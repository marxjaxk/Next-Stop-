-- Social profiles: a short bio, a profile photo, and follower / following counts and lists.

-- ---------- bio and photo ----------
alter table public.profiles add column if not exists bio text;
alter table public.profiles drop constraint if exists profiles_bio_ok;
alter table public.profiles add constraint profiles_bio_ok check (bio is null or char_length(bio) <= 160) not valid;
update public.profiles set bio = left(bio, 160) where char_length(bio) > 160;
alter table public.profiles validate constraint profiles_bio_ok;

-- the photo must be a file in the person's own folder of the public "photos" bucket
update public.profiles set avatar_url = null
 where avatar_url is not null
   and not (avatar_url ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$' and split_part(avatar_url,'/',1) = id::text);
alter table public.profiles drop constraint if exists profiles_avatar_ok;
alter table public.profiles add constraint profiles_avatar_ok check (avatar_url is null
  or (avatar_url ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,80}$' and split_part(avatar_url,'/',1) = id::text));

-- the public card now carries the bio too (same safe columns otherwise)
create or replace view public.public_profiles with (security_barrier) as
  select id, name, avatar_url, city, level, bio from public.profiles;
-- read-only: a one-table view can be written through, and this one runs with its owner's rights
revoke insert, update, delete, truncate, trigger, references on public.public_profiles from public, anon, authenticated;
revoke select on public.public_profiles from public, anon;   -- signed-in people only, like production
grant select on public.public_profiles to authenticated;

-- a suspended account can't change its bio either (same rule as name, photo and city)
create or replace function public.profiles_banned_edit() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.id = auth.uid() and ns_private.is_banned(new.id)
     and (new.name is distinct from old.name or new.avatar_url is distinct from old.avatar_url
          or new.city is distinct from old.city or new.bio is distinct from old.bio) then
    raise exception 'Your account is suspended, so your profile can''t be changed right now.' using errcode='P0001';
  end if;
  return new;
end $$;
revoke execute on function public.profiles_banned_edit() from public, anon, authenticated;

-- ---------- counts for a profile ----------
create or replace function public.profile_stats(p_uid uuid) returns json
language sql stable security definer set search_path = public as $$
  select case when auth.uid() is null or p_uid is null or (p_uid <> auth.uid() and is_blocked(auth.uid(), p_uid))
    then json_build_object('posts',0,'followers',0,'following',0,'you_follow',false,'follows_you',false)
  else json_build_object(
    'posts',      (select count(*) from posts p where p.user_id = p_uid and p.hidden_at is null
                     and (p_uid = auth.uid() or can_see_post(p))),
    'followers',  (select count(*) from follows f join profiles x on x.id = f.follower
                     where f.followee = p_uid and (x.banned_until is null or x.banned_until <= now())),
    'following',  (select count(*) from follows f join profiles x on x.id = f.followee
                     where f.follower = p_uid and (x.banned_until is null or x.banned_until <= now())),
    'you_follow', exists(select 1 from follows where follower = auth.uid() and followee = p_uid),
    'follows_you',exists(select 1 from follows where follower = p_uid and followee = auth.uid()))
  end $$;

-- ---------- my followers / who I follow (only your own lists: other people's would show who their friends are) ----------
create or replace function public.follow_list(p_uid uuid, p_kind text)
returns table(id uuid, name text, avatar_url text, city text, level smallint)
language sql stable security definer set search_path = public as $$
  select x.id, x.name, x.avatar_url, x.city, x.level
    from follows f
    join profiles x on x.id = case when p_kind = 'followers' then f.follower else f.followee end
   where auth.uid() is not null
     and p_kind in ('followers','following')
     and (case when p_kind = 'followers' then f.followee else f.follower end) = p_uid
     and p_uid = auth.uid()
     and (x.id = auth.uid() or not is_blocked(auth.uid(), x.id))
     and (x.banned_until is null or x.banned_until <= now())
   order by f.created_at desc
   limit 200
$$;

revoke execute on function public.profile_stats(uuid), public.follow_list(uuid,text) from public, anon;
grant execute on function public.profile_stats(uuid), public.follow_list(uuid,text) to authenticated;
