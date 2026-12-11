-- Let a signed-in person permanently delete their own account (required by Apple and Google).
-- Groups they lead pass to the longest-standing member; empty groups are removed.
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

revoke all on function public.delete_account() from public, anon;
grant execute on function public.delete_account() to authenticated;
