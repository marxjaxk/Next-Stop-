-- 1) Which of my friends are going to upcoming events I can see.
-- 2) An admin dashboard: counts across the app, admins only.

create or replace function public.friends_going() returns table(event_id uuid, user_id uuid, name text, avatar_url text)
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return; end if;
  return query
    select r.event_id, r.user_id, p.name, p.avatar_url
      from rsvps r
      join events e on e.id = r.event_id
      join profiles p on p.id = r.user_id
     where r.user_id <> me
       and e.starts_at > now() - interval '3 hours'
       and e.starts_at < now() + interval '60 days'
       and ns_private.can_see_event(e, me)
       and exists(select 1 from follows a where a.follower = me and a.followee = r.user_id)
       and exists(select 1 from follows b where b.follower = r.user_id and b.followee = me)
       and not ns_private.is_blocked(me, r.user_id)
       and not ns_private.is_banned(r.user_id)
     order by r.created_at desc
     limit 500;
end $$;
revoke execute on function public.friends_going() from public, anon;
grant execute on function public.friends_going() to authenticated;

create or replace function public.admin_stats() returns json
language plpgsql stable security definer set search_path = public as $$
declare wk timestamptz := now() - interval '7 days';
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return json_build_object(
    'users',            (select count(*) from profiles),
    'new_users_7d',     (select count(*) from profiles where created_at > wk),
    'active_7d',        (select count(*) from user_state where updated_at > wk),
    'push_devices',     (select count(*) from push_subs),
    'events_upcoming',  (select count(*) from events where starts_at > now() and not is_plan),
    'plans_upcoming',   (select count(*) from events where starts_at > now() and is_plan),
    'rsvps_7d',         (select count(*) from rsvps where created_at > wk),
    'posts_7d',         (select count(*) from posts where created_at > wk),
    'groups',           (select count(*) from groups),
    'businesses',       (select count(*) from businesses where verified),
    'biz_apps_new',     (select count(*) from biz_applications where status = 'new'),
    'deals_live',       (select count(*) from deals where business_id is not null and active and (ends_at is null or ends_at > now())),
    'claims_7d',        (select count(*) from deal_claims where claimed_at > wk),
    'claims_total',     (select count(*) from deal_claims),
    'tonight_posts_7d', (select count(*) from biz_tonight where created_at > wk),
    'reports_open',     (select count(*) from reports where status = 'open'),
    'banned',           (select count(*) from profiles where banned_until > now()),
    'top_towns',        coalesce((select json_agg(t) from (select coalesce(nullif(city,''),'Unknown') as city, count(*) as n from profiles group by 1 order by 2 desc limit 6) t), '[]'::json),
    'signups_by_day',   coalesce((select json_agg(t order by t.day) from (select (created_at at time zone 'America/Chicago')::date as day, count(*) as n from profiles where created_at > now() - interval '14 days' group by 1) t), '[]'::json)
  );
end $$;
revoke execute on function public.admin_stats() from public, anon;
grant execute on function public.admin_stats() to authenticated;
