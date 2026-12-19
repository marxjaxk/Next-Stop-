-- Launch waitlist, invite rewards, and simple usage stats.
--
-- waitlist: emails from the launch page. Anyone can join; nobody can read it but admins (admin_waitlist()).
-- invite_joins: when someone NEW (account made in the last 14 days) accepts your friend invite, it counts once.
--   my_invite_stats(): how many have joined from my invites (badge at 3).
-- usage_daily: which features get used, counted once per person per day. The person is stored only as a hash
--   with a random salt that is thrown away the next day, so days can't be linked together and nobody can be identified. admin_usage() for the dashboard.

-- ---------- waitlist ----------
create table if not exists public.waitlist (
  email      text primary key check (email ~* '^[^@\s]{1,64}@[^@\s]{1,190}\.[a-z]{2,24}$'),
  city       text check (char_length(city) <= 80),
  source     text check (char_length(source) <= 40),
  created_at timestamptz not null default now()
);
alter table public.waitlist enable row level security;
revoke all on public.waitlist from anon, authenticated, public;

create table if not exists public.ns_waitlist_rate (day date not null, n int not null default 0, primary key (day));
alter table public.ns_waitlist_rate enable row level security;
revoke all on public.ns_waitlist_rate from anon, authenticated, public;

create or replace function public.join_waitlist(p_email text, p_city text default null, p_source text default null) returns json
language plpgsql security definer set search_path = public as $$
declare e text := lower(btrim(coalesce(p_email,''))); d date := current_date; n int;
begin
  if e !~* '^[^@\s]{1,64}@[^@\s]{1,190}\.[a-z]{2,24}$' then raise exception 'That email doesn''t look right' using errcode='P0001'; end if;
  insert into ns_waitlist_rate(day) values (d) on conflict (day) do update set n = ns_waitlist_rate.n + 1 returning ns_waitlist_rate.n into n;
  if n > 2000 then raise exception 'Lots of sign-ups today. Try again tomorrow.' using errcode='P0001'; end if;
  insert into waitlist(email, city, source) values (e, nullif(left(btrim(p_city),80),''), nullif(left(btrim(p_source),40),''))
  on conflict (email) do nothing;
  return json_build_object('ok', true);   -- same answer whether new or already on the list
end $$;
revoke execute on function public.join_waitlist(text,text,text) from public;
grant execute on function public.join_waitlist(text,text,text) to anon, authenticated;

create or replace function public.admin_waitlist() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return json_build_object(
    'total', (select count(*) from waitlist),
    'week',  (select count(*) from waitlist where created_at > now() - interval '7 days'),
    'cities', coalesce((select json_agg(t) from (select coalesce(city,'(not given)') as city, count(*) as n from waitlist group by 1 order by 2 desc limit 10) t), '[]'::json),
    'recent', coalesce((select json_agg(t) from (select email, city, created_at from waitlist order by created_at desc limit 50) t), '[]'::json));
end $$;
revoke execute on function public.admin_waitlist() from public, anon;
grant execute on function public.admin_waitlist() to authenticated;

-- ---------- invite rewards ----------
create table if not exists public.invite_joins (
  joined_user uuid primary key references auth.users(id) on delete cascade,   -- each new person counts for one inviter, once
  owner       uuid not null references auth.users(id) on delete cascade,
  created_at  timestamptz not null default now()
);
create index if not exists invite_joins_owner on public.invite_joins(owner);
alter table public.invite_joins enable row level security;
revoke all on public.invite_joins from anon, authenticated, public;

create or replace function public.accept_invite(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); l invite_links; e events; g groups;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into l from invite_links where token = lower(trim(p_token));
  if l.token is null or l.created_at < now() - interval '30 days' then raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
  if is_blocked(me, l.owner) or ns_private.is_banned(l.owner) then raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
  if l.kind = 'friend' then
    if l.owner = me then return json_build_object('kind','friend','self',true); end if;
    perform set_config('ns.quiet','1',true);
    insert into follows(follower,followee) values (me,l.owner),(l.owner,me) on conflict do nothing;
    perform set_config('ns.quiet','',true);
    -- invite rewards: a brand-new account (made in the last 14 days) counts once, for one inviter
    if exists(select 1 from auth.users u where u.id = me and u.created_at > now() - interval '14 days') then
      insert into invite_joins(joined_user, owner) values (me, l.owner) on conflict do nothing;
    end if;
    perform ns_notify(l.owner,'social', ns_name(me)||' joined with your invite. You''re friends now.', null,
                      '?open=u:'||me, me, 'inv:'||me);
    return json_build_object('kind','friend','user',l.owner);
  elsif l.kind = 'event' then
    select * into e from events where id = l.target;
    if e.id is null or e.hidden_at is not null or e.status <> 'approved' then
      raise exception 'This event is no longer available' using errcode='P0001'; end if;
    if e.visibility <> 'anyone' and e.host <> l.owner then
      raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
    insert into event_invites(event_id,user_id) values (e.id,me) on conflict do nothing;
    return json_build_object('kind','event','event',e.id);
  else
    select * into g from groups where id = l.target;
    if g.id is null or g.hidden_at is not null or not is_member(g.id, l.owner)
       or (g.visibility = 'private' and not is_leader(g.id, l.owner)) then
      raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
    insert into group_members(group_id,user_id) values (g.id,me) on conflict do nothing;
    return json_build_object('kind','group','group',g.id);
  end if;
end $$;

create or replace function public.my_invite_stats() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('joined', (select count(*) from invite_joins where owner = auth.uid()), 'goal', 3)
$$;
revoke execute on function public.my_invite_stats() from public, anon;
grant execute on function public.my_invite_stats() to authenticated;

-- ---------- usage stats (anonymous) ----------
create table if not exists public.usage_daily (
  day     date not null default current_date,
  feature text not null check (feature ~ '^[a-z_]{2,30}$'),
  who     text not null,            -- md5(day + user id + that day's random salt, deleted the next day): can't be linked back to a person
  primary key (day, feature, who)
);
alter table public.usage_daily enable row level security;
revoke all on public.usage_daily from anon, authenticated, public;

create or replace function public.log_use(p_feature text) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); salt text;
begin
  if me is null or p_feature is null or p_feature !~ '^[a-z_]{2,30}$' then return; end if;
  if p_feature not in ('open','spin','mystery','drop','event_open','going','rate','share','calendar','group_chat','poll','search','post','plan','deal','passport','progress','map') then return; end if;
  -- a new random salt every day; yesterday's is deleted, so nobody (not even with database access) can match rows to people
  select coalesce((select value from ns_config where key = 'usage_salt:'||current_date), '') into salt;
  if salt = '' then salt := md5(random()::text || clock_timestamp()::text);
    insert into ns_config(key, value) values ('usage_salt:'||current_date, salt) on conflict (key) do nothing;
    select value into salt from ns_config where key = 'usage_salt:'||current_date;
    delete from ns_config where key like 'usage_salt:%' and key <> 'usage_salt:'||current_date; end if;
  insert into usage_daily(day, feature, who) values (current_date, p_feature, md5(current_date::text || me::text || salt))
  on conflict do nothing;
end $$;
revoke execute on function public.log_use(text) from public, anon;
grant execute on function public.log_use(text) to authenticated;

create or replace function public.admin_usage() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return json_build_object(
    'daily', coalesce((select json_agg(t order by t.day) from (
        select day, count(distinct who) filter (where feature = 'open') as people from usage_daily
         where day > current_date - 14 group by day) t), '[]'::json),
    'features', coalesce((select json_agg(t) from (
        select feature, count(*) as uses_7d from usage_daily where day > current_date - 7 and feature <> 'open'
         group by feature order by 2 desc) t), '[]'::json));
end $$;
revoke execute on function public.admin_usage() from public, anon;
grant execute on function public.admin_usage() to authenticated;

-- old rows aren't needed: keep 90 days
do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-usage-trim','17 4 * * *','delete from public.usage_daily where day < current_date - 90;')$j$;
  end if;
end $$;
