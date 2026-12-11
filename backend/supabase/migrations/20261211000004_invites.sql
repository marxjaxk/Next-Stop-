-- Invite links: a short token in a link like https://.../?i=k7f3a9c2d1
--   friend : opening it and signing in makes you and the sender friends (you follow each other)
--   event  : lets you see the event, even a private one
--   group  : adds you to the group, even a private one
-- Tokens are only reachable through the functions below; the table itself is closed.

create table if not exists public.invite_links (
  token      text primary key,
  kind       text not null check (kind in ('friend','event','group')),
  owner      uuid not null references auth.users(id) on delete cascade,
  target     uuid,
  created_at timestamptz not null default now()
);
create unique index if not exists invite_links_one_per_target
  on public.invite_links(kind, owner, coalesce(target,'00000000-0000-0000-0000-000000000000'::uuid));
alter table public.invite_links enable row level security;   -- no policies: functions only

-- random token without needing pgcrypto on the search path
create or replace function public.ns_token(n int default 10) returns text
language sql volatile set search_path = public as $$
  select substr(replace(gen_random_uuid()::text,'-',''),1,n)
$$;

-- same reason: private-group join codes now use gen_random_uuid()
create or replace function public.groups_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into group_members(group_id,user_id,role) values (new.id,new.leader,'leader')
    on conflict do nothing;
  if new.visibility='private' then
    insert into group_secrets(group_id,join_code)
    values (new.id, upper(substr(replace(gen_random_uuid()::text,'-',''),1,8)));
  end if;
  return new;
end $$;

-- make (or reuse) my invite link token
create or replace function public.create_invite(p_kind text, p_target uuid default null) returns text
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); t text; e events; g groups;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if p_kind = 'friend' then
    p_target := null;
  elsif p_kind = 'event' then
    select * into e from events where id = p_target;
    if e.id is null or not can_see_event(e, me) then
      raise exception 'Event not found' using errcode='P0001'; end if;
    if e.visibility <> 'anyone' and e.host <> me then
      raise exception 'Only the host can invite people to this event' using errcode='P0001'; end if;
  elsif p_kind = 'group' then
    select * into g from groups where id = p_target;
    if g.id is null or not is_member(g.id, me) then
      raise exception 'Join the group first' using errcode='P0001'; end if;
    if g.visibility = 'private' and not is_leader(g.id, me) then
      raise exception 'Only the leader can invite people to a private group' using errcode='P0001'; end if;
  else
    raise exception 'Unknown invite type' using errcode='P0001';
  end if;
  select token into t from invite_links
   where kind = p_kind and owner = me and target is not distinct from p_target;
  if t is null then
    loop
      t := ns_token(10);
      begin
        insert into invite_links(token,kind,owner,target) values (t,p_kind,me,p_target);
        exit;
      exception when unique_violation then
        select token into t from invite_links
         where kind = p_kind and owner = me and target is not distinct from p_target;
        exit when t is not null;
      end;
    end loop;
  end if;
  return t;
end $$;

-- what the link is, shown before sign-in (only what the invite card needs)
create or replace function public.invite_preview(p_token text) returns json
language plpgsql stable security definer set search_path = public as $$
declare l invite_links; p profiles; e events; g groups; n int;
begin
  select * into l from invite_links where token = lower(trim(p_token));
  if l.token is null then return null; end if;
  select * into p from profiles where id = l.owner;
  if l.kind = 'event' then
    select * into e from events where id = l.target;
    if e.id is null or e.status <> 'approved' or e.starts_at < now() - interval '6 hours' then return null; end if;
    select count(*) into n from rsvps where event_id = e.id;
    return json_build_object('kind','event','from',coalesce(p.name,'A friend'),'from_id',l.owner,
      'id',e.id,'title',e.title,'starts_at',e.starts_at,'place',e.place,'going',n);
  elsif l.kind = 'group' then
    select * into g from groups where id = l.target;
    if g.id is null then return null; end if;
    select count(*) into n from group_members where group_id = g.id;
    return json_build_object('kind','group','from',coalesce(p.name,'A friend'),'from_id',l.owner,
      'id',g.id,'name',g.name,'members',n,'private',g.visibility='private');
  end if;
  return json_build_object('kind','friend','from',coalesce(p.name,'A friend'),'from_id',l.owner,'city',p.city);
end $$;

-- use the link (after signing in)
create or replace function public.accept_invite(p_token text) returns json
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); l invite_links; e events; g groups;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into l from invite_links where token = lower(trim(p_token));
  if l.token is null then raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
  if is_blocked(me, l.owner) then raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
  if l.kind = 'friend' then
    if l.owner = me then return json_build_object('kind','friend','self',true); end if;
    insert into follows(follower,followee) values (me,l.owner),(l.owner,me) on conflict do nothing;
    return json_build_object('kind','friend','user',l.owner);
  elsif l.kind = 'event' then
    select * into e from events where id = l.target;
    if e.id is null or e.status <> 'approved' then
      raise exception 'This event is no longer available' using errcode='P0001'; end if;
    if e.visibility <> 'anyone' and e.host <> l.owner then
      raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
    insert into event_invites(event_id,user_id) values (e.id,me) on conflict do nothing;
    return json_build_object('kind','event','event',e.id);
  else
    select * into g from groups where id = l.target;
    if g.id is null or not is_member(g.id, l.owner)
       or (g.visibility = 'private' and not is_leader(g.id, l.owner)) then
      raise exception 'This invite link is no longer active' using errcode='P0001'; end if;
    insert into group_members(group_id,user_id) values (g.id,me) on conflict do nothing;
    return json_build_object('kind','group','group',g.id);
  end if;
end $$;

-- an invite to an event lets you see it, whatever its visibility
create or replace function public.can_see_event(e public.events, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when uid is not null and e.host = uid then true
    when e.group_id is not null and is_leader(e.group_id, uid) then true
    when e.status <> 'approved' then false
    when uid is not null and is_blocked(uid, e.host) then false
    when e.visibility = 'anyone'  then true
    when uid is null then false
    when exists(select 1 from event_invites i where i.event_id=e.id and i.user_id=uid) then true
    when e.visibility = 'friends' then are_friends(uid, e.host)
    when e.visibility = 'group'   then is_member(e.group_id, uid)
    else false end
$$;

revoke all on public.invite_links from anon, authenticated;
revoke execute on function public.create_invite(text,uuid), public.accept_invite(text), public.invite_preview(text), public.ns_token(int) from public;
grant execute on function public.create_invite(text,uuid), public.accept_invite(text) to authenticated;
grant execute on function public.invite_preview(text) to anon, authenticated;

-- make the new functions callable right away
notify pgrst, 'reload schema';
