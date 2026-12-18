-- "Around town": real local events (concerts, shows, holiday events) added by admins, each linked to its
-- official or ticket page. Anyone can read upcoming ones; only admins can add, edit or remove them.

create table if not exists public.local_events (
  id          bigint generated always as identity primary key,
  title       text not null check (char_length(trim(title)) between 3 and 120),
  starts_at   timestamptz not null,
  ends_at     timestamptz,
  place       text check (place is null or char_length(place) <= 160),
  address     text check (address is null or char_length(address) <= 200),
  cat         text not null default 'social' check (cat in ('social','music','art','food','active','outdoors','night','learn')),
  price_text  text check (price_text is null or char_length(price_text) <= 60),
  url         text check (url is null or (url ~ '^https://' and char_length(url) <= 400)),
  source      text check (source is null or char_length(source) <= 80),
  city        text not null default 'Springfield, MO' check (char_length(city) <= 80),
  created_by  uuid default auth.uid() references auth.users(id) on delete set null,
  created_at  timestamptz not null default now(),
  unique (title, starts_at)
);
create index if not exists local_events_time on public.local_events(starts_at);
alter table public.local_events enable row level security;
drop policy if exists "see local events" on public.local_events;
drop policy if exists "admins add local events" on public.local_events;
drop policy if exists "admins edit local events" on public.local_events;
drop policy if exists "admins remove local events" on public.local_events;
create policy "see local events" on public.local_events for select using (coalesce(ends_at, starts_at) > now() - interval '6 hours');
create policy "admins add local events" on public.local_events for insert with check (public.is_admin());
create policy "admins edit local events" on public.local_events for update using (public.is_admin()) with check (public.is_admin());
create policy "admins remove local events" on public.local_events for delete using (public.is_admin());
revoke all on public.local_events from public, anon, authenticated;
grant select on public.local_events to anon, authenticated;
grant insert (title, starts_at, ends_at, place, address, cat, price_text, url, source, city), update (title, starts_at, ends_at, place, address, cat, price_text, url, source, city), delete on public.local_events to authenticated;

-- first batch, checked against the linked pages on Dec 17, 2026 (Central time)
insert into public.local_events(title, starts_at, ends_at, place, address, cat, price_text, url, source, created_by) values
 ('Springfield Ballet: The Nutcracker', '2026-12-18 19:00-06', null, 'Landers Theatre', '311 E Walnut St, Springfield, MO', 'art', 'Tickets', 'https://www.promotix.com/event-discovery/cities/springfield-mo/events/', 'Springfield Ballet', null),
 ('Springfield Ballet: The Nutcracker', '2026-12-19 14:00-06', null, 'Landers Theatre', '311 E Walnut St, Springfield, MO', 'art', 'Tickets', 'https://www.promotix.com/event-discovery/cities/springfield-mo/events/', 'Springfield Ballet', null),
 ('Springfield Ballet: The Nutcracker', '2026-12-20 14:00-06', null, 'Landers Theatre', '311 E Walnut St, Springfield, MO', 'art', 'Tickets', 'https://www.promotix.com/event-discovery/cities/springfield-mo/events/', 'Springfield Ballet', null),
 ('Candlelight: Christmas Classics', '2026-12-18 20:30-06', null, 'Stone Chapel at Drury University', '900 N Benton Ave, Springfield, MO', 'music', 'Tickets', 'https://allevents.in/springfield-mo/concerts', 'Candlelight Concerts', null),
 ('Ron Funches (comedy)', '2026-12-18 19:00-06', null, 'Springfield Comedy Club', '420 W College St, Springfield, MO', 'night', 'Tickets', 'https://picksbyevent.com/metros/springfield-mo/', 'Springfield Comedy Club', null),
 ('Ron Funches (comedy)', '2026-12-19 18:00-06', null, 'Springfield Comedy Club', '420 W College St, Springfield, MO', 'night', 'Tickets', 'https://picksbyevent.com/metros/springfield-mo/', 'Springfield Comedy Club', null),
 ('Springfield Symphony: A Hollywood Christmas', '2026-12-19 19:30-06', null, 'Juanita K. Hammons Hall', '525 S John Q Hammons Pkwy, Springfield, MO', 'music', 'Tickets', 'https://www.springfieldmosymphony.org/concerts/', 'Springfield Symphony Orchestra', null),
 ('A Charlie Brown Christmas Live on Stage', '2026-12-20 19:00-06', null, 'Juanita K. Hammons Hall', '525 S John Q Hammons Pkwy, Springfield, MO', 'art', 'Tickets', 'https://www.hammonshall.com/viewshow.aspx?ID=3691', 'Juanita K. Hammons Hall', null),
 ('Bryce Stanley (comedy)', '2026-12-26 18:00-06', null, 'Springfield Comedy Club', '420 W College St, Springfield, MO', 'night', 'Tickets', 'https://picksbyevent.com/metros/springfield-mo/', 'Springfield Comedy Club', null),
 ('Noon Year''s Eve at the Discovery Center', '2026-12-31 10:00-06', '2026-12-31 13:00-06', 'Discovery Center', '438 E St Louis St, Springfield, MO', 'social', 'Admission', 'https://venunite.com/events/noon-years-eve-118', 'Discovery Center', null),
 ('David Koechner (comedy)', '2026-12-31 19:30-06', null, 'Springfield Comedy Club', '420 W College St, Springfield, MO', 'night', 'Tickets', 'https://picksbyevent.com/metros/springfield-mo/', 'Springfield Comedy Club', null),
 ('honestav: New Year''s Eve show', '2026-12-31 21:00-06', null, 'Shrine Mosque', '601 St Louis St, Springfield, MO', 'music', 'Tickets', 'https://events.extrachill.com/events/honestav-new-years-av', 'Shrine Mosque', null),
 ('CTRL New Year''s Eve party', '2026-12-31 21:00-06', null, 'CTRL Nightclub', 'Springfield, MO', 'night', 'From $15', 'https://venunite.com/events/ctrl-new-years-eve-thursday-dec-31-springfield', 'CTRL Nightclub', null),
 ('Missouri State Bears vs. Delaware (basketball)', '2027-01-07 19:00-06', null, 'Great Southern Bank Arena', '685 S John Q Hammons Pkwy, Springfield, MO', 'active', 'Tickets', 'https://picksbyevent.com/metros/springfield-mo/', 'Missouri State Athletics', null)
on conflict (title, starts_at) do nothing;
