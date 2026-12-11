-- =====================================================================
-- Next Stop — core schema (Supabase / Postgres 15+)
-- Everything here is protected by Row Level Security (RLS).
-- =====================================================================
create extension if not exists pgcrypto;

-- ---------- helpers --------------------------------------------------
create or replace function public.touch_updated_at() returns trigger
language plpgsql as $$ begin new.updated_at := now(); return new; end $$;

-- ---------- profiles -------------------------------------------------
create table public.profiles (
  id            uuid primary key references auth.users(id) on delete cascade,
  name          text not null default '' check (char_length(name) <= 60),
  avatar_url    text,
  city          text default 'Springfield, MO',
  home_lat      double precision,
  home_lng      double precision,
  level         smallint not null default 1 check (level between 1 and 5),
  interests     text[] not null default '{}',
  budgets       smallint[] not null default '{0,1,2}',
  max_drive_min smallint not null default 45,
  mode          text not null default 'solo',
  auth_via      text,
  plus_until    timestamptz,                 -- set by billing webhook only
  is_business   boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);
create trigger profiles_touch before update on public.profiles
  for each row execute function public.touch_updated_at();

-- users may not grant themselves Plus or business status
create or replace function public.profiles_guard() returns trigger
language plpgsql as $$
begin
  if current_setting('request.jwt.claim.role', true) in ('authenticated','anon') then
    if tg_op = 'INSERT' then
      new.plus_until := null; new.is_business := false;
    else
      new.plus_until := old.plus_until; new.is_business := old.is_business;
    end if;
  end if;
  return new;
end $$;
create trigger profiles_guard before insert or update on public.profiles
  for each row execute function public.profiles_guard();

-- auto-create a profile row when someone signs up
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, name, auth_via)
  values (new.id,
          coalesce(new.raw_user_meta_data->>'name', new.raw_user_meta_data->>'full_name', ''),
          coalesce(new.raw_app_meta_data->>'provider', 'email'))
  on conflict (id) do nothing;
  insert into public.user_state (user_id) values (new.id) on conflict do nothing;
  return new;
end $$;

create or replace function public.is_plus(uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select plus_until > now() from profiles where id = uid), false)
$$;

-- public card (safe columns only) — use this to show other people
create view public.public_profiles with (security_barrier) as
  select id, name, avatar_url, city, level from public.profiles;

-- ---------- private per-user app state (streaks, saved, xp …) -------
create table public.user_state (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  data       jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create trigger user_state_touch before update on public.user_state
  for each row execute function public.touch_updated_at();

create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------- social graph & safety ------------------------------------
create table public.follows (
  follower uuid default auth.uid() references auth.users(id) on delete cascade,
  followee uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (follower, followee),
  check (follower <> followee)
);
create table public.blocks (
  blocker uuid default auth.uid() references auth.users(id) on delete cascade,
  blocked uuid references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker, blocked)
);
create table public.reports (
  id          bigint generated always as identity primary key,
  reporter    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  target_type text not null check (target_type in ('user','post','event','group','comment')),
  target_id   text not null,
  reason      text not null check (char_length(reason) <= 500),
  status      text not null default 'open' check (status in ('open','reviewed','actioned')),
  created_at  timestamptz not null default now()
);

create or replace function public.are_friends(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from follows where follower=a and followee=b)
     and exists(select 1 from follows where follower=b and followee=a)
$$;
create or replace function public.is_blocked(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from blocks where (blocker=a and blocked=b) or (blocker=b and blocked=a))
$$;

-- ---------- activity catalog (read-only to users) --------------------
create table public.activities (
  id         integer primary key,
  title      text not null,
  pitch      text,
  cat        text not null,
  cost       smallint not null default 0 check (cost between 0 and 3),
  level      smallint not null default 1,
  minutes    integer,
  place      text,
  lat        double precision,
  lng        double precision,
  kind       text,                -- 'city' | 'daytrip' | 'holiday' | ...
  info       jsonb,               -- price / hours / address / phone / website
  extra      jsonb,               -- app tuning fields (who, interests, tags)
  starts_on  date,                -- holiday window
  ends_on    date,
  active     boolean not null default true
);
create index activities_cat on public.activities(cat) where active;

create table public.completions (
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  activity_id integer not null references public.activities(id),
  done_at     timestamptz not null default now(),
  primary key (user_id, activity_id)
);

-- ---------- groups ---------------------------------------------------
create table public.groups (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 2 and 60),
  descr       text check (char_length(descr) <= 500),
  cat         text not null default 'social',
  visibility  text not null default 'public' check (visibility in ('public','private')),
  leader      uuid not null default auth.uid() references auth.users(id),
  created_at  timestamptz not null default now()
);
create table public.group_secrets (          -- join codes; never readable directly
  group_id  uuid primary key references public.groups(id) on delete cascade,
  join_code text not null unique
);
create table public.group_members (
  group_id  uuid references public.groups(id) on delete cascade,
  user_id   uuid references auth.users(id) on delete cascade,
  role      text not null default 'member' check (role in ('leader','member')),
  joined_at timestamptz not null default now(),
  primary key (group_id, user_id)
);

create or replace function public.is_member(g uuid, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from group_members where group_id=g and user_id=uid)
$$;
create or replace function public.is_leader(g uuid, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from groups where id=g and leader=uid)
$$;

-- leader becomes a member automatically; private groups get a join code
create or replace function public.groups_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into group_members(group_id,user_id,role) values (new.id,new.leader,'leader')
    on conflict do nothing;
  if new.visibility='private' then
    insert into group_secrets(group_id,join_code)
    values (new.id, upper(substr(encode(gen_random_bytes(6),'hex'),1,8)));
  end if;
  return new;
end $$;
create trigger groups_after_insert after insert on public.groups
  for each row execute function public.groups_after_insert();

-- creating a group is a Plus feature
create or replace function public.groups_before_insert() returns trigger
language plpgsql as $$
begin
  if current_setting('request.jwt.claim.role', true)='authenticated' and not public.is_plus() then
    raise exception 'Creating a group needs Next Stop+' using errcode='P0001';
  end if;
  new.leader := coalesce(auth.uid(), new.leader);
  return new;
end $$;
create trigger groups_before_insert before insert on public.groups
  for each row execute function public.groups_before_insert();

-- ---------- events ---------------------------------------------------
create table public.events (
  id          uuid primary key default gen_random_uuid(),
  host        uuid not null default auth.uid() references auth.users(id) on delete cascade,
  group_id    uuid references public.groups(id) on delete cascade,
  activity_id integer references public.activities(id),
  title       text not null check (char_length(title) between 3 and 90),
  descr       text check (char_length(descr) <= 1000),
  starts_at   timestamptz not null,
  place       text,
  lat         double precision,
  lng         double precision,
  cat         text not null default 'social',
  cost        smallint not null default 0,
  price_text  text,
  capacity    integer check (capacity is null or capacity > 0),
  visibility  text not null default 'anyone' check (visibility in ('anyone','friends','group','private')),
  status      text not null default 'approved' check (status in ('approved','pending','declined')),
  photo_path  text,
  created_at  timestamptz not null default now(),
  check (visibility <> 'group' or group_id is not null)
);
create index events_time on public.events(starts_at);
create table public.event_invites (
  event_id uuid references public.events(id) on delete cascade,
  user_id  uuid references auth.users(id) on delete cascade,
  primary key (event_id, user_id)
);
create table public.rsvps (
  event_id   uuid references public.events(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);

-- rules for new events: group events by non-leaders wait for approval;
-- private events need Plus; you can only post into groups you belong to
create or replace function public.events_before_insert() returns trigger
language plpgsql as $$
begin
  if current_setting('request.jwt.claim.role', true)='authenticated' then
    new.host := auth.uid();
    if new.visibility='private' and not public.is_plus() then
      raise exception 'Private events need Next Stop+' using errcode='P0001';
    end if;
    if new.group_id is not null then
      if not public.is_member(new.group_id) then
        raise exception 'Join the group before proposing an event' using errcode='P0001';
      end if;
      new.status := case when public.is_leader(new.group_id) then 'approved' else 'pending' end;
    else
      new.status := 'approved';
    end if;
  end if;
  return new;
end $$;
create trigger events_before_insert before insert on public.events
  for each row execute function public.events_before_insert();

-- hosts can't approve their own pending group event by editing it
create or replace function public.events_before_update() returns trigger
language plpgsql as $$
begin
  if current_setting('request.jwt.claim.role', true)='authenticated' then
    new.host := old.host; new.group_id := old.group_id;
    if new.status is distinct from old.status and not public.is_leader(old.group_id) then
      new.status := old.status;
    end if;
  end if;
  return new;
end $$;
create trigger events_before_update before update on public.events
  for each row execute function public.events_before_update();

create or replace function public.can_see_event(e public.events, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when uid is not null and e.host = uid then true
    when e.group_id is not null and is_leader(e.group_id, uid) then true
    when e.status <> 'approved' then false
    when uid is not null and is_blocked(uid, e.host) then false
    when e.visibility = 'anyone'  then true
    when uid is null then false
    when e.visibility = 'friends' then are_friends(uid, e.host)
    when e.visibility = 'group'   then is_member(e.group_id, uid)
    when e.visibility = 'private' then exists(select 1 from event_invites i where i.event_id=e.id and i.user_id=uid)
    else false end
$$;

-- ---------- posts / check-ins ---------------------------------------
create table public.posts (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null default auth.uid() references auth.users(id) on delete cascade,
  activity_id integer references public.activities(id),
  event_id    uuid references public.events(id) on delete set null,
  note        text check (char_length(note) <= 500),
  rating      text,
  photo_path  text,
  visibility  text not null default 'friends' check (visibility in ('public','friends','me')),
  created_at  timestamptz not null default now()
);
create index posts_time on public.posts(created_at desc);
create table public.post_props (
  post_id uuid references public.posts(id) on delete cascade,
  user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
  primary key (post_id, user_id)
);
create table public.comments (
  id         uuid primary key default gen_random_uuid(),
  post_id    uuid not null references public.posts(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body       text not null check (char_length(body) between 1 and 400),
  created_at timestamptz not null default now()
);

create or replace function public.can_see_post(p public.posts, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when uid = p.user_id then true
    when uid is not null and is_blocked(uid, p.user_id) then false
    when p.visibility='public' then true
    when p.visibility='friends' then uid is not null and are_friends(uid, p.user_id)
    else false end
$$;

-- ---------- businesses & deals --------------------------------------
create table public.businesses (
  id         uuid primary key default gen_random_uuid(),
  owner      uuid references auth.users(id),
  name       text not null,
  tier       text not null default 'free' check (tier in ('free','featured','sponsor')),
  verified   boolean not null default false,
  created_at timestamptz not null default now()
);
create table public.deals (
  id             text primary key,
  business_id    uuid references public.businesses(id) on delete cascade,
  activity_id    integer references public.activities(id),
  biz_name       text not null,
  value          text not null,
  title          text not null,
  days           smallint[] not null default '{0,1,2,3,4,5,6}',
  until_text     text default 'close',
  starts_at      timestamptz,
  ends_at        timestamptz,
  qty            integer,                    -- total available (null = unlimited)
  once_per_user  boolean not null default true,
  min_level      smallint not null default 1,
  group_id       uuid references public.groups(id),
  plus_only      boolean not null default false,
  plus_early_hrs smallint not null default 0,
  active         boolean not null default true
);
create table public.deal_codes (               -- hidden until claimed
  deal_id text primary key references public.deals(id) on delete cascade,
  code    text not null
);
create table public.deal_claims (
  id         bigint generated always as identity primary key,
  deal_id    text not null references public.deals(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  claimed_at timestamptz not null default now(),
  redeemed   boolean not null default false
);
create index deal_claims_deal on public.deal_claims(deal_id);

create view public.deal_stock with (security_barrier) as
  select d.id, d.qty, count(c.id)::int as claimed,
         case when d.qty is null then null else greatest(d.qty - count(c.id), 0)::int end as remaining
  from public.deals d left join public.deal_claims c on c.deal_id=d.id
  group by d.id;

-- one call does every check and hands back the code
create or replace function public.claim_deal(p_deal text) returns text
language plpgsql security definer set search_path = public as $$
declare d deals; uid uuid := auth.uid(); n int; lvl int; c text;
begin
  if uid is null then raise exception 'Sign in to claim deals' using errcode='P0001'; end if;
  select * into d from deals where id=p_deal and active for update;
  if not found then raise exception 'That deal is no longer available' using errcode='P0001'; end if;
  if d.ends_at is not null and now() > d.ends_at then raise exception 'That deal has ended' using errcode='P0001'; end if;
  if d.starts_at is not null then
    if now() < d.starts_at - make_interval(hours => d.plus_early_hrs) then
      raise exception 'That deal has not started yet' using errcode='P0001'; end if;
    if now() < d.starts_at and not is_plus(uid) then
      raise exception 'Early access is for Next Stop+' using errcode='P0001'; end if;
  end if;
  if d.plus_only and not is_plus(uid) then raise exception 'This deal is for Next Stop+' using errcode='P0001'; end if;
  if d.group_id is not null and not is_member(d.group_id, uid) then
    raise exception 'This deal is for group members' using errcode='P0001'; end if;
  select level into lvl from profiles where id=uid;
  if coalesce(lvl,1) < d.min_level then
    raise exception 'Reach comfort level % to unlock this', d.min_level using errcode='P0001'; end if;
  if d.once_per_user and exists(select 1 from deal_claims where deal_id=d.id and user_id=uid) then
    select code into c from deal_codes where deal_id=d.id; return c; end if;
  if d.qty is not null then
    select count(*) into n from deal_claims where deal_id=d.id;
    if n >= d.qty then raise exception 'All claimed — check back next week' using errcode='P0001'; end if;
  end if;
  insert into deal_claims(deal_id,user_id) values (d.id, uid);
  select code into c from deal_codes where deal_id=d.id;
  return c;
end $$;

-- business owners see how their deals perform
create view public.deal_stats with (security_barrier) as
  select d.id, d.business_id, d.title, count(c.id)::int as claims,
         count(c.id) filter (where c.redeemed)::int as redeemed
  from public.deals d join public.businesses b on b.id=d.business_id
  left join public.deal_claims c on c.deal_id=d.id
  where b.owner = auth.uid()
  group by d.id;

-- ---------- RPCs for groups -----------------------------------------
create or replace function public.join_group(p_group uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if (select visibility from groups where id=p_group) <> 'public' then
    raise exception 'This group is private — ask the leader for the code' using errcode='P0001'; end if;
  insert into group_members(group_id,user_id) values (p_group, auth.uid()) on conflict do nothing;
end $$;

create or replace function public.join_group_with_code(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare g uuid;
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select group_id into g from group_secrets where join_code = upper(trim(p_code));
  if g is null then raise exception 'That code did not match a group' using errcode='P0001'; end if;
  insert into group_members(group_id,user_id) values (g, auth.uid()) on conflict do nothing;
  return g;
end $$;

create or replace function public.group_join_code(p_group uuid) returns text
language sql stable security definer set search_path = public as $$
  select join_code from group_secrets where group_id=p_group and is_leader(p_group)
$$;

create or replace function public.review_event(p_event uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = public as $$
declare g uuid;
begin
  select group_id into g from events where id=p_event;
  if g is null or not is_leader(g) then
    raise exception 'Only the group leader can approve events' using errcode='P0001'; end if;
  update events set status = case when p_approve then 'approved' else 'declined' end where id=p_event;
end $$;

-- ---------- Row Level Security --------------------------------------
alter table public.profiles      enable row level security;
alter table public.user_state    enable row level security;
alter table public.follows       enable row level security;
alter table public.blocks        enable row level security;
alter table public.reports       enable row level security;
alter table public.activities    enable row level security;
alter table public.completions   enable row level security;
alter table public.groups        enable row level security;
alter table public.group_secrets enable row level security;
alter table public.group_members enable row level security;
alter table public.events        enable row level security;
alter table public.event_invites enable row level security;
alter table public.rsvps         enable row level security;
alter table public.posts         enable row level security;
alter table public.post_props    enable row level security;
alter table public.comments      enable row level security;
alter table public.businesses    enable row level security;
alter table public.deals         enable row level security;
alter table public.deal_codes    enable row level security;   -- no policies = no direct access
alter table public.deal_claims   enable row level security;

create policy "own profile" on public.profiles for select using (id = auth.uid());
create policy "edit own profile" on public.profiles for update using (id = auth.uid()) with check (id = auth.uid());

create policy "own state" on public.user_state for all using (user_id = auth.uid()) with check (user_id = auth.uid());

create policy "see my follows" on public.follows for select using (auth.uid() in (follower, followee));
create policy "follow" on public.follows for insert with check (follower = auth.uid() and not public.is_blocked(follower, followee));
create policy "unfollow" on public.follows for delete using (follower = auth.uid());

create policy "my blocks" on public.blocks for all using (blocker = auth.uid()) with check (blocker = auth.uid());
create policy "file report" on public.reports for insert with check (reporter = auth.uid());
create policy "my reports" on public.reports for select using (reporter = auth.uid());

create policy "catalog is public" on public.activities for select using (active);

create policy "my stamps" on public.completions for all using (user_id = auth.uid()) with check (user_id = auth.uid());

create policy "see groups" on public.groups for select using (visibility='public' or leader = auth.uid() or public.is_member(id));
create policy "create group" on public.groups for insert with check (auth.uid() is not null);
create policy "leader edits group" on public.groups for update using (leader = auth.uid());
create policy "leader deletes group" on public.groups for delete using (leader = auth.uid());

create policy "see members" on public.group_members for select using (public.is_member(group_id) or exists(select 1 from public.groups g where g.id=group_id and g.visibility='public'));
create policy "leave group" on public.group_members for delete using (user_id = auth.uid() or public.is_leader(group_id));

create policy "see events" on public.events for select using (public.can_see_event(events));
create policy "host events" on public.events for insert with check (auth.uid() is not null);
create policy "edit own event" on public.events for update using (host = auth.uid() or public.is_leader(group_id));
create policy "delete own event" on public.events for delete using (host = auth.uid() or public.is_leader(group_id));

create policy "see invites" on public.event_invites for select using (user_id = auth.uid() or exists(select 1 from public.events e where e.id=event_id and e.host=auth.uid()));
create policy "host invites" on public.event_invites for insert with check (exists(select 1 from public.events e where e.id=event_id and e.host=auth.uid()));
create policy "host uninvites" on public.event_invites for delete using (exists(select 1 from public.events e where e.id=event_id and e.host=auth.uid()));

create policy "see rsvps" on public.rsvps for select using (exists(select 1 from public.events e where e.id=event_id and public.can_see_event(e)));
create policy "rsvp" on public.rsvps for insert with check (user_id = auth.uid() and exists(select 1 from public.events e where e.id=event_id and public.can_see_event(e) and e.status='approved'));
create policy "un-rsvp" on public.rsvps for delete using (user_id = auth.uid());

create policy "see posts" on public.posts for select using (public.can_see_post(posts));
create policy "write posts" on public.posts for insert with check (user_id = auth.uid());
create policy "edit posts" on public.posts for update using (user_id = auth.uid());
create policy "delete posts" on public.posts for delete using (user_id = auth.uid());

create policy "see props" on public.post_props for select using (exists(select 1 from public.posts p where p.id=post_id and public.can_see_post(p)));
create policy "give props" on public.post_props for insert with check (user_id = auth.uid() and exists(select 1 from public.posts p where p.id=post_id and public.can_see_post(p)));
create policy "take back props" on public.post_props for delete using (user_id = auth.uid());

create policy "see comments" on public.comments for select using (exists(select 1 from public.posts p where p.id=post_id and public.can_see_post(p)) and not public.is_blocked(auth.uid(), user_id));
create policy "comment" on public.comments for insert with check (user_id = auth.uid() and exists(select 1 from public.posts p where p.id=post_id and public.can_see_post(p)));
create policy "delete comment" on public.comments for delete using (user_id = auth.uid() or exists(select 1 from public.posts p where p.id=post_id and p.user_id=auth.uid()));

create policy "see businesses" on public.businesses for select using (true);
create policy "owner edits business" on public.businesses for update using (owner = auth.uid());

create policy "see deals" on public.deals for select using (active and (group_id is null or public.is_member(group_id)));
create policy "my claims" on public.deal_claims for select using (user_id = auth.uid());

-- ---------- grants (Supabase roles) ---------------------------------
grant usage on schema public to anon, authenticated;
grant select on public.activities, public.deals, public.deal_stock, public.businesses to anon, authenticated;
grant select on public.events to anon;
grant select on public.public_profiles to authenticated;
grant select, insert, update, delete on all tables in schema public to authenticated;
revoke all on public.deal_codes, public.group_secrets from anon, authenticated;
grant select on public.deal_stats to authenticated;
grant execute on function public.claim_deal(text), public.join_group(uuid), public.join_group_with_code(text),
  public.group_join_code(uuid), public.review_event(uuid, boolean), public.is_plus(uuid) to authenticated;
