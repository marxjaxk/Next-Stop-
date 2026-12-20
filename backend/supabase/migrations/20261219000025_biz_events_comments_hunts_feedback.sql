-- 1. Business events: approved businesses post their own events into "Around town".
--      biz_event_save / biz_event_delete / my_biz_events. Free plan: 3 upcoming, Featured/Sponsor: 15 (and marked Featured).
-- 2. Comments: replies (one level), likes, @mentions (with notifications).
-- 3. Next Stop Hunts: find spots around town by GPS or a spot code; finish a hunt to earn a badge and maybe a partner reward.
-- 4. Feedback: anyone can send a note from the app; admins see it on the dashboard.

-- ============ 1. business events ============
alter table public.local_events add column if not exists business_id uuid references public.businesses(id) on delete cascade;
alter table public.local_events add column if not exists featured boolean not null default false;
create index if not exists local_events_biz on public.local_events(business_id, starts_at) where business_id is not null;
grant select (business_id, featured) on public.local_events to anon, authenticated;

-- a business's events show only while it is approved and its owner isn't suspended
drop policy if exists "see local events" on public.local_events;
create policy "see local events" on public.local_events for select
  using (coalesce(ends_at, starts_at) > now() - interval '6 hours' and public.biz_ok(business_id));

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
           null::uuid, e.created_at, e.ext_id, e.feed_id, e.lat, e.lng, e.business_id, e.featured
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

create or replace function public.biz_event_save(p_business uuid, p_id bigint, p_title text, p_starts timestamptz, p_ends timestamptz,
  p_place text, p_address text, p_city text, p_lat double precision, p_lng double precision, p_cat text, p_price text, p_url text)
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
      insert into local_events(title, starts_at, ends_at, place, address, cat, price_text, url, source, city, lat, lng, business_id, featured, created_by)
      values (p_title, p_starts, p_ends, p_place, p_address, p_cat, p_price, p_url, b.name, p_city, p_lat, p_lng, b.id, b.tier <> 'free', me)
      returning id into v_id;
    exception when unique_violation then
      raise exception 'There''s already an event with that name at that time' using errcode='P0001';
    end;
  else
    begin
      update local_events set title = p_title, starts_at = p_starts, ends_at = p_ends, place = p_place, address = p_address, cat = p_cat,
             price_text = p_price, url = p_url, source = b.name, city = p_city, lat = p_lat, lng = p_lng, featured = b.tier <> 'free'
       where id = p_id and business_id = b.id
      returning id into v_id;
    exception when unique_violation then
      raise exception 'There''s already an event with that name at that time' using errcode='P0001';
    end;
    if v_id is null then raise exception 'That event isn''t yours' using errcode='P0001'; end if;
  end if;
  return v_id;
end $$;

create or replace function public.biz_event_delete(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from local_events e using businesses b
   where e.id = p_id and b.id = e.business_id and b.owner = auth.uid() and auth.uid() is not null;
  if not found then raise exception 'Only the business owner can do that' using errcode='P0001'; end if;
end $$;

create or replace function public.my_biz_events(p_business uuid) returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object('id', e.id, 'title', e.title, 'starts_at', e.starts_at, 'ends_at', e.ends_at, 'place', e.place,
           'address', e.address, 'city', e.city, 'lat', e.lat, 'lng', e.lng, 'cat', e.cat, 'price_text', e.price_text, 'url', e.url, 'featured', e.featured,
           'going', (select count(*) from local_going g where g.event_id = e.id)) order by e.starts_at), '[]'::json)
    from local_events e join businesses b on b.id = e.business_id
   where b.id = p_business and b.owner = auth.uid() and auth.uid() is not null
     and coalesce(e.ends_at, e.starts_at) > now() - interval '6 hours'
$$;
revoke execute on function public.biz_event_save(uuid,bigint,text,timestamptz,timestamptz,text,text,text,double precision,double precision,text,text,text),
  public.biz_event_delete(bigint), public.my_biz_events(uuid) from public, anon;
grant execute on function public.biz_event_save(uuid,bigint,text,timestamptz,timestamptz,text,text,text,double precision,double precision,text,text,text),
  public.biz_event_delete(bigint), public.my_biz_events(uuid) to authenticated;

-- ============ 2. comment replies, likes, mentions ============
alter table public.comments add column if not exists parent_id uuid references public.comments(id) on delete cascade;
alter table public.comments add column if not exists mentions uuid[] not null default '{}';
create index if not exists comments_parent on public.comments(parent_id) where parent_id is not null;

create or replace function public.comments_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare par comments; p posts; m uuid; keep uuid[] := '{}';
begin
  if public.ns_role() in ('authenticated','anon') then
    new.user_id := auth.uid(); new.created_at := now(); new.hidden_at := null; new.hidden_why := null;
  end if;
  if (select count(*) from comments where user_id = new.user_id and created_at > now() - interval '1 minute') >= 10 then
    raise exception 'Slow down a little. Try again in a minute.' using errcode='P0001'; end if;
  if new.parent_id is not null then
    select * into par from comments where id = new.parent_id;
    if par.id is null or par.post_id <> new.post_id then raise exception 'That comment is gone' using errcode='P0001'; end if;
    if par.parent_id is not null then new.parent_id := par.parent_id; end if;   -- replies stay one level deep
  end if;
  select * into p from posts where id = new.post_id;
  foreach m in array coalesce(new.mentions, '{}'::uuid[]) loop
    exit when cardinality(keep) >= 5;
    if m is not null and m <> new.user_id and not (m = any(keep)) and p.id is not null
       and exists(select 1 from profiles pr where pr.id = m and not ns_private.is_banned(m))
       and ns_private.can_see_post(p, m) and not is_blocked(new.user_id, m) then
      keep := keep || m;
    end if;
  end loop;
  new.mentions := keep;
  return new;
end $$;
drop trigger if exists comments_before_insert on public.comments;
create trigger comments_before_insert before insert on public.comments for each row execute function public.comments_before_insert();
-- people can't edit comments (no update policy), but keep these columns locked anyway
revoke update on public.comments from authenticated;

create or replace function public.ntf_comment_extra() returns trigger
language plpgsql security definer set search_path = public as $$
declare owner uuid; pa uuid; m uuid; who text := ns_name(new.user_id);
begin
  select user_id into owner from posts where id = new.post_id;   -- the owner already got "commented on your check-in"
  if new.parent_id is not null then
    select user_id into pa from comments where id = new.parent_id;
    if pa is distinct from owner then
      perform ns_notify(pa, 'social', who||' replied to your comment', new.body, '?open=post:'||new.post_id, new.user_id, 'cr:'||new.id);
    end if;
  end if;
  foreach m in array new.mentions loop
    -- only people with a connection hear about it, and at most 5 mention alerts an hour from one person
    if m is distinct from owner and m is distinct from pa
       and (exists(select 1 from follows f where f.follower = m and f.followee = new.user_id)
            or exists(select 1 from comments c where c.post_id = new.post_id and c.user_id = m and c.id <> new.id))
       and (select count(*) from notifications n where n.actor = new.user_id and n.ref like 'cm:%' and n.created_at > now() - interval '1 hour') < 5 then
      perform ns_notify(m, 'social', who||' mentioned you in a comment', new.body, '?open=post:'||new.post_id, new.user_id, 'cm:'||new.id||':'||m);
    end if;
  end loop;
  return null;
end $$;
drop trigger if exists ntf_comment_extra on public.comments;
create trigger ntf_comment_extra after insert on public.comments for each row execute function public.ntf_comment_extra();

create table if not exists public.comment_likes (
  comment_id uuid not null references public.comments(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (comment_id, user_id)
);
alter table public.comment_likes enable row level security;
drop policy if exists "see comment likes" on public.comment_likes;
drop policy if exists "like comments" on public.comment_likes;
drop policy if exists "unlike comments" on public.comment_likes;
create policy "see comment likes" on public.comment_likes for select
  using (exists(select 1 from public.comments c where c.id = comment_id) and not public.is_blocked(auth.uid(), user_id));
create policy "like comments" on public.comment_likes for insert
  with check (user_id = auth.uid() and exists(select 1 from public.comments c where c.id = comment_id));
create policy "unlike comments" on public.comment_likes for delete using (user_id = auth.uid());
revoke all on public.comment_likes from public, anon, authenticated;
grant select, insert, delete on public.comment_likes to authenticated;
drop trigger if exists zz_block_banned on public.comment_likes;
create trigger zz_block_banned before insert on public.comment_likes for each row execute function public.block_banned();

create or replace function public.ntf_comment_like() returns trigger
language plpgsql security definer set search_path = public as $$
declare c comments;
begin
  select * into c from comments where id = new.comment_id;
  perform ns_notify(c.user_id, 'social', ns_name(new.user_id)||' liked your comment', c.body, '?open=post:'||c.post_id, new.user_id, 'cl:'||c.id);
  return null;
end $$;
drop trigger if exists ntf_comment_like on public.comment_likes;
create trigger ntf_comment_like after insert on public.comment_likes for each row execute function public.ntf_comment_like();

-- ============ 3. Next Stop Hunts ============
create table if not exists public.hunts (
  id          bigint generated always as identity primary key,
  title       text not null check (char_length(btrim(title)) between 3 and 80),
  descr       text check (descr is null or char_length(descr) <= 300),
  city        text not null default 'Springfield, MO' check (char_length(city) <= 80),
  lat         double precision not null check (lat between -90 and 90),
  lng         double precision not null check (lng between -180 and 180),
  reward      text check (reward is null or char_length(reward) <= 160),
  business_id uuid references public.businesses(id) on delete set null,
  active      boolean not null default true,
  ends_at     timestamptz,
  created_by  uuid default auth.uid() references auth.users(id) on delete set null,
  created_at  timestamptz not null default now()
);
create table if not exists public.hunt_spots (
  id        bigint generated always as identity primary key,
  hunt_id   bigint not null references public.hunts(id) on delete cascade,
  name      text not null check (char_length(btrim(name)) between 2 and 80),
  clue      text check (clue is null or char_length(clue) <= 300),
  lat       double precision not null check (lat between -90 and 90),
  lng       double precision not null check (lng between -180 and 180),
  radius_m  int not null default 75 check (radius_m between 25 and 500),
  code      text not null check (code ~ '^[A-Z0-9]{6}$'),
  sort      int not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists hunt_spots_hunt on public.hunt_spots(hunt_id, sort);
create table if not exists public.hunt_finds (
  spot_id  bigint not null references public.hunt_spots(id) on delete cascade,
  user_id  uuid not null references auth.users(id) on delete cascade,
  how      text not null check (how in ('gps','code')),
  found_at timestamptz not null default now(),
  primary key (spot_id, user_id)
);
create table if not exists public.hunt_done (
  hunt_id     bigint not null references public.hunts(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  reward_code text,
  done_at     timestamptz not null default now(),
  primary key (hunt_id, user_id)
);
create table if not exists public.hunt_tries (
  user_id uuid not null references auth.users(id) on delete cascade,
  at      timestamptz not null default now()
);
create index if not exists hunt_tries_user on public.hunt_tries(user_id, at);
alter table public.hunts enable row level security;
alter table public.hunt_spots enable row level security;
alter table public.hunt_finds enable row level security;
alter table public.hunt_done enable row level security;
alter table public.hunt_tries enable row level security;
revoke all on public.hunts, public.hunt_spots, public.hunt_finds, public.hunt_done, public.hunt_tries from public, anon, authenticated;

create or replace function public.ns_miles(a_lat double precision, a_lng double precision, b_lat double precision, b_lng double precision) returns double precision
language sql immutable as $$
  select 3959 * 2 * asin(sqrt(power(sin(radians(b_lat - a_lat) / 2), 2) + cos(radians(a_lat)) * cos(radians(b_lat)) * power(sin(radians(b_lng - a_lng) / 2), 2)))
$$;

-- hunts near a point, with each spot's clue and rough area (never its code or exact spot)
create or replace function public.hunts_near(p_lat double precision, p_lng double precision, p_miles int default 40) returns json
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then return '[]'::json; end if;
  p_miles := least(greatest(coalesce(p_miles, 40), 5), 75);
  return coalesce((select json_agg(x order by x->>'title') from (
    select json_build_object('id', h.id, 'title', h.title, 'descr', h.descr, 'city', h.city, 'reward', h.reward,
             'biz', (select b.name from businesses b where b.id = h.business_id and b.verified), 'ends_at', h.ends_at,
             'done', exists(select 1 from hunt_done d where d.hunt_id = h.id and d.user_id = me),
             'reward_code', (select d.reward_code from hunt_done d where d.hunt_id = h.id and d.user_id = me),
             'finishers', (select count(*) from hunt_done d where d.hunt_id = h.id),
             'needs_code', h.reward is not null,
             'spots', coalesce((select json_agg(json_build_object('id', s.id, 'name', s.name, 'clue', s.clue,
                         'area_lat', round(s.lat::numeric, 2), 'area_lng', round(s.lng::numeric, 2), 'radius_m', s.radius_m,
                         'found', exists(select 1 from hunt_finds f where f.spot_id = s.id and f.user_id = me)) order by s.sort, s.id)
                        from hunt_spots s where s.hunt_id = h.id), '[]'::json)) x
      from hunts h
     where h.active and (h.ends_at is null or h.ends_at > now())
       and exists(select 1 from hunt_spots s where s.hunt_id = h.id)
       and ns_miles(p_lat, p_lng, h.lat, h.lng) <= p_miles
     limit 30) q), '[]'::json);
end $$;
revoke execute on function public.hunts_near(double precision,double precision,int) from public;
grant execute on function public.hunts_near(double precision,double precision,int) to anon, authenticated;

create or replace function public.hunt_checkin(p_spot bigint, p_lat double precision default null, p_lng double precision default null, p_code text default null)
returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); s hunt_spots; h hunts; how text; dist double precision; got int; tot int; rc text; fresh boolean := false;
begin
  if me is null then raise exception 'Sign in to check in' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  select * into s from hunt_spots where id = p_spot;
  select * into h from hunts where id = s.hunt_id;
  if s.id is null or not h.active or (h.ends_at is not null and h.ends_at <= now()) then raise exception 'That hunt is over' using errcode='P0001'; end if;
  if exists(select 1 from hunt_finds where spot_id = s.id and user_id = me) then
    how := 'already';
  else
    delete from hunt_tries where user_id = me and at < now() - interval '1 day';
    if (select count(*) from hunt_tries where user_id = me and at > now() - interval '10 minutes') >= 20 then
      raise exception 'Too many tries. Take a breather and try again in a few minutes.' using errcode='P0001'; end if;
    insert into hunt_tries(user_id) values (me);
    if p_code is not null and upper(btrim(p_code)) = s.code then how := 'code';
    elsif h.reward is not null then
      raise exception 'This hunt has a reward, so enter the code posted at the spot' using errcode='P0001';
    elsif p_lat is not null and p_lng is not null and p_lat between -90 and 90 and p_lng between -180 and 180 then
      dist := ns_miles(p_lat, p_lng, s.lat, s.lng) * 1609.34;
      if dist <= s.radius_m + 30 then how := 'gps'; end if;
    end if;
    if how is null then
      if p_code is not null then raise exception 'That code doesn''t match this spot' using errcode='P0001'; end if;
      if dist is null then raise exception 'Turn on location or enter the spot code' using errcode='P0001'; end if;
      return json_build_object('found', false, 'hint', case when dist < 300 then 'hot' when dist < 1000 then 'warm' else 'cold' end);
    end if;
    insert into hunt_finds(spot_id, user_id, how) values (s.id, me, how) on conflict do nothing;
    fresh := true;
  end if;
  select count(*) into tot from hunt_spots where hunt_id = h.id;
  select count(*) into got from hunt_spots sp join hunt_finds f on f.spot_id = sp.id and f.user_id = me where sp.hunt_id = h.id;
  if got >= tot then
    insert into hunt_done(hunt_id, user_id, reward_code)
    values (h.id, me, case when h.reward is not null then 'NS-'||upper(substr(md5(gen_random_uuid()::text), 1, 8)) end)
    on conflict do nothing;
  end if;
  select reward_code into rc from hunt_done where hunt_id = h.id and user_id = me;
  return json_build_object('found', true, 'how', how, 'fresh', fresh, 'got', got, 'total', tot, 'done', got >= tot,
                           'reward', case when got >= tot then h.reward end, 'reward_code', rc);
end $$;
revoke execute on function public.hunt_checkin(bigint,double precision,double precision,text) from public, anon;
grant execute on function public.hunt_checkin(bigint,double precision,double precision,text) to authenticated;

-- admin: create and manage hunts
create or replace function public.admin_hunts() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(json_build_object('id', h.id, 'title', h.title, 'descr', h.descr, 'city', h.city, 'lat', h.lat, 'lng', h.lng,
           'reward', h.reward, 'business_id', h.business_id, 'active', h.active, 'ends_at', h.ends_at,
           'finishers', (select count(*) from hunt_done d where d.hunt_id = h.id),
           'spots', coalesce((select json_agg(json_build_object('id', s.id, 'name', s.name, 'clue', s.clue, 'lat', s.lat, 'lng', s.lng,
                       'radius_m', s.radius_m, 'code', s.code, 'finds', (select count(*) from hunt_finds f where f.spot_id = s.id)) order by s.sort, s.id)
                      from hunt_spots s where s.hunt_id = h.id), '[]'::json)) order by h.created_at desc) from hunts h), '[]'::json);
end $$;

create or replace function public.admin_hunt_save(p_id bigint, p_title text, p_descr text, p_city text, p_lat double precision, p_lng double precision,
  p_reward text, p_active boolean, p_ends timestamptz) returns bigint
language plpgsql security definer set search_path = public as $$
declare v_id bigint;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_title := btrim(coalesce(p_title,''));
  if char_length(p_title) not between 3 and 80 then raise exception 'Give the hunt a name (3 to 80 characters)' using errcode='P0001'; end if;
  if p_lat is null or p_lng is null then raise exception 'Add where the hunt is' using errcode='P0001'; end if;
  p_descr := nullif(left(btrim(coalesce(p_descr,'')),300),''); p_reward := nullif(left(btrim(coalesce(p_reward,'')),160),'');
  p_city := coalesce(nullif(left(btrim(coalesce(p_city,'')),80),''), 'Springfield, MO');
  if p_id is null then
    insert into hunts(title, descr, city, lat, lng, reward, active, ends_at) values (p_title, p_descr, p_city, p_lat, p_lng, p_reward, coalesce(p_active, true), p_ends)
    returning id into v_id;
  else
    update hunts set title = p_title, descr = p_descr, city = p_city, lat = p_lat, lng = p_lng, reward = p_reward,
           active = coalesce(p_active, active), ends_at = p_ends where id = p_id returning id into v_id;
    if v_id is null then raise exception 'That hunt is gone' using errcode='P0001'; end if;
  end if;
  return v_id;
end $$;

create or replace function public.admin_hunt_delete(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  delete from hunts where id = p_id;
end $$;

create or replace function public.admin_hunt_spot_save(p_hunt bigint, p_id bigint, p_name text, p_clue text, p_lat double precision, p_lng double precision,
  p_radius int default 75) returns json
language plpgsql security definer set search_path = public as $$
declare s hunt_spots;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_name := btrim(coalesce(p_name,''));
  if char_length(p_name) not between 2 and 80 then raise exception 'Give the spot a name' using errcode='P0001'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then raise exception 'Add the spot''s location' using errcode='P0001'; end if;
  p_clue := nullif(left(btrim(coalesce(p_clue,'')),300),''); p_radius := least(greatest(coalesce(p_radius, 75), 25), 500);
  if p_id is null then
    if not exists(select 1 from hunts where id = p_hunt) then raise exception 'That hunt is gone' using errcode='P0001'; end if;
    if (select count(*) from hunt_spots where hunt_id = p_hunt) >= 12 then raise exception 'A hunt can have up to 12 spots' using errcode='P0001'; end if;
    insert into hunt_spots(hunt_id, name, clue, lat, lng, radius_m, code, sort)
    values (p_hunt, p_name, p_clue, p_lat, p_lng, p_radius,
            translate(upper(substr(md5(gen_random_uuid()::text), 1, 6)), '01', '79'),
            (select coalesce(max(sort), 0) + 1 from hunt_spots where hunt_id = p_hunt))
    returning * into s;
  else
    update hunt_spots set name = p_name, clue = p_clue, lat = p_lat, lng = p_lng, radius_m = p_radius where id = p_id returning * into s;
    if s.id is null then raise exception 'That spot is gone' using errcode='P0001'; end if;
  end if;
  return json_build_object('id', s.id, 'code', s.code);
end $$;

create or replace function public.admin_hunt_spot_delete(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  delete from hunt_spots where id = p_id;
end $$;
revoke execute on function public.admin_hunts(), public.admin_hunt_save(bigint,text,text,text,double precision,double precision,text,boolean,timestamptz),
  public.admin_hunt_delete(bigint), public.admin_hunt_spot_save(bigint,bigint,text,text,double precision,double precision,int),
  public.admin_hunt_spot_delete(bigint) from public, anon;
grant execute on function public.admin_hunts(), public.admin_hunt_save(bigint,text,text,text,double precision,double precision,text,boolean,timestamptz),
  public.admin_hunt_delete(bigint), public.admin_hunt_spot_save(bigint,bigint,text,text,double precision,double precision,int),
  public.admin_hunt_spot_delete(bigint) to authenticated;

-- ============ 4. feedback ============
create table if not exists public.feedback (
  id         bigint generated always as identity primary key,
  user_id    uuid references auth.users(id) on delete set null,
  kind       text not null default 'other' check (kind in ('bug','idea','other')),
  body       text not null check (char_length(body) between 1 and 1000),
  page       text check (page is null or char_length(page) <= 60),
  device     text check (device is null or char_length(device) <= 200),
  status     text not null default 'new' check (status in ('new','done')),
  created_at timestamptz not null default now()
);
create index if not exists feedback_time on public.feedback(created_at desc);
alter table public.feedback enable row level security;
revoke all on public.feedback from public, anon, authenticated;

create or replace function public.send_feedback(p_kind text, p_body text, p_page text default null, p_device text default null) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); v_id bigint; a record;
begin
  p_body := btrim(coalesce(p_body,''));
  if char_length(p_body) < 3 then raise exception 'Tell us a little more' using errcode='P0001'; end if;
  p_body := left(p_body, 1000);
  if coalesce(p_kind,'') not in ('bug','idea','other') then p_kind := 'other'; end if;
  if (select count(*) from feedback where created_at > now() - interval '1 day') >= 3000 then
    raise exception 'We''re getting a lot of notes right now. Try again tomorrow.' using errcode='P0001'; end if;
  if me is null then
    if (select count(*) from feedback where user_id is null and created_at > now() - interval '1 day') >= 200 then
      raise exception 'Sign in to send feedback' using errcode='P0001'; end if;
  else
    if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
    if (select count(*) from feedback where user_id = me and created_at > now() - interval '1 day') >= 10 then
      raise exception 'Thanks! That''s plenty for today. Send more tomorrow.' using errcode='P0001'; end if;
  end if;
  insert into feedback(user_id, kind, body, page, device)
  values (me, p_kind, p_body, nullif(left(btrim(coalesce(p_page,'')),60),''), nullif(left(btrim(coalesce(p_device,'')),200),''))
  returning id into v_id;
  for a in select user_id from admins loop
    perform ns_notify(a.user_id, 'mod', 'New '||case p_kind when 'bug' then 'bug report' when 'idea' then 'idea' else 'feedback' end,
                      'New notes are waiting on your dashboard.', '?open=fb:new', null, 'fb:'||to_char(now() at time zone 'America/Chicago','YYYYMMDDHH24'));
  end loop;
end $$;
revoke execute on function public.send_feedback(text,text,text,text) from public;
grant execute on function public.send_feedback(text,text,text,text) to anon, authenticated;

create or replace function public.admin_feedback() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return json_build_object(
    'open', (select count(*) from feedback where status = 'new'),
    'recent', coalesce((select json_agg(x) from (
       select f.id, f.kind, f.body, f.page, f.device, f.status, f.created_at, coalesce(ns_name(f.user_id), 'Signed out') as who
         from feedback f order by (f.status = 'new') desc, f.created_at desc limit 100) x), '[]'::json));
end $$;
create or replace function public.admin_feedback_set(p_id bigint, p_status text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  if p_status not in ('new','done') then raise exception 'Bad status' using errcode='P0001'; end if;
  update feedback set status = p_status where id = p_id;
end $$;
revoke execute on function public.admin_feedback(), public.admin_feedback_set(bigint,text) from public, anon;
grant execute on function public.admin_feedback(), public.admin_feedback_set(bigint,text) to authenticated;
