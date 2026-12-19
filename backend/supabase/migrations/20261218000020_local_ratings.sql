-- Ratings after Around town events.
--   * People who said "I'm going" can rate the event (1-5 stars, would go again) from 1 hour after it starts until 4 days later.
--   * my_rate_queue(): the events waiting for my rating.
--   * local_rating_summary(ids): for each event, the rating of that same event at the same venue across all its dates,
--     shown only once at least 3 people have rated it.
--   * admin_ratings(): top-rated events and venues for the admin dashboard.

create table if not exists public.local_ratings (
  event_id   bigint not null,
  user_id    uuid not null default auth.uid() references auth.users(id) on delete cascade,
  stars      smallint not null check (stars between 1 and 5),
  again      boolean,
  title_key  text not null,
  place_key  text not null default '',
  title      text not null,
  place      text,
  created_at timestamptz not null default now(),
  primary key (event_id, user_id)
);
create index if not exists local_ratings_key on public.local_ratings(title_key, place_key);
alter table public.local_ratings enable row level security;
drop policy if exists "see my ratings" on public.local_ratings;
create policy "see my ratings" on public.local_ratings for select using (user_id = auth.uid());
revoke all on public.local_ratings from anon, authenticated;
grant select on public.local_ratings to authenticated;

create or replace function public.ns_rate_key(t text) returns text
language sql immutable as $$ select trim(regexp_replace(lower(coalesce(t,'')), '[^a-z0-9]+', ' ', 'g')) $$;

-- rating goes through this function so the event's title/venue are copied from the server, not the client
create or replace function public.rate_local_event(p_event bigint, p_stars int, p_again boolean) returns void
language plpgsql security definer set search_path = public as $$
declare me uuid := auth.uid(); e local_events;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Not allowed' using errcode='P0001'; end if;
  if p_stars is null or p_stars < 1 or p_stars > 5 then raise exception 'Pick 1 to 5 stars' using errcode='P0001'; end if;
  select * into e from local_events where id = p_event;
  if not found then raise exception 'That event is gone' using errcode='P0001'; end if;
  if not exists(select 1 from local_going g where g.event_id = p_event and g.user_id = me) then
    raise exception 'Only people who went can rate it' using errcode='P0001'; end if;
  if e.starts_at > now() - interval '1 hour' or e.starts_at < now() - interval '4 days' then
    raise exception 'Ratings open after the event' using errcode='P0001'; end if;
  insert into local_ratings(event_id, user_id, stars, again, title_key, place_key, title, place)
  values (p_event, me, p_stars, p_again, ns_rate_key(e.title), ns_rate_key(e.place), e.title, e.place)
  on conflict (event_id, user_id) do update set stars = excluded.stars, again = excluded.again, created_at = now();
end $$;
revoke execute on function public.rate_local_event(bigint,int,boolean) from public, anon;
grant execute on function public.rate_local_event(bigint,int,boolean) to authenticated;

-- events I said I'd go to, that have happened, that I haven't rated or skipped
create table if not exists public.local_rate_skip (
  event_id bigint not null,
  user_id  uuid not null default auth.uid() references auth.users(id) on delete cascade,
  primary key (event_id, user_id)
);
alter table public.local_rate_skip enable row level security;
drop policy if exists "my skips" on public.local_rate_skip;
drop policy if exists "add my skip" on public.local_rate_skip;
create policy "my skips" on public.local_rate_skip for select using (user_id = auth.uid());
create policy "add my skip" on public.local_rate_skip for insert with check (user_id = auth.uid());
revoke all on public.local_rate_skip from anon;
grant select, insert on public.local_rate_skip to authenticated;

create or replace function public.my_rate_queue() returns table(event_id bigint, title text, place text, starts_at timestamptz)
language plpgsql stable security definer set search_path = public as $$
declare me uuid := auth.uid();
begin
  if me is null then return; end if;
  return query
    select e.id, e.title, e.place, e.starts_at
      from local_going g join local_events e on e.id = g.event_id
     where g.user_id = me
       and e.starts_at <= now() - interval '1 hour' and e.starts_at >= now() - interval '4 days'
       and not exists(select 1 from local_ratings r where r.event_id = e.id and r.user_id = me)
       and not exists(select 1 from local_rate_skip k where k.event_id = e.id and k.user_id = me)
     order by e.starts_at desc limit 3;
end $$;
revoke execute on function public.my_rate_queue() from public, anon;
grant execute on function public.my_rate_queue() to authenticated;

create or replace function public.local_rating_summary(p_ids bigint[]) returns table(event_id bigint, avg_stars numeric, n int, again_pct int)
language plpgsql stable security definer set search_path = public as $$
begin
  if p_ids is null or cardinality(p_ids) = 0 then return; end if;
  if cardinality(p_ids) > 300 then p_ids := p_ids[1:300]; end if;
  -- one vote per person: average each person's ratings for this event+venue first, then average the people
  return query
    with per as (
      select e.id as eid, r.user_id, avg(r.stars) as s, bool_or(r.again) filter (where r.again is not null) as ag
        from local_events e
        join local_ratings r on r.title_key = ns_rate_key(e.title) and r.place_key = ns_rate_key(e.place)
       where e.id = any(p_ids) and not ns_private.is_banned(r.user_id)
       group by e.id, r.user_id)
    select eid, round(avg(s)::numeric, 1), count(*)::int,
           case when count(ag) > 0 then round(100.0 * count(*) filter (where ag) / count(ag))::int end
      from per group by eid having count(*) >= 3;
end $$;
revoke execute on function public.local_rating_summary(bigint[]) from public;
grant execute on function public.local_rating_summary(bigint[]) to anon, authenticated;

create or replace function public.admin_ratings() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return json_build_object(
    'total', (select count(*) from local_ratings),
    'events', coalesce((select json_agg(t) from (
        select max(title) as title, max(place) as place, round(avg(s)::numeric,1) as avg, count(*) as n,
               round(100.0 * count(*) filter (where ag) / nullif(count(ag),0)) as again_pct
          from (select title_key, place_key, user_id, max(title) as title, max(place) as place, avg(stars) as s,
                       bool_or(again) filter (where again is not null) as ag
                  from local_ratings group by title_key, place_key, user_id) p
         group by title_key, place_key having count(*) >= 2
         order by avg(s) desc, count(*) desc limit 15) t), '[]'::json),
    'venues', coalesce((select json_agg(t) from (
        select max(place) as place, round(avg(s)::numeric,1) as avg, count(*) as n
          from (select place_key, user_id, max(place) as place, avg(stars) as s from local_ratings where place_key <> '' group by place_key, user_id) p
         group by place_key having count(*) >= 3
         order by avg(s) desc, count(*) desc limit 10) t), '[]'::json)
  );
end $$;
revoke execute on function public.admin_ratings() from public, anon;
grant execute on function public.admin_ratings() to authenticated;
