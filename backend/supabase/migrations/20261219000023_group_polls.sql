-- Polls in group chat ("Friday or Saturday?").
--   create_group_poll(group, question, options): posts the poll as a chat message, 2-6 options.
--   vote_group_poll(poll, choice): one vote per person, can change it; choice -1 takes it back.
--   Members of the group (with a working chat) can see polls and votes.

create table if not exists public.group_polls (
  id         bigint generated always as identity primary key,
  group_id   uuid not null references public.groups(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  question   text not null check (char_length(btrim(question)) between 1 and 200),
  options    text[] not null check (cardinality(options) between 2 and 6),
  created_at timestamptz not null default now()
);
create index if not exists group_polls_by_group on public.group_polls(group_id, id);
alter table public.group_polls enable row level security;
drop policy if exists "see polls" on public.group_polls;
create policy "see polls" on public.group_polls for select using (public.group_chat_open(group_id) and public.chat_sender_ok(user_id));
revoke all on public.group_polls from anon, public;
grant select on public.group_polls to authenticated;

alter table public.group_messages add column if not exists poll_id bigint references public.group_polls(id) on delete cascade;

create table if not exists public.group_poll_votes (
  poll_id    bigint not null references public.group_polls(id) on delete cascade,
  user_id    uuid not null references auth.users(id) on delete cascade,
  choice     smallint not null,
  created_at timestamptz not null default now(),
  primary key (poll_id, user_id)
);
alter table public.group_poll_votes enable row level security;
drop policy if exists "see votes" on public.group_poll_votes;
create policy "see votes" on public.group_poll_votes for select
  using (exists(select 1 from public.group_polls p where p.id = poll_id and public.group_chat_open(p.group_id)) and public.chat_sender_ok(user_id));
revoke all on public.group_poll_votes from anon, public;
grant select on public.group_poll_votes to authenticated;

create or replace function public.create_group_poll(p_group uuid, p_question text, p_options text[]) returns bigint
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); opts text[]; pid bigint;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if not group_chat_open(p_group) then raise exception 'Join the group first' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  select array_agg(left(btrim(o), 80)) into opts from unnest(coalesce(p_options,'{}'::text[])) o where btrim(o) <> '';
  if coalesce(cardinality(opts),0) < 2 or cardinality(opts) > 6 then raise exception 'Give the poll 2 to 6 options' using errcode='P0001'; end if;
  if coalesce(char_length(btrim(p_question)),0) < 1 then raise exception 'Ask a question' using errcode='P0001'; end if;
  if (select count(*) from group_polls where user_id = me and created_at > now() - interval '1 hour') >= 10 then
    raise exception 'That''s a lot of polls. Try again later.' using errcode='P0001'; end if;
  insert into group_polls(group_id, user_id, question, options) values (p_group, me, left(btrim(p_question), 200), opts) returning id into pid;
  insert into group_messages(group_id, user_id, body, poll_id) values (p_group, me, 'Poll: '||left(btrim(p_question), 200), pid);
  return pid;
end $$;

create or replace function public.vote_group_poll(p_poll bigint, p_choice int) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); p group_polls;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into p from group_polls where id = p_poll;
  if not found or not group_chat_open(p.group_id) then raise exception 'That poll is gone' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  if p_choice is null or p_choice < 0 then delete from group_poll_votes where poll_id = p_poll and user_id = me; return; end if;
  if p_choice >= cardinality(p.options) then raise exception 'Pick one of the options' using errcode='P0001'; end if;
  insert into group_poll_votes(poll_id, user_id, choice) values (p_poll, me, p_choice)
  on conflict (poll_id, user_id) do update set choice = excluded.choice, created_at = now();
end $$;

revoke execute on function public.create_group_poll(uuid,text,text[]), public.vote_group_poll(bigint,int) from public, anon;
grant execute on function public.create_group_poll(uuid,text,text[]), public.vote_group_poll(bigint,int) to authenticated;

-- a chat message can only carry a poll from the same group, made by the same person
create or replace function public.group_messages_poll_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.poll_id is not null and not exists(select 1 from group_polls p where p.id = new.poll_id and p.group_id = new.group_id and p.user_id = new.user_id) then
    raise exception 'That poll belongs somewhere else' using errcode='P0001';
  end if;
  return new;
end $$;
drop trigger if exists zz_poll_check on public.group_messages;
create trigger zz_poll_check before insert on public.group_messages for each row execute function public.group_messages_poll_check();
revoke execute on function public.group_messages_poll_check() from public, anon, authenticated;
