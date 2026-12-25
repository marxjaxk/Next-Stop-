-- St. Louis on Around town before Ticketmaster/SeatGeek: public calendars from the city, museums and local groups.
-- Each feed sits at its venue (or downtown) so events show for people near St. Louis, not Springfield.
-- A feed that won't load just shows its error on the dashboard and can be paused there.
insert into public.ns_feeds(kind, url, source, city, cat, lat, lng) values
  ('ics', 'https://www.stlouis-mo.gov/customcf/endpoints/events/iCalGen.cfm?eventType=Community%20Events', 'City of St. Louis', 'St. Louis, MO', 'social', 38.6270, -90.1994),
  ('ics', 'https://explorestlouis.com/events/list/?ical=1', 'Explore St. Louis', 'St. Louis, MO', 'social', 38.6270, -90.1994),
  ('ics', 'https://www.citymuseum.org/events/list/?ical=1', 'City Museum', 'St. Louis, MO', 'social', 38.6336, -90.2006),
  ('ics', 'https://www.slam.org/events/list/?ical=1', 'Saint Louis Art Museum', 'St. Louis, MO', 'art', 38.6393, -90.2944),
  ('ics', 'https://landmarks-stl.org/events/list/?ical=1', 'Landmarks Association', 'St. Louis, MO', 'learn', 38.6137, -90.2034)
on conflict (kind, url) do nothing;
select public.feeds_fetch();
