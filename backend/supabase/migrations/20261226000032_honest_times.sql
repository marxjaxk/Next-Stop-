-- Honest event times.
--   * A calendar that lists a date but no time no longer turns into "12:00 AM" or "9:00 AM": the event is marked
--     time_tba and the app says "See details for time".
--   * For those, the database opens the event's own page (politely: robots.txt, one page per site at a time) and reads
--     the time when the page states it next to the event's date, or in the hidden event data sites keep for Google.
--   * Cancelled and postponed events leave the lists; people who said they're going get told. Same for a changed time.
--   * Admins can fix a time by hand, and that always wins.
-- No AI and no outside service.
do $$ begin
  if current_setting('server_version_num')::int < 150000 then raise exception 'This update needs Postgres 15 or newer'; end if;
end $$;

alter table public.local_events add column if not exists time_tba boolean not null default false;
alter table public.local_events add column if not exists status text check (status is null or status in ('cancelled','postponed'));
alter table public.local_events add column if not exists checked_at timestamptz;
alter table public.local_events add column if not exists time_src text check (time_src is null or time_src in ('feed','page','admin'));
alter table public.local_events add column if not exists status_src text check (status_src is null or status_src in ('feed','page','admin'));
grant select (time_tba, status, checked_at) on public.local_events to anon, authenticated;

-- the same name at the same time in two different places is two events
alter table public.local_events drop constraint if exists local_events_title_starts_at_key;
create unique index if not exists local_events_same on public.local_events (title, starts_at, lower(coalesce(place,'')));

-- City calendar rows used to carry the start time in their id, so a changed time made a second copy. Use the day instead.
do $$ declare q record; nid text; begin
  for q in select id, ext_id, starts_at from public.local_events where ext_id ~ '^rss:.*:\d{9,11}$' order by id desc loop
    nid := regexp_replace(q.ext_id, ':\d{9,11}$', '') || ':' || to_char(q.starts_at at time zone 'America/Chicago','YYYYMMDD');
    if exists(select 1 from public.local_events where ext_id = nid) then
      insert into public.local_going(event_id, user_id, remind, created_at) select k.id, g.user_id, g.remind, g.created_at from public.local_going g, public.local_events k where g.event_id = q.id and k.ext_id = nid on conflict do nothing;
      delete from public.local_events where id = q.id;
    else update public.local_events set ext_id = nid where id = q.id; end if;
  end loop;
end $$;

-- An event with no known time is stored at 9 PM on its day: it sorts and expires correctly, and the app never shows that hour.
create or replace function public.ns_tba_start(p timestamptz, p_tz text) returns timestamptz
language sql stable set search_path = public as $$ select ((p at time zone p_tz)::date + time '21:00') at time zone p_tz $$;

drop function if exists public.ns_feed_upsert(public.ns_feeds,text,text,timestamptz,timestamptz,text,text,text,text,text,double precision,double precision);
create or replace function public.ns_feed_upsert(p_feed public.ns_feeds, p_ext text, p_title text, p_start timestamptz, p_end timestamptz,
  p_place text, p_address text, p_url text, p_price text, p_city text, p_lat double precision default null, p_lng double precision default null,
  p_tba boolean default false, p_status text default null) returns int
language plpgsql security definer set search_path = public as $$
begin
  p_title := left(ns_unescape(p_title), 120);
  if p_title is null or char_length(p_title) < 3 or p_start is null then return 0; end if;
  if coalesce(p_end, p_start) < now() - interval '6 hours' or p_start > now() + interval '120 days' then return 0; end if;
  -- long-running things that started days ago would show a past date on the card; skip them
  if p_start < now() - interval '1 day' then return 0; end if;
  -- government business isn't a night out
  if p_title ~* '\m(city council|board of aldermen|aldermen meeting|commission meeting|planning (and|&) zoning|board of adjustment|work session|public hearing|board meeting|committee meeting|court dates?|closed for|office closed|holiday closure)\M' then return 0; end if;
  if p_status is null then
    -- only a label counts ("CANCELLED: Fair", "Fair - Postponed"), not a word in a show's name
    if p_feed.kind in ('civic_rss','ics') then
      p_status := lower(coalesce(substring(lower(p_title) from '^\W*(cancel?led|postponed)\M\W*[:!)–-]'), substring(p_title from '^\W*(CANCEL?LED|POSTPONED)\M'),
                                 substring(lower(p_title) from '[-–:([*]\s*(cancel?led|postponed)\W*$')));
      p_status := case when p_status like 'cancel%' then 'cancelled' else p_status end;
    end if;
  end if;
  if p_end is not null and p_end <= p_start then p_end := null; end if;
  if p_tba and p_end < p_start + interval '12 hours' then p_end := null; end if;   -- "ends 11:59 PM" just means all day
  if p_url is not null and (p_url !~ '^https://' or char_length(p_url) > 400) then p_url := null; end if;
  -- the same event from a second calendar that writes the venue a little differently, or not at all
  if not exists(select 1 from local_events where ext_id = left(p_ext,300)) and exists(
       select 1 from local_events o where o.title = p_title and o.starts_at = p_start and o.feed_id is distinct from p_feed.id
          and (coalesce(o.place,'') = '' or coalesce(ns_unescape(p_place),'') = '' or position(lower(o.place) in lower(ns_unescape(p_place))) > 0
               or position(lower(ns_unescape(p_place)) in lower(o.place)) > 0)) then return 0; end if;
  begin
    insert into local_events(title, starts_at, ends_at, place, address, cat, price_text, url, source, city, ext_id, feed_id, lat, lng, time_tba, status, status_src, time_src, checked_at)
    values (p_title, p_start, p_end, left(ns_unescape(p_place),160), left(ns_unescape(p_address),200),
            ns_guess_cat(p_title, p_feed.cat), left(p_price,60), p_url, left(p_feed.source,80),
            left(coalesce(nullif(p_city,''), p_feed.city),80), left(p_ext,300), p_feed.id,
            coalesce(p_lat, p_feed.lat), coalesce(p_lng, p_feed.lng),
            coalesce(p_tba,false), p_status, case when p_status is not null then 'feed' end, 'feed', now())
    on conflict (ext_id) do update set title = excluded.title,
      -- a time an admin fixed always stays; a time read from the event's page stays while the calendar still has none
      starts_at = case when (local_events.time_src = 'admin' or (local_events.time_src = 'page' and excluded.time_tba and not local_events.time_tba
        and (local_events.starts_at at time zone 'America/Chicago')::date = (excluded.starts_at at time zone 'America/Chicago')::date)) then local_events.starts_at else excluded.starts_at end,
      ends_at   = case when (local_events.time_src = 'admin' or (local_events.time_src = 'page' and excluded.time_tba and not local_events.time_tba
        and (local_events.starts_at at time zone 'America/Chicago')::date = (excluded.starts_at at time zone 'America/Chicago')::date)) then local_events.ends_at   else excluded.ends_at end,
      time_tba  = case when (local_events.time_src = 'admin' or (local_events.time_src = 'page' and excluded.time_tba and not local_events.time_tba
        and (local_events.starts_at at time zone 'America/Chicago')::date = (excluded.starts_at at time zone 'America/Chicago')::date)) then local_events.time_tba  else excluded.time_tba end,
      time_src  = case when (local_events.time_src = 'admin' or (local_events.time_src = 'page' and excluded.time_tba and not local_events.time_tba
        and (local_events.starts_at at time zone 'America/Chicago')::date = (excluded.starts_at at time zone 'America/Chicago')::date)) then local_events.time_src  else excluded.time_src end,
      status     = case when local_events.status_src = 'admin' or (local_events.status_src = 'page' and excluded.status is null) then local_events.status else excluded.status end,
      status_src = case when local_events.status_src = 'admin' or (local_events.status_src = 'page' and excluded.status is null) then local_events.status_src else excluded.status_src end,
      checked_at = now(),
      place = excluded.place, address = excluded.address, price_text = excluded.price_text, url = excluded.url,
      lat = excluded.lat, lng = excluded.lng, city = excluded.city;
  exception when unique_violation then
    -- the same event is already listed from another calendar: keep that one, and move anyone going over to it
    insert into local_going(event_id, user_id, remind, created_at)
      select o.id, g.user_id, g.remind, g.created_at from local_events mine join local_going g on g.event_id = mine.id
        join local_events o on o.title = p_title and o.starts_at = p_start and o.id <> mine.id and lower(coalesce(o.place,'')) = lower(coalesce(left(ns_unescape(p_place),160),'')) and not (mine.ext_id like 'rss:%' and o.feed_id = mine.feed_id and o.url = mine.url)
       where mine.ext_id = left(p_ext,300) on conflict do nothing;
    delete from local_events mine where mine.ext_id = left(p_ext,300) and coalesce(mine.time_src,'') <> 'admin'
       and exists(select 1 from local_events o where o.title = p_title and o.starts_at = p_start and o.id <> mine.id and lower(coalesce(o.place,'')) = lower(coalesce(left(ns_unescape(p_place),160),'')) and not (mine.ext_id like 'rss:%' and o.feed_id = mine.feed_id and o.url = mine.url));
    return 0;
  end;
  return 1;
end $$;

create or replace function public.ns_feed_ingest_base(p_feed bigint, p_body text) returns int
language plpgsql security definer set search_path = public as $$
declare f ns_feeds; n int := 0; it xml; doc xml; tx text; d1 text; d2 text; t1 text; t2 text; loc text; lnk text;
        s timestamptz; e timestamptz; ev text; ln text; k text; v text; summary text; dtstart text; dtend text; location text; url text; uid text;
        j jsonb; x jsonb; venue jsonb; seg text; price text; tba boolean; s0 timestamptz; used text[] := '{}'; xid text; st text; tz text; tz0 text;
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
      if t1 is null or t1 !~* '^\d{1,2}:\d{2} ?(am|pm)$' then t1 := '09:00 AM'; t2 := null; tba := true; else tba := false; end if;
      begin
        s := (to_timestamp(d1 || ' ' || t1, 'FMMonth FMDD, YYYY HH12:MI AM')::timestamp) at time zone 'America/Chicago';
        e := case when t2 ~* '^\d{1,2}:\d{2} ?(am|pm)$'
                  then (to_timestamp(coalesce(d2, d1) || ' ' || t2, 'FMMonth FMDD, YYYY HH12:MI AM')::timestamp) at time zone 'America/Chicago' end;
      exception when others then continue; end;
      s0 := s;                                                            -- the row's id keeps using the old value, so it updates in place
      if t1 ~* '^12:00 ?am$' and (t2 is null or t2 ~* '(11:59 ?pm|12:00 ?am)') then tba := true; end if;
      if tba then s := ns_tba_start(s, 'America/Chicago'); end if;
      if t2 ~* '11:59 ?pm' then e := null; end if;                        -- CivicEngage's "until end of day"
      loc := regexp_replace(coalesce(loc,''), '<br\s*/?>', '|', 'gi'); loc := regexp_replace(loc, '<[^>]*>', '', 'g');
      xid := 'rss:' || left(coalesce(lnk, tx), 270) || ':' || to_char(s0 at time zone 'America/Chicago','YYYYMMDD');
      if xid = any(used) then xid := xid || ':' || to_char(s0 at time zone 'America/Chicago','HH24MI'); end if;     -- two sessions on one day
      used := used || xid;
      n := n + ns_feed_upsert(f, xid, tx, s, e,
                              nullif(btrim(split_part(loc, '|', 1)), ''), nullif(btrim(replace(substr(loc, position('|' in loc) + 1), '|', ', ')), ''),
                              lnk, null, null, null, null, tba);
    end loop;

  elsif f.kind = 'ics' then
    p_body := regexp_replace(replace(p_body, E'\r\n', E'\n'), E'\n[ \t]', '', 'g');     -- unfold long lines
    foreach ev in array coalesce((select array_agg(q.part) from (select part from regexp_split_to_table(p_body, 'BEGIN:VEVENT') as part offset 1) q), '{}'::text[]) loop
      ev := split_part(ev, 'END:VEVENT', 1);
      summary := null; dtstart := null; dtend := null; location := null; url := null; uid := null; st := null; tz := 'America/Chicago';
      foreach ln in array string_to_array(ev, E'\n') loop
        k := upper(split_part(split_part(ln, ':', 1), ';', 1)); v := substr(ln, position(':' in ln) + 1);
        if k = 'SUMMARY' then summary := v;
        elsif k = 'STATUS' then st := case when upper(btrim(v)) = 'CANCELLED' then 'cancelled' end;
        elsif k = 'DTSTART' then dtstart := btrim(v);
          tz0 := substring(split_part(ln, ':', 1) from 'TZID="?([^";:]+)');
          if tz0 is not null and tz0 <> tz then
            begin perform now() at time zone tz0; tz := tz0; exception when others then null; end;
          end if;
        elsif k = 'DTEND' then dtend := btrim(v);
        elsif k = 'LOCATION' then location := v;
        elsif k = 'URL' then url := v;
        elsif k = 'UID' then uid := v; end if;
      end loop;
      summary := replace(replace(replace(replace(coalesce(summary,''), '\,', ','), '\;', ';'), '\n', ' '), '\\', '\');
      location := replace(replace(replace(coalesce(location,''), '\,', ','), '\;', ';'), '\n', ', ');
      begin
        s := case when dtstart ~ '^\d{8}T\d{6}Z$' then to_timestamp(dtstart, 'YYYYMMDD"T"HH24MISS"Z"')::timestamp at time zone 'UTC'
                  when dtstart ~ '^\d{8}T\d{6}$'  then to_timestamp(dtstart, 'YYYYMMDD"T"HH24MISS')::timestamp at time zone tz
                  when dtstart ~ '^\d{8}$'         then (to_date(dtstart, 'YYYYMMDD') + time '09:00') at time zone tz end;
        e := case when dtend ~ '^\d{8}T\d{6}Z$' then to_timestamp(dtend, 'YYYYMMDD"T"HH24MISS"Z"')::timestamp at time zone 'UTC'
                  when dtend ~ '^\d{8}T\d{6}$'  then to_timestamp(dtend, 'YYYYMMDD"T"HH24MISS')::timestamp at time zone tz end;
      exception when others then continue; end;
      -- a date with no time, or midnight to midnight, means the calendar didn't list a time
      s0 := s;
      tba := dtstart ~ '^\d{8}$' or (dtstart ~ 'T000000$' and (dtend is null or dtend ~ '(^\d{8}$|T(000000|2359\d\d)$)'));
      if tba then s := ns_tba_start(s, tz); end if;
      n := n + ns_feed_upsert(f, 'ics:' || f.id || ':' || coalesce(nullif(btrim(uid),'') || ':' || to_char(s0 at time zone 'America/Chicago','YYYYMMDD'), summary || ':' || coalesce(extract(epoch from s0)::bigint, 0)), summary, s, e,
                              nullif(btrim(split_part(location, ',', 1)), ''), nullif(btrim(location), ''), nullif(btrim(url), ''), null, null, null, null, tba, st);
    end loop;

  elsif f.kind = 'ticketmaster' then
    j := p_body::jsonb;
    for x in select * from jsonb_array_elements(coalesce(j #> '{_embedded,events}', '[]'::jsonb)) loop
      venue := x #> '{_embedded,venues,0}';
      begin
        if coalesce((x #>> '{dates,start,dateTBD}')::boolean, false) or coalesce((x #>> '{dates,start,dateTBA}')::boolean, false) then continue; end if;
        tz := coalesce(nullif(x #>> '{dates,timezone}', ''), nullif(venue ->> 'timezone', ''), 'America/Chicago');
        tba := coalesce((x #>> '{dates,start,timeTBA}')::boolean, false) or coalesce((x #>> '{dates,start,noSpecificTime}')::boolean, false)
               or ((x #>> '{dates,start,dateTime}') is null and (x #>> '{dates,start,localTime}') is null);
        s := case when tba then ns_tba_start(((x #>> '{dates,start,localDate}')::date)::timestamp at time zone tz, tz)
                  else coalesce((x #>> '{dates,start,dateTime}')::timestamptz,
                                ((x #>> '{dates,start,localDate}') || ' ' || (x #>> '{dates,start,localTime}'))::timestamp at time zone tz) end;
        st := case x #>> '{dates,status,code}' when 'cancelled' then 'cancelled' when 'canceled' then 'cancelled' when 'postponed' then 'postponed' end;
      exception when others then continue; end;
      seg := x #>> '{classifications,0,segment,name}';
      price := case when (x #>> '{priceRanges,0,min}') is not null then 'From $' || round((x #>> '{priceRanges,0,min}')::numeric) else 'Tickets' end;
      n := n + ns_feed_upsert(f, 'tm:' || (x ->> 'id'), x ->> 'name', s, null,
                              venue ->> 'name', concat_ws(', ', venue #>> '{address,line1}', venue #>> '{city,name}', venue #>> '{state,stateCode}'),
                              x ->> 'url', price, concat_ws(', ', venue #>> '{city,name}', venue #>> '{state,stateCode}'),
                              nullif(venue #>> '{location,latitude}','')::double precision, nullif(venue #>> '{location,longitude}','')::double precision, tba, st);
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
        s := ns_tba_start((x ->> 'datetime_local')::date::timestamp at time zone tz, tz);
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
                            x ->> 'url', price, concat_ws(', ', nullif(v ->> 'city',''), nullif(v ->> 'state','')), la, lo, coalesce((x ->> 'time_tbd')::boolean, false));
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
           null::uuid, e.created_at, e.ext_id, e.feed_id, e.lat, e.lng, e.business_id, e.featured, e.ages, e.time_tba, e.status, e.checked_at, null::text, null::text
      from local_events e
     where (coalesce(e.ends_at, e.starts_at) > now() - interval '3 hours'
            -- all-day events are listed at midnight: keep them until the day is over
            or (e.ends_at is null and e.cat not in ('night','music') and e.starts_at > now() - interval '26 hours'
                and (e.starts_at at time zone 'America/Chicago')::time = time '00:00'
                and (e.starts_at at time zone 'America/Chicago')::date = (now() at time zone 'America/Chicago')::date))
       and e.starts_at < now() + interval '60 days'
       and biz_ok(e.business_id)
       -- cancelled and postponed events only stay visible to people who said they're going
       and (e.status is null or (me is not null and exists(select 1 from local_going g where g.event_id = e.id and g.user_id = me)))
       and e.lat between p_lat - dlat and p_lat + dlat and e.lng between p_lng - dlng and p_lng + dlng
       and 3959 * 2 * asin(sqrt(power(sin(radians(e.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(e.lat)) * power(sin(radians(e.lng - p_lng) / 2), 2))) <= p_miles
     order by e.starts_at
     limit 250;
end $$;
create or replace function public.queue_local_reminders(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare lt timestamp := p_now at time zone 'America/Chicago'; d date := lt::date; r record; sent int := 0;
begin
  if extract(hour from lt) < 8 or extract(hour from lt) >= 11 then return 0; end if;
  for r in select g.user_id, e.id, e.title, e.starts_at, e.place, e.time_tba
             from local_going g join local_events e on e.id = g.event_id
            where g.remind and e.status is null and (e.starts_at at time zone 'America/Chicago')::date = d and e.starts_at > p_now
              and not ns_private.is_banned(g.user_id)
              and not exists(select 1 from ns_local_log l where l.user_id = g.user_id and l.day = d and l.kind = 'lr:'||e.id)
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.user_id, d, 'lr:'||r.id) on conflict do nothing;
    perform ns_notify(r.user_id, 'reminder', 'Today: '||r.title,
                      case when r.time_tba then coalesce(r.place||'. ', '')||'Check the event page for the start time.'
                           else to_char(r.starts_at at time zone 'America/Chicago', 'FMHH12:MI AM')||coalesce(' at '||r.place, '')||'. Tap for directions.' end,
                      '?open=local:'||r.id, null, 'lr:'||r.id);
    sent := sent + 1;
  end loop;
  return sent;
end $$;

-- ---------- tell people who are going ----------
create or replace function public.local_events_changed() returns trigger
language plpgsql security definer set search_path = public as $$
declare g record; t text; b text; ref text; w text;
begin
  if new.starts_at < now() then return null; end if;
  w := to_char(new.starts_at at time zone 'America/Chicago', 'Dy, Mon FMDD "at" FMHH12:MI AM');
  if new.status is not null and new.status is distinct from old.status then
    t := case new.status when 'cancelled' then 'Cancelled: ' else 'Postponed: ' end || new.title;
    b := 'The organizer changed this event. Tap for details before you head out.'; ref := 'lx:' || new.id || ':' || new.status;
  elsif new.status is null and old.status is not null then
    t := 'Back on: ' || new.title; b := case when new.time_tba then 'It''s happening ' || to_char(new.starts_at at time zone 'America/Chicago', 'Dy, Mon FMDD') else w end || coalesce(', ' || new.place, '') || '.'; ref := 'lx:' || new.id || ':on';
  elsif new.status is null and not new.time_tba and old.time_tba then
    t := 'Time added: ' || new.title; b := w || coalesce(', ' || new.place, '') || '.'; ref := 'lt:' || new.id || ':' || extract(epoch from new.starts_at)::bigint;
  elsif new.status is null and not new.time_tba and abs(extract(epoch from new.starts_at - old.starts_at)) >= 900 then
    t := 'New time: ' || new.title; b := 'Now ' || w || coalesce(', ' || new.place, '') || '.'; ref := 'lt:' || new.id || ':' || extract(epoch from new.starts_at)::bigint;
  else return null; end if;
  for g in select user_id from local_going where event_id = new.id and not ns_private.is_banned(user_id) limit 5000 loop
    -- at most 3 time changes a day about one event; cancelled, postponed and back on always go out
    if ref like 'lt:%' and (select count(*) from notifications x where x.user_id = g.user_id and x.created_at > now() - interval '1 day' and x.ref like 'lt:' || new.id || ':%') >= 3 then continue; end if;
    perform ns_notify(g.user_id, 'reminder', t, b, '?open=local:' || new.id, null, ref || ':' || extract(epoch from clock_timestamp())::bigint);
  end loop;
  return null;
end $$;
drop trigger if exists local_events_changed on public.local_events;
create trigger local_events_changed after update of starts_at, time_tba, status on public.local_events for each row
  when (old.starts_at is distinct from new.starts_at or old.time_tba is distinct from new.time_tba or old.status is distinct from new.status)
  execute function public.local_events_changed();

-- ---------- reading an event's own page ----------
create or replace function public.ns_clock(h text, m text, ap text) returns time
language sql immutable as $$
  select case when h::int between 1 and 12 and coalesce(m,'0')::int < 60 and ap is not null
              then make_time(h::int % 12 + case when lower(left(ap,1)) = 'p' then 12 else 0 end, coalesce(m,'0')::int, 0) end
$$;

-- What a page says about one event on one day. Returns nothing unless it is sure.
create or replace function public.ns_page_read(p_html text, p_day date, p_title text, out o_start timestamptz, out o_end timestamptz, out o_status text, out o_sched boolean)
language plpgsql stable set search_path = public as $$
declare blk text; j jsonb; e jsonb; sd text; ls timestamptz; le timestamptz; t text; m text[]; pat text; a time; b time; seen time; seen_b time; amb boolean := false; nt text; nn text; cnt int := 0; live int := 0; rest text; ht text; i int; k int; dpat text; pre text; post text; ok boolean; good boolean := false;
begin
  if p_html is null or p_day is null then return; end if;
  p_html := left(p_html, 1500000);
  nt := lower(regexp_replace(coalesce(ns_unescape(p_title),''), '[^A-Za-z0-9]+', '', 'g'));
  -- 1) event data sites publish for search engines (schema.org)
  for blk in select x[1] from regexp_matches(p_html, '<script[^>]*application/ld\+json[^>]*>(.*?)</script>', 'gi') as x limit 20 loop
    begin j := btrim(blk)::jsonb; exception when others then continue; end;
    for e in select q from jsonb_path_query(j, '$.** ? (exists (@.startDate))') as q limit 60 loop
      if jsonb_typeof(e) <> 'object' or coalesce(e ->> '@type','') !~ 'Event|Festival' then continue; end if;
      sd := coalesce(e ->> 'startDate','');
      if left(sd, 10) !~ '^\d{4}-\d{2}-\d{2}$' or left(sd, 10) <> p_day::text then continue; end if;
      nn := lower(regexp_replace(coalesce(ns_unescape(regexp_replace(e ->> 'name', '&#?[a-z0-9]+;', '', 'gi')),''), '[^A-Za-z0-9]+', '', 'g'));
      if char_length(nn) < 4 or char_length(nt) < 4 or not (nn = nt or (char_length(p_title) >= 118 and char_length(nt) >= 60 and left(nn, char_length(nt)) = nt)) then continue; end if;   -- same name only (we cut names at 120 letters)
      cnt := cnt + 1;
      if coalesce(e ->> 'eventStatus','') ~* 'Cancel' then o_status := 'cancelled';
      elsif coalesce(e ->> 'eventStatus','') ~* 'Postponed' then o_status := 'postponed';
      else live := live + 1; if coalesce(e ->> 'eventStatus','') ~* 'Scheduled' then o_sched := true; end if; end if;
      begin
        ls := case when sd ~ 'T\d{2}:\d{2}.*(Z|[+-]\d{2}:?\d{2})$' then sd::timestamptz when sd ~ 'T\d{2}:\d{2}' then left(sd, 19)::timestamp at time zone 'America/Chicago' end;
        t := coalesce(e ->> 'endDate','');
        le := case when t ~ 'T\d{2}:\d{2}.*(Z|[+-]\d{2}:?\d{2})$' then t::timestamptz when t ~ 'T\d{2}:\d{2}' then left(t, 19)::timestamp at time zone 'America/Chicago' end;
      exception when others then ls := null; le := null; end;
      if sd ~ '(Z|[+-]00:?00)$' then ls := null; end if;                    -- often a site with its time zone set wrong
      -- midnight means "all day", and the small hours are usually a time zone mistake
      if ls is not null and (ls at time zone 'America/Chicago')::time >= time '06:00' and (ls at time zone 'America/Chicago')::date = p_day then
        if o_start is not null and o_start <> ls then amb := true; end if;
        o_start := ls; o_end := case when le > ls and le < ls + interval '18 hours' then le end;
      end if;
    end loop;
  end loop;
  if live > 0 then o_status := null; end if;                               -- one showing cancelled, another still on
  if amb then o_start := null; o_end := null; return; end if;
  if o_start is not null then return; end if;
  -- 2) the words on the page: only right under this event's own title, and only "December 31 from 5pm-9pm" style
  t := regexp_replace(p_html, '<script[^>]*>.*?</script>', ' ', 'gi');
  t := regexp_replace(t, '<style[^>]*>.*?</style>', ' ', 'gi');
  t := regexp_replace(t, '<noscript[^>]*>.*?</noscript>', ' ', 'gi');
  t := replace(replace(t, chr(1), ' '), chr(2), ' ');
  t := regexp_replace(t, '<h[1-6](\s[^>]*)?>', chr(1), 'gi'); t := regexp_replace(t, '</h[1-6]>', chr(2), 'gi');     -- keep track of headings
  t := regexp_replace(t, '<[^>]*>', ' ', 'g');
  t := replace(replace(replace(replace(replace(t, '&#8211;', '-'), '&ndash;', '-'), '&#8212;', '-'), '&mdash;', '-'), '&nbsp;', ' ');
  t := replace(replace(replace(replace(t, '&#160;', ' '), chr(160), ' '), chr(8211), '-'), chr(8212), '-');
  t := replace(t, '&amp;', '&');
  t := regexp_replace(t, '\s+', ' ', 'g');
  -- the heading that is this event's title
  rest := null; k := 0;
  loop
    i := position(chr(1) in t); k := k + 1; exit when i = 0 or k > 400;
    t := substr(t, i + 1); i := position(chr(2) in t); exit when i = 0;
    ht := lower(regexp_replace(regexp_replace(left(t, least(i - 1, 400)), '&#?[a-z0-9]+;', '', 'gi'), '[^A-Za-z0-9]+', '', 'g'));
    if char_length(nt) >= 4 and (ht = nt or (char_length(p_title) >= 118 and char_length(nt) >= 60 and left(ht, char_length(nt)) = nt)) then rest := substr(t, i + 1, 1500); exit; end if;
  end loop;
  if rest is null then return; end if;
  dpat := '\m(?:' || to_char(p_day,'FMMonth') || '|' || to_char(p_day,'Mon') || ')\.? 0?' || extract(day from p_day)::int || '(?:st|nd|rd|th)?\M';
  -- stop at the next heading that starts something else ("Related Events", another show's name)
  t := chr(2); k := 0;
  loop
    i := position(chr(1) in rest); k := k + 1; if i = 0 or k > 12 then t := t || rest; exit; end if;
    t := t || left(rest, i - 1); rest := substr(rest, i + 1); i := position(chr(2) in rest); if i = 0 then exit; end if;
    ht := btrim(left(rest, i - 1));
    if ht <> '' and regexp_replace(ht, dpat, '', 'i') !~* '^\W*((mon|tues|wednes|thurs|fri|satur|sun)day)?\W*(\d{4})?\W*((from|at)?\W*[\d:]+ ?([ap]\.?m\.?)?( ?- ?[\d:]+ ?[ap]\.?m\.?)?)?\W*$'
       and ht !~* '^\W*(event )?(details?|dates?|times?|when|date (and|&) time|about|overview|description)\W*$' then exit; end if;
    t := t || chr(1) || ht || chr(2); rest := substr(rest, i + 1);
  end loop;
  if t ~* '\m(related|upcoming|other|more|similar) events?\M' then t := regexp_replace(t, '\m(related|upcoming|other|more|similar) events?\M.*$', '', 'i'); end if;
  pat := dpat || '(?:,? ' || extract(year from p_day)::int || ')?(?:,? (?:from|at|starts at|starting at) |, | - | \| )(\d{1,2})(?::(\d{2}))? ?(?:([ap]\.?m)\M\.?)?(?: ?(?:-|to|until|till) ?(\d{1,2})(?::(\d{2}))? ?([ap]\.?m)\M\.?)?';
  k := 1;
  loop
    i := regexp_instr(t, pat, 1, k, 0, 'i'); exit when i = 0 or k > 20;
    m := regexp_match(substr(t, i), '^' || pat, 'i');
    pre := regexp_replace(left(t, i - 1), '^.*[' || chr(1) || chr(2) || ']', '');       -- what comes before it in the same block
    ok := pre ~* '^\W*(when|date|date (and|&) time)?\W*((mon|tues|wednes|thurs|fri|satur|sun)day|mon|tue|wed|thu|fri|sat|sun)?\W*$'
          and (substr(t, i - char_length(pre) - 1, 1) = chr(1) or i = regexp_instr(t, dpat, 1, 1, 0, 'i'));   -- in a heading, or the first date under the title
    post := substr(t, regexp_instr(t, pat, 1, k, 1, 'i'), 45); k := k + 1;
    if m[3] is null and m[6] is null then continue; end if;
    -- door times, or more than one time: leave it alone
    if post ~ '^ ?[:;,(]' or post ~ '^ ?[a-z]' or post ~* '^ ?vip\M' then return; end if;          -- "at 8pm: Balloon Drop", "at 5pm for members"
    if post ~* '\m(doors?|deadline|regist\w*|closes?|check-?in)\M' or post ~* '^ ?(&|,|/|\||\+|and|or|then) ?\d{1,2}(:\d{2})? ?[ap]\.?m' then return; end if;
    a := ns_clock(m[1], m[2], coalesce(m[3], m[6])); b := case when m[4] is not null then ns_clock(m[4], m[5], m[6]) end;
    -- "11 - 2pm": the first one is the morning
    if m[3] is null and b is not null and a > b then a := a - interval '12 hours'; end if;
    if a is null or a < time '06:00' then continue; end if;
    if seen is not null and seen <> a then return; end if;                 -- two different times for the same day: don't guess
    seen := a; seen_b := coalesce(b, seen_b); good := good or ok;
  end loop;
  if not good then return; end if;
  if seen is not null then
    o_start := (p_day + seen) at time zone 'America/Chicago';
    if seen_b is not null then
      o_end := (p_day + seen_b) at time zone 'America/Chicago';
      if o_end <= o_start then o_end := o_end + interval '1 day'; end if;
      if o_end > o_start + interval '18 hours' then o_end := null; end if;
    end if;
  end if;
end $$;

create table if not exists public.ns_page_hosts (
  host text primary key, robots text, ok boolean, opened_at timestamptz, fetched_at timestamptz, request_id bigint, asked_at timestamptz);
create table if not exists public.ns_page_checks (
  event_id bigint primary key references public.local_events(id) on delete cascade,
  last_at timestamptz, request_id bigint, asked_at timestamptz, result text);
alter table public.ns_page_hosts enable row level security;
alter table public.ns_page_checks enable row level security;
revoke all on public.ns_page_hosts, public.ns_page_checks from anon, authenticated;

-- may we open this path? (the site's robots.txt rules for every bot, or for ours by name)
create or replace function public.ns_robots_ok(p_robots text, p_path text) returns boolean
language plpgsql immutable set search_path = public as $$
declare ln text; k text; v text; mine boolean := false; was_agent boolean := false; best int := -1; ok boolean := true; pat text;
begin
  foreach ln in array string_to_array(replace(left(coalesce(p_robots,''), 100000), E'\r', ''), E'\n') loop
    ln := btrim(split_part(ln, '#', 1)); if ln = '' or position(':' in ln) = 0 then continue; end if;
    k := lower(btrim(split_part(ln, ':', 1))); v := btrim(substr(ln, position(':' in ln) + 1));
    if k = 'user-agent' then
      if not was_agent then mine := false; end if;
      if v = '*' or lower(v) like 'nextstop%' then mine := true; end if;
      was_agent := true;
    else
      was_agent := false;
      if mine and k in ('allow','disallow') and v <> '' then
        pat := replace(replace(replace(rtrim(v, '$'), '\', '\\'), '%', '\%'), '_', '\_');
        pat := replace(pat, '*', '%') || case when right(v,1) = '$' then '' else '%' end;
        if p_path like pat and (char_length(v) > best or (char_length(v) = best and k = 'allow')) then best := char_length(v); ok := k = 'allow'; end if;
      end if;
    end if;
  end loop;
  return ok;
end $$;

-- use what a page said
create or replace function public.ns_page_apply(p_event bigint, p_html text) returns text
language plpgsql security definer set search_path = public as $$
declare e local_events; r record; res text := 'no time on page';
begin
  select * into e from local_events where id = p_event;
  if e.id is null then return null; end if;
  select * into r from ns_page_read(p_html, (e.starts_at at time zone 'America/Chicago')::date, e.title);
  begin
    if r.o_start is not null and e.time_src is distinct from 'admin' and (e.time_tba or e.time_src = 'page') then
      update local_events set starts_at = r.o_start, ends_at = case when e.ends_at > r.o_start + interval '18 hours' then e.ends_at else r.o_end end, time_tba = false, time_src = 'page' where id = e.id;
      res := 'time found';
    elsif r.o_start is not null then res := case when abs(extract(epoch from r.o_start - e.starts_at)) < 60 then 'time matches' else 'page differs' end; end if;
  exception when unique_violation then res := 'duplicate'; end;
  if e.status_src is distinct from 'admin' then
    if r.o_status is not null then update local_events set status = r.o_status, status_src = 'page' where id = e.id; res := r.o_status;
    elsif r.o_sched and e.status_src = 'page' then update local_events set status = null, status_src = null where id = e.id; end if;
  end if;
  update local_events set checked_at = now() where id = e.id;
  return res;
end $$;

-- every 5 minutes: read answers, then open a few more pages (at most 4, one per site)
create or replace function public.pages_run() returns int
language plpgsql security definer set search_path = public as $$
declare r record; st int; body text; rid bigint; n int := 0; h text; hh ns_page_hosts; hosts text[] := '{}'; hdr jsonb := '{"User-Agent":"NextStopBot/1.0 (+https://marxjaxk.github.io/Next-Stop-/)"}';
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return 0; end if;
  for r in select * from ns_page_hosts where request_id is not null loop
    st := null; body := null;
    begin execute 'select status_code, content from net._http_response where id = $1' into st, body using r.request_id; exception when others then null; end;
    if st is null and r.asked_at > now() - interval '10 minutes' then continue; end if;
    -- no robots.txt means everything is allowed; an error means stay away until we can read it
    update ns_page_hosts set robots = case when st between 200 and 299 then left(body, 100000) end, ok = coalesce(st between 200 and 299 or st in (404, 410), false),
           fetched_at = now(), request_id = null where host = r.host;
  end loop;
  for r in select * from ns_page_checks where request_id is not null loop
    st := null; body := null;
    begin execute 'select status_code, content from net._http_response where id = $1' into st, body using r.request_id; exception when others then null; end;
    if st is null and r.asked_at > now() - interval '10 minutes' then continue; end if;
    begin
      update ns_page_checks set request_id = null, last_at = now(),
             result = case when st between 200 and 299 and octet_length(coalesce(body,'')) < 4000000 then ns_page_apply(r.event_id, body) else 'page answered ' || coalesce(st::text, 'nothing') end
       where event_id = r.event_id;
    exception when others then update ns_page_checks set request_id = null, last_at = now(), result = left('error: ' || sqlerrm, 200) where event_id = r.event_id; end;
    n := n + 1;
  end loop;
  for r in select * from (select distinct on (lower(substring(e.url from '^https://([^/]+)'))) e.id, e.url, e.time_tba, e.starts_at, c.last_at from local_events e join ns_feeds f on f.id = e.feed_id left join ns_page_checks c on c.event_id = e.id
            where f.active and f.kind in ('civic_rss','ics') and e.business_id is null and e.time_src is distinct from 'admin'
              and e.url ~ '^https://([A-Za-z0-9-]+\.)+[A-Za-z]{2,}(/|$)' and e.url !~* '^https://[^/]*\.(local|internal|localhost|lan|test)(/|$)'
              and e.starts_at between now() and now() + interval '60 days' and c.request_id is null
              and (c.last_at is null or c.last_at < now() - case when e.starts_at < now() + interval '36 hours' then interval '6 hours'
                                                                 when e.starts_at < now() + interval '8 days' then interval '1 day' else interval '7 days' end)
            order by lower(substring(e.url from '^https://([^/]+)')), (c.last_at is null and e.time_tba) desc, e.time_tba desc, e.starts_at) z
            order by (select o.opened_at from ns_page_hosts o where o.host = lower(substring(z.url from '^https://([^/]+)'))) nulls first, z.starts_at limit 200 loop
    exit when cardinality(hosts) >= 4;
    h := lower(substring(r.url from '^https://([^/]+)'));
    if h = any(hosts) then continue; end if;
    select * into hh from ns_page_hosts where host = h;
    if hh.request_id is not null then continue; end if;
    hosts := hosts || h;
    update ns_page_hosts set opened_at = now() where host = h;
    if hh.host is null or hh.fetched_at is null or hh.fetched_at < now() - (case when hh.ok then interval '7 days' else interval '1 day' end) then
      execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 15000)' into rid using 'https://' || h || '/robots.txt', hdr;
      insert into ns_page_hosts(host, request_id, asked_at) values (h, rid, now()) on conflict (host) do update set request_id = excluded.request_id, asked_at = now();
    elsif not hh.ok or not ns_robots_ok(hh.robots, coalesce(nullif(substring(r.url from '^https://[^/]+(/.*)$'), ''), '/')) then
      insert into ns_page_checks(event_id, last_at, result) values (r.id, now(), 'site asks bots not to') on conflict (event_id) do update set last_at = now(), result = excluded.result;
    else
      execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 20000)' into rid using r.url, hdr;
      insert into ns_page_checks(event_id, request_id, asked_at) values (r.id, rid, now()) on conflict (event_id) do update set request_id = excluded.request_id, asked_at = now();
    end if;
  end loop;
  return n;
end $$;

-- ---------- admins can fix an event by hand ----------
create or replace function public.admin_event_fix(p_id bigint, p_starts timestamptz, p_tba boolean, p_status text default null) returns void
language plpgsql security definer set search_path = public as $$
declare e local_events;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  select * into e from local_events where id = p_id;
  if e.id is null then raise exception 'That event is gone' using errcode='P0001'; end if;
  if e.business_id is not null then raise exception 'The business sets the time on its own events' using errcode='P0001'; end if;
  if p_starts is null or p_starts < now() - interval '1 day' or p_starts > now() + interval '1 year' then raise exception 'Pick a time in the next year' using errcode='P0001'; end if;
  if p_status is not null and p_status not in ('cancelled','postponed') then p_status := null; end if;
  if coalesce(p_tba,false) then p_starts := ns_tba_start(p_starts, 'America/Chicago'); end if;
  update local_events set starts_at = p_starts, ends_at = case when ends_at > p_starts then ends_at end, time_tba = coalesce(p_tba,false), time_src = 'admin',
         status = p_status, status_src = case when p_status is distinct from status then 'admin' else status_src end, checked_at = now() where id = p_id;
exception when unique_violation then raise exception 'There''s already an event with that name at that time' using errcode='P0001';
end $$;

revoke execute on function public.ns_tba_start(timestamptz,text), public.ns_clock(text,text,text), public.ns_page_read(text,date,text), public.ns_robots_ok(text,text),
  public.ns_page_apply(bigint,text), public.pages_run(), public.local_events_changed(), public.queue_local_reminders(timestamptz),
  public.ns_feed_ingest_base(bigint,text), public.ns_feed_ingest_sg(public.ns_feeds,text),
  public.ns_feed_upsert(public.ns_feeds,text,text,timestamptz,timestamptz,text,text,text,text,text,double precision,double precision,boolean,text)
  from public, anon, authenticated;
revoke execute on function public.events_near(double precision,double precision,int) from public;
grant execute on function public.events_near(double precision,double precision,int) to anon, authenticated;
revoke execute on function public.admin_event_fix(bigint,timestamptz,boolean,text) from public, anon;
grant execute on function public.admin_event_fix(bigint,timestamptz,boolean,text) to authenticated;

do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-pages','3-58/5 * * * *','select public.pages_run();')$j$;
  end if;
end $$;
-- read the calendars again now so wrong times are corrected within minutes
do $$ begin perform public.feeds_fetch(); exception when others then null; end $$;
