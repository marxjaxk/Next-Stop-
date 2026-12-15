-- "Tonight" posts from approved businesses: tonight's special, who's playing, cover charge, start time.
-- One post per business per day, up to two weeks ahead. Plans show the post for the place and night you picked.

create table if not exists public.biz_tonight (
  id          bigint generated always as identity primary key,
  business_id uuid not null references public.businesses(id) on delete cascade,
  day         date not null,
  special     text check (special   is null or char_length(special)   <= 200),
  performer   text check (performer is null or char_length(performer) <= 100),
  cover       text check (cover     is null or char_length(cover)     <= 60),
  start_time  text check (start_time is null or char_length(start_time) <= 30),
  place       text check (place     is null or char_length(place)     <= 120),
  created_at  timestamptz not null default now(),
  unique (business_id, day)
);
alter table public.biz_tonight enable row level security;
drop policy if exists "see tonight" on public.biz_tonight;
create policy "see tonight" on public.biz_tonight for select
  using (public.biz_ok(business_id) and day >= ((now() at time zone 'America/Chicago')::date - 1));
revoke all on public.biz_tonight from public, anon, authenticated;
grant select on public.biz_tonight to anon, authenticated;     -- writes only through the functions below

-- what's posted for a date range, with the business name (approved, non-suspended businesses only)
create or replace function public.tonight_list(p_from date, p_to date)
returns table(id bigint, business_id uuid, biz_name text, day date, special text, performer text, cover text, start_time text, place text)
language sql stable security definer set search_path = public as $$
  select t.id, t.business_id, b.name, t.day, t.special, t.performer, t.cover, t.start_time, t.place
    from biz_tonight t join businesses b on b.id = t.business_id
   where biz_ok(t.business_id)
     and t.day between greatest(p_from, (now() at time zone 'America/Chicago')::date - 1) and least(p_to, p_from + 31)
   order by t.day, b.name
   limit 300
$$;

-- post or update a business's night
create or replace function public.biz_tonight_save(p_business uuid, p_day date, p_special text default null,
  p_performer text default null, p_cover text default null, p_time text default null, p_place text default null)
returns bigint
language plpgsql security definer set search_path = public as $$
declare b businesses; me uuid := auth.uid(); today date := (now() at time zone 'America/Chicago')::date; v_id bigint;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into b from businesses where businesses.id = p_business;
  if b.id is null or b.owner is distinct from me then raise exception 'Only the business owner can do that' using errcode='P0001'; end if;
  if not b.verified then raise exception 'Your business isn''t approved yet' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  if p_day is null or p_day < today or p_day > today + 14 then raise exception 'Pick a day in the next two weeks' using errcode='P0001'; end if;
  p_special := nullif(left(btrim(coalesce(p_special,'')),200),''); p_performer := nullif(left(btrim(coalesce(p_performer,'')),100),'');
  p_cover := nullif(left(btrim(coalesce(p_cover,'')),60),''); p_time := nullif(left(btrim(coalesce(p_time,'')),30),'');
  p_place := nullif(left(btrim(coalesce(p_place,'')),120),'');
  if p_special is null and p_performer is null then raise exception 'Add a special or who''s playing' using errcode='P0001'; end if;
  if (select count(*) from biz_tonight where business_id = b.id and day >= today) >= 14 and not exists(select 1 from biz_tonight where business_id = b.id and day = p_day) then
    raise exception 'You can post up to 14 nights ahead' using errcode='P0001'; end if;
  insert into biz_tonight(business_id, day, special, performer, cover, start_time, place)
  values (b.id, p_day, p_special, p_performer, p_cover, p_time, p_place)
  on conflict (business_id, day) do update set special = excluded.special, performer = excluded.performer,
     cover = excluded.cover, start_time = excluded.start_time, place = excluded.place, created_at = now()
  returning id into v_id;
  return v_id;
end $$;

create or replace function public.biz_tonight_delete(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from biz_tonight t using businesses b
   where t.id = p_id and b.id = t.business_id and b.owner = auth.uid();
  if not found then raise exception 'Only the business owner can do that' using errcode='P0001'; end if;
end $$;

revoke execute on function public.biz_tonight_save(uuid,date,text,text,text,text,text), public.biz_tonight_delete(bigint) from public, anon;
grant execute on function public.biz_tonight_save(uuid,date,text,text,text,text,text), public.biz_tonight_delete(bigint) to authenticated;
revoke execute on function public.tonight_list(date,date) from public;
grant execute on function public.tonight_list(date,date) to anon, authenticated;
