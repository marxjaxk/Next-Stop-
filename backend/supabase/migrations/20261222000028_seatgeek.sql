-- SeatGeek as a second source for Around town (concerts, sports, comedy, theater) in every city.
-- Same pattern as Ticketmaster: the admin pastes the Client ID in the dashboard (stored in ns_config 'sg_key'),
-- and the areas people look at get asked about every 4 hours. Nothing runs until a Client ID is set.

alter table public.ns_feeds drop constraint if exists ns_feeds_kind_check;
alter table public.ns_feeds add constraint ns_feeds_kind_check check (kind in ('civic_rss','ics','ticketmaster','seatgeek'));

insert into public.ns_feeds(kind, url, source, cat, active)
select 'seatgeek', null, 'SeatGeek', 'music', false
where not exists (select 1 from public.ns_feeds where kind = 'seatgeek');

create or replace function public.ns_sg_url(p_lat double precision, p_lng double precision) returns text
language plpgsql stable security definer set search_path = public as $$
declare k text;
begin
  select value into k from ns_config where key = 'sg_key';
  if k is null then return null; end if;
  return 'https://api.seatgeek.com/2/events?client_id=' || k
      || '&lat=' || round(p_lat::numeric, 3) || '&lon=' || round(p_lng::numeric, 3)
      || '&range=40mi&per_page=150&sort=datetime_utc.asc'
      || '&datetime_utc.gte=' || to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS')
      || '&datetime_utc.lte=' || to_char((now() + interval '60 days') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS');
end $$;

-- read one SeatGeek answer
create or replace function public.ns_feed_ingest_sg(f public.ns_feeds, p_body text) returns int
language plpgsql security definer set search_path = public as $$
declare n int := 0; x jsonb; v jsonb; s timestamptz; tz text; typ text; price text; c text; la double precision; lo double precision;
begin
  for x in select * from jsonb_array_elements(coalesce((p_body::jsonb) -> 'events', '[]'::jsonb)) loop
    v := x -> 'venue';
    if coalesce((x ->> 'datetime_tbd')::boolean, false) then continue; end if;
    tz := coalesce(nullif(v ->> 'timezone', ''), 'America/Chicago');
    begin
      if coalesce((x ->> 'time_tbd')::boolean, false) then
        s := ((x ->> 'datetime_local')::date + time '19:00') at time zone tz;
      else
        s := (x ->> 'datetime_utc')::timestamp at time zone 'UTC';
      end if;
      la := nullif(v #>> '{location,lat}','')::double precision; lo := nullif(v #>> '{location,lon}','')::double precision;
    exception when others then continue; end;
    -- already listed from Ticketmaster or a calendar: same venue, within 15 minutes
    if exists(select 1 from local_events e where e.feed_id is distinct from f.id and lower(e.place) = lower(v ->> 'name')
              and e.starts_at between s - interval '15 minutes' and s + interval '15 minutes') then continue; end if;
    typ := coalesce(x ->> 'type', '');
    price := case when (x #>> '{stats,lowest_price}') ~ '^[0-9.]+$' then 'From $' || round((x #>> '{stats,lowest_price}')::numeric) else 'Tickets' end;
    n := n + ns_feed_upsert(f, 'sg:' || (x ->> 'id'), x ->> 'title', s, null,
                            v ->> 'name', concat_ws(', ', nullif(v ->> 'address',''), nullif(v ->> 'extended_address','')),
                            x ->> 'url', price, concat_ws(', ', nullif(v ->> 'city',''), nullif(v ->> 'state','')), la, lo);
    c := case when typ in ('concert','music_festival','classical','classical_opera','classical_orchestral_instrumental','classical_vocal') then 'music'
              when typ in ('comedy','theater','broadway_tickets_national','dance_performance_tour','cirque_du_soleil','film','literary') then 'art'
              when typ ~ '(^|_)(nba|nfl|mlb|nhl|mls|ncaa|wnba|soccer|sports|baseball|football|basketball|hockey|racing|nascar|golf|tennis|wrestling|boxing|mma|ufc|rodeo|motocross|monster_truck)' then 'active'
              when typ = 'family' then 'social' end;
    if c is not null then update local_events set cat = c where ext_id = 'sg:' || (x ->> 'id'); end if;   -- SeatGeek's own type beats a guess from the title
    if typ = 'family' then update local_events set ages = coalesce(ages, 'family') where ext_id = 'sg:' || (x ->> 'id'); end if;
  end loop;
  update ns_feeds set last_ok = now(), last_count = n, last_error = null where id = f.id;
  return n;
exception when others then
  update ns_feeds set last_error = left(sqlerrm, 200) where id = f.id;
  return 0;
end $$;

-- the existing reader handles RSS, calendars and Ticketmaster; send SeatGeek answers to the new one
do $$ begin
  if not exists(select 1 from pg_proc p join pg_namespace s on s.oid = p.pronamespace where s.nspname = 'public' and p.proname = 'ns_feed_ingest_base') then
    alter function public.ns_feed_ingest(bigint, text) rename to ns_feed_ingest_base;
  end if;
end $$;
create or replace function public.ns_feed_ingest(p_feed bigint, p_body text) returns int
language plpgsql security definer set search_path = public as $$
declare f ns_feeds;
begin
  select * into f from ns_feeds where id = p_feed;
  if f.id is null or p_body is null then return 0; end if;
  if f.kind = 'seatgeek' then return ns_feed_ingest_sg(f, p_body); end if;
  return ns_feed_ingest_base(p_feed, p_body);
end $$;

-- ask Ticketmaster and SeatGeek (whichever have keys) about one area
create or replace function public.ns_fetch_area(p_cell text, p_fresh boolean default false) returns boolean
language plpgsql security definer set search_path = public as $$
declare a ns_event_areas; f ns_feeds; u text; rid bigint; b ns_fetch_budget; d date := (now() at time zone 'UTC')::date; sent boolean := false;
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return false; end if;
  select * into a from ns_event_areas where cell = p_cell;
  if a.cell is null then return false; end if;
  for f in select * from ns_feeds where kind in ('ticketmaster','seatgeek') and active order by id loop
    u := case f.kind when 'ticketmaster' then ns_tm_url(a.lat, a.lng) else ns_sg_url(a.lat, a.lng) end;
    if u is null then continue; end if;
    insert into ns_fetch_budget(day) values (d) on conflict (day) do nothing;
    select * into b from ns_fetch_budget where day = d for update;
    if b.n >= 5000 or (p_fresh and b.fresh >= 500) then exit; end if;
    update ns_fetch_budget set n = n + 1, fresh = fresh + case when p_fresh then 1 else 0 end where day = d;
    execute 'select net.http_get(url := $1, timeout_milliseconds := 20000)' into rid using u;
    insert into ns_feed_requests(request_id, feed_id, cell) values (rid, f.id, a.cell) on conflict do nothing;
    sent := true;
  end loop;
  delete from ns_fetch_budget where day < d - 7;
  if sent then update ns_event_areas set last_fetched = now() where cell = a.cell; end if;
  return sent;
end $$;

create or replace function public.feeds_fetch() returns int
language plpgsql security definer set search_path = public as $$
declare f ns_feeds; rid bigint; n int := 0; c text;
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return 0; end if;
  delete from ns_feed_requests where at < now() - interval '1 day';
  delete from ns_event_areas where last_seen < now() - interval '30 days';
  for f in select * from ns_feeds where active and kind not in ('ticketmaster','seatgeek') and url is not null loop
    begin
      execute 'select net.http_get(url := $1, timeout_milliseconds := 20000)' into rid using f.url;
      insert into ns_feed_requests(request_id, feed_id) values (rid, f.id) on conflict do nothing;
      n := n + 1;
    exception when others then update ns_feeds set last_error = left(sqlerrm, 200) where id = f.id;
    end;
  end loop;
  for c in select cell from ns_event_areas
            where last_seen > now() - interval '7 days' and (last_fetched is null or last_fetched < now() - interval '4 hours')
            order by last_fetched nulls first limit 150 loop
    begin if ns_fetch_area(c) then n := n + 1; end if; exception when others then null; end;
  end loop;
  return n;
end $$;

revoke execute on function public.ns_sg_url(double precision,double precision), public.ns_feed_ingest_sg(public.ns_feeds,text),
  public.ns_feed_ingest(bigint,text), public.ns_feed_ingest_base(bigint,text), public.ns_fetch_area(text,boolean), public.feeds_fetch()
  from public, anon, authenticated;

-- ---------- admin ----------
create or replace function public.admin_feeds() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(json_build_object('id',id,'kind',kind,'url',url,'source',source,'active',active,
    'last_ok',last_ok,'last_count',last_count,'last_error',last_error,
    'has_key', case kind when 'ticketmaster' then exists(select 1 from ns_config where key='tm_key')
                         when 'seatgeek' then exists(select 1 from ns_config where key='sg_key') end,
    'areas', case when kind in ('ticketmaster','seatgeek') then (select count(*) from ns_event_areas where last_seen > now() - interval '7 days') end) order by id) from ns_feeds), '[]'::json);
end $$;

create or replace function public.admin_feed_set(p_id bigint, p_active boolean, p_remove boolean default false) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  if p_remove then
    delete from local_events where feed_id = p_id;
    delete from ns_feeds where id = p_id and kind not in ('ticketmaster','seatgeek');
    update ns_feeds set active = false where id = p_id;
  else
    update ns_feeds set active = p_active where id = p_id;
  end if;
end $$;

create or replace function public.admin_set_sg_key(p_key text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_key := btrim(coalesce(p_key,''));
  if p_key !~ '^[A-Za-z0-9_=-]{12,100}$' then raise exception 'That doesn''t look like a SeatGeek Client ID' using errcode='P0001'; end if;
  insert into ns_config(key, value) values ('sg_key', p_key) on conflict (key) do update set value = excluded.value;
  update ns_feeds set active = true where kind = 'seatgeek';
  update ns_event_areas set last_fetched = null;
  perform feeds_fetch();
end $$;
revoke execute on function public.admin_feeds(), public.admin_feed_set(bigint,boolean,boolean), public.admin_set_sg_key(text) from public, anon;
grant execute on function public.admin_feeds(), public.admin_feed_set(bigint,boolean,boolean), public.admin_set_sg_key(text) to authenticated;
