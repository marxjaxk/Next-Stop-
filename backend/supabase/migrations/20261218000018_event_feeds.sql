-- Keeps "Around town" filled automatically, wherever the user is.
-- Each user's app asks events_near(lat, lng). That marks their area (a ~35-mile grid cell) as wanted; areas people
-- use get their Ticketmaster events fetched and refreshed every few hours, so St. Louis, Denver or any city works.
-- Every 4 hours the database fetches each active feed (pg_net), and every 5 minutes it reads the answers
-- and adds or updates events in local_events. Past events drop off by themselves.
-- Feed kinds:
--   civic_rss    : CivicEngage calendar RSS (City of Springfield, Park Board, ...)
--   ics          : any iCal / Google Calendar link
--   ticketmaster : Ticketmaster Discovery API around Springfield (needs a key, set from the admin dashboard)

alter table public.local_events add column if not exists ext_id text;
alter table public.local_events add column if not exists feed_id bigint;
alter table public.local_events add column if not exists lat double precision;
alter table public.local_events add column if not exists lng double precision;
update public.local_events set lat = 37.209, lng = -93.292 where lat is null and city ilike 'Springfield, MO%';
create index if not exists local_events_geo on public.local_events(lat, lng);
grant insert (lat, lng), update (lat, lng) on public.local_events to authenticated;

-- areas people are looking at (grid cells about 35 miles across)
create table if not exists public.ns_event_areas (
  cell         text primary key,
  lat          double precision not null,
  lng          double precision not null,
  last_seen    timestamptz not null default now(),
  last_fetched timestamptz,
  created_by   uuid,
  created_at   timestamptz not null default now()
);
-- how many Ticketmaster calls went out each day (Ticketmaster allows 5,000; we stop at 3,000)
create table if not exists public.ns_fetch_budget (day date primary key, n int not null default 0, fresh int not null default 0);
alter table public.ns_fetch_budget enable row level security;
revoke all on public.ns_fetch_budget from anon, authenticated;
alter table public.ns_event_areas enable row level security;
revoke all on public.ns_event_areas from anon, authenticated;
create unique index if not exists local_events_ext on public.local_events(ext_id);

create table if not exists public.ns_feeds (
  id          bigint generated always as identity primary key,
  kind        text not null check (kind in ('civic_rss','ics','ticketmaster')),
  url         text check (url is null or (url ~ '^https://' and char_length(url) <= 500)),
  source      text not null check (char_length(source) between 1 and 80),
  city        text not null default 'Springfield, MO' check (char_length(city) <= 80),
  cat         text not null default 'social' check (cat in ('social','music','art','food','active','outdoors','night','learn')),
  lat         double precision not null default 37.209,
  lng         double precision not null default -93.292,
  active      boolean not null default true,
  last_ok     timestamptz,
  last_count  int,
  last_error  text,
  created_at  timestamptz not null default now(),
  unique (kind, url)
);
alter table public.ns_feeds enable row level security;          -- no policies: admin functions below only
revoke all on public.ns_feeds from anon, authenticated;

create table if not exists public.ns_feed_requests (
  request_id bigint primary key,
  feed_id    bigint not null references public.ns_feeds(id) on delete cascade,
  cell       text,
  at         timestamptz not null default now()
);
alter table public.ns_feed_requests enable row level security;
revoke all on public.ns_feed_requests from anon, authenticated;

insert into public.ns_feeds(kind, url, source, cat) values
  ('civic_rss', 'https://www.springfieldmo.gov/RSSFeed.aspx?ModID=58&CID=Permitted-Events-52', 'City of Springfield', 'social')
on conflict (kind, url) do nothing;
insert into public.ns_feeds(kind, url, source, cat, active)
  select 'ticketmaster', null, 'Ticketmaster', 'music', false
  where not exists (select 1 from public.ns_feeds where kind = 'ticketmaster');

-- ---------- helpers ----------
create or replace function public.ns_unescape(t text) returns text
language sql immutable set search_path = public as $$
  select nullif(btrim(regexp_replace(replace(replace(replace(replace(replace(replace(coalesce(t,''),
    '&lt;','<'),'&gt;','>'),'&quot;','"'),'&#39;',''''),'&apos;',''''),'&amp;','&'), '\s+', ' ', 'g')), '')
$$;

create or replace function public.ns_guess_cat(t text, fallback text) returns text
language sql immutable set search_path = public as $$
  select case
    when t ~* '(new year|nye|party|comedy|comedian|dj |night ?club|bar crawl|pub crawl)' then 'night'
    when t ~* '(concert|music|band|symphony|orchestra|jazz|choir|chorus|blues|bluegrass|live at|tour\M)' then 'music'
    when t ~* '(theat|ballet|musical|broadway|film|movie|museum|gallery|art |arts|opera|dance|nutcracker)' then 'art'
    when t ~* '(\mrun\M|5k|10k|race|marathon|walk\M|ride\M|bike|basketball|football|soccer|hockey|baseball|volleyball|bears|tournament|yoga|fitness|skate)' then 'active'
    when t ~* '(food|taste|brew|wine|beer|market|chili|bbq|barbecue|cook|dinner|brunch|festival of)' then 'food'
    when t ~* '(park|trail|hike|nature|garden|lake|outdoor|camp out|fishing|kayak|float)' then 'outdoors'
    when t ~* '(class|workshop|lecture|library|learn|seminar|talk\M)' then 'learn'
    else coalesce(fallback,'social') end
$$;

-- add or update one event from a feed (a duplicate of a hand-added event is skipped)
create or replace function public.ns_feed_upsert(p_feed public.ns_feeds, p_ext text, p_title text, p_start timestamptz, p_end timestamptz,
  p_place text, p_address text, p_url text, p_price text, p_city text, p_lat double precision default null, p_lng double precision default null) returns int
language plpgsql security definer set search_path = public as $$
begin
  p_title := left(ns_unescape(p_title), 120);
  if p_title is null or char_length(p_title) < 3 or p_start is null then return 0; end if;
  if coalesce(p_end, p_start) < now() - interval '6 hours' or p_start > now() + interval '120 days' then return 0; end if;
  if p_end is not null and p_end <= p_start then p_end := null; end if;
  if p_url is not null and (p_url !~ '^https://' or char_length(p_url) > 400) then p_url := null; end if;
  begin
    insert into local_events(title, starts_at, ends_at, place, address, cat, price_text, url, source, city, ext_id, feed_id, lat, lng)
    values (p_title, p_start, p_end, left(ns_unescape(p_place),160), left(ns_unescape(p_address),200),
            ns_guess_cat(p_title, p_feed.cat), left(p_price,60), p_url, left(p_feed.source,80),
            left(coalesce(nullif(p_city,''), p_feed.city),80), left(p_ext,300), p_feed.id,
            coalesce(p_lat, p_feed.lat), coalesce(p_lng, p_feed.lng))
    on conflict (ext_id) do update set title = excluded.title, starts_at = excluded.starts_at, ends_at = excluded.ends_at,
      place = excluded.place, address = excluded.address, price_text = excluded.price_text, url = excluded.url,
      lat = excluded.lat, lng = excluded.lng, city = excluded.city;
  exception when unique_violation then return 0;   -- same title and time already listed
  end;
  return 1;
end $$;

-- ---------- reading each kind of feed ----------
create or replace function public.ns_feed_ingest(p_feed bigint, p_body text) returns int
language plpgsql security definer set search_path = public as $$
declare f ns_feeds; n int := 0; it xml; doc xml; tx text; d1 text; d2 text; t1 text; t2 text; loc text; lnk text;
        s timestamptz; e timestamptz; ev text; ln text; k text; v text; summary text; dtstart text; dtend text; location text; url text; uid text;
        j jsonb; x jsonb; venue jsonb; seg text; price text;
begin
  select * into f from ns_feeds where id = p_feed;
  if f.id is null or p_body is null then return 0; end if;

  if f.kind = 'civic_rss' then
    begin doc := p_body::xml; exception when others then raise exception 'not valid RSS'; end;
    foreach it in array xpath('/rss/channel/item', doc) loop
      tx  := ns_unescape((xpath('/*/title/text()', it))[1]::text);
      lnk := ns_unescape((xpath('/*/link/text()', it))[1]::text);
      d1  := ns_unescape((xpath('/*/*[local-name()="EventDates"]/text()', it))[1]::text);
      t1  := ns_unescape((xpath('/*/*[local-name()="EventTimes"]/text()', it))[1]::text);
      loc := ns_unescape((xpath('/*/*[local-name()="Location"]/text()', it))[1]::text);
      if d1 is null then continue; end if;
      d2 := nullif(btrim(split_part(d1, ' - ', 2)), ''); d1 := btrim(split_part(d1, ' - ', 1));
      t2 := nullif(btrim(split_part(coalesce(t1,''), ' - ', 2)), ''); t1 := nullif(btrim(split_part(coalesce(t1,''), ' - ', 1)), '');
      if t1 is null or t1 !~* '^\d{1,2}:\d{2} ?(am|pm)$' then t1 := '09:00 AM'; t2 := null; end if;
      begin
        s := (to_timestamp(d1 || ' ' || t1, 'FMMonth FMDD, YYYY HH12:MI AM')::timestamp) at time zone 'America/Chicago';
        e := case when t2 ~* '^\d{1,2}:\d{2} ?(am|pm)$'
                  then (to_timestamp(coalesce(d2, d1) || ' ' || t2, 'FMMonth FMDD, YYYY HH12:MI AM')::timestamp) at time zone 'America/Chicago' end;
      exception when others then continue; end;
      if t2 ~* '11:59 ?pm' then e := null; end if;                        -- CivicEngage's "until end of day"
      loc := regexp_replace(coalesce(loc,''), '<br\s*/?>', '|', 'gi'); loc := regexp_replace(loc, '<[^>]*>', '', 'g');
      n := n + ns_feed_upsert(f, 'rss:' || coalesce(lnk, tx) || ':' || extract(epoch from s)::bigint, tx, s, e,
                              nullif(btrim(split_part(loc, '|', 1)), ''), nullif(btrim(replace(substr(loc, position('|' in loc) + 1), '|', ', ')), ''),
                              lnk, null, null);
    end loop;

  elsif f.kind = 'ics' then
    p_body := regexp_replace(replace(p_body, E'\r\n', E'\n'), E'\n[ \t]', '', 'g');     -- unfold long lines
    foreach ev in array coalesce((select array_agg(q.part) from (select part from regexp_split_to_table(p_body, 'BEGIN:VEVENT') as part offset 1) q), '{}'::text[]) loop
      ev := split_part(ev, 'END:VEVENT', 1);
      summary := null; dtstart := null; dtend := null; location := null; url := null; uid := null;
      foreach ln in array string_to_array(ev, E'\n') loop
        k := upper(split_part(split_part(ln, ':', 1), ';', 1)); v := substr(ln, position(':' in ln) + 1);
        if k = 'SUMMARY' then summary := v;
        elsif k = 'DTSTART' then dtstart := v;
        elsif k = 'DTEND' then dtend := v;
        elsif k = 'LOCATION' then location := v;
        elsif k = 'URL' then url := v;
        elsif k = 'UID' then uid := v; end if;
      end loop;
      summary := replace(replace(replace(replace(coalesce(summary,''), '\,', ','), '\;', ';'), '\n', ' '), '\\', '\');
      location := replace(replace(replace(coalesce(location,''), '\,', ','), '\;', ';'), '\n', ', ');
      begin
        s := case when dtstart ~ '^\d{8}T\d{6}Z$' then to_timestamp(dtstart, 'YYYYMMDD"T"HH24MISS"Z"')::timestamp at time zone 'UTC'
                  when dtstart ~ '^\d{8}T\d{6}$'  then to_timestamp(dtstart, 'YYYYMMDD"T"HH24MISS')::timestamp at time zone 'America/Chicago'
                  when dtstart ~ '^\d{8}$'         then (to_date(dtstart, 'YYYYMMDD') + time '09:00') at time zone 'America/Chicago' end;
        e := case when dtend ~ '^\d{8}T\d{6}Z$' then to_timestamp(dtend, 'YYYYMMDD"T"HH24MISS"Z"')::timestamp at time zone 'UTC'
                  when dtend ~ '^\d{8}T\d{6}$'  then to_timestamp(dtend, 'YYYYMMDD"T"HH24MISS')::timestamp at time zone 'America/Chicago' end;
      exception when others then continue; end;
      n := n + ns_feed_upsert(f, 'ics:' || f.id || ':' || coalesce(nullif(btrim(uid),'') || ':' || to_char(s at time zone 'America/Chicago','YYYYMMDD'), summary || ':' || coalesce(extract(epoch from s)::bigint, 0)), summary, s, e,
                              nullif(btrim(split_part(location, ',', 1)), ''), nullif(btrim(location), ''), nullif(btrim(url), ''), null, null);
    end loop;

  elsif f.kind = 'ticketmaster' then
    j := p_body::jsonb;
    for x in select * from jsonb_array_elements(coalesce(j #> '{_embedded,events}', '[]'::jsonb)) loop
      venue := x #> '{_embedded,venues,0}';
      begin
        s := coalesce((x #>> '{dates,start,dateTime}')::timestamptz,
                      ((x #>> '{dates,start,localDate}') || ' ' || coalesce(x #>> '{dates,start,localTime}', '19:00:00'))::timestamp at time zone 'America/Chicago');
      exception when others then continue; end;
      seg := x #>> '{classifications,0,segment,name}';
      price := case when (x #>> '{priceRanges,0,min}') is not null then 'From $' || round((x #>> '{priceRanges,0,min}')::numeric) else 'Tickets' end;
      n := n + ns_feed_upsert(f, 'tm:' || (x ->> 'id'), x ->> 'name', s, null,
                              venue ->> 'name', concat_ws(', ', venue #>> '{address,line1}', venue #>> '{city,name}', venue #>> '{state,stateCode}'),
                              x ->> 'url', price, concat_ws(', ', venue #>> '{city,name}', venue #>> '{state,stateCode}'),
                              nullif(venue #>> '{location,latitude}','')::double precision, nullif(venue #>> '{location,longitude}','')::double precision);
      -- category from Ticketmaster when the title alone doesn't say
      update local_events set cat = case seg when 'Music' then 'music' when 'Sports' then 'active' when 'Arts & Theatre' then 'art' when 'Film' then 'art' else cat end
       where ext_id = 'tm:' || (x ->> 'id') and cat = 'social';
    end loop;
  end if;

  update ns_feeds set last_ok = now(), last_count = n, last_error = null where id = f.id;
  return n;
exception when others then
  update ns_feeds set last_error = left(sqlerrm, 200) where id = p_feed;
  return 0;
end $$;

-- ---------- fetching (needs pg_net, i.e. on Supabase) ----------
create or replace function public.ns_tm_url(p_lat double precision, p_lng double precision) returns text
language plpgsql stable security definer set search_path = public as $$
declare k text;
begin
  select value into k from ns_config where key = 'tm_key';
  if k is null then return null; end if;
  return 'https://app.ticketmaster.com/discovery/v2/events.json?apikey=' || k
      || '&latlong=' || round(p_lat::numeric, 3) || ',' || round(p_lng::numeric, 3)
      || '&radius=40&unit=miles&size=150&sort=date,asc&endDateTime=' || to_char((now() + interval '60 days') at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
end $$;

-- ask Ticketmaster about one area now (used by the job and the first time someone looks at a new area)
create or replace function public.ns_fetch_area(p_cell text, p_fresh boolean default false) returns boolean
language plpgsql security definer set search_path = public as $$
declare a ns_event_areas; f ns_feeds; u text; rid bigint; b ns_fetch_budget; d date := (now() at time zone 'UTC')::date;
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return false; end if;
  select * into a from ns_event_areas where cell = p_cell;
  select * into f from ns_feeds where kind = 'ticketmaster' and active limit 1;
  if a.cell is null or f.id is null then return false; end if;
  u := ns_tm_url(a.lat, a.lng);
  if u is null then return false; end if;
  insert into ns_fetch_budget(day) values (d) on conflict (day) do nothing;
  select * into b from ns_fetch_budget where day = d for update;
  if b.n >= 3000 or (p_fresh and b.fresh >= 300) then return false; end if;
  update ns_fetch_budget set n = n + 1, fresh = fresh + case when p_fresh then 1 else 0 end where day = d;
  delete from ns_fetch_budget where day < d - 7;
  execute 'select net.http_get(url := $1, timeout_milliseconds := 20000)' into rid using u;
  insert into ns_feed_requests(request_id, feed_id, cell) values (rid, f.id, a.cell) on conflict do nothing;
  update ns_event_areas set last_fetched = now() where cell = a.cell;
  return true;
end $$;

create or replace function public.feeds_fetch() returns int
language plpgsql security definer set search_path = public as $$
declare f ns_feeds; rid bigint; n int := 0; c text;
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return 0; end if;
  delete from ns_feed_requests where at < now() - interval '1 day';
  delete from ns_event_areas where last_seen < now() - interval '30 days';
  for f in select * from ns_feeds where active and kind <> 'ticketmaster' and url is not null loop
    begin
      execute 'select net.http_get(url := $1, timeout_milliseconds := 20000)' into rid using f.url;
      insert into ns_feed_requests(request_id, feed_id) values (rid, f.id) on conflict do nothing;
      n := n + 1;
    exception when others then update ns_feeds set last_error = left(sqlerrm, 200) where id = f.id;
    end;
  end loop;
  -- areas people looked at this week, stalest first (Ticketmaster allows 5,000 calls a day; this stays far below)
  for c in select cell from ns_event_areas
            where last_seen > now() - interval '7 days' and (last_fetched is null or last_fetched < now() - interval '4 hours')
            order by last_fetched nulls first limit 150 loop
    begin if ns_fetch_area(c) then n := n + 1; end if; exception when others then null; end;
  end loop;
  return n;
end $$;

create or replace function public.feeds_process() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; st int; body text;
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return 0; end if;
  for r in select * from ns_feed_requests order by at loop
    begin
      execute 'select status_code, content from net._http_response where id = $1' into st, body using r.request_id;
    exception when others then st := null; body := null; end;
    if st is null and r.at > now() - interval '10 minutes' then continue; end if;   -- not answered yet
    if st between 200 and 299 and octet_length(coalesce(body,'')) > 5000000 then
      update ns_feeds set last_error = 'Feed too large (over 5 MB), skipped' where id = r.feed_id;
    elsif st between 200 and 299 then n := n + ns_feed_ingest(r.feed_id, body);
    elsif st = 429 and r.cell is not null then update ns_event_areas set last_fetched = null where cell = r.cell;   -- try again later
    else update ns_feeds set last_error = 'Feed answered ' || coalesce(st::text, 'nothing') where id = r.feed_id; end if;
    delete from ns_feed_requests where request_id = r.request_id;
  end loop;
  delete from local_events where ext_id is not null and coalesce(ends_at, starts_at) < now() - interval '2 days';
  return n;
end $$;

revoke execute on function public.ns_tm_url(double precision,double precision), public.ns_fetch_area(text,boolean) from public, anon, authenticated;
revoke execute on function public.ns_feed_upsert(public.ns_feeds,text,text,timestamptz,timestamptz,text,text,text,text,text,double precision,double precision),
  public.ns_feed_ingest(bigint,text), public.feeds_fetch(), public.feeds_process()
  from public, anon, authenticated;

do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-feeds-fetch','7 */4 * * *','select public.feeds_fetch();')$j$;
    execute $j$select cron.schedule('ns-feeds-process','*/5 * * * *','select public.feeds_process();')$j$;
  end if;
end $$;
select public.feeds_fetch();      -- first pull right away

-- ---------- what the app calls: events near a spot ----------
create or replace function public.events_near(p_lat double precision, p_lng double precision, p_miles int default 40) returns setof public.local_events
language plpgsql security definer set search_path = public as $$
declare c text; a ns_event_areas; dlat double precision; dlng double precision; me uuid := auth.uid();
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then return; end if;
  p_miles := least(greatest(coalesce(p_miles, 40), 5), 75);
  c := (round(p_lat * 2) / 2)::text || ',' || (round(p_lng * 2) / 2)::text;
  -- only signed-in people in the US and Canada can add an area to keep up to date (at most 10 new areas each a day)
  if me is not null and p_lat between 18 and 72 and p_lng between -170 and -50 then
    if exists(select 1 from ns_event_areas where cell = c) then
      update ns_event_areas set last_seen = now() where cell = c returning * into a;
    elsif (select count(*) from ns_event_areas where created_by = me and created_at > now() - interval '1 day') < 10 then
      insert into ns_event_areas(cell, lat, lng, created_by) values (c, round(p_lat * 2) / 2, round(p_lng * 2) / 2, me)
      on conflict (cell) do update set last_seen = now() returning * into a;
    end if;
    -- a brand-new area: fetch right away (within a daily budget and 20 a minute across everyone)
    if a.cell is not null and a.last_fetched is null and (select count(*) from ns_event_areas where last_fetched > now() - interval '1 minute') < 20 then
      begin perform ns_fetch_area(c, true); exception when others then null; end;
    end if;
  end if;
  dlat := p_miles / 69.0; dlng := p_miles / greatest(1, 69.0 * cos(radians(p_lat)));
  return query
    select * from local_events e
     where coalesce(e.ends_at, e.starts_at) > now() - interval '3 hours'
       and e.starts_at < now() + interval '60 days'
       and e.lat between p_lat - dlat and p_lat + dlat and e.lng between p_lng - dlng and p_lng + dlng
       and 3959 * 2 * asin(sqrt(power(sin(radians(e.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(e.lat)) * power(sin(radians(e.lng - p_lng) / 2), 2))) <= p_miles
     order by e.starts_at
     limit 250;
end $$;
revoke execute on function public.events_near(double precision,double precision,int) from public;
grant execute on function public.events_near(double precision,double precision,int) to anon, authenticated;

-- people don't need to see which admin added an event
revoke select on public.local_events from anon, authenticated;
grant select (id, title, starts_at, ends_at, place, address, cat, price_text, url, source, city, created_at, ext_id, feed_id, lat, lng) on public.local_events to anon, authenticated;

-- belt and braces: app users never touch pg_net directly (the request log holds the Ticketmaster key)
do $$ begin
  if exists(select 1 from pg_namespace where nspname = 'net') then
    execute 'revoke all on schema net from anon, authenticated';
    execute 'revoke all on all tables in schema net from anon, authenticated';
  end if;
end $$;

-- ---------- admin controls (dashboard) ----------
create or replace function public.admin_feeds() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(json_build_object('id',id,'kind',kind,'url',url,'source',source,'active',active,
    'last_ok',last_ok,'last_count',last_count,'last_error',last_error,
    'has_key', case when kind='ticketmaster' then exists(select 1 from ns_config where key='tm_key') end,
    'areas', case when kind='ticketmaster' then (select count(*) from ns_event_areas where last_seen > now() - interval '7 days') end) order by id) from ns_feeds), '[]'::json);
end $$;

create or replace function public.admin_feed_add(p_url text, p_source text) returns bigint
language plpgsql security definer set search_path = public as $$
declare v_kind text; v_id bigint;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_url := btrim(coalesce(p_url,'')); p_url := regexp_replace(p_url, '^webcal://', 'https://', 'i');
  if p_url !~ '^https://' or char_length(p_url) > 500 then raise exception 'Paste a link that starts with https://' using errcode='P0001'; end if;
  v_kind := case when p_url ~* 'RSSFeed\.aspx' then 'civic_rss' else 'ics' end;
  insert into ns_feeds(kind, url, source) values (v_kind, p_url, left(coalesce(nullif(btrim(p_source),''),'Calendar'),80))
  on conflict (kind, url) do update set active = true returning id into v_id;
  perform feeds_fetch();
  return v_id;
end $$;

create or replace function public.admin_feed_set(p_id bigint, p_active boolean, p_remove boolean default false) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  if p_remove then
    delete from local_events where feed_id = p_id;
    delete from ns_feeds where id = p_id and kind <> 'ticketmaster';
    update ns_feeds set active = false where id = p_id;
  else
    update ns_feeds set active = p_active where id = p_id;
  end if;
end $$;

create or replace function public.admin_set_tm_key(p_key text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_key := btrim(coalesce(p_key,''));
  if p_key !~ '^[A-Za-z0-9]{16,64}$' then raise exception 'That doesn''t look like a Ticketmaster Consumer Key' using errcode='P0001'; end if;
  insert into ns_config(key, value) values ('tm_key', p_key) on conflict (key) do update set value = excluded.value;
  update ns_feeds set active = true where kind = 'ticketmaster';
  update ns_event_areas set last_fetched = null;
  perform feeds_fetch();
end $$;

create or replace function public.admin_feeds_refresh() returns int
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return feeds_fetch();
end $$;

revoke execute on function public.admin_feeds(), public.admin_feed_add(text,text), public.admin_feed_set(bigint,boolean,boolean),
  public.admin_set_tm_key(text), public.admin_feeds_refresh() from public, anon;
grant execute on function public.admin_feeds(), public.admin_feed_add(text,text), public.admin_feed_set(bigint,boolean,boolean),
  public.admin_set_tm_key(text), public.admin_feeds_refresh() to authenticated;
