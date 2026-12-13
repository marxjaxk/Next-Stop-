-- Security fixes from the independent review (Dec 11).
--  1. Server-side permission checks now work with current Supabase, which only sends
--     request.jwt.claims (the old request.jwt.claim.role setting is empty there).
--  2. Lookups like "is X blocked by Y" only answer about yourself when called from the app.
--  3. Reports: rate limit, no faking the status, target must exist, banned users can't report,
--     auto-hide only counts established accounts and never hides an admin's content.
--  4. Suspended people can't edit their old posts, events, groups or name; a ban hides all their events;
--     dismissing reports un-hides auto-hidden content.
--  5. Invite links expire after 30 days, can be reset, and don't work for hidden events or groups.
--  6. A bad time zone can't break everyone's reminders. Push addresses must belong to a real push service.
--  7. Businesses can't verify or upgrade themselves. Ratings, photo paths and event cost are checked.

-- ---------- 1. who is calling ----------
create or replace function public.ns_role() returns text
language sql stable as $$
  select coalesce(nullif(current_setting('request.jwt.claim.role', true), ''),
                  nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role')
$$;

-- Plus features (creating groups, private events) are only enforced once billing is live.
-- Turn on with: insert into public.ns_config values ('plus_required','on') on conflict (key) do update set value='on';
create or replace function public.ns_plus_required() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select value = 'on' from ns_config where key = 'plus_required'), false) $$;

create or replace function public.profiles_guard() returns trigger
language plpgsql as $$
begin
  if public.ns_role() in ('authenticated','anon') then
    if tg_op = 'INSERT' then
      new.plus_until := null; new.is_business := false; new.created_at := now();
    else
      new.plus_until := old.plus_until; new.is_business := old.is_business; new.created_at := old.created_at;
    end if;
  end if;
  return new;
end $$;

create or replace function public.groups_before_insert() returns trigger
language plpgsql as $$
begin
  if public.ns_role()='authenticated' and public.ns_plus_required() and not public.is_plus() then
    raise exception 'Creating a group needs Next Stop+' using errcode='P0001';
  end if;
  new.leader := coalesce(auth.uid(), new.leader);
  return new;
end $$;

create or replace function public.events_before_insert() returns trigger
language plpgsql as $$
begin
  if public.ns_role()='authenticated' then
    new.host := auth.uid();
    if new.visibility='private' and public.ns_plus_required() and not public.is_plus() then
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
    new.host := old.host; new.group_id := old.group_id;
    if new.status is distinct from old.status and not public.is_leader(old.group_id) then
      new.status := old.status;
    end if;
  end if;
  return new;
end $$;

-- businesses: owners edit their name, not their badge or tier
create or replace function public.businesses_guard() returns trigger
language plpgsql as $$
begin
  if public.ns_role() in ('authenticated','anon') then
    new.verified := old.verified; new.tier := old.tier; new.owner := old.owner;
  end if;
  return new;
end $$;
drop trigger if exists businesses_guard on public.businesses;
create trigger businesses_guard before update on public.businesses for each row execute function public.businesses_guard();

-- ---------- 2. private lookups ----------
-- The real checks move to a schema the app can't call directly (row-level rules keep using them).
-- What's left in public answers only about the person calling, unless a server function asks.
create schema if not exists ns_private;
grant usage on schema ns_private to anon, authenticated;
create or replace function public.ns_trusted() returns boolean
language sql stable as $$ select current_user not in ('anon','authenticated') $$;

do $$
begin
  if to_regprocedure('ns_private.is_blocked(uuid,uuid)') is null then
    alter function public.is_blocked(uuid,uuid) set schema ns_private;
    alter function public.are_friends(uuid,uuid) set schema ns_private;
    alter function public.is_member(uuid,uuid)   set schema ns_private;
    alter function public.is_leader(uuid,uuid)   set schema ns_private;
    alter function public.is_plus(uuid)          set schema ns_private;
    alter function public.is_admin(uuid)         set schema ns_private;
    alter function public.is_banned(uuid)        set schema ns_private;
  end if;
  if to_regprocedure('ns_private.can_see_post(public.posts,uuid)') is null then
    alter function public.can_see_post(public.posts, uuid)   set schema ns_private;
    alter function public.can_see_event(public.events, uuid) set schema ns_private;
  end if;
end $$;

create or replace function public.is_blocked(a uuid, b uuid) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or auth.uid() in (a, b) then ns_private.is_blocked(a, b) else false end $$;
create or replace function public.are_friends(a uuid, b uuid) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or auth.uid() in (a, b) then ns_private.are_friends(a, b) else false end $$;
create or replace function public.is_member(g uuid, uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or uid = auth.uid() then ns_private.is_member(g, uid) else false end $$;
create or replace function public.is_leader(g uuid, uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or uid = auth.uid() then ns_private.is_leader(g, uid) else false end $$;
create or replace function public.is_plus(uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or uid = auth.uid() then ns_private.is_plus(uid) else false end $$;
create or replace function public.is_admin(uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or uid = auth.uid() then ns_private.is_admin(uid) else false end $$;
create or replace function public.is_banned(uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select case when ns_trusted() or uid = auth.uid() then ns_private.is_banned(uid) else false end $$;
-- "can this person see that?" also answers only for the caller
create or replace function public.can_see_post(p public.posts, uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select ns_private.can_see_post(p, case when ns_trusted() then uid else auth.uid() end) $$;
create or replace function public.can_see_event(e public.events, uid uuid default auth.uid()) returns boolean
language sql stable set search_path = public as $$
  select ns_private.can_see_event(e, case when ns_trusted() then uid else auth.uid() end) $$;
revoke execute on function public.ns_trusted() from public;
grant execute on function public.ns_trusted() to anon, authenticated;

-- ---------- 3. reports ----------
create or replace function public.reports_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare n_hour int; n_day int; ok boolean;
begin
  if public.ns_role() in ('authenticated','anon') then
    new.reporter := auth.uid();
    new.status := 'open';
    new.created_at := now();
  end if;
  if new.reporter is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select count(*) filter (where created_at > now() - interval '1 hour'), count(*)
    into n_hour, n_day from reports where reporter = new.reporter and created_at > now() - interval '1 day';
  if n_hour >= 10 or n_day >= 30 then
    raise exception 'You''ve sent a lot of reports. Thanks. We''ll look at those first, then you can send more.' using errcode='P0001';
  end if;
  ok := case
    when new.target_id !~ '^[0-9a-f-]{36}$' then false
    when new.target_type = 'user'    then exists(select 1 from profiles where id = new.target_id::uuid)
    when new.target_type = 'post'    then exists(select 1 from posts    where id = new.target_id::uuid)
    when new.target_type = 'comment' then exists(select 1 from comments where id = new.target_id::uuid)
    when new.target_type = 'event'   then exists(select 1 from events   where id = new.target_id::uuid)
    when new.target_type = 'group'   then exists(select 1 from groups   where id = new.target_id::uuid)
    else false end;
  if not ok then raise exception 'That can''t be reported. It may have been deleted.' using errcode='P0001'; end if;
  return new;
end $$;
drop trigger if exists reports_before_insert on public.reports;
create trigger reports_before_insert before insert on public.reports for each row execute function public.reports_before_insert();
drop trigger if exists zz_block_banned on public.reports;
create trigger zz_block_banned before insert on public.reports for each row execute function public.block_banned();

create or replace function public.reports_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare n int; tbl text; a record; t json; hid boolean := false;
begin
  -- only accounts older than 2 days count toward hiding something automatically
  select count(distinct r.reporter) into n from reports r join profiles p on p.id = r.reporter
   where r.target_type = new.target_type and r.target_id = new.target_id and r.status = 'open'
     and p.created_at < now() - interval '2 days' and not ns_private.is_banned(r.reporter);
  tbl := case new.target_type when 'post' then 'posts' when 'comment' then 'comments' when 'event' then 'events' end;
  if n >= 3 and tbl is not null and new.target_id ~ '^[0-9a-f-]{36}$'
     and not coalesce(ns_private.is_admin(mod_author(new.target_type, new.target_id)), false) then
    perform set_config('ns.mod','1',true);
    execute format('update public.%I set hidden_at = now(), hidden_why = ''auto'' where id = $1::uuid and hidden_at is null', tbl) using new.target_id;
    hid := true;
    perform set_config('ns.mod','',true);
  end if;
  t := mod_preview(new.target_type, new.target_id);
  for a in select user_id from admins loop
    perform ns_notify(a.user_id, 'mod',
      case when hid then 'Auto-hidden after '||n||' reports: ' else 'New report: ' end || new.target_type || coalesce(' · '||(t->>'title'),''),
      new.reason, '?open=mod:queue', null, 'rep:'||new.target_type||':'||new.target_id||':'||least(n,3));
  end loop;
  return null;
end $$;


-- ---------- 4. suspensions ----------
do $$ declare t text; begin
  foreach t in array array['posts','comments','events','groups'] loop
    execute format('drop trigger if exists zz_block_banned_edit on public.%I', t);
    execute format('create trigger zz_block_banned_edit before update on public.%I for each row execute function public.block_banned()', t);
  end loop;
end $$;
create or replace function public.profiles_banned_edit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.id = auth.uid() and ns_private.is_banned(new.id)
     and (new.name is distinct from old.name or new.avatar_url is distinct from old.avatar_url or new.city is distinct from old.city) then
    raise exception 'Your account is suspended, so your profile can''t be changed right now.' using errcode='P0001';
  end if;
  return new;
end $$;
drop trigger if exists zz_profiles_banned_edit on public.profiles;
create trigger zz_profiles_banned_edit before update on public.profiles for each row execute function public.profiles_banned_edit();
revoke execute on function public.profiles_banned_edit(), public.reports_before_insert(), public.businesses_guard() from public, anon, authenticated;

create or replace function public.mod_action(p_type text, p_id text, p_action text, p_days int default null, p_note text default null) returns json
language plpgsql security definer set search_path = public as $$
declare au uuid := mod_author(p_type, p_id); tbl text;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  perform set_config('ns.mod','1',true);
  tbl := case p_type when 'post' then 'posts' when 'comment' then 'comments' when 'event' then 'events' when 'group' then 'groups' end;
  if p_action = 'dismiss' then
    update reports set status = 'reviewed' where target_type = p_type and target_id = p_id and status = 'open';
    if tbl is not null and p_id ~ '^[0-9a-f-]{36}$' then
      execute format('update public.%I set hidden_at = null, hidden_why = null where id = $1::uuid and hidden_why = ''auto''', tbl) using p_id;
    end if;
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
    update events   set hidden_at = now(), hidden_why = 'ban' where host = au and hidden_at is null;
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


-- ---------- 5. invite links ----------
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
  delete from invite_links where kind = p_kind and owner = me and target is not distinct from p_target
     and created_at < now() - interval '30 days';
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

-- turn off my current link and get a new one
create or replace function public.reset_invite(p_kind text, p_target uuid default null) returns text
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  delete from invite_links where kind = p_kind and owner = auth.uid()
     and target is not distinct from (case when p_kind = 'friend' then null else p_target end);
  return create_invite(p_kind, p_target);
end $$;

create or replace function public.invite_preview(p_token text) returns json
language plpgsql stable security definer set search_path = public as $$
declare l invite_links; p profiles; e events; g groups; n int;
begin
  select * into l from invite_links where token = lower(trim(p_token));
  if l.token is null or l.created_at < now() - interval '30 days' or ns_private.is_banned(l.owner) then return null; end if;
  select * into p from profiles where id = l.owner;
  if l.kind = 'event' then
    select * into e from events where id = l.target;
    if e.id is null or e.hidden_at is not null or e.status <> 'approved' or e.starts_at < now() - interval '6 hours' then return null; end if;
    select count(*) into n from rsvps where event_id = e.id;
    return json_build_object('kind','event','from',coalesce(p.name,'A friend'),'from_id',l.owner,
      'id',e.id,'title',e.title,'starts_at',e.starts_at,'place',e.place,'going',n);
  elsif l.kind = 'group' then
    select * into g from groups where id = l.target;
    if g.id is null or g.hidden_at is not null then return null; end if;
    select count(*) into n from group_members where group_id = g.id;
    return json_build_object('kind','group','from',coalesce(p.name,'A friend'),'from_id',l.owner,
      'id',g.id,'name',g.name,'members',n,'private',g.visibility='private');
  end if;
  return json_build_object('kind','friend','from',coalesce(p.name,'A friend'),'from_id',l.owner,'city',p.city);
end $$;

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

revoke execute on function public.reset_invite(text,uuid) from public, anon;
grant execute on function public.reset_invite(text,uuid) to authenticated;

-- ---------- 6. reminders and push ----------
create or replace function public.push_prefs_tz() returns trigger
language plpgsql as $$
begin
  if new.tz is null or char_length(new.tz) > 64 or not exists(select 1 from pg_timezone_names where name = new.tz) then
    new.tz := 'America/Chicago';
  end if;
  return new;
end $$;
drop trigger if exists push_prefs_tz on public.push_prefs;
create trigger push_prefs_tz before insert or update of tz on public.push_prefs for each row execute function public.push_prefs_tz();
update public.push_prefs set tz = 'America/Chicago' where not exists(select 1 from pg_timezone_names n where n.name = push_prefs.tz);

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
    begin   -- one bad row can't stop everyone else's reminders
      select coalesce(p.tz,'America/Chicago') into tz from push_prefs p where p.user_id = r.user_id;
      tz := coalesce(tz,'America/Chicago');
      perform ns_notify(r.user_id,'reminder',
        case when r.which = 1 then 'Tomorrow: '||r.title else 'Starting soon: '||r.title end,
        trim(to_char(r.starts_at at time zone tz,'FMHH12:MI AM'))||coalesce(' · '||r.place,''),
        '?open=ev:'||r.id, null, 'rem'||r.which||':'||r.id);
      n := n + 1;
    exception when others then
      raise warning 'reminder skipped for event %: %', r.id, sqlerrm;
    end;
  end loop;
  return n;
end $$;

create or replace function public.save_push_sub(p_endpoint text, p_p256dh text, p_auth text, p_ua text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if p_endpoint !~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/'
     or char_length(p_endpoint) > 1000 then raise exception 'Bad push address' using errcode='P0001'; end if;
  delete from push_subs where endpoint = p_endpoint;                  -- a shared device moves to whoever signed in last
  insert into push_subs(endpoint,user_id,p256dh,auth,ua) values (p_endpoint,auth.uid(),p_p256dh,p_auth,left(p_ua,200));
  insert into push_prefs(user_id) values (auth.uid()) on conflict do nothing;
end $$;

delete from public.push_subs where endpoint !~ '^https://(fcm\.googleapis\.com|updates\.push\.services\.mozilla\.com|push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/';
revoke execute on function public.push_prefs_tz() from public, anon, authenticated;

-- ---------- 7. data checks (new rows only; old rows are left alone) ----------
select set_config('ns.mod','1',true);
update public.posts  set rating = null where rating is not null and (char_length(rating) > 16 or rating ~ '[<>"''&`]');
update public.posts  set photo_path = null where photo_path is not null and photo_path !~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$';
update public.events set photo_path = null where photo_path is not null and photo_path !~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$';
update public.events set cost = least(3, greatest(0, cost)) where cost not between 0 and 3;
select set_config('ns.mod','',true);
alter table public.posts  drop constraint if exists posts_rating_ok;
alter table public.posts  add constraint posts_rating_ok check (rating is null or (char_length(rating) <= 16 and rating !~ '[<>"''&`]')) not valid;
alter table public.posts  drop constraint if exists posts_photo_ok;
alter table public.posts  add constraint posts_photo_ok check (photo_path is null or photo_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$') not valid;
alter table public.events drop constraint if exists events_photo_ok;
alter table public.events add constraint events_photo_ok check (photo_path is null or photo_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$') not valid;
alter table public.events drop constraint if exists events_cost_ok;
alter table public.events add constraint events_cost_ok check (cost between 0 and 3) not valid;
alter table public.posts  validate constraint posts_rating_ok;
alter table public.posts  validate constraint posts_photo_ok;
alter table public.events validate constraint events_photo_ok;
alter table public.events validate constraint events_cost_ok;

-- ---------- 8. deleting your account always works, even while suspended ----------
create or replace function public.block_banned() returns trigger
language plpgsql security definer set search_path = public as $$
declare u timestamptz;
begin
  if current_setting('ns.deleting', true) = '1' then return coalesce(new, old); end if;
  select banned_until into u from profiles where id = auth.uid();
  if u is not null and u > now() then
    raise exception 'Your account is suspended%', case when u = 'infinity' then '.' else ' until '||to_char(u at time zone 'America/Chicago','Mon DD')||'.' end
      using errcode = 'P0001';
  end if;
  return new;
end $$;
create or replace function public.delete_account()
returns void
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  me uuid := auth.uid();
  g record;
  heir uuid;
begin
  if me is null then
    raise exception 'Sign in first';
  end if;
  perform set_config('ns.deleting', '1', true);

  for g in select id from public.groups where leader = me loop
    select user_id into heir
      from public.group_members
     where group_id = g.id and user_id <> me
     order by joined_at
     limit 1;
    if heir is not null then
      update public.groups set leader = heir where id = g.id;
    else
      update public.deals set group_id = null where group_id = g.id;
      delete from public.groups where id = g.id;
    end if;
  end loop;

  update public.businesses set owner = null where owner = me;
  delete from auth.users where id = me;
end;
$$;
revoke execute on function public.block_banned() from public, anon, authenticated;

notify pgrst, 'reload schema';
