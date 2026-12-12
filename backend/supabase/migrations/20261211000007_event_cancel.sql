-- When a host cancels (deletes) an event, everyone who RSVP'd gets a notice.
create or replace function public.ntf_event_cancel() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if old.status <> 'approved' or old.starts_at < now() then return old; end if;
  for r in select user_id from rsvps where event_id = old.id and user_id <> old.host loop
    perform ns_notify(r.user_id, 'reminder', 'Canceled: '||old.title,
      ns_name(old.host)||' canceled this event'||coalesce(' at '||old.place,'')||'.', null, null, 'cx:'||old.id);
  end loop;
  return old;
end $$;
drop trigger if exists ntf_event_cancel on public.events;
create trigger ntf_event_cancel before delete on public.events for each row execute function public.ntf_event_cancel();
revoke execute on function public.ntf_event_cancel() from public, anon, authenticated;
