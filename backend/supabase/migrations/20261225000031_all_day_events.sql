-- All-day events (calendars list them at midnight, with no end time) used to drop off the list around 3 AM
-- on the day they happen. Same function as before otherwise.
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
     where (coalesce(e.ends_at, e.starts_at) > now() - interval '3 hours'
            -- all-day events are listed at midnight: keep them until the day is over
            or (e.ends_at is null and e.cat not in ('night','music') and e.starts_at > now() - interval '26 hours'
                and (e.starts_at at time zone 'America/Chicago')::time = time '00:00'
                and (e.starts_at at time zone 'America/Chicago')::date = (now() at time zone 'America/Chicago')::date))
       and e.starts_at < now() + interval '60 days'
       and biz_ok(e.business_id)
       and e.lat between p_lat - dlat and p_lat + dlat and e.lng between p_lng - dlng and p_lng + dlng
       and 3959 * 2 * asin(sqrt(power(sin(radians(e.lat - p_lat) / 2), 2) + cos(radians(p_lat)) * cos(radians(e.lat)) * power(sin(radians(e.lng - p_lng) / 2), 2))) <= p_miles
     order by e.starts_at
     limit 250;
end $$;
revoke execute on function public.events_near(double precision,double precision,int) from public;
grant execute on function public.events_near(double precision,double precision,int) to anon, authenticated;
