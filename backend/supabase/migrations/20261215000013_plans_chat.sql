-- "Who's in?" plans with friends, and a chat for every event.
--   make_plan(): a private event that only the invited friends can see. Each friend gets a notification
--                and answers with the normal RSVP ("I'm in"). Plans never need Next Stop+.
--   event_messages: a chat for the host, the people going, and (for plans) everyone invited.

alter table public.events add column if not exists is_plan boolean not null default false;

-- plans skip the Plus rule for private events; nobody can mark their own event as a plan by hand
create or replace function public.events_before_insert() returns trigger
language plpgsql as $$
begin
  if public.ns_role()='authenticated' then
    new.host := auth.uid();
    if coalesce(current_setting('ns.plan', true),'') <> '1' then new.is_plan := false; end if;
    if new.visibility='private' and not new.is_plan and public.ns_plus_required() and not public.is_plus() then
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

create or replace function public.events_before_update() returns trigger
language plpgsql as $$
begin
  if public.ns_role()='authenticated' then
    new.host := old.host; new.group_id := old.group_id; new.is_plan := old.is_plan;
    if old.is_plan then new.visibility := old.visibility; end if;     -- a plan stays private
    if new.status is distinct from old.status and not public.is_leader(old.group_id) then
      new.status := old.status;
    end if;
  end if;
  return new;
end $$;

-- ---------- make a plan and invite friends ----------
create or replace function public.make_plan(p_title text, p_starts_at timestamptz, p_place text default null,
  p_note text default null, p_activity int default null, p_cat text default 'social', p_friends uuid[] default '{}')
returns uuid
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); eid uuid; f uuid; t text := trim(coalesce(p_title,'')); pl text := nullif(left(trim(coalesce(p_place,'')),200),''); tz text;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  if char_length(t) < 3 then raise exception 'Give the plan a name' using errcode='P0001'; end if;
  if p_starts_at is null or p_starts_at < now() - interval '1 hour' or p_starts_at > now() + interval '1 year' then
    raise exception 'Pick a time in the next year' using errcode='P0001'; end if;
  if coalesce(cardinality(p_friends),0) > 25 then raise exception 'Invite up to 25 friends at a time' using errcode='P0001'; end if;
  if (select count(*) from events where host = me and is_plan and created_at > now() - interval '1 day') >= 15 then
    raise exception 'That''s a lot of plans for one day. Try again tomorrow.' using errcode='P0001'; end if;

  perform set_config('ns.plan','1',true);
  insert into events(title, descr, starts_at, place, activity_id, cat, visibility, is_plan)
  values (left(t,90), nullif(left(trim(coalesce(p_note,'')),1000),''), p_starts_at, pl,
          case when exists(select 1 from activities a where a.id = p_activity) then p_activity end,
          case when p_cat ~ '^[a-z]{2,20}$' then p_cat else 'social' end, 'private', true)
  returning id into eid;
  perform set_config('ns.plan','',true);
  insert into rsvps(event_id, user_id) values (eid, me) on conflict do nothing;

  perform set_config('ns.invite','1',true);
  foreach f in array coalesce(p_friends,'{}') loop
    continue when f is null or f = me or not are_friends(me, f) or is_blocked(me, f) or ns_private.is_banned(f);
    insert into event_invites(event_id, user_id) values (eid, f) on conflict do nothing;
    select coalesce(p.tz,'America/Chicago') into tz from push_prefs p where p.user_id = f;
    perform ns_notify(f, 'social', ns_name(me)||' invited you: '||left(t,60),
      trim(to_char(p_starts_at at time zone coalesce(tz,'America/Chicago'), 'Dy, Mon FMDD "at" FMHH12:MI AM'))||coalesce(' · '||pl,'')||'. Are you in?',
      '?open=ev:'||eid, me, 'plan:'||eid);
  end loop;
  perform set_config('ns.invite','',true);
  return eid;
end $$;

-- add more friends to a plan later (host only)
create or replace function public.plan_invite(p_event uuid, p_friends uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); e events; f uuid; n int := 0; tz text;
begin
  select * into e from events where id = p_event;
  if e.id is null or e.host is distinct from me or not e.is_plan then raise exception 'Only the person who made the plan can invite' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  if coalesce(cardinality(p_friends),0) > 25 then raise exception 'Invite up to 25 friends at a time' using errcode='P0001'; end if;
  if (select count(*) from event_invites where event_id = p_event) + coalesce(cardinality(p_friends),0) > 60 then
    raise exception 'A plan can have up to 60 people' using errcode='P0001'; end if;
  perform set_config('ns.invite','1',true);
  foreach f in array coalesce(p_friends,'{}') loop
    continue when f is null or f = me or not are_friends(me, f) or is_blocked(me, f) or ns_private.is_banned(f);
    insert into event_invites(event_id, user_id) values (p_event, f) on conflict do nothing;
    continue when not found;
    select coalesce(p.tz,'America/Chicago') into tz from push_prefs p where p.user_id = f;
    perform ns_notify(f, 'social', ns_name(me)||' invited you: '||left(e.title,60),
      trim(to_char(e.starts_at at time zone coalesce(tz,'America/Chicago'), 'Dy, Mon FMDD "at" FMHH12:MI AM'))||coalesce(' · '||e.place,'')||'. Are you in?',
      '?open=ev:'||e.id, me, 'plan:'||e.id);
    n := n + 1;
  end loop;
  perform set_config('ns.invite','',true);
  return n;
end $$;

-- nobody adds people to a plan by hand: only make_plan / plan_invite (friends only), or yourself via an invite link
create or replace function public.event_invites_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.ns_role() in ('authenticated','anon')
     and coalesce(current_setting('ns.invite', true),'') <> '1'
     and new.user_id is distinct from auth.uid()
     and exists(select 1 from events e where e.id = new.event_id and e.is_plan) then
    raise exception 'Invite friends from the plan instead' using errcode='P0001';
  end if;
  return new;
end $$;
drop trigger if exists event_invites_guard on public.event_invites;
create trigger event_invites_guard before insert on public.event_invites for each row execute function public.event_invites_guard();
revoke execute on function public.event_invites_guard() from public, anon, authenticated;

-- ---------- chat ----------
create table if not exists public.event_messages (
  id         bigint generated always as identity primary key,
  event_id   uuid not null references public.events(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body       text not null check (char_length(btrim(body)) between 1 and 500),
  created_at timestamptz not null default now()
);
create index if not exists event_messages_by_event on public.event_messages(event_id, id);
alter table public.event_messages enable row level security;

-- who is in an event's chat: the host, anyone going, and everyone invited to a plan
create or replace function public.in_event_chat(p_event uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and exists(
    select 1 from events e
     where e.id = p_event and e.status = 'approved' and e.hidden_at is null
       and (e.host = auth.uid()
            or exists(select 1 from rsvps r where r.event_id = e.id and r.user_id = auth.uid())
            or (e.is_plan and exists(select 1 from event_invites i where i.event_id = e.id and i.user_id = auth.uid())))
       and not is_blocked(auth.uid(), e.host))
$$;

-- a message shows if you're in the chat, you haven't blocked each other, and the sender isn't suspended
create or replace function public.chat_sender_ok(p_sender uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and not is_blocked(auth.uid(), p_sender)
     and not exists(select 1 from profiles p where p.id = p_sender and p.banned_until > now())
$$;
drop policy if exists "read chat" on public.event_messages;
create policy "read chat" on public.event_messages for select
  using (public.in_event_chat(event_id) and public.chat_sender_ok(user_id));
drop policy if exists "write chat" on public.event_messages;
create policy "write chat" on public.event_messages for insert
  with check (user_id = auth.uid() and public.in_event_chat(event_id));
drop policy if exists "delete chat" on public.event_messages;
create policy "delete chat" on public.event_messages for delete
  using (user_id = auth.uid() or exists(select 1 from public.events e where e.id = event_id and e.host = auth.uid()));
revoke all on public.event_messages from anon, public;
grant select, insert, delete on public.event_messages to authenticated;

-- no editing who sent it or when; slow down floods; suspended accounts can't post
create or replace function public.event_messages_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.ns_role() in ('authenticated','anon') then
    new.user_id := auth.uid(); new.created_at := now(); new.body := btrim(new.body);
    if (select count(*) from event_messages where user_id = auth.uid() and created_at > now() - interval '1 minute') >= 20 then
      raise exception 'Slow down a little. Try again in a minute.' using errcode='P0001'; end if;
  end if;
  return new;
end $$;
drop trigger if exists event_messages_before_insert on public.event_messages;
create trigger event_messages_before_insert before insert on public.event_messages for each row execute function public.event_messages_before_insert();
drop trigger if exists zz_block_banned on public.event_messages;
create trigger zz_block_banned before insert on public.event_messages for each row execute function public.block_banned();

-- tell everyone else in the chat (at most one notification per chat per hour each)
create or replace function public.ntf_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare e events; u uuid;
begin
  select * into e from events where id = new.event_id;
  -- plans (all friends of the planner): tell everyone. Open events: tell the host only, so strangers can't spam a crowd.
  for u in
    select e.host
    union select r.user_id from rsvps r where e.is_plan and r.event_id = e.id
    union select i.user_id from event_invites i where e.is_plan and i.event_id = e.id
  loop
    continue when u = new.user_id;
    perform ns_notify(u, 'social', ns_name(new.user_id)||' in '||left(e.title,60), left(new.body,140),
      '?open=chat:'||e.id, new.user_id, 'm:'||e.id||':'||to_char(now(),'YYYYMMDDHH24'));
  end loop;
  return null;
exception when others then
  raise warning 'chat notification skipped: %', sqlerrm; return null;
end $$;
drop trigger if exists ntf_message on public.event_messages;
create trigger ntf_message after insert on public.event_messages for each row execute function public.ntf_message();

revoke execute on function public.event_messages_before_insert(), public.ntf_message() from public, anon, authenticated;
revoke execute on function public.make_plan(text,timestamptz,text,text,int,text,uuid[]), public.plan_invite(uuid,uuid[]), public.in_event_chat(uuid), public.chat_sender_ok(uuid) from public, anon;
grant execute on function public.make_plan(text,timestamptz,text,text,int,text,uuid[]), public.plan_invite(uuid,uuid[]), public.in_event_chat(uuid), public.chat_sender_ok(uuid) to authenticated;
