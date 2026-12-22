-- One-time push: "Christmas week" events nudge, Wednesday Dec 23 2026 from 5:30 PM Central.
-- Runs from the existing 10-minute cron, sends once per person, only to people with local alerts on (ns_notify 'local').
create or replace function public.queue_xmas_push(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare lt timestamp := p_now at time zone 'America/Chicago'; d date := lt::date; r record; sent int := 0;
begin
  if lt >= timestamp '2026-12-24 00:00' and p_now > now() - interval '1 minute' then   -- done: remove the job
    begin perform cron.unschedule('ns-xmas26'); exception when others then null; end;
    return 0;
  end if;
  if lt < timestamp '2026-12-23 17:30' or lt >= timestamp '2026-12-23 21:00' then return 0; end if;
  for r in select p.id from profiles p
            where not ns_private.is_banned(p.id)
              and not exists(select 1 from ns_local_log l where l.user_id = p.id and l.day = d and l.kind = 'xmas26')
            limit 2000 loop
    insert into ns_local_log(user_id, day, kind) values (r.id, d, 'xmas26') on conflict do nothing;
    perform ns_notify(r.id, 'local', 'Christmas week near you',
                      'Everyone''s home for the holidays. Here''s where to take them.',
                      '?open=tab:events', null, 'xmas26');
    sent := sent + 1;
  end loop;
  return sent;
end $$;
revoke execute on function public.queue_xmas_push(timestamptz) from public, anon, authenticated;

do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-xmas26','*/10 * * * *','select public.queue_xmas_push();')$j$;
  end if;
end $$;
