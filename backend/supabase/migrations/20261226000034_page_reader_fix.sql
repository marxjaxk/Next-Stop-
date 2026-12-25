-- Page reader: pages with more than one <script> lost everything between the first and the last one.
-- In Postgres the first repeat in a pattern decides whether the whole match is short or long, so [^>]* made ".*?" long.
create or replace function public.ns_page_read(p_html text, p_day date, p_title text, out o_start timestamptz, out o_end timestamptz, out o_status text, out o_sched boolean)
language plpgsql stable set search_path = public as $$
declare blk text; j jsonb; e jsonb; sd text; ls timestamptz; le timestamptz; t text; m text[]; pat text; a time; b time; seen time; seen_b time; amb boolean := false; nt text; nn text; cnt int := 0; live int := 0; rest text; ht text; i int; k int; dpat text; pre text; post text; ok boolean; good boolean := false;
begin
  if p_html is null or p_day is null then return; end if;
  p_html := left(p_html, 1500000);
  -- not things the site hid or crossed out
  p_html := regexp_replace(p_html, '<!--.*?-->', ' ', 'g');
  p_html := regexp_replace(p_html, '<template[^>]*?>.*?</template>', ' ', 'gi');
  p_html := regexp_replace(p_html, '<(?:s|del|strike)(?:\s[^>]*?)??>.*?</(?:s|del|strike)>', ' ', 'gi');
  nt := lower(regexp_replace(coalesce(ns_unescape(p_title),''), '[^A-Za-z0-9]+', '', 'g'));
  -- 1) event data sites publish for search engines (schema.org)
  for blk in select x[1] from regexp_matches(p_html, '<script[^>]*?application/ld\+json[^>]*>(.*?)</script>', 'gi') as x limit 20 loop
    begin j := btrim(blk)::jsonb; exception when others then continue; end;
    for e in select q from jsonb_path_query(j, '$.** ? (exists (@.startDate))') as q limit 60 loop
      if jsonb_typeof(e) <> 'object' or coalesce(e ->> '@type','') !~ 'Event|Festival' then continue; end if;
      sd := coalesce(e ->> 'startDate','');
      if left(sd, 10) !~ '^\d{4}-\d{2}-\d{2}$' or left(sd, 10) <> p_day::text then continue; end if;
      nn := lower(regexp_replace(coalesce(ns_unescape(regexp_replace(e ->> 'name', '&#?[a-z0-9]+;', '', 'gi')),''), '[^A-Za-z0-9]+', '', 'g'));
      if char_length(nn) < 4 or char_length(nt) < 4 or not (nn = nt or (char_length(p_title) >= 118 and char_length(nt) >= 60 and left(nn, char_length(nt)) = nt)) then continue; end if;   -- same name only (we cut names at 120 letters)
      cnt := cnt + 1;
      if coalesce(e ->> 'eventStatus','') ~* 'Cancel' then o_status := 'cancelled';
      elsif coalesce(e ->> 'eventStatus','') ~* 'Postponed' then o_status := 'postponed';
      else live := live + 1; if coalesce(e ->> 'eventStatus','') ~* 'Scheduled' then o_sched := true; end if; end if;
      begin
        ls := case when sd ~ 'T\d{2}:\d{2}.*(Z|[+-]\d{2}:?\d{2})$' then sd::timestamptz when sd ~ 'T\d{2}:\d{2}' then left(sd, 19)::timestamp at time zone 'America/Chicago' end;
        t := coalesce(e ->> 'endDate','');
        le := case when t ~ 'T\d{2}:\d{2}.*(Z|[+-]\d{2}:?\d{2})$' then t::timestamptz when t ~ 'T\d{2}:\d{2}' then left(t, 19)::timestamp at time zone 'America/Chicago' end;
      exception when others then ls := null; le := null; end;
      if sd ~ '(Z|[+-]00:?00)$' then ls := null; end if;                    -- often a site with its time zone set wrong
      -- midnight means "all day", and the small hours are usually a time zone mistake
      if ls is not null and (ls at time zone 'America/Chicago')::time >= time '06:00' and (ls at time zone 'America/Chicago')::date = p_day then
        if o_start is not null and o_start <> ls then amb := true; end if;
        good := good or coalesce(e ->> 'eventStatus','') !~* 'Cancel|Postponed';
        o_start := ls; o_end := case when le > ls and le < ls + interval '18 hours' then le end;
      end if;
    end loop;
  end loop;
  if live > 0 then o_status := null; end if;                               -- one showing cancelled, another still on
  if amb then o_start := null; o_end := null; return; end if;
  if live > 0 and not good then o_start := null; o_end := null; end if;     -- a cancelled showing's time isn't the live one's
  good := false;
  if o_start is not null then return; end if;
  -- 2) the words on the page: only right under this event's own title, and only "December 31 from 5pm-9pm" style
  t := regexp_replace(p_html, '<script[^>]*?>.*?</script>', ' ', 'gi');
  t := regexp_replace(t, '<style[^>]*?>.*?</style>', ' ', 'gi');
  t := regexp_replace(t, '<noscript[^>]*?>.*?</noscript>', ' ', 'gi');
  t := replace(replace(t, chr(1), ' '), chr(2), ' ');
  t := regexp_replace(t, '<h[1-6](\s[^>]*)?>', chr(1), 'gi'); t := regexp_replace(t, '</h[1-6]>', chr(2), 'gi');     -- keep track of headings
  t := regexp_replace(t, '<[^>]*>', ' ', 'g');
  t := replace(replace(replace(replace(replace(t, '&#8211;', '-'), '&ndash;', '-'), '&#8212;', '-'), '&mdash;', '-'), '&nbsp;', ' ');
  t := replace(replace(replace(replace(t, '&#160;', ' '), chr(160), ' '), chr(8211), '-'), chr(8212), '-');
  t := replace(t, '&amp;', '&');
  t := regexp_replace(t, '\s+', ' ', 'g');
  -- the heading that is this event's title
  rest := null; k := 0;
  loop
    i := position(chr(1) in t); k := k + 1; exit when i = 0 or k > 400;
    t := substr(t, i + 1); i := position(chr(2) in t); exit when i = 0;
    ht := lower(regexp_replace(regexp_replace(left(t, least(i - 1, 400)), '&#?[a-z0-9]+;', '', 'gi'), '[^A-Za-z0-9]+', '', 'g'));
    if char_length(nt) >= 4 and (ht = nt or (char_length(p_title) >= 118 and char_length(nt) >= 60 and left(ht, char_length(nt)) = nt)) then rest := substr(t, i + 1, 1500); exit; end if;
  end loop;
  if rest is null then return; end if;
  dpat := '\m(?:' || to_char(p_day,'FMMonth') || '|' || to_char(p_day,'Mon') || ')\.? 0?' || extract(day from p_day)::int || '(?:st|nd|rd|th)?\M';
  -- stop at the next heading that starts something else ("Related Events", another show's name)
  t := chr(2); k := 0;
  loop
    i := position(chr(1) in rest); k := k + 1; if i = 0 or k > 12 then t := t || rest; exit; end if;
    t := t || left(rest, i - 1); rest := substr(rest, i + 1); i := position(chr(2) in rest); if i = 0 then exit; end if;
    ht := btrim(left(rest, i - 1));
    if ht <> '' and regexp_replace(ht, dpat, '', 'i') !~* '^\W*((mon|tues|wednes|thurs|fri|satur|sun)day)?\W*(\d{4})?\W*((from|at)?\W*[\d:]+ ?([ap]\.?m\.?)?( ?- ?[\d:]+ ?[ap]\.?m\.?)?)?\W*$'
       and ht !~* '^\W*(event )?(details?|dates?|times?|when|date (and|&) time|about|overview|description)\W*$' then exit; end if;
    t := t || chr(1) || ht || chr(2); rest := substr(rest, i + 1);
  end loop;
  if t ~* '\m(related|upcoming|other|more|similar) events?\M' then t := regexp_replace(t, '\m(related|upcoming|other|more|similar) events?\M.*$', '', 'i'); end if;
  pat := dpat || '(?:,? ' || extract(year from p_day)::int || ')?(?:,? (?:from|at|starts at|starting at) |, | - | \| )(\d{1,2})(?::(\d{2}))? ?(?:([ap]\.?m)\M\.?)?(?: ?(?:-|to|until|till) ?(\d{1,2})(?::(\d{2}))? ?([ap]\.?m)\M\.?)?';
  k := 1;
  loop
    i := regexp_instr(t, pat, 1, k, 0, 'i'); exit when i = 0 or k > 20;
    m := regexp_match(substr(t, i), '^' || pat, 'i');
    pre := regexp_replace(left(t, i - 1), '^.*[' || chr(1) || chr(2) || ']', '');       -- what comes before it in the same block
    ok := pre ~* '^\W*(when|date|date (and|&) time)?\W*((mon|tues|wednes|thurs|fri|satur|sun)day|mon|tue|wed|thu|fri|sat|sun)?\W*$'
          and (substr(t, i - char_length(pre) - 1, 1) = chr(1) or i = regexp_instr(t, dpat, 1, 1, 0, 'i'));   -- in a heading, or the first date under the title
    post := substr(t, regexp_instr(t, pat, 1, k, 1, 'i'), 45); k := k + 1;
    if m[3] is null and m[6] is null then continue; end if;
    -- door times, or more than one time: leave it alone
    if post ~ '^ ?[:;,(]' or post ~ '^ ?[a-z]' or post ~* '^ ?vip\M' then return; end if;          -- "at 8pm: Balloon Drop", "at 5pm for members"
    if post ~* '\m(doors?|deadline|regist\w*|closes?|check-?in)\M' or post ~* '^ ?(&|,|/|\||\+|and|or|then) ?\d{1,2}(:\d{2})? ?[ap]\.?m' then return; end if;
    a := ns_clock(m[1], m[2], coalesce(m[3], m[6])); b := case when m[4] is not null then ns_clock(m[4], m[5], m[6]) end;
    -- "11 - 2pm": the first one is the morning
    if m[3] is null and b is not null and a > b then a := a - interval '12 hours'; end if;
    if a is null or a < time '06:00' then continue; end if;
    if seen is not null and seen <> a then return; end if;                 -- two different times for the same day: don't guess
    seen := a; seen_b := coalesce(b, seen_b); good := good or ok;
  end loop;
  if not good then return; end if;
  if seen is not null then
    o_start := (p_day + seen) at time zone 'America/Chicago';
    if seen_b is not null then
      o_end := (p_day + seen_b) at time zone 'America/Chicago';
      if o_end <= o_start then o_end := o_end + interval '1 day'; end if;
      if o_end > o_start + interval '18 hours' then o_end := null; end if;
    end if;
  end if;
end $$;

update public.ns_page_checks c set last_at = null from public.local_events e where e.id = c.event_id and e.time_tba and c.request_id is null;   -- look again
