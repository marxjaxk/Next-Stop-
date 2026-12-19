-- Group chat (GroupMe-style) for every group.
--   group_messages: members only. Blocked people's messages are hidden, suspended accounts can't post,
--                   20 messages a minute at most, the sender or the group leader can delete.
--   group_message_likes: a heart on a message (one per person).
--   group_chat_state: where each person has read up to, and whether they muted the group.
--   my_group_chats(): my groups with the last message and how many I haven't read.
--   Notifications: everyone else in the group, at most one per group per hour each, not if muted.

create table if not exists public.group_messages (
  id         bigint generated always as identity primary key,
  group_id   uuid not null references public.groups(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  body       text not null check (char_length(btrim(body)) between 1 and 1000),
  created_at timestamptz not null default now()
);
create index if not exists group_messages_by_group on public.group_messages(group_id, id);

-- a group hidden by moderators (or whose leader is suspended) has no working chat
create or replace function public.group_chat_open(p_group uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_member(p_group) and exists(select 1 from groups g where g.id = p_group and g.hidden_at is null)
$$;
revoke execute on function public.group_chat_open(uuid) from public, anon;
grant execute on function public.group_chat_open(uuid) to authenticated;
alter table public.group_messages enable row level security;

drop policy if exists "read group chat" on public.group_messages;
create policy "read group chat" on public.group_messages for select
  using (public.group_chat_open(group_id) and public.chat_sender_ok(user_id));
drop policy if exists "write group chat" on public.group_messages;
create policy "write group chat" on public.group_messages for insert
  with check (user_id = auth.uid() and public.group_chat_open(group_id));
drop policy if exists "delete group chat" on public.group_messages;
create policy "delete group chat" on public.group_messages for delete
  using (user_id = auth.uid() or public.is_leader(group_id));
revoke all on public.group_messages from anon, public;
grant select, insert, delete on public.group_messages to authenticated;

create or replace function public.group_messages_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.ns_role() in ('authenticated','anon') then
    new.user_id := auth.uid(); new.created_at := now(); new.body := btrim(new.body);
    if (select count(*) from group_messages where user_id = auth.uid() and created_at > now() - interval '1 minute') >= 20 then
      raise exception 'Slow down a little. Try again in a minute.' using errcode='P0001'; end if;
  end if;
  return new;
end $$;
drop trigger if exists group_messages_before_insert on public.group_messages;
create trigger group_messages_before_insert before insert on public.group_messages for each row execute function public.group_messages_before_insert();
drop trigger if exists zz_block_banned on public.group_messages;
create trigger zz_block_banned before insert on public.group_messages for each row execute function public.block_banned();

-- hearts
create table if not exists public.group_message_likes (
  message_id bigint not null references public.group_messages(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (message_id, user_id)
);
alter table public.group_message_likes enable row level security;
drop policy if exists "see hearts" on public.group_message_likes;
create policy "see hearts" on public.group_message_likes for select
  using (exists(select 1 from public.group_messages m where m.id = message_id and public.group_chat_open(m.group_id)) and public.chat_sender_ok(user_id));
drop policy if exists "add heart" on public.group_message_likes;
create policy "add heart" on public.group_message_likes for insert
  with check (user_id = auth.uid() and not ns_private.is_banned(auth.uid())
              and exists(select 1 from public.group_messages m where m.id = message_id and public.group_chat_open(m.group_id)));
drop policy if exists "remove heart" on public.group_message_likes;
create policy "remove heart" on public.group_message_likes for delete using (user_id = auth.uid());
revoke all on public.group_message_likes from anon, public;
grant select, insert, delete on public.group_message_likes to authenticated;

-- read position and mute
create table if not exists public.group_chat_state (
  group_id  uuid not null references public.groups(id) on delete cascade,
  user_id   uuid not null default auth.uid() references auth.users(id) on delete cascade,
  last_read bigint not null default 0,
  muted     boolean not null default false,
  primary key (group_id, user_id)
);
alter table public.group_chat_state enable row level security;
drop policy if exists "my chat state" on public.group_chat_state;
create policy "my chat state" on public.group_chat_state for select using (user_id = auth.uid());
revoke all on public.group_chat_state from anon, public;
grant select on public.group_chat_state to authenticated;

create or replace function public.group_chat_read(p_group uuid, p_last bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not is_member(p_group) then return; end if;
  insert into group_chat_state(group_id, user_id, last_read) values (p_group, auth.uid(), greatest(coalesce(p_last,0),0))
  on conflict (group_id, user_id) do update set last_read = greatest(group_chat_state.last_read, excluded.last_read);
end $$;
create or replace function public.group_chat_mute(p_group uuid, p_muted boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or not is_member(p_group) then raise exception 'Join the group first' using errcode='P0001'; end if;
  insert into group_chat_state(group_id, user_id, muted) values (p_group, auth.uid(), coalesce(p_muted,false))
  on conflict (group_id, user_id) do update set muted = excluded.muted;
end $$;

create or replace function public.my_group_chats() returns table(group_id uuid, name text, last_body text, last_at timestamptz, last_name text, unread int, muted boolean)
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return; end if;
  return query
    select g.id, g.name, lm.body, lm.created_at, ns_name(lm.user_id),
           (select count(*)::int from (select 1 from group_messages m
              where m.group_id = g.id and m.id > coalesce(s.last_read,0) and m.user_id <> me
                and not is_blocked(me, m.user_id)
                and not exists(select 1 from profiles p where p.id = m.user_id and p.banned_until > now()) limit 99) x),
           coalesce(s.muted, false)
      from group_members gm join groups g on g.id = gm.group_id
      left join group_chat_state s on s.group_id = g.id and s.user_id = me
      left join lateral (select m.body, m.created_at, m.user_id from group_messages m
                          where m.group_id = g.id and not is_blocked(me, m.user_id)
                            and not exists(select 1 from profiles p where p.id = m.user_id and p.banned_until > now())
                          order by m.id desc limit 1) lm on true
     where gm.user_id = me and g.hidden_at is null
     order by lm.created_at desc nulls last, g.name;
end $$;

-- notify everyone else in the group (one per group per hour each; skips muted)
create or replace function public.ntf_group_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare g groups; u uuid;
begin
  select * into g from groups where id = new.group_id;
  if g.hidden_at is not null then return null; end if;
  for u in select gm.user_id from group_members gm
            where gm.group_id = new.group_id and gm.user_id <> new.user_id
              and not exists(select 1 from group_chat_state s where s.group_id = gm.group_id and s.user_id = gm.user_id and s.muted)
            limit 500 loop
    perform ns_notify(u, 'group', ns_name(new.user_id)||' in '||left(g.name,60), left(new.body,140),
      '?open=gchat:'||g.id, new.user_id, 'gm:'||g.id||':'||to_char(now(),'YYYYMMDDHH24'));
  end loop;
  return null;
exception when others then
  raise warning 'group chat notification skipped: %', sqlerrm; return null;
end $$;
drop trigger if exists ntf_group_message on public.group_messages;
create trigger ntf_group_message after insert on public.group_messages for each row execute function public.ntf_group_message();

revoke execute on function public.group_messages_before_insert(), public.ntf_group_message() from public, anon, authenticated;
revoke execute on function public.group_chat_read(uuid,bigint), public.group_chat_mute(uuid,boolean), public.my_group_chats() from public, anon;
grant execute on function public.group_chat_read(uuid,bigint), public.group_chat_mute(uuid,boolean), public.my_group_chats() to authenticated;
