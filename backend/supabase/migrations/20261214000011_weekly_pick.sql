-- Weekly "Your next stop" pick.
-- Every Thursday at 6 PM in each person's own time zone, anyone with notifications on gets one idea for the weekend.
--   Springfield: a real idea from the app, matched to their interests, level and budget, never the same one twice.
--   Other cities: a nudge that opens a fresh pick inside the app (the app knows that city's ideas).
-- People can turn it off under You > Notifications > Weekly pick.

-- ---------- the ideas the server can pick from (copied from the app) ----------
create table if not exists public.ns_ideas (
  id        int primary key,
  title     text not null,
  descr     text not null default '',
  cost      smallint not null default 0,     -- 0 free, 1 under $20, 2 $20-50, 3 more
  level     smallint not null default 1,
  interests text[] not null default '{}',
  excl      text[] not null default '{}',      -- skip for people who said no to these (heights, crowds, alcohol, cold)
  place     text not null default '',
  season_from smallint,                       -- months it makes sense (null = all year)
  season_to   smallint,
  active    boolean not null default true
);
alter table public.ns_ideas add column if not exists excl text[] not null default '{}';
alter table public.ns_ideas add column if not exists season_from smallint;
alter table public.ns_ideas add column if not exists season_to smallint;
alter table public.ns_ideas enable row level security;   -- no policies: server only
revoke all on public.ns_ideas from anon, authenticated;
insert into public.ns_ideas(id,title,descr,cost,level,interests,excl,place) values
  (1,'Ride through Fantastic Caverns','America''s only ride-through cave, tucked right outside Springfield. Go on a weekday when it''s quiet.',2,1,'{outdoors,learning}','{}','Fantastic Caverns'),
  (2,'Eat the original Springfield cashew chicken','Springfield is where cashew chicken was born. Go to the source and order it like it''s 1963.',1,1,'{food}','{}','Leong''s Asian Diner'),
  (3,'Walk First Friday Art Walk','Downtown galleries open up the first Friday of every month. Talk to one artist about their work.',0,2,'{art,social}','{crowds}','Downtown Springfield'),
  (4,'Rent a kayak on Lake Springfield','Paddle out an hour before sunset and just sit out there with no phone.',1,2,'{outdoors,active}','{cold}','Lake Springfield Boathouse'),
  (5,'Bike a stretch of the Frisco Highline','Old railroad turned trail running north toward Bolivar. Ride out until you hit somewhere you''ve never been.',0,2,'{outdoors,active}','{}','Frisco Highline Trail'),
  (6,'Walk Wilson''s Creek Battlefield at golden hour','Do the driving loop, then walk the trail to Bloody Hill and read every marker.',0,1,'{learning,outdoors}','{}','Wilson''s Creek National Battlefield'),
  (7,'Find the Mizumoto Japanese Stroll Garden','A real Japanese garden hiding in Springfield. Feed the koi and slow way down.',1,1,'{outdoors,art}','{}','Mizumoto Japanese Stroll Garden'),
  (8,'Hike Busiek State Forest','Creek crossings, ridges, and real trails 30 minutes south. Wear shoes you can get wet.',0,3,'{outdoors,active}','{cold}','Busiek State Forest'),
  (9,'Catch a Springfield Cardinals game','Pick a player you''ve never heard of and cheer for him like he''s family.',1,1,'{social,active}','{crowds}','Hammons Field'),
  (10,'Take the Askinosie chocolate factory tour','Bean-to-bar chocolate made downtown. Leave with a flavor you''ve never tried.',1,1,'{food,learning}','{}','Askinosie Chocolate'),
  (11,'Spend an afternoon at Wonders of Wildlife','The giant aquarium and wildlife museum next to Bass Pro. Find the shark tunnel.',3,1,'{learning,outdoors}','{}','Wonders of Wildlife'),
  (12,'Go on a Pythian Castle ghost tour','A real castle in Springfield with a history as a WWII POW camp. Go at night.',2,3,'{learning,nightlife}','{}','Pythian Castle'),
  (13,'Get throwed rolls at Lambert''s','Yes, they throw the rolls. Catch one on the first try.',1,1,'{food}','{}','Lambert''s Cafe Ozark'),
  (14,'Explore the Ozark Mill at Finley Farms','Old mill on the Finley River, restaurant, and grounds to walk. Make a whole afternoon out of it.',2,1,'{food,outdoors}','{}','Ozark Mill at Finley Farms'),
  (15,'See a band you''ve never heard of','Pick a local show at a venue you''ve never been to. Stand near the front.',1,2,'{music,nightlife}','{crowds}','live music venue Springfield MO'),
  (16,'Ice skate at Jordan Valley Ice Park','Hold the wall as long as you need, but finish one full lap without it.',1,2,'{active}','{}','Jordan Valley Ice Park'),
  (17,'Do the Farmers Market dinner challenge','Only cook what you buy at the market. No grocery store backup.',1,1,'{food}','{}','Farmers Market of the Ozarks'),
  (18,'Play at the Discovery Center','The science museum isn''t just for kids. Try every hands-on exhibit.',1,1,'{learning}','{}','Discovery Center of Springfield'),
  (19,'Walk C-Street and eat at a spot you''ve never tried','Historic Commercial Street. Rule: you have to try a place you''ve never been to.',1,1,'{food,social}','{}','Commercial Street Springfield MO'),
  (20,'Explore the caves at Sequiota Park','A park with cave mouths and a spring right in the city. Bring a flashlight for the two small caves — most people drive by it for years.',0,1,'{outdoors}','{}','Sequiota Park'),
  (21,'Sunrise at Valley Water Mill','Be at the lake before 7am. Coffee in hand, phone in pocket.',0,2,'{outdoors}','{cold}','Valley Water Mill Park'),
  (22,'See a play at Springfield Little Theatre','Live theater in a 1909 building. Get there early and look at the ceiling.',2,2,'{art,music}','{}','Landers Theatre'),
  (23,'Catch a show at the Gillioz','A restored 1926 theater on Route 66. Go to whatever''s playing that you''d never normally pick.',2,2,'{music,art}','{}','Gillioz Theatre'),
  (24,'Float the James River','Rent a canoe and float a stretch. Pack lunch in a dry bag.',2,3,'{outdoors,active}','{cold}','James River canoe rental'),
  (25,'Day trip to Dogwood Canyon','Tram, bike, or walk a private nature park with waterfalls and bison near Branson.',3,2,'{outdoors}','{}','Dogwood Canyon Nature Park'),
  (26,'Paddleboard Table Rock Lake','Try to stand up the whole time. You will fall in. That''s the point.',2,3,'{outdoors,active}','{cold}','Table Rock Lake paddleboard rental'),
  (27,'Throw axes','Book a lane. Loser buys dessert.',2,2,'{active,social}','{}','axe throwing Springfield MO'),
  (28,'Beat an escape room','Pick the room with the hardest rating. You''ve got 60 minutes.',2,2,'{learning,social}','{}','escape room Springfield MO'),
  (29,'Get on stage at an open mic','One song, one poem, or three minutes of jokes. Sign up before you talk yourself out of it.',0,5,'{music,social}','{crowds}','open mic Springfield MO'),
  (30,'Just go watch an open mic','Watch this time. Clap the loudest for the nervous ones.',0,2,'{music,nightlife}','{}','open mic Springfield MO'),
  (31,'Take a beginner dance class','Salsa, swing, or line dancing. Everyone''s bad together on beginner night.',1,4,'{active,music,social}','{}','beginner dance class Springfield MO'),
  (32,'Try a climbing gym','Rent shoes, take the intro, and top one route before you leave.',2,3,'{active}','{heights}','climbing gym Springfield MO'),
  (33,'Take a pottery wheel class','Your first bowl will be ugly. Keep it anyway.',3,3,'{art,learning}','{}','pottery class Springfield MO'),
  (34,'$10 thrift outfit swap','$10 each to dress the other person. You both wear it to dinner. No vetoes.',1,3,'{social,art}','{}','thrift store Springfield MO'),
  (35,'Volunteer for one shift','Animal shelter, food bank, or a build site. Just show up and help.',0,2,'{social}','{}','volunteer Springfield MO'),
  (36,'Sing one karaoke song','Just one. Pick something the whole room knows.',1,4,'{music,nightlife}','{crowds}','karaoke Springfield MO'),
  (37,'Play bar trivia','Make up a ridiculous team name. Try not to finish last.',0,2,'{learning,nightlife}','{}','trivia night Springfield MO'),
  (38,'Eat dinner alone, no phone','Sit-down restaurant, table for one, no screen.',1,3,'{food}','{}','restaurant Springfield MO'),
  (39,'Ask 3 strangers for their favorite local spot','Then go to the best answer this week.',0,4,'{social}','{}',''),
  (40,'Join a pickup pickleball game','Walk up and ask if they need a fourth.',0,3,'{active,social}','{}','pickleball courts Springfield MO'),
  (41,'Free trial boxing or jiu-jitsu class','Most gyms give the first class free. Go humble.',0,4,'{active}','{}','boxing gym Springfield MO'),
  (42,'Take an improv class','The best comfort-zone workout there is. Say ''yes, and.''',2,5,'{social}','{}','improv class Springfield MO'),
  (43,'Eat a cuisine you''ve never tried','Ethiopian, Peruvian, Burmese — anything you can''t describe. Order what the server says is their favorite.',2,2,'{food}','{}','international restaurant Springfield MO'),
  (44,'International grocery run','Buy 3 things you''ve never seen and try them at home.',1,1,'{food}','{}','international grocery Springfield MO'),
  (45,'Stargaze away from city lights','Drive 30+ minutes out, lay a blanket in the truck bed, and find three constellations.',0,1,'{outdoors,learning}','{cold}',''),
  (46,'Go to the Springfield Art Museum','Free admission. Pick one piece and stare at it for 5 full minutes.',0,1,'{art,learning}','{}','Springfield Art Museum'),
  (47,'Visit Dickerson Park Zoo','Go at opening when the animals are most active. Find your new favorite animal.',1,1,'{outdoors,learning}','{}','Dickerson Park Zoo'),
  (48,'Do Route 66 like a tourist','History Museum on the Square, a photo on the Mother Road, and a frozen custard after.',1,1,'{learning,food}','{}','History Museum on the Square'),
  (49,'Brewery tasting flight','Go to a taproom you''ve never been to and order the flight.',1,1,'{food,nightlife}','{alcohol}','Mother''s Brewing Company'),
  (50,'Camp one night','Tent, fire, hot dogs. One night counts.',1,3,'{outdoors}','{cold}','campground near Springfield MO'),
  (51,'Sign up for a 5K','Walk it, run it, doesn''t matter. Just cross the line.',2,3,'{active}','{crowds}','5K race Springfield MO'),
  (52,'Go ziplining','Clip in and send it. Scream if you need to.',3,4,'{outdoors,active}','{heights}','zipline Branson MO'),
  (53,'Indoor skydiving','Wind tunnel, real flying, no plane. The ultimate shell-breaker.',3,5,'{active}','{heights}','indoor skydiving'),
  (54,'Spin-the-globe dinner','Spin a globe, then cook a dish from wherever you land.',1,1,'{food,learning}','{}',''),
  (55,'Midnight pancakes at a 24-hour diner','Round up the crew and go at midnight.',1,1,'{food,nightlife}','{}','24 hour diner Springfield MO')
on conflict (id) do update set title=excluded.title, descr=excluded.descr, cost=excluded.cost,
  level=excluded.level, interests=excluded.interests, excl=excluded.excl, place=excluded.place;
update public.ns_ideas set season_from = v.f, season_to = v.t
  from (values (4,4,10),(7,4,10),(9,4,9),(24,5,9),(26,5,9),(50,4,10)) v(id,f,t) where ns_ideas.id = v.id;   -- water and camping: warm months only

-- ---------- what was sent (people can clear their inbox, so this is kept separately) ----------
create table if not exists public.ns_weekly_log (
  user_id uuid not null references auth.users(id) on delete cascade,
  week    text not null,              -- e.g. 2026-51
  idea_id int,
  sent_at timestamptz not null default now(),
  primary key (user_id, week)
);
alter table public.ns_weekly_log enable row level security;   -- no policies: server only
revoke all on public.ns_weekly_log from anon, authenticated;

-- ---------- a switch for it ----------
alter table public.push_prefs add column if not exists weekly boolean not null default true;

alter table public.notifications drop constraint if exists notifications_kind_check;
alter table public.notifications add constraint notifications_kind_check check (kind in ('reminder','social','group','mod','weekly'));

create or replace function public.ns_notify(p_user uuid, p_kind text, p_title text, p_body text, p_url text, p_actor uuid, p_ref text) returns void
language plpgsql security definer set search_path = public as $$
declare pr push_prefs; allow boolean;
begin
  if p_user is null or p_user = p_actor then return; end if;
  if p_kind <> 'mod' and p_actor is not null and is_blocked(p_user, p_actor) then return; end if;
  select * into pr from push_prefs where user_id = p_user;
  allow := case p_kind when 'reminder' then coalesce(pr.reminders,true)
                       when 'social'   then coalesce(pr.social,true)
                       when 'mod'      then true
                       when 'weekly'   then coalesce(pr.weekly,true)
                       else coalesce(pr.groups,true) end;
  insert into notifications(user_id,kind,title,body,url,actor,ref,push)
  values (p_user,p_kind,left(p_title,120),left(p_body,200),p_url,p_actor,p_ref,allow)
  on conflict (user_id, ref) where ref is not null do nothing;
end $$;

-- ---------- the weekly job ----------
create or replace function public.queue_weekly(p_now timestamptz default now()) returns int
language plpgsql security definer set search_path = public as $$
declare r record; lt timestamp; wk text; idea ns_ideas; n int := 0;
begin
  for r in
    select s.user_id, coalesce(pp.tz,'America/Chicago') as tz, pr.city, pr.interests, pr.level, pr.budgets,
           -- "never suggest" answers and finished ideas live in the app's saved state
           case when jsonb_typeof(us.data->'profile'->'nos') = 'array'
                then array(select jsonb_array_elements_text(us.data->'profile'->'nos')) else '{}'::text[] end as nos,
           case when jsonb_typeof(us.data->'done') = 'array'
                then array(select (e->>'id')::int from jsonb_array_elements(us.data->'done') e
                            where jsonb_typeof(e) = 'object' and (e->>'id') ~ '^[0-9]{1,9}$') else '{}'::int[] end as done
      from (select distinct user_id from push_subs) s
      join profiles pr on pr.id = s.user_id
      left join push_prefs pp on pp.user_id = s.user_id
      left join user_state us on us.user_id = s.user_id
     where coalesce(pp.weekly, true)
       and (pr.banned_until is null or pr.banned_until <= p_now)
  loop
    begin   -- one bad row can't stop everyone else's pick
      lt := p_now at time zone r.tz;
      continue when extract(isodow from lt) <> 4 or extract(hour from lt) <> 18;   -- Thursday, 6 PM their time
      wk := to_char(lt, 'IYYY-IW');
      continue when exists(select 1 from ns_weekly_log where user_id = r.user_id and week = wk);
      idea := null;
      -- the Springfield area, the same towns the app treats as Springfield
      if coalesce(nullif(r.city,''),'Springfield, MO') ~* '(springfield|nixa|ozark|republic|willard|battlefield|strafford|rogersville|branson|hollister|joplin|ash grove|marshfield|bolivar)'
         and coalesce(r.city,'') !~* ',\s*(il|ill|illinois|ma|mass|oh|ohio|or|oregon|va|virginia|tn|ky|nj|vt|pa|ar|arkansas)\M' then
        -- best match first: fits their level and budget, shares an interest; nothing they ruled out, did, or already got
        select i.* into idea from ns_ideas i
         where i.active
           and not (i.excl && r.nos)
           and not (i.id = any(r.done))
           and (i.season_from is null
                or (i.season_from <= i.season_to and extract(month from lt) between i.season_from and i.season_to)
                or (i.season_from >  i.season_to and (extract(month from lt) >= i.season_from or extract(month from lt) <= i.season_to)))
           and not exists(select 1 from ns_weekly_log x where x.user_id = r.user_id and x.idea_id = i.id)
         order by (i.level <= coalesce(r.level,1) + 1) desc,
                  (coalesce(cardinality(r.budgets),0) = 0 or i.cost = any(r.budgets)) desc,
                  (i.interests && coalesce(r.interests,'{}')) desc,
                  random()
         limit 1;
      end if;
      insert into ns_weekly_log(user_id, week, idea_id) values (r.user_id, wk, idea.id);
      if idea.id is not null then
        perform ns_notify(r.user_id, 'weekly', 'Your next stop: '||idea.title, idea.descr, '?open=act:'||idea.id, null, 'wk:'||wk);
      else
        perform ns_notify(r.user_id, 'weekly', 'Your next stop is ready',
          'We picked something new for you to try this weekend. Tap to see it.', '?open=pick:week', null, 'wk:'||wk);
      end if;
      n := n + 1;
    exception when others then
      raise warning 'weekly pick skipped for %: %', r.user_id, sqlerrm;
    end;
  end loop;
  return n;
end $$;
revoke execute on function public.queue_weekly(timestamptz) from public, anon, authenticated;

-- ---------- Supabase only: check every 10 minutes (each person gets it once, at 6 PM their time) ----------
do $$ begin
  if exists(select 1 from pg_extension where extname='pg_cron') then
    execute $j$select cron.schedule('ns-weekly','*/10 * * * *','select public.queue_weekly();')$j$;
  end if;
end $$;
