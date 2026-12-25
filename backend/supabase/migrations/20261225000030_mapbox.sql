-- Mapbox map style for the in-app map.
-- The admin pastes a Mapbox PUBLIC token (pk.…) in the dashboard. Public tokens are made to sit in web
-- pages (Mapbox limits them to the app's own web address), so the app may read it back. Secret tokens
-- (sk.…) are refused so one never ends up in the app.

create or replace function public.admin_set_map_token(p_token text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  p_token := btrim(coalesce(p_token,''));
  if p_token = '' then
    delete from ns_config where key = 'map_token';
    return;
  end if;
  if p_token like 'sk.%' then
    raise exception 'That''s a secret token. Use your default public token, the one that starts with pk.' using errcode='P0001';
  end if;
  if p_token !~ '^pk\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{10,}$' or length(p_token) > 400 then
    raise exception 'That doesn''t look like a Mapbox public token (it starts with pk.)' using errcode='P0001';
  end if;
  insert into ns_config(key, value) values ('map_token', p_token) on conflict (key) do update set value = excluded.value;
end $$;

-- What the app reads: the public token, or null when there is none (the app then keeps the plain map).
create or replace function public.map_token() returns text
language sql stable security definer set search_path = public as $$
  select value from ns_config where key = 'map_token' and value like 'pk.%'
$$;

revoke execute on function public.admin_set_map_token(text) from public, anon;
grant execute on function public.admin_set_map_token(text) to authenticated;
revoke execute on function public.map_token() from public;
grant execute on function public.map_token() to anon, authenticated;
