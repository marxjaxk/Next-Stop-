-- Approved businesses post their own deals.
--   biz_deal_save()  : create or edit a deal (owner of a verified business only)
--   my_businesses()  : the owner's businesses, deals, codes and claim counts
--   biz_ok()         : a business's deals show only while it is verified and its owner isn't suspended
-- Free plan: 1 live deal. Featured and Challenge sponsor: 5.

alter table public.deals add column if not exists descr text check (descr is null or char_length(descr) <= 300);
alter table public.deals add column if not exists place text check (place is null or char_length(place) <= 120);
alter table public.deals add column if not exists cat text not null default 'social';
alter table public.deals add column if not exists created_at timestamptz not null default now();

-- sample deals loaded with the activity catalog (no business behind them) are switched off
update public.deals set active = false where business_id is null;

-- an approved business keeps its approved name; renames go through us
create or replace function public.businesses_guard() returns trigger
language plpgsql as $$
begin
  if public.ns_role() in ('authenticated','anon') and coalesce(current_setting('ns.trusted', true),'') <> '1'
     and coalesce(current_setting('ns.deleting', true),'') <> '1' then   -- deleting your account lets go of your business
    new.verified := old.verified; new.tier := old.tier; new.owner := old.owner; new.name := old.name;
  end if;
  return new;
end $$;

create or replace function public.biz_ok(p_business uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select p_business is null or exists(select 1 from businesses b where b.id = p_business and b.verified
           and (b.owner is null or not ns_private.is_banned(b.owner)))
$$;
grant execute on function public.biz_ok(uuid) to anon, authenticated;

drop policy if exists "see deals" on public.deals;
create policy "see deals" on public.deals for select
  using (active and public.biz_ok(business_id) and (group_id is null or public.is_member(group_id)));

-- deals from a suspended or unverified business can't be claimed either
create or replace function public.claim_deal(p_deal text) returns text
language plpgsql security definer set search_path = public as $$
declare d deals; uid uuid := auth.uid(); n int; lvl int; c text;
begin
  if uid is null then raise exception 'Sign in to claim deals' using errcode='P0001'; end if;
  select * into d from deals where id=p_deal and active for update;
  if not found or not biz_ok(d.business_id) then raise exception 'That deal is no longer available' using errcode='P0001'; end if;
  if d.ends_at is not null and now() > d.ends_at then raise exception 'That deal has ended' using errcode='P0001'; end if;
  if d.starts_at is not null then
    if now() < d.starts_at - make_interval(hours => d.plus_early_hrs) then
      raise exception 'That deal has not started yet' using errcode='P0001'; end if;
    if now() < d.starts_at and not is_plus(uid) then
      raise exception 'Early access is for Next Stop+' using errcode='P0001'; end if;
  end if;
  if d.plus_only and not is_plus(uid) then raise exception 'This deal is for Next Stop+' using errcode='P0001'; end if;
  if d.group_id is not null and not is_member(d.group_id, uid) then
    raise exception 'This deal is for group members' using errcode='P0001'; end if;
  select level into lvl from profiles where id=uid;
  if coalesce(lvl,1) < d.min_level then
    raise exception 'Reach comfort level % to unlock this', d.min_level using errcode='P0001'; end if;
  if d.once_per_user and exists(select 1 from deal_claims where deal_id=d.id and user_id=uid) then
    select code into c from deal_codes where deal_id=d.id; return c; end if;
  if d.qty is not null then
    select count(*) into n from deal_claims where deal_id=d.id;
    if n >= d.qty then raise exception 'All claimed — check back next week' using errcode='P0001'; end if;
  end if;
  insert into deal_claims(deal_id,user_id) values (d.id, uid);
  select code into c from deal_codes where deal_id=d.id;
  return c;
end $$;

create or replace function public.biz_deal_save(
  p_business uuid, p_deal text, p_title text, p_value text, p_descr text default null,
  p_days smallint[] default '{0,1,2,3,4,5,6}', p_until text default 'close',
  p_from date default null, p_to date default null, p_qty int default null,
  p_code text default null, p_place text default null, p_cat text default 'social', p_active boolean default true
) returns text
language plpgsql security definer set search_path = public as $$
declare b businesses; me uuid := auth.uid(); v_id text := p_deal; live int; cap int;
begin
  if me is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  select * into b from businesses where businesses.id = p_business for update;   -- one save at a time per business
  if b.id is null or b.owner is distinct from me then raise exception 'Only the business owner can do that' using errcode='P0001'; end if;
  if not b.verified then raise exception 'Your business isn''t approved yet' using errcode='P0001'; end if;
  if ns_private.is_banned(me) then raise exception 'Your account is suspended.' using errcode='P0001'; end if;
  p_title := trim(coalesce(p_title,'')); p_value := trim(coalesce(p_value,'')); p_code := upper(trim(coalesce(p_code,'')));
  if char_length(p_title) not between 3 and 80 then raise exception 'Give the deal a short title (3 to 80 characters)' using errcode='P0001'; end if;
  if char_length(p_value) not between 1 and 20 then raise exception 'Say what it''s worth in 20 characters or less, like "$5 off"' using errcode='P0001'; end if;
  if p_code !~ '^[A-Z0-9-]{3,20}$' then raise exception 'The code needs 3 to 20 letters or numbers' using errcode='P0001'; end if;
  if p_days is null or cardinality(p_days) = 0 or exists(select 1 from unnest(p_days) x where x not between 0 and 6) then
    raise exception 'Pick at least one day' using errcode='P0001'; end if;
  if p_from is not null and p_to is not null and p_to < p_from then raise exception 'The end date is before the start date' using errcode='P0001'; end if;
  if p_to is not null and p_to < (now() at time zone 'America/Chicago')::date then raise exception 'The end date has already passed' using errcode='P0001'; end if;
  if p_qty is not null and p_qty not between 1 and 10000 then raise exception 'Limit must be between 1 and 10,000' using errcode='P0001'; end if;
  if p_cat not in ('social','food','active','outdoors','arts','learn','night','chill') then p_cat := 'social'; end if;
  if v_id is not null and not exists(select 1 from deals where deals.id = p_deal and business_id = b.id) then
    raise exception 'Deal not found' using errcode='P0001'; end if;
  if v_id is not null and exists(select 1 from deal_claims where deal_id = v_id)
     and p_code is distinct from (select code from deal_codes where deal_id = v_id) then
    raise exception 'People have already claimed this deal with its code. To use a new code, post a new deal.' using errcode='P0001';
  end if;
  if p_active then
    cap := case when b.tier = 'free' then 1 else 5 end;
    select count(*) into live from deals where business_id = b.id and active and deals.id is distinct from p_deal
       and (ends_at is null or ends_at > now());
    if live >= cap then
      raise exception '%', case when cap = 1 then 'The Free plan has 1 live deal. Pause your other deal first, or ask us about Featured.'
                               else 'You can have 5 live deals at a time. Pause one first.' end using errcode='P0001';
    end if;
  end if;
  if v_id is null then
    v_id := 'b' || ns_token(11);
    insert into deals(id, business_id, biz_name, value, title, descr, days, until_text, starts_at, ends_at, qty, place, cat, active, once_per_user)
    values (v_id, b.id, b.name, p_value, p_title, nullif(trim(p_descr),''), p_days, left(coalesce(nullif(trim(p_until),''),'close'),20),
            (p_from::timestamp at time zone 'America/Chicago'), ((p_to + 1)::timestamp at time zone 'America/Chicago'),
            p_qty, nullif(trim(p_place),''), p_cat, p_active, true);
  else
    update deals set biz_name = b.name, value = p_value, title = p_title, descr = nullif(trim(p_descr),''), days = p_days,
           until_text = left(coalesce(nullif(trim(p_until),''),'close'),20),
           starts_at = (p_from::timestamp at time zone 'America/Chicago'), ends_at = ((p_to + 1)::timestamp at time zone 'America/Chicago'),
           qty = p_qty, place = nullif(trim(p_place),''), cat = p_cat, active = p_active
     where deals.id = p_deal;
  end if;
  insert into deal_codes(deal_id, code) values (v_id, p_code) on conflict (deal_id) do update set code = excluded.code;
  return v_id;
end $$;

create or replace function public.my_businesses() returns json
language sql stable security definer set search_path = public as $$
  select coalesce(json_agg(json_build_object(
    'id', b.id, 'name', b.name, 'tier', b.tier, 'verified', b.verified,
    'deals', coalesce((select json_agg(json_build_object(
        'id', d.id, 'title', d.title, 'value', d.value, 'descr', d.descr, 'days', d.days, 'until', d.until_text,
        'from', (d.starts_at at time zone 'America/Chicago')::date, 'to', ((d.ends_at at time zone 'America/Chicago') - interval '1 day')::date,
        'qty', d.qty, 'place', d.place, 'cat', d.cat, 'active', d.active, 'code', (select code from deal_codes where deal_id = d.id),
        'claims', (select count(*) from deal_claims c where c.deal_id = d.id)) order by d.created_at desc)
      from deals d where d.business_id = b.id), '[]'::json)) order by b.created_at), '[]'::json)
  from businesses b where b.owner = auth.uid()
$$;

revoke execute on function public.biz_deal_save(uuid,text,text,text,text,smallint[],text,date,date,int,text,text,text,boolean), public.my_businesses() from public, anon;
grant execute on function public.biz_deal_save(uuid,text,text,text,text,smallint[],text,date,date,int,text,text,text,boolean), public.my_businesses() to authenticated;

notify pgrst, 'reload schema';
