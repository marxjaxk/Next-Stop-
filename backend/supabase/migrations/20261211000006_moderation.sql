-- Moderation: admins review reports, hide content, suspend accounts.
--   admins        : who can moderate (only server-side changes add people here)
--   hidden_at     : on posts, comments, events, groups. Hidden content is only visible to its author.
--   banned_until  : on profiles. Suspended people can still browse but can't post, comment, host, RSVP, follow or join.
--   3 different people reporting the same post/comment/event hides it automatically until an admin looks.

create table if not exists public.admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.admins enable row level security;     -- no policies: functions only
revoke all on public.admins from anon, authenticated;
insert into public.admins(user_id)
  select id from auth.users where id = 'a23e1abb-7c97-46ee-a977-dab5ca0574ab'   -- Marcus
on conflict do nothing;

create table if not exists public.mod_log (
  id          bigint generated always as identity primary key,
  admin       uuid references auth.users(id) on delete set null,
  action      text not null,
  target_type text not null,
  target_id   text not null,
  note        text,
  created_at  timestamptz not null default now()
);
alter table public.mod_log enable row level security;
revoke all on public.mod_log from anon, authenticated;

alter table public.profiles add column if not exists banned_until timestamptz;
alter table public.profiles add column if not exists ban_reason text;
alter table public.posts    add column if not exists hidden_at timestamptz, add column if not exists hidden_why text;
alter table public.comments add column if not exists hidden_at timestamptz, add column if not exists hidden_why text;
alter table public.events   add column if not exists hidden_at timestamptz, add column if not exists hidden_why text;
alter table public.groups   add column if not exists hidden_at timestamptz, add column if not exists hidden_why text;
create unique index if not exists reports_once on public.reports(reporter, target_type, target_id);

create or replace function public.is_admin(uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select uid is not null and exists(select 1 from admins where user_id = uid)
$$;
create or replace function public.is_banned(uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select uid is not null and exists(select 1 from profiles where id = uid and banned_until > now())
$$;
create or replace function public.my_status() returns json
language sql stable security definer set search_path = public as $$
  select json_build_object('admin', is_admin(), 'banned_until', (select banned_until from profiles where id = auth.uid()))
$$;

-- ---------- suspended people can't create anything ----------
create or replace function public.block_banned() returns trigger
language plpgsql security definer set search_path = public as $$
declare u timestamptz;
begin
  select banned_until into u from profiles where id = auth.uid();
  if u is not null and u > now() then
    raise exception 'Your account is suspended%', case when u = 'infinity' then '.' else ' until '||to_char(u at time zone 'America/Chicago','Mon DD')||'.' end
      using errcode = 'P0001';
  end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['posts','comments','events','rsvps','post_props','follows','groups','group_members'] loop
    execute format('drop trigger if exists zz_block_banned on public.%I', t);
    execute format('create trigger zz_block_banned before insert on public.%I for each row execute function public.block_banned()', t);
  end loop;
end $$;

-- ---------- hidden content disappears for everyone but its author ----------
create or replace function public.can_see_post(p public.posts, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when uid = p.user_id then true
    when p.hidden_at is not null then false
    when uid is not null and is_blocked(uid, p.user_id) then false
    when p.visibility='public' then true
    when p.visibility='friends' then uid is not null and are_friends(uid, p.user_id)
    else false end
$$;
create or replace function public.can_see_event(e public.events, uid uuid default auth.uid()) returns boolean
language sql stable security definer set search_path = public as $$
  select case
    when uid is not null and e.host = uid then true
    when e.hidden_at is not null then false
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
drop policy if exists "see comments" on public.comments;
create policy "see comments" on public.comments for select using (
  (hidden_at is null or user_id = auth.uid())
  and exists(select 1 from public.posts p where p.id=post_id and public.can_see_post(p))
  and not public.is_blocked(auth.uid(), user_id));
drop policy if exists "see groups" on public.groups;
create policy "see groups" on public.groups for select using (
  (hidden_at is null or leader = auth.uid())
  and (visibility='public' or leader = auth.uid() or public.is_member(id)));

-- people may not unhide their own things by editing them
create or replace function public.keep_hidden() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() and coalesce(current_setting('ns.mod', true),'') <> '1' then
    new.hidden_at := old.hidden_at; new.hidden_why := old.hidden_why;
  end if;
  return new;
end $$;
do $$ declare t text; begin
  foreach t in array array['posts','comments','events','groups'] loop
    execute format('drop trigger if exists keep_hidden on public.%I', t);
    execute format('create trigger keep_hidden before update on public.%I for each row execute function public.keep_hidden()', t);
  end loop;
end $$;
create or replace function public.keep_ban() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() and coalesce(current_setting('ns.mod', true),'') <> '1' then
    new.banned_until := old.banned_until; new.ban_reason := old.ban_reason;
  end if;
  return new;
end $$;
drop trigger if exists keep_ban on public.profiles;
create trigger keep_ban before update on public.profiles for each row execute function public.keep_ban();

-- ---------- notifications can now be moderation alerts ----------
alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in ('reminder','social','group','mod'));
create or replace function public.ns_notify(p_user uuid, p_kind text, p_title text, p_body text, p_url text, p_actor uuid, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
declare pr push_prefs; allow boolean;
begin
  if p_user is null or p_user = p_actor then return; end if;
  if p_kind <> 'mod' and p_actor is not null and is_blocked(p_user, p_actor) then return; end if;
  select * into pr from push_prefs where user_id = p_user;
  allow := case p_kind when 'reminder' then coalesce(pr.reminders,true)
                       when 'social'   then coalesce(pr.social,true)
                       when 'mod'      then true
                       else coalesce(pr.groups,true) end;
  insert into notifications(user_id,kind,title,body,url,actor,ref,push)
  values (p_user,p_kind,left(p_title,120),left(p_body,200),p_url,p_actor,p_ref,allow)
  on conflict (user_id, ref) where ref is not null do nothing;
end $$;

-- ---------- what a report points at ----------
create or replace function public.mod_author(p_type text, p_id text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare u uuid;
begin
  if p_type = 'user' then return case when p_id ~ '^[0-9a-f-]{36}$' then p_id::uuid end; end if;
  if p_id !~ '^[0-9a-f-]{36}$' then return null; end if;
  if p_type = 'post' then select user_id into u from posts where id = p_id::uuid;
  elsif p_type = 'comment' then select user_id into u from comments where id = p_id::uuid;
  elsif p_type = 'event' then select host into u from events where id = p_id::uuid;
  elsif p_type = 'group' then select leader into u from groups where id = p_id::uuid;
  end if;
  return u;
end $$;

create or replace function public.mod_preview(p_type text, p_id text) returns json
language plpgsql stable security definer set search_path = public as $$
declare j json; au uuid := mod_author(p_type, p_id);
begin
  if au is null and p_type <> 'user' then return json_build_object('gone', true); end if;
  if p_type = 'post' then
    select json_build_object('title', coalesce(a.title,'Check-in'), 'text', p.note, 'photo', p.photo_path, 'hidden', p.hidden_at is not null, 'when', p.created_at)
      into j from posts p left join activities a on a.id = p.activity_id where p.id = p_id::uuid;
  elsif p_type = 'comment' then
    select json_build_object('title', 'Comment', 'text', c.body, 'hidden', c.hidden_at is not null, 'when', c.created_at, 'post', c.post_id)
      into j from comments c where c.id = p_id::uuid;
  elsif p_type = 'event' then
    select json_build_object('title', e.title, 'text', concat_ws(' · ', to_char(e.starts_at at time zone 'America/Chicago','Dy Mon DD, FMHH12:MI AM'), e.place, e.descr), 'hidden', e.hidden_at is not null, 'when', e.created_at)
      into j from events e where e.id = p_id::uuid;
  elsif p_type = 'group' then
    select json_build_object('title', g.name, 'text', g.descr, 'hidden', g.hidden_at is not null, 'when', g.created_at)
      into j from groups g where g.id = p_id::uuid;
  else
    select json_build_object('title', coalesce(nullif(name,''),'Someone'), 'text', city, 'hidden', false, 'when', created_at)
      into j from profiles where id = au;
  end if;
  if j is null then return json_build_object('gone', true); end if;
  return (j::jsonb || jsonb_build_object('author', au, 'author_name', ns_name(au), 'banned', is_banned(au),
          'banned_until', (select banned_until from profiles where id = au), 'author_admin', is_admin(au)))::json;
end $$;

-- the review list: one row per reported thing
create or replace function public.mod_queue(p_status text default 'open') returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(q) from (
    select r.target_type as type, r.target_id as id, count(*) as reports, count(distinct r.reporter) as reporters,
           array_agg(distinct r.reason) as reasons, min(r.created_at) as first_at, max(r.created_at) as last_at,
           bool_or(r.status = 'actioned') as actioned, mod_preview(r.target_type, r.target_id) as target
      from reports r
     where (p_status = 'open' and r.status = 'open')
        or (p_status <> 'open' and r.status <> 'open' and r.created_at > now() - interval '60 days')
     group by r.target_type, r.target_id
     order by max(r.created_at) desc
     limit 100) q), '[]'::json);
end $$;

create or replace function public.mod_open_count() returns int
language sql stable security definer set search_path = public as $$
  select case when is_admin() then (select count(distinct (target_type, target_id))::int from reports where status = 'open') else 0 end
$$;

-- what an admin does about it
create or replace function public.mod_action(p_type text, p_id text, p_action text, p_days int default null, p_note text default null) returns json
language plpgsql security definer set search_path = public as $$
declare au uuid := mod_author(p_type, p_id); tbl text;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  perform set_config('ns.mod','1',true);
  tbl := case p_type when 'post' then 'posts' when 'comment' then 'comments' when 'event' then 'events' when 'group' then 'groups' end;
  if p_action = 'dismiss' then
    update reports set status = 'reviewed' where target_type = p_type and target_id = p_id and status = 'open';
  elsif p_action in ('hide','unhide') then
    if tbl is null then raise exception 'People can be suspended, not hidden' using errcode='P0001'; end if;
    execute format('update public.%I set hidden_at = %s, hidden_why = %L where id = $1::uuid', tbl,
                   case when p_action = 'hide' then 'now()' else 'null' end, case when p_action = 'hide' then 'mod' end) using p_id;
    update reports set status = case when p_action = 'hide' then 'actioned' else 'reviewed' end
     where target_type = p_type and target_id = p_id and status = 'open';
  elsif p_action = 'ban' then
    if au is null then raise exception 'Nobody to suspend' using errcode='P0001'; end if;
    if is_admin(au) then raise exception 'Admins can''t be suspended here' using errcode='P0001'; end if;
    update profiles set banned_until = case when p_days is null then 'infinity'::timestamptz else now() + p_days * interval '1 day' end,
                        ban_reason = left(p_note, 300) where id = au;
    update posts    set hidden_at = now(), hidden_why = 'ban' where user_id = au and hidden_at is null;
    update comments set hidden_at = now(), hidden_why = 'ban' where user_id = au and hidden_at is null;
    update events   set hidden_at = now(), hidden_why = 'ban' where host = au and hidden_at is null and starts_at > now();
    update groups   set hidden_at = now(), hidden_why = 'ban' where leader = au and hidden_at is null;
    update reports set status = 'actioned' where status = 'open' and (
      (target_type = 'user' and target_id = au::text) or (target_type = p_type and target_id = p_id) or mod_author(target_type, target_id) = au);
  elsif p_action = 'unban' then
    if au is null then raise exception 'Nobody to restore' using errcode='P0001'; end if;
    update profiles set banned_until = null, ban_reason = null where id = au;
    update posts    set hidden_at = null, hidden_why = null where user_id = au and hidden_why = 'ban';
    update comments set hidden_at = null, hidden_why = null where user_id = au and hidden_why = 'ban';
    update events   set hidden_at = null, hidden_why = null where host = au and hidden_why = 'ban';
    update groups   set hidden_at = null, hidden_why = null where leader = au and hidden_why = 'ban';
  else
    raise exception 'Unknown action' using errcode='P0001';
  end if;
  insert into mod_log(admin, action, target_type, target_id, note)
  values (auth.uid(), p_action || coalesce(' '||p_days||'d',''), p_type, p_id, left(p_note,300));
  perform set_config('ns.mod','',true);
  return json_build_object('ok', true, 'author', au);
end $$;

-- ---------- new report: tell the admins, auto-hide after 3 different people ----------
create or replace function public.reports_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare n int; tbl text; a record; t json;
begin
  select count(distinct reporter) into n from reports
   where target_type = new.target_type and target_id = new.target_id and status = 'open';
  tbl := case new.target_type when 'post' then 'posts' when 'comment' then 'comments' when 'event' then 'events' end;
  if n >= 3 and tbl is not null and new.target_id ~ '^[0-9a-f-]{36}$' then
    perform set_config('ns.mod','1',true);
    execute format('update public.%I set hidden_at = now(), hidden_why = ''auto'' where id = $1::uuid and hidden_at is null', tbl) using new.target_id;
    perform set_config('ns.mod','',true);
  end if;
  t := mod_preview(new.target_type, new.target_id);
  for a in select user_id from admins loop
    perform ns_notify(a.user_id, 'mod',
      case when n >= 3 and tbl is not null then 'Auto-hidden after '||n||' reports: ' else 'New report: ' end || new.target_type || coalesce(' · '||(t->>'title'),''),
      new.reason, '?open=mod:queue', null, 'rep:'||new.target_type||':'||new.target_id||':'||least(n,3));
  end loop;
  return null;
end $$;
drop trigger if exists reports_after_insert on public.reports;
create trigger reports_after_insert after insert on public.reports for each row execute function public.reports_after_insert();

-- ---------- permissions ----------
revoke execute on function public.mod_author(text,text), public.mod_preview(text,text), public.block_banned(), public.keep_hidden(), public.keep_ban()
  from public, anon, authenticated;
revoke execute on function public.mod_queue(text), public.mod_action(text,text,text,int,text), public.mod_open_count(), public.my_status()
  from public, anon;
grant execute on function public.mod_queue(text), public.mod_action(text,text,text,int,text), public.mod_open_count(), public.my_status(),
  public.is_admin(uuid), public.is_banned(uuid) to authenticated;

notify pgrst, 'reload schema';
