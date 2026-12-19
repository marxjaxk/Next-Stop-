-- "I'm going" on Around town events, a morning-of reminder, and the Friday 4 PM Weekend Drop alert.
--   * local_going: one row per person per event. People only ever see their own rows.
--   * local_going_info(ids): how many people are going, plus up to 3 mutual friends who are going.
--   * queue_local_reminders(): 8-11 AM Central on the day of the event, one reminder per event.
--   * queue_weekend_drop(): Friday 4-9 PM Central, one alert per person per week.
-- Reminders use the Reminders switch; the Weekend Drop uses the "Deals & events" switch.

create table if not exists public.local_going (
  event_id   bigint not null references public.local_events(id) on delete cascade,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  remind     boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
create index if not exists local_going_user on public.local_going(user_id);

alter table public.local_going enable row level security;
drop policy if exists "see my going" on public.local_going;
drop policy if exists "mark going" on public.local_going;
drop policy if exists "unmark going" on public.local_going;
create policy "see my going" on public.local_going for select using (user_id = auth.uid());
create policy "mark going" on public.local_going for insert with check (
  user_id = auth.uid()
  and not ns_private.is_banned(auth.uid())
  and exists(select 1 from public.local_events e where e.id = event_id and coalesce(e.ends_at, e.starts_at) > now())
  and (select count(*) from public.local_going g where g.user_id = auth.uid() and g.created_at > now() - interval '1 day') < 60
);
create policy "unmark going" on public.local_going for delete using (user_id = auth.uid());
revoke all on public.local_going from anon;
grant select, insert, delete on public.local_going to authenticated;

-- counts for everyone; friend names only for signed-in people, mutual follows, nobody blocked or banned
create or replace function public.local_going_info(p_ids bigint[]) returns table(event_id bigint, going int, friends json)
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if p_ids is null or cardinality(p_ids) = 0 then return; end if;
  if cardinality(p_ids) > 300 then p_ids := p_ids[1:300]; end if;
  return query
    select e.id,
           (select count(*)::int from local_going g where g.event_id = e.id and not ns_private.is_banned(g.user_id)),
           coalesce((select json_agg(json_build_object('id', f.user_id, 'name', f.name, 'avatar_url', f.avatar_url))
                       from (select g.user_id, p.name, p.avatar_url
                               from local_going g join profiles p on p.id = g.user_id
                              where me is not null and g.event_id = e.id and g.user_id <> me
                                and exists(select 1 from follows a where a.follower = me and a.followee = g.user_id)
                                and exists(select 1 from follows b where b.follower = g.user_id and b.followee = me)
                                and not ns_private.is_blocked(me, g.user_id)
                                and not ns_private.is_banned(g.user_id)
                              order by g.created_at desc limit 3) f), '[]'::json)
      from local_events e
     where e.id = any(p_ids) and coalesce(e.ends_at, e.starts_at) > now() - interval '6 hours';
end $$;
revoke execute on function public.local_going_info(bigint[]) from public;
grant execute on function public.local_going_info(bigint[]) to anon, authenticated;

-- ---------- morning-of reminder ----------
create or replace function public.queue_local_reminders(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare lt timestamp := p_now at time zone 'America/Chicago'; d date := lt::date; r record; sent int := 0;
begin
  if extract(hour from lt) < 8 or extract(hour from lt) >= 11 then return 0; end if;
  for r in select g.user_id, e.id, e.title, e.starts_at, e.place
             from local_going g join local_events e on e.id = g.event_id
            where g.remind and (e.starts_at at time zone 'America/Chicago')::date = d and e.starts_at > p_now
              and not ns_private.is_banned(g.user_id)
              and not exists(select 1 from ns_local_log l where l.user_id = g.user_id and l.day = d and l.kind = 'lr:'||e.id)
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.user_id, d, 'lr:'||r.id) on conflict do nothing;
    perform ns_notify(r.user_id, 'reminder', 'Today: '||r.title,
                      to_char(r.starts_at at time zone 'America/Chicago', 'FMHH12:MI AM')||coalesce(' at '||r.place, '')||'. Tap for directions.',
                      '?open=local:'||r.id, null, 'lr:'||r.id);
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.queue_local_reminders(timestamptz) from public, anon, authenticated;

-- ---------- Weekend Drop: Friday 4 PM ----------
create or replace function public.queue_weekend_drop(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare lt timestamp := p_now at time zone 'America/Chicago'; d date := lt::date; r record; sent int := 0;
begin
  if extract(isodow from lt) <> 5 or extract(hour from lt) < 16 or extract(hour from lt) >= 21 then return 0; end if;
  for r in select p.id from profiles p
            where not ns_private.is_banned(p.id)
              and not exists(select 1 from ns_local_log l where l.user_id = p.id and l.day = d and l.kind = 'drop')
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.id, d, 'drop') on conflict do nothing;
    perform ns_notify(r.id, 'local', 'Your Weekend Drop is here',
                      '3 picks for this weekend, picked for you. Tap to see them.',
                      '?open=drop', null, 'wd:'||d);
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.queue_weekend_drop(timestamptz) from public, anon, authenticated;

do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-drop','*/10 * * * *','select public.queue_weekend_drop();')$j$;
    execute $j$select cron.schedule('ns-local-remind','*/10 * * * *','select public.queue_local_reminders();')$j$;
  end if;
end $$;
