-- Ages on events: 'all' (all ages), 'family' (good for kids), '18+', '21+', or null (not listed).
-- Businesses pick it when they post; for city feeds and Ticketmaster we read it from the title ("21+", "All ages", "Family", "Kids").
alter table public.local_events add column if not exists ages text check (ages is null or ages in ('all','family','18+','21+'));
grant select (ages) on public.local_events to anon, authenticated;

create or replace function public.ns_guess_ages(p text) returns text
language sql immutable as $$
  select case
    when p ~* '(\m21\s*(\+|and\s+(over|up|older)|&\s*(over|up))|\mover\s+21\M|\mages?\s+21\M)' then '21+'
    when p ~* '(\m18\s*(\+|and\s+(over|up|older)|&\s*(over|up))|\mover\s+18\M|\mages?\s+18\M)' then '18+'
    when p ~* '\mall[\s-]+ages\M' then 'all'
    when p ~* '(\mfamily[\s-]+(friendly|fun|night|day|event|movie|festival|skate|swim|craft)|\mfor\s+(the\s+)?(whole\s+)?family\M|\m(families|kids|children|childrens|toddlers?|storytime|preschool|tots)\M|\mstory\s+time\M)' then 'family'
    else null end
$$;

create or replace function public.local_events_ages() returns trigger
language plpgsql as $$
begin
  if new.ages is null then
    new.ages := ns_guess_ages(coalesce(new.title,'')||' '||coalesce(new.price_text,''));
    if new.ages = 'family' and coalesce(new.cat,'') in ('music','night') then new.ages := null; end if;   -- "Kid Rock" is not a kids' show
  end if;
  return new;
end $$;
drop trigger if exists local_events_ages on public.local_events;
create trigger local_events_ages before insert or update of title, ages on public.local_events for each row execute function public.local_events_ages();
update public.local_events set ages = ns_guess_ages(coalesce(title,'')||' '||coalesce(price_text,'')) where ages is null;
update public.local_events set ages = null where ages = 'family' and cat in ('music','night');

-- events_near: same as before, plus the ages column
create or replace function public.events_near(p_lat double precision, p_lng double precision, p_miles int default 40) returns setof public.local_events
language plpgsql security definer set search_path = public as $$
declare c text; a ns_event_areas; dlat double precision; dlng double precision; me uuid := auth.uid();
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then return; end if;
  p_miles := least(greatest(coalesce(p_miles, 40), 5), 75);
  c := (round(p_lat * 2) / 2)::text || ',' || (round(p_lng * 2) / 2)::text;
  if me is not null and p_lat between 18 and 72 and p_lng between -170 and -50 then
    if exists(select 1 from ns_event_areas where cell = c) then
      update ns_event_areas set last_seen = now() where cell = c returning * into a;
    elsif (select count(*) from ns_event_areas where created_by = me and created_at > now() - interval '1 day') < 10 then
      insert into ns_event_areas(cell, lat, lng, created_by) values (c, round(p_lat * 2) / 2, round(p_lng * 2) / 2, me)
      on conflict (cell) do update set last_seen = now() returning * into a;
    end if;
    if a.cell is not null and a.last_fetched is null and (select count(*) from ns_event_areas where last_fetched > now() - interval '1 minute') < 20 then
      begin perform ns_fetch_area(c, true); exception when others then null; end;
    end if;
  end if;
  dlat := p_miles / 69.0; dlng := p_miles / greatest(1, 69.0 * cos(radians(p_lat)));
  return query
    select e.id, e.title, e.starts_at, e.ends_at, e.place, e.address, e.cat, e.price_text, e.url, e.source, e.city,
           null::uuid, e.created_at, e.ext_id, e.feed_id, e.lat, e.lng, e.business_id, e.featured, e.ages
      from local_events e
     where coalesce(e.ends_at, e.starts_at) > now() - interval '3 hours'
       and e.starts_at < now() + interval '60 days'
       and biz_ok(e.business_id)
       and e.lat between p_lat - dlat and p_lat + dlat and e.lng between p_lng - dlng and p_lng + dlng
       and 3959 * 2 * asin(sqrt(power(sin(radians(e.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(e.lat)) * power(sin(radians(e.lng - p_lng) / 2), 2))) <= p_miles
     order by e.starts_at
     limit 250;
end $$;
revoke execute on function public.events_near(double precision,double precision,int) from public;
grant execute on function public.events_near(double precision,double precision,int) to anon, authenticated;

-- businesses choose the ages when they post (new last argument)
drop function if exists public.biz_event_save(uuid,bigint,text,timestamptz,timestamptz,text,text,text,double precision,double precision,text,text,text);
create or replace function public.biz_event_save(p_business uuid, p_id bigint, p_title text, p_starts timestamptz, p_ends timestamptz,
  p_place text, p_address text, p_city text, p_lat double precision, p_lng double precision, p_cat text, p_price text, p_url text, p_ages text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare b businesses; me uuid := auth.uid(); cap int; v_id bigint;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into b from businesses where businesses.id = p_business;
  if b.id is null or b.owner is distinct from me then raise exception 'Only the business owner can do that' using errcode='P0001'; end if;
  if not b.verified then raise exception 'Your business isn''t approved yet' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  p_title := btrim(coalesce(p_title,''));
  if char_length(p_title) not between 3 and 120 then raise exception 'Give it a name (3 to 120 characters)' using errcode='P0001'; end if;
  if p_starts is null or p_starts < now() - interval '1 hour' or p_starts > now() + interval '60 days' then
    raise exception 'Pick a start time in the next 60 days' using errcode='P0001'; end if;
  if p_ends is not null and (p_ends <= p_starts or p_ends > p_starts + interval '3 days') then
    raise exception 'The end time has to be after the start (and within 3 days)' using errcode='P0001'; end if;
  if p_lat is null or p_lng is null or p_lat not between 18 and 72 or p_lng not between -170 and -50 then
    raise exception 'Add the city so people nearby see it' using errcode='P0001'; end if;
  p_url := nullif(btrim(coalesce(p_url,'')),'');
  if p_url is not null and (p_url !~ '^https://[^[:space:]]+$' or char_length(p_url) > 400) then
    raise exception 'The link has to start with https://' using errcode='P0001'; end if;
  if p_ages is not null and p_ages not in ('all','family','18+','21+') then p_ages := null; end if;
  if coalesce(p_cat,'') not in ('social','music','art','food','active','outdoors','night','learn') then p_cat := 'social'; end if;
  p_place := nullif(left(btrim(coalesce(p_place,'')),160),''); p_address := nullif(left(btrim(coalesce(p_address,'')),200),'');
  p_price := nullif(left(btrim(coalesce(p_price,'')),60),''); p_city := coalesce(nullif(left(btrim(coalesce(p_city,'')),80),''), 'Springfield, MO');
  if p_id is null then
    cap := case when b.tier = 'free' then 3 else 15 end;
    if (select count(*) from local_events where business_id = b.id and coalesce(ends_at, starts_at) > now()) >= cap then
      raise exception 'Your plan has % upcoming events at a time. Delete one or upgrade to Featured.', cap using errcode='P0001'; end if;
    if (select count(*) from local_events where business_id = b.id and created_at > now() - interval '1 day') >= 20 then
      raise exception 'That''s a lot of events for one day. Try again tomorrow.' using errcode='P0001'; end if;
    begin
      insert into local_events(title, starts_at, ends_at, place, address, cat, price_text, url, source, city, lat, lng, business_id, featured, created_by, ages)
      values (p_title, p_starts, p_ends, p_place, p_address, p_cat, p_price, p_url, b.name, p_city, p_lat, p_lng, b.id, b.tier <> 'free', me, p_ages)
      returning id into v_id;
    exception when unique_violation then
      raise exception 'There''s already an event with that name at that time' using errcode='P0001';
    end;
  else
    begin
      update local_events set title = p_title, starts_at = p_starts, ends_at = p_ends, place = p_place, address = p_address, cat = p_cat,
             price_text = p_price, url = p_url, source = b.name, city = p_city, lat = p_lat, lng = p_lng, featured = b.tier <> 'free', ages = p_ages
       where id = p_id and business_id = b.id
      returning id into v_id;
    exception when unique_violation then
      raise exception 'There''s already an event with that name at that time' using errcode='P0001';
    end;
    if v_id is null then raise exception 'That event isn''t yours' using errcode='P0001'; end if;
  end if;
  return v_id;
end $$;

create or replace function public.my_biz_events(p_business uuid) returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', e.id, 'title', e.title, 'starts_at', e.starts_at, 'ends_at', e.ends_at, 'place', e.place,
           'address', e.address, 'city', e.city, 'lat', e.lat, 'lng', e.lng, 'cat', e.cat, 'price_text', e.price_text, 'url', e.url, 'featured', e.featured, 'ages', e.ages,
           'going', (select count(*) from local_going g where g.event_id = e.id)) order by e.starts_at), '[]'::json)
    from local_events e join businesses b on b.id = e.business_id
   where b.id = p_business and b.owner = auth.uid() and auth.uid() is not null
     and coalesce(e.ends_at, e.starts_at) > now() - interval '6 hours'
$$;
revoke execute on function public.biz_event_save(uuid,bigint,text,timestamptz,timestamptz,text,text,text,double precision,double precision,text,text,text,text) from public, anon;
grant execute on function public.biz_event_save(uuid,bigint,text,timestamptz,timestamptz,text,text,text,double precision,double precision,text,text,text,text) to authenticated;
