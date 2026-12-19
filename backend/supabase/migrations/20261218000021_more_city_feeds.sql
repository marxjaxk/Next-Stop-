-- More cities on Around town, without waiting on Ticketmaster:
--   Branson (city community calendar, special events, park programs), Kansas City (family events, convention center),
--   Excelsior Springs (KC area), and more of Springfield (sports commission, botanical gardens).
-- Also: feeds skip government meetings, and things that started more than a day ago.

create or replace function public.ns_feed_upsert(p_feed public.ns_feeds, p_ext text, p_title text, p_start timestamptz, p_end timestamptz,
  p_place text, p_address text, p_url text, p_price text, p_city text, p_lat double precision default null, p_lng double precision default null) returns int
language plpgsql security definer set search_path = public as $$
begin
  p_title := left(ns_unescape(p_title), 120);
  if p_title is null or char_length(p_title) < 3 or p_start is null then return 0; end if;
  if coalesce(p_end, p_start) < now() - interval '6 hours' or p_start > now() + interval '120 days' then return 0; end if;
  -- long-running things that started days ago would show a past date on the card; skip them
  if p_start < now() - interval '1 day' then return 0; end if;
  -- government business isn't a night out
  if p_title ~* '\m(city council|board of aldermen|aldermen meeting|commission meeting|planning (and|&) zoning|board of adjustment|work session|public hearing|board meeting|committee meeting|court dates?|closed for|office closed|holiday closure)\M' then return 0; end if;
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

insert into public.ns_feeds(kind, url, source, city, cat, lat, lng) values
  ('civic_rss', 'https://www.bransonmo.gov/RSSFeed.aspx?ModID=58&CID=Community-Calendar-34', 'City of Branson', 'Branson, MO', 'social', 36.6437, -93.2185),
  ('civic_rss', 'https://www.bransonmo.gov/RSSFeed.aspx?ModID=58&CID=Special-Events-14', 'City of Branson', 'Branson, MO', 'social', 36.6437, -93.2185),
  ('civic_rss', 'https://www.bransonmo.gov/RSSFeed.aspx?ModID=58&CID=Park-ProgramsEvents-30', 'Branson Parks', 'Branson, MO', 'outdoors', 36.6437, -93.2185),
  ('ics', 'https://ifamilykc.com/kansas-city-events-calendar/list/?ical=1', 'iFamilyKC', 'Kansas City, MO', 'social', 39.0997, -94.5786),
  ('ics', 'https://kcconvention.com/events/?ical=1', 'KC Convention Center', 'Kansas City, MO', 'social', 39.0997, -94.5856),
  ('ics', 'https://events.excelsiorcitizen.com/events/list/?ical=1', 'Excelsior Citizen', 'Excelsior Springs, MO', 'social', 39.3392, -94.2260),
  ('ics', 'https://springfieldmosports.org/events/list/?ical=1', 'Springfield Sports Commission', 'Springfield, MO', 'active', 37.2090, -93.2920),
  ('ics', 'https://www.friendsofthegarden.org/events/list/?ical=1', 'Springfield Botanical Gardens', 'Springfield, MO', 'outdoors', 37.1795, -93.3424)
on conflict (kind, url) do nothing;

-- clear out meetings already listed from earlier feeds
delete from public.local_events where feed_id is not null and title ~* '\m(city council|board of aldermen|aldermen meeting|commission meeting|planning (and|&) zoning|board of adjustment|work session|public hearing|board meeting|committee meeting)\M';

-- pull the new calendars now instead of waiting for the next 4-hour run
do $$ begin perform public.feeds_fetch(); exception when others then null; end $$;
