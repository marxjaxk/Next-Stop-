-- Business applications: the "Apply" form on the For businesses page now reaches the admins.
--   biz_applications : one row per application (applicants see only their own)
--   biz_app_queue()  : admins list applications
--   biz_app_decide() : admins approve (creates a verified business owned by the applicant) or decline
-- Applicants must be signed in. Three applications a day per person at most.

create table if not exists public.biz_applications (
  id          uuid primary key default gen_random_uuid(),
  applicant   uuid not null default auth.uid() references auth.users(id) on delete cascade,
  biz_name    text not null check (char_length(trim(biz_name)) between 2 and 80),
  contact     text not null check (char_length(trim(contact)) between 1 and 60),
  email       text not null check (char_length(email) <= 120 and email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'),
  phone       text check (phone is null or char_length(phone) <= 30),
  kind        text check (kind is null or char_length(kind) <= 40),
  tier        text not null default 'free' check (tier in ('free','featured','sponsor')),
  offer       text check (offer is null or char_length(offer) <= 600),
  status      text not null default 'new' check (status in ('new','approved','declined')),
  note        text check (note is null or char_length(note) <= 300),
  business_id uuid references public.businesses(id) on delete set null,
  created_at  timestamptz not null default now(),
  decided_at  timestamptz
);
create index if not exists biz_applications_status on public.biz_applications(status, created_at desc);
alter table public.biz_applications enable row level security;
drop policy if exists "apply" on public.biz_applications;
drop policy if exists "my applications" on public.biz_applications;
create policy "apply" on public.biz_applications for insert with check (applicant = auth.uid());
create policy "my applications" on public.biz_applications for select using (applicant = auth.uid());
revoke all on public.biz_applications from anon, authenticated;
grant select, insert on public.biz_applications to authenticated;

-- applicants can't approve themselves or flood the inbox
create or replace function public.biz_app_before_insert() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if public.ns_role() in ('authenticated','anon') then
    new.applicant := auth.uid(); new.status := 'new'; new.note := null;
    new.business_id := null; new.decided_at := null; new.created_at := now();
  end if;
  if new.applicant is null then raise exception 'Sign in first' using errcode='P0001'; end if;
  if (select count(*) from biz_applications where applicant = new.applicant and created_at > now() - interval '1 day') >= 3 then
    raise exception 'You''ve already applied today. We''ll be in touch soon.' using errcode='P0001';
  end if;
  new.biz_name := trim(new.biz_name); new.contact := trim(new.contact); new.email := lower(trim(new.email));
  return new;
end $$;
drop trigger if exists biz_app_before_insert on public.biz_applications;
create trigger biz_app_before_insert before insert on public.biz_applications for each row execute function public.biz_app_before_insert();
drop trigger if exists zz_block_banned on public.biz_applications;
create trigger zz_block_banned before insert on public.biz_applications for each row execute function public.block_banned();

-- tell the admins
create or replace function public.biz_app_after_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare a record;
begin
  for a in select user_id from admins loop
    perform ns_notify(a.user_id, 'mod', 'New business application: '||new.biz_name,
      initcap(new.tier)||' plan · '||new.contact, '?open=biz:apps', new.applicant, 'bizapp:'||new.id);
  end loop;
  return null;
end $$;
drop trigger if exists biz_app_after_insert on public.biz_applications;
create trigger biz_app_after_insert after insert on public.biz_applications for each row execute function public.biz_app_after_insert();

-- admins: the list
create or replace function public.biz_app_queue(p_status text default 'new') returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(q) from (
    select b.id, b.biz_name, b.contact, b.email, b.phone, b.kind, b.tier, b.offer, b.status, b.note, b.created_at, b.decided_at,
           b.applicant, ns_name(b.applicant) as applicant_name
      from biz_applications b
     where (p_status = 'new' and b.status = 'new') or (p_status <> 'new' and b.status <> 'new')
     order by b.created_at desc limit 100) q), '[]'::json);
end $$;

-- admins: approve or decline
create or replace function public.biz_app_decide(p_id uuid, p_approve boolean, p_note text default null) returns json
language plpgsql security definer set search_path = public as $$
declare b biz_applications; bid uuid;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  select * into b from biz_applications where id = p_id for update;
  if b.id is null then raise exception 'Application not found' using errcode='P0001'; end if;
  if b.status <> 'new' then raise exception 'Already decided' using errcode='P0001'; end if;
  if p_approve and ns_private.is_banned(b.applicant) then raise exception 'This person is suspended' using errcode='P0001'; end if;
  if p_approve then
    perform set_config('ns.trusted','1',true);
    insert into businesses(owner, name, tier, verified) values (b.applicant, b.biz_name, 'free', true) returning id into bid;
    update profiles set is_business = true where id = b.applicant;
    perform set_config('ns.trusted','',true);
    update biz_applications set status = 'approved', decided_at = now(), business_id = bid, note = left(p_note,300) where id = p_id;
    perform ns_notify(b.applicant, 'social', 'You''re approved: '||b.biz_name,
      'Your business is now on Next Stop. We''ll email '||b.email||' about next steps.', './', auth.uid(), 'bizok:'||p_id);
  else
    update biz_applications set status = 'declined', decided_at = now(), note = left(p_note,300) where id = p_id;
  end if;
  insert into mod_log(admin, action, target_type, target_id, note)
  values (auth.uid(), case when p_approve then 'biz approve' else 'biz decline' end, 'business', p_id::text, left(p_note,300));
  return json_build_object('ok', true, 'business', bid);
end $$;

-- the Plus/business guards let approvals through
create or replace function public.profiles_guard() returns trigger
language plpgsql as $$
begin
  if public.ns_role() in ('authenticated','anon') and coalesce(current_setting('ns.trusted', true),'') <> '1' then
    if tg_op = 'INSERT' then
      new.plus_until := null; new.is_business := false; new.created_at := now();
    else
      new.plus_until := old.plus_until; new.is_business := old.is_business; new.created_at := old.created_at;
    end if;
  end if;
  return new;
end $$;


revoke execute on function public.biz_app_before_insert(), public.biz_app_after_insert() from public, anon, authenticated;
revoke execute on function public.biz_app_queue(text), public.biz_app_decide(uuid,boolean,text) from public, anon;
grant execute on function public.biz_app_queue(text), public.biz_app_decide(uuid,boolean,text) to authenticated;

notify pgrst, 'reload schema';
