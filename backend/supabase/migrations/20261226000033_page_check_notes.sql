-- See what the page reader found, from the dashboard; and don't count a security check or an empty answer as "checked".
-- calendars also write quotes and dashes as number codes (&#8217;)
create or replace function public.ns_unescape(t text) returns text
language sql immutable set search_path = public as $$
  select nullif(btrim(regexp_replace(replace(replace(replace(replace(replace(replace(
    replace(replace(replace(replace(replace(replace(replace(replace(replace(coalesce(t,''),
    '&#8217;','’'),'&#8216;','‘'),'&#8220;','“'),'&#8221;','”'),'&#8211;','–'),'&#8212;','—'),'&#8230;','…'),'&#038;','&'),'&nbsp;',' '),
    '&lt;','<'),'&gt;','>'),'&quot;','"'),'&#39;',''''),'&apos;',''''),'&amp;','&'), '\s+', ' ', 'g')), '')
$$;

create or replace function public.ns_page_apply(p_event bigint, p_html text) returns text
language plpgsql security definer set search_path = public as $$
declare e local_events; r record; res text := 'no time on page'; seen boolean;
begin
  select * into e from local_events where id = p_event;
  if e.id is null then return null; end if;
  -- a security check or an empty page isn't the event page: don't say we checked
  seen := position(lower(regexp_replace(ns_unescape(e.title), '[^A-Za-z0-9]+', '', 'g')) in lower(regexp_replace(regexp_replace(left(coalesce(p_html,''), 1500000), '&#?[a-z0-9]+;', '', 'gi'), '[^A-Za-z0-9]+', '', 'g'))) > 0;
  if not seen then      -- the name may have formatting inside it
    seen := position(lower(regexp_replace(ns_unescape(e.title), '[^A-Za-z0-9]+', '', 'g')) in lower(regexp_replace(regexp_replace(regexp_replace(left(coalesce(p_html,''), 1500000), '<[^>]*>', '', 'g'), '&#?[a-z0-9]+;', '', 'gi'), '[^A-Za-z0-9]+', '', 'g'))) > 0;
  end if;
  if not seen then return 'event name not on the page we got (' || char_length(coalesce(p_html,'')) || ' letters)'; end if;
  select * into r from ns_page_read(p_html, (e.starts_at at time zone 'America/Chicago')::date, e.title);
  begin
    if r.o_start is not null and e.time_src is distinct from 'admin' and (e.time_tba or e.time_src = 'page') then
      update local_events set starts_at = r.o_start, ends_at = case when e.ends_at > r.o_start + interval '18 hours' then e.ends_at else r.o_end end, time_tba = false, time_src = 'page' where id = e.id;
      res := 'time found';
    elsif r.o_start is not null then res := case when abs(extract(epoch from r.o_start - e.starts_at)) < 60 then 'time matches' else 'page differs' end; end if;
  exception when unique_violation then res := 'duplicate'; end;
  if e.status_src is distinct from 'admin' then
    if r.o_status is not null then update local_events set status = r.o_status, status_src = 'page' where id = e.id; res := r.o_status;
    elsif r.o_sched and e.status_src = 'page' then update local_events set status = null, status_src = null where id = e.id; end if;
  end if;
  update local_events set checked_at = now() where id = e.id;
  return res;
end $$;

create or replace function public.pages_run() returns int
language plpgsql security definer set search_path = public as $$
declare r record; st int; body text; rid bigint; n int := 0; h text; hh ns_page_hosts; hosts text[] := '{}'; hdr jsonb := '{"User-Agent":"NextStopBot/1.0 (+https://marxjaxk.github.io/Next-Stop-/)"}';
begin
  if not exists(select 1 from pg_extension where extname = 'pg_net') then return 0; end if;
  for r in select * from ns_page_hosts where request_id is not null loop
    st := null; body := null;
    begin execute 'select status_code, content from net._http_response where id = $1' into st, body using r.request_id; exception when others then null; end;
    if st is null and r.asked_at > now() - interval '10 minutes' then continue; end if;
    -- no robots.txt means everything is allowed; an error means stay away until we can read it
    update ns_page_hosts set robots = case when st between 200 and 299 then left(body, 100000) end, ok = coalesce(st between 200 and 299 or st in (404, 410), false),
           fetched_at = now(), request_id = null where host = r.host;
  end loop;
  for r in select * from ns_page_checks where request_id is not null loop
    st := null; body := null;
    begin execute 'select status_code, content from net._http_response where id = $1' into st, body using r.request_id; exception when others then null; end;
    if st is null and r.asked_at > now() - interval '10 minutes' then continue; end if;
    begin
      update ns_page_checks set request_id = null, last_at = now(),
             result = case when st = 200 and octet_length(coalesce(body,'')) < 4000000 then ns_page_apply(r.event_id, body) else 'page answered ' || coalesce(st::text, 'nothing') end
       where event_id = r.event_id;
    exception when others then update ns_page_checks set request_id = null, last_at = now(), result = left('error: ' || sqlerrm, 200) where event_id = r.event_id; end;
    n := n + 1;
  end loop;
  for r in select * from (select distinct on (lower(substring(e.url from '^https://([^/]+)'))) e.id, e.url, e.time_tba, e.starts_at, c.last_at from local_events e join ns_feeds f on f.id = e.feed_id left join ns_page_checks c on c.event_id = e.id
            where f.active and f.kind in ('civic_rss','ics') and e.business_id is null and e.time_src is distinct from 'admin'
              and e.url ~ '^https://([A-Za-z0-9-]+\.)+[A-Za-z]{2,}(/|$)' and e.url !~* '^https://[^/]*\.(local|internal|localhost|lan|test)(/|$)'
              and e.starts_at between now() and now() + interval '60 days' and c.request_id is null
              and (c.last_at is null or c.last_at < now() - case when e.starts_at < now() + interval '36 hours' then interval '6 hours'
                                                                 when e.starts_at < now() + interval '8 days' then interval '1 day' else interval '7 days' end)
            order by lower(substring(e.url from '^https://([^/]+)')), (c.last_at is null and e.time_tba) desc, e.time_tba desc, e.starts_at) z
            order by (select o.opened_at from ns_page_hosts o where o.host = lower(substring(z.url from '^https://([^/]+)'))) nulls first, z.starts_at limit 200 loop
    exit when cardinality(hosts) >= 4;
    h := lower(substring(r.url from '^https://([^/]+)'));
    if h = any(hosts) then continue; end if;
    select * into hh from ns_page_hosts where host = h;
    if hh.request_id is not null then continue; end if;
    hosts := hosts || h;
    update ns_page_hosts set opened_at = now() where host = h;
    if hh.host is null or hh.fetched_at is null or hh.fetched_at < now() - (case when hh.ok then interval '7 days' else interval '1 day' end) then
      execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 15000)' into rid using 'https://' || h || '/robots.txt', hdr;
      insert into ns_page_hosts(host, request_id, asked_at) values (h, rid, now()) on conflict (host) do update set request_id = excluded.request_id, asked_at = now();
    elsif not hh.ok or not ns_robots_ok(hh.robots, coalesce(nullif(substring(r.url from '^https://[^/]+(/.*)$'), ''), '/')) then
      insert into ns_page_checks(event_id, last_at, result) values (r.id, now(), 'site asks bots not to') on conflict (event_id) do update set last_at = now(), result = excluded.result;
    else
      execute 'select net.http_get(url := $1, headers := $2, timeout_milliseconds := 20000)' into rid using r.url, hdr;
      insert into ns_page_checks(event_id, request_id, asked_at) values (r.id, rid, now()) on conflict (event_id) do update set request_id = excluded.request_id, asked_at = now();
    end if;
  end loop;
  return n;
end $$;

create or replace function public.admin_page_checks() returns json
language plpgsql stable security definer set search_path = public as $$
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  return coalesce((select json_agg(x) from (
    select e.id, e.title, e.starts_at, e.time_tba, e.url, c.result, c.last_at, c.request_id is not null as waiting, h.ok as site_ok
      from local_events e join ns_feeds f on f.id = e.feed_id and f.kind in ('civic_rss','ics')
      left join ns_page_checks c on c.event_id = e.id left join ns_page_hosts h on h.host = lower(substring(e.url from '^https://([^/]+)'))
     where e.starts_at > now() and (e.time_tba or c.result is not null) order by e.time_tba desc, e.starts_at limit 60) x), '[]'::json);
end $$;

-- look again at everything that still has no time
create or replace function public.admin_pages_recheck() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if not is_admin() then raise exception 'Admins only' using errcode='P0001'; end if;
  update ns_page_checks c set last_at = null from local_events e where e.id = c.event_id and e.time_tba and c.request_id is null;
  get diagnostics n = row_count;
  update ns_page_hosts set fetched_at = null where not coalesce(ok, false) and request_id is null;
  return n;
end $$;
revoke execute on function public.ns_page_apply(bigint,text), public.pages_run() from public, anon, authenticated;
revoke execute on function public.admin_page_checks(), public.admin_pages_recheck() from public, anon;
grant execute on function public.admin_page_checks(), public.admin_pages_recheck() to authenticated;
update public.ns_page_checks set last_at = null where request_id is null;      -- look again with the clearer notes
