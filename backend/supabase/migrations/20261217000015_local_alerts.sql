-- Deals & events notifications:
--   * a new deal from a local business (at most one deal alert a day per person)
--   * "Tonight around town": one alert in the late afternoon when businesses have posted for tonight
--   * a friend is hosting an event you can join
--   * a new event in a group you're in
-- Deals and tonight alerts have their own switch ("Deals & events"); friend and group events use the
-- existing Friends and Groups switches. Everything still lands under the bell when push is off.

alter table public.push_prefs add column if not exists local boolean not null default true;

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check
  check (kind in ('reminder','social','group','mod','weekly','local'));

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
                       when 'weekly'   then coalesce(pr.weekly,true)
                       when 'local'    then coalesce(pr.local,true)
                       else coalesce(pr.groups,true) end;
  insert into notifications(user_id,kind,title,body,url,actor,ref,push)
  values (p_user,p_kind,left(p_title,120),left(p_body,200),p_url,p_actor,p_ref,allow)
  on conflict (user_id, ref) where ref is not null do nothing;
end $$;

-- who already got today's deal / tonight alert (clearing the inbox doesn't bring a second one)
create table if not exists public.ns_local_log (
  user_id uuid not null references auth.users(id) on delete cascade,
  day     date not null,
  kind    text not null,
  primary key (user_id, day, kind)
);
alter table public.ns_local_log enable row level security;   -- no policies: server only
revoke all on public.ns_local_log from anon, authenticated;

-- the same towns the weekly pick treats as the Springfield area (businesses are all there for now)
create or replace function public.ns_local_area(p_city text) returns boolean
language sql immutable set search_path = public as $$
  select coalesce(nullif(p_city,''),'Springfield, MO') ~* '(springfield|nixa|ozark|republic|willard|battlefield|strafford|rogersville|branson|hollister|joplin|ash grove|marshfield|bolivar)'
     and coalesce(p_city,'') !~* ',\s*(il|ill|illinois|ma|mass|oh|ohio|or|oregon|va|virginia|tn|ky|nj|vt|pa|ar|arkansas)\M'
$$;

-- ---------- new deals ----------
-- A live deal is queued here; the 10-minute job below alerts people in batches, so a business's save stays fast.
create table if not exists public.ns_deal_queue (
  deal_id   text primary key references public.deals(id) on delete cascade,
  queued_at timestamptz not null default now()
);
alter table public.ns_deal_queue enable row level security;   -- no policies: server only
revoke all on public.ns_deal_queue from anon, authenticated;

create or replace function public.ntf_deal() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.business_id is null or not new.active or new.plus_only or new.group_id is not null then return null; end if;
  if tg_op = 'UPDATE' and old.active then return null; end if;            -- only when it goes live
  if new.ends_at is not null and new.ends_at <= now() then return null; end if;
  insert into ns_deal_queue(deal_id) values (new.id) on conflict (deal_id) do update set queued_at = now();
  return null;
end $$;
drop trigger if exists ntf_deal on public.deals;
create trigger ntf_deal after insert or update of active on public.deals for each row execute function public.ntf_deal();

-- every 10 minutes: the newest claimable deal goes to up to 2,000 more people who haven't had a deal alert today
create or replace function public.queue_deals(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare today date := (p_now at time zone 'America/Chicago')::date; d deals; owner uuid; r record; sent int := 0;
begin
  delete from ns_deal_queue q where q.queued_at < p_now - interval '3 days'
     or not exists(select 1 from deals x where x.id = q.deal_id and x.active and (x.ends_at is null or x.ends_at > p_now));
  select x.* into d from ns_deal_queue q join deals x on x.id = q.deal_id
   where x.active and biz_ok(x.business_id)
     and (x.starts_at is null or x.starts_at <= p_now + interval '12 hours')     -- don't announce it days before it can be claimed
   order by q.queued_at desc limit 1;
  if d.id is null then return 0; end if;
  select b.owner into owner from businesses b where b.id = d.business_id;
  for r in select p.id from profiles p
            where ns_local_area(p.city) and not ns_private.is_banned(p.id) and p.id is distinct from owner
              and not is_blocked(p.id, owner)
              and not exists(select 1 from ns_local_log l where l.user_id = p.id and l.day = today and l.kind = 'deal')
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.id, today, 'deal') on conflict do nothing;
    perform ns_notify(r.id, 'local', 'New deal: '||d.value||' at '||d.biz_name, d.title,
                      '?open=deal:'||d.id, owner, 'dl:'||today);      -- one deal alert a day per person
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.queue_deals(timestamptz) from public, anon, authenticated;

-- ---------- tonight around town (late afternoon, once a day) ----------
create or replace function public.queue_tonight(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare lt timestamp := p_now at time zone 'America/Chicago'; d date := lt::date; n int; first record; r record; sent int := 0;
begin
  if extract(hour from lt) < 16 or extract(hour from lt) >= 21 then return 0; end if;
  select count(*) into n from biz_tonight t where t.day = d and biz_ok(t.business_id);
  if n = 0 then return 0; end if;
  select b.name, coalesce(t.performer, t.special) as what into first
    from biz_tonight t join businesses b on b.id = t.business_id
   where t.day = d and biz_ok(t.business_id)
   order by (t.performer is null), t.created_at limit 1;
  for r in select p.id from profiles p
            where ns_local_area(p.city) and not ns_private.is_banned(p.id)
              and not exists(select 1 from ns_local_log l where l.user_id = p.id and l.day = d and l.kind = 'tonight')
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.id, d, 'tonight') on conflict do nothing;
    perform ns_notify(r.id, 'local', 'Tonight: '||first.what||' at '||first.name,
                      case when n > 1 then (n-1)||' more '||case when n = 2 then 'spot is' else 'spots are' end||' posting tonight. Tap to see.'
                           else 'Tap to see the details.' end,
                      '?open=tonight:'||d, null, 'tn:'||d);
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.queue_tonight(timestamptz) from public, anon, authenticated;

do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-tonight','*/10 * * * *','select public.queue_tonight();')$j$;
    execute $j$select cron.schedule('ns-deals','*/10 * * * *','select public.queue_deals();')$j$;
  end if;
end $$;

-- ---------- a friend is hosting / a new event in your group ----------
create or replace function public.ntf_event_new() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record; g groups; when_txt text;
begin
  if coalesce(current_setting('ns.quiet', true),'') = '1' then return null; end if;
  if new.is_plan or new.status <> 'approved' or new.starts_at <= now() then return null; end if;
  if tg_op = 'UPDATE' and old.status = 'approved' then return null; end if;   -- only when it first goes live
  -- at most 3 event alerts a day from one host, so nobody can flood their friends or group
  if (select count(*) from events x where x.host = new.host and x.id <> new.id and not x.is_plan
        and x.status = 'approved' and x.created_at > now() - interval '1 day'
        and (x.created_at, x.id) < (new.created_at, new.id)) >= 3 then return null; end if;
  when_txt := to_char(new.starts_at at time zone 'America/Chicago', 'Dy Mon FMDD, FMHH12:MI AM');
  if new.group_id is not null then
    select * into g from groups where id = new.group_id;
    for r in select m.user_id from group_members m where m.group_id = new.group_id and m.user_id <> new.host limit 500 loop
      perform ns_notify(r.user_id, 'group', 'New event in '||g.name||': '||left(new.title,60), when_txt,
                        '?open=ev:'||new.id, new.host, 'ge:'||new.id);
    end loop;
  elsif new.visibility in ('anyone','friends') then
    for r in select f.followee as u from follows f
              where f.follower = new.host
                and exists(select 1 from follows b where b.follower = f.followee and b.followee = new.host)
              limit 500 loop
      perform ns_notify(r.u, 'social', ns_name(new.host)||' is hosting: '||left(new.title,60), when_txt,
                        '?open=ev:'||new.id, new.host, 'eh:'||new.id);
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists ntf_event_new on public.events;
create trigger ntf_event_new after insert or update of status on public.events for each row execute function public.ntf_event_new();

revoke execute on function public.ntf_deal(), public.ntf_event_new(), public.ns_local_area(text) from public, anon, authenticated;
