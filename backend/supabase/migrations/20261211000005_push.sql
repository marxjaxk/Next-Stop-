-- Notifications: an in-app inbox (the bell) plus phone/desktop push.
--   notifications : one row per message for a person (the inbox)
--   push_subs     : each device that turned on push
--   push_prefs    : what a person wants pushed (reminders / friends & comments / groups)
-- Rows are added by triggers below and by queue_reminders() (run every 10 minutes by pg_cron).
-- Each new row pings the "push" Edge Function through pg_net, which does the actual sending.

-- ---------- settings the server needs (closed table) ----------
create table if not exists public.ns_config (key text primary key, value text not null);
alter table public.ns_config enable row level security;          -- no policies: server only
revoke all on public.ns_config from anon, authenticated;
insert into public.ns_config(key,value) values
  ('push_url','https://bopogoxrmbjtwwyggtxj.supabase.co/functions/v1/push'),
  ('push_key','eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6ImJvcG9nb3hybWJqdHd3eWdndHhqIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTY5NTIzNTcsImV4cCI6MjExMjUyODM1N30.V4eQ6UmZ71h1kNjM-TaeN3Ztpai8hsWp4fDrJg2EHxw')
on conflict (key) do nothing;

-- ---------- tables ----------
create table if not exists public.push_subs (
  endpoint   text primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  p256dh     text not null,
  auth       text not null,
  ua         text,
  created_at timestamptz not null default now()
);
create index if not exists push_subs_user on public.push_subs(user_id);
alter table public.push_subs enable row level security;
drop policy if exists "my devices" on public.push_subs;
create policy "my devices" on public.push_subs for select using (user_id = auth.uid());

create table if not exists public.push_prefs (
  user_id    uuid primary key default auth.uid() references auth.users(id) on delete cascade,
  reminders  boolean not null default true,
  social     boolean not null default true,
  groups     boolean not null default true,
  tz         text not null default 'America/Chicago',
  updated_at timestamptz not null default now()
);
alter table public.push_prefs enable row level security;
drop policy if exists "my prefs" on public.push_prefs;
create policy "my prefs" on public.push_prefs for all using (user_id = auth.uid()) with check (user_id = auth.uid());

create table if not exists public.notifications (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  kind       text not null check (kind in ('reminder','social','group')),
  title      text not null,
  body       text,
  url        text,
  actor      uuid references auth.users(id) on delete cascade,
  ref        text,
  push       boolean not null default true,
  created_at timestamptz not null default now(),
  read_at    timestamptz,
  sent_at    timestamptz
);
create unique index if not exists notifications_once on public.notifications(user_id, ref) where ref is not null;
create index if not exists notifications_inbox on public.notifications(user_id, created_at desc);
alter table public.notifications enable row level security;
drop policy if exists "my inbox" on public.notifications;
drop policy if exists "mark read" on public.notifications;
drop policy if exists "clear inbox" on public.notifications;
create policy "my inbox"    on public.notifications for select using (user_id = auth.uid());
create policy "mark read"   on public.notifications for update using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "clear inbox" on public.notifications for delete using (user_id = auth.uid());
revoke insert, update on public.notifications from anon, authenticated;
grant select, delete on public.notifications to authenticated;
grant update (read_at) on public.notifications to authenticated;
grant select on public.push_subs to authenticated;
grant select, insert, update, delete on public.push_prefs to authenticated;

-- ---------- devices ----------
create or replace function public.save_push_sub(p_endpoint text, p_p256dh text, p_auth text, p_ua text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if p_endpoint !~ '^https://' then raise exception 'Bad push address' using errcode='P0001'; end if;
  delete from push_subs where endpoint = p_endpoint;                  -- a shared device moves to whoever signed in last
  insert into push_subs(endpoint,user_id,p256dh,auth,ua) values (p_endpoint,auth.uid(),p_p256dh,p_auth,left(p_ua,200));
  insert into push_prefs(user_id) values (auth.uid()) on conflict do nothing;
end $$;
create or replace function public.remove_push_sub(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from push_subs where endpoint = p_endpoint and user_id = auth.uid()
$$;

-- ---------- adding a notification ----------
create or replace function public.ns_name(u uuid) returns text
language sql stable security definer set search_path = public as $$
  select coalesce(nullif(trim(name),''),'Someone') from profiles where id = u
$$;

create or replace function public.ns_notify(p_user uuid, p_kind text, p_title text, p_body text, p_url text, p_actor uuid, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
declare pr push_prefs; allow boolean;
begin
  if p_user is null or p_user = p_actor then return; end if;
  if p_actor is not null and is_blocked(p_user, p_actor) then return; end if;
  select * into pr from push_prefs where user_id = p_user;
  allow := case p_kind when 'reminder' then coalesce(pr.reminders,true)
                       when 'social'   then coalesce(pr.social,true)
                       else coalesce(pr.groups,true) end;
  insert into notifications(user_id,kind,title,body,url,actor,ref,push)
  values (p_user,p_kind,left(p_title,120),left(p_body,200),p_url,p_actor,p_ref,allow)
  on conflict (user_id, ref) where ref is not null do nothing;
end $$;

-- ask the Edge Function to send (only where pg_net exists, i.e. on Supabase)
create or replace function public.ns_push_kick(p_id bigint default null) returns void
language plpgsql security definer set search_path = public as $$
declare u text; k text;
begin
  if not exists(select 1 from pg_extension where extname='pg_net') then return; end if;
  select value into u from ns_config where key='push_url';
  select value into k from ns_config where key='push_key';
  if u is null then return; end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3)'
    using u, jsonb_build_object('id',p_id), jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||k);
exception when others then raise warning 'push kick failed: %', sqlerrm;
end $$;

create or replace function public.notifications_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.push and exists(select 1 from push_subs where user_id = new.user_id) then perform ns_push_kick(new.id); end if;
  return null;
end $$;
drop trigger if exists notifications_after_insert on public.notifications;
create trigger notifications_after_insert after insert on public.notifications
  for each row execute function public.notifications_after_insert();

-- ---------- what triggers a notification ----------
create or replace function public.ntf_comment() returns trigger
language plpgsql security definer set search_path = public as $$
declare owner uuid;
begin
  select user_id into owner from posts where id = new.post_id;
  perform ns_notify(owner,'social', ns_name(new.user_id)||' commented on your check-in', new.body,
                    '?open=post:'||new.post_id, new.user_id, 'c:'||new.id);
  return null;
end $$;
drop trigger if exists ntf_comment on public.comments;
create trigger ntf_comment after insert on public.comments for each row execute function public.ntf_comment();

create or replace function public.ntf_prop() returns trigger
language plpgsql security definer set search_path = public as $$
declare owner uuid; t text;
begin
  select p.user_id, a.title into owner, t from posts p left join activities a on a.id = p.activity_id where p.id = new.post_id;
  perform ns_notify(owner,'social', ns_name(new.user_id)||' gave you props', t,
                    '?open=post:'||new.post_id, new.user_id, 'p:'||new.post_id||':'||new.user_id);
  return null;
end $$;
drop trigger if exists ntf_prop on public.post_props;
create trigger ntf_prop after insert on public.post_props for each row execute function public.ntf_prop();

create or replace function public.ntf_follow() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('ns.quiet', true),'') = '1' then return null; end if;
  if exists(select 1 from follows where follower = new.followee and followee = new.follower) then
    perform ns_notify(new.followee,'social', ns_name(new.follower)||' followed you back. You''re friends now.', null,
                      '?open=u:'||new.follower, new.follower, 'f:'||new.follower);
  else
    perform ns_notify(new.followee,'social', ns_name(new.follower)||' started following you', 'Follow back to be friends.',
                      '?open=u:'||new.follower, new.follower, 'f:'||new.follower);
  end if;
  return null;
end $$;
drop trigger if exists ntf_follow on public.follows;
create trigger ntf_follow after insert on public.follows for each row execute function public.ntf_follow();

create or replace function public.ntf_rsvp() returns trigger
language plpgsql security definer set search_path = public as $$
declare e events;
begin
  select * into e from events where id = new.event_id;
  perform ns_notify(e.host,'social', ns_name(new.user_id)||' is going to '||e.title, null,
                    '?open=ev:'||e.id, new.user_id, 'r:'||e.id||':'||new.user_id);
  return null;
end $$;
drop trigger if exists ntf_rsvp on public.rsvps;
create trigger ntf_rsvp after insert on public.rsvps for each row execute function public.ntf_rsvp();

create or replace function public.ntf_event() returns trigger
language plpgsql security definer set search_path = public as $$
declare g groups;
begin
  if new.group_id is null then return null; end if;
  select * into g from groups where id = new.group_id;
  if tg_op = 'INSERT' and new.status = 'pending' then
    perform ns_notify(g.leader,'group', ns_name(new.host)||' proposed an event in '||g.name, new.title||'. Tap to approve or decline.',
                      '?open=g:'||g.id, new.host, 'ep:'||new.id);
  elsif tg_op = 'UPDATE' and old.status = 'pending' and new.status <> 'pending' then
    perform ns_notify(new.host,'group',
                      case when new.status='approved' then 'Your event is live in '||g.name else 'Your event wasn''t approved in '||g.name end,
                      new.title, '?open='||case when new.status='approved' then 'ev:'||new.id else 'g:'||g.id end,
                      auth.uid(), 'ed:'||new.id);
  end if;
  return null;
end $$;
drop trigger if exists ntf_event on public.events;
create trigger ntf_event after insert or update of status on public.events for each row execute function public.ntf_event();

create or replace function public.ntf_join() returns trigger
language plpgsql security definer set search_path = public as $$
declare g groups;
begin
  if new.role = 'leader' then return null; end if;
  select * into g from groups where id = new.group_id;
  perform ns_notify(g.leader,'group', ns_name(new.user_id)||' joined '||g.name, null,
                    '?open=g:'||g.id, new.user_id, 'gj:'||g.id||':'||new.user_id);
  return null;
end $$;
drop trigger if exists ntf_join on public.group_members;
create trigger ntf_join after insert on public.group_members for each row execute function public.ntf_join();

-- invite links: one friendly note to the person who shared the link (instead of two "followed you" notes)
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
    perform set_config('ns.quiet','1',true);
    insert into follows(follower,followee) values (me,l.owner),(l.owner,me) on conflict do nothing;
    perform set_config('ns.quiet','',true);
    perform ns_notify(l.owner,'social', ns_name(me)||' joined with your invite. You''re friends now.', null,
                      '?open=u:'||me, me, 'inv:'||me);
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

-- ---------- event reminders: the day before and 2 hours before ----------
create or replace function public.queue_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0; tz text;
begin
  for r in
    select x.user_id, e.id, e.title, e.place, e.starts_at,
           case when e.starts_at <= now() + interval '2 hours' then 2 else 1 end as which
      from (select event_id, user_id from rsvps
            union select id, host from events) x
      join events e on e.id = x.event_id
     where e.status = 'approved'
       and (e.starts_at between now() + interval '23 hours' and now() + interval '24 hours'
         or e.starts_at between now() + interval '90 minutes' and now() + interval '2 hours')
  loop
    select coalesce(p.tz,'America/Chicago') into tz from push_prefs p where p.user_id = r.user_id;
    tz := coalesce(tz,'America/Chicago');
    perform ns_notify(r.user_id,'reminder',
      case when r.which = 1 then 'Tomorrow: '||r.title else 'Starting soon: '||r.title end,
      trim(to_char(r.starts_at at time zone tz,'FMHH12:MI AM'))||coalesce(' · '||r.place,''),
      '?open=ev:'||r.id, null, 'rem'||r.which||':'||r.id);
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- permissions ----------
revoke execute on function public.ns_notify(uuid,text,text,text,text,uuid,text), public.ns_push_kick(bigint),
  public.queue_reminders(), public.ns_name(uuid) from public, anon, authenticated;
grant execute on function public.save_push_sub(text,text,text,text), public.remove_push_sub(text) to authenticated;

-- ---------- Supabase only: background sending + the 10-minute reminder job ----------
do $$ begin
  begin create extension if not exists pg_net with schema extensions;
  exception when others then raise notice 'pg_net not available here: %', sqlerrm; end;
  begin create extension if not exists pg_cron with schema extensions;
  exception when others then
    begin create extension if not exists pg_cron;
    exception when others then raise notice 'pg_cron not available here: %', sqlerrm; end;
  end;
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-reminders','*/10 * * * *',
      'select public.queue_reminders(); select public.ns_push_kick(null);')$j$;
  end if;
end $$;

notify pgrst, 'reload schema';
