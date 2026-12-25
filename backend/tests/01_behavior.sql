\set ON_ERROR_STOP 1
-- users: A has Plus, B and C are free
insert into auth.users(id,email,raw_user_meta_data) values
 ('00000000-0000-0000-0000-00000000000a','a@x.com','{"name":"Avery"}'),
 ('00000000-0000-0000-0000-00000000000b','b@x.com','{"name":"Blake"}'),
 ('00000000-0000-0000-0000-00000000000c','c@x.com','{"name":"Casey"}');
update public.profiles set plus_until = now() + interval '30 days' where id='00000000-0000-0000-0000-00000000000a';
insert into public.ns_config(key,value) values ('plus_required','on') on conflict (key) do update set value='on';   -- billing live
insert into public.activities(id,title,cat) values (101,'Throw axes','active');
create table public.t_ids(k text primary key, v uuid);  grant all on public.t_ids to authenticated;

create or replace function public.t_as(u text) returns void language plpgsql as $$
begin
  -- like PostgREST 10+: only request.jwt.claims is set
  perform set_config('request.jwt.claim.sub', '', false);
  perform set_config('request.jwt.claim.role', '', false);
  perform set_config('request.jwt.claims', json_build_object('role','authenticated','sub', case u when 'A' then '00000000-0000-0000-0000-00000000000a'
     when 'B' then '00000000-0000-0000-0000-00000000000b' when 'C' then '00000000-0000-0000-0000-00000000000c' when 'D' then '00000000-0000-0000-0000-00000000000d' when 'E' then '00000000-0000-0000-0000-00000000000e' when 'F' then '00000000-0000-0000-0000-00000000000f' end)::text, false);
end $$;
grant execute on function public.t_as(text) to authenticated;
create or replace function public.t_ok(cond boolean, msg text) returns void language plpgsql as $$
begin if not coalesce(cond,false) then raise exception 'FAIL: %', msg; end if; raise notice 'pass: %', msg; end $$;
grant execute on function public.t_ok(boolean,text) to authenticated;
create or replace function public.t_fails(sql text, msg text) returns void language plpgsql as $$
begin begin execute sql; exception when others then raise notice 'pass: % (%)', msg, sqlerrm; return; end;
  raise exception 'FAIL (should have been blocked): %', msg; end $$;
grant execute on function public.t_fails(text,text) to authenticated;

select public.t_ok((select count(*) from public.profiles)=3, 'profiles auto-created on signup');
set role authenticated;

-- 1. nobody can give themselves Plus
select public.t_as('B');
update public.profiles set plus_until = now() + interval '1 year', name='Blake B' where id=auth.uid();
select public.t_ok((select plus_until is null and name='Blake B' from public.profiles where id=auth.uid()), 'B cannot self-grant Plus but can edit name');
select public.t_ok((select count(*) from public.profiles)=1, 'B sees only own private profile row');
select public.t_ok((select count(*) from public.public_profiles)=3, 'public cards visible');

-- 2. groups
select public.t_fails($$insert into public.groups(name) values ('B group')$$, 'free user cannot create a group');
select public.t_as('A');
with x as (insert into public.groups(name,visibility) values ('417 Newcomers','public') returning id) insert into public.t_ids select 'g1', id from x;
with x as (insert into public.groups(name,visibility) values ('Supper Club','private') returning id) insert into public.t_ids select 'g2', id from x;
select public.t_ok(public.is_leader((select v from public.t_ids where k='g1')), 'A leads g1');
select public.t_as('B');
select public.join_group((select v from public.t_ids where k='g1'));
select public.t_ok(public.is_member((select v from public.t_ids where k='g1')), 'B joined public group');
select public.t_fails($$select public.join_group((select v from public.t_ids where k='g2'))$$, 'B cannot join private group without code');
select public.t_fails($$select * from public.group_secrets$$, 'join codes are not readable');
select public.t_ok((select count(*) from public.groups where id=(select v from public.t_ids where k='g2'))=0, 'private group hidden from non-members');
select public.t_ok(public.group_join_code((select v from public.t_ids where k='g2')) is null, 'non-leader cannot fetch code');
reset role; select set_config('my.code', (select join_code from public.group_secrets limit 1), false); set role authenticated;
select public.t_as('B');
select public.t_ok(public.join_group_with_code(current_setting('my.code')) is not null, 'B joins private group with code');

-- 3. group event proposals need leader approval
with x as (insert into public.events(title,starts_at,group_id,visibility)
  values ('Taco crawl', now()+interval '2 days', (select v from public.t_ids where k='g1'), 'group') returning id) insert into public.t_ids select 'e1', id from x;
select public.t_ok((select status from public.events where id=(select v from public.t_ids where k='e1'))='pending', 'member proposal starts pending');
update public.events set status='approved' where id=(select v from public.t_ids where k='e1');
select public.t_ok((select status from public.events where id=(select v from public.t_ids where k='e1'))='pending', 'proposer cannot self-approve');
select public.t_fails($$select public.review_event((select v from public.t_ids where k='e1'), true)$$, 'non-leader cannot approve');
select public.t_as('C');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e1'))=0, 'outsider cannot see pending group event');
select public.t_fails($$insert into public.events(title,starts_at,group_id,visibility) values ('sneak', now()+interval '1 day', (select v from public.t_ids where k='g1'),'group')$$, 'non-member cannot propose into group');
select public.t_as('A');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e1'))=1, 'leader sees pending proposal');
select public.review_event((select v from public.t_ids where k='e1'), true);
select public.t_ok((select status from public.events where id=(select v from public.t_ids where k='e1'))='approved', 'leader approves');
select public.t_as('C');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e1'))=0, 'approved group event still members-only');
select public.t_as('B');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e1'))=1, 'member sees approved group event');
insert into public.rsvps(event_id) values ((select v from public.t_ids where k='e1'));
select public.t_ok((select count(*) from public.rsvps)=1, 'member can RSVP');

-- 4. private events (Plus) with invites
select public.t_fails($$insert into public.events(title,starts_at,visibility) values ('My secret dinner', now()+interval '3 days','private')$$, 'free user cannot host private event');
select public.t_as('A');
with x as (insert into public.events(title,starts_at,visibility) values ('Friendsgiving', now()+interval '3 days','private') returning id) insert into public.t_ids select 'e2', id from x;
insert into public.event_invites(event_id,user_id) values ((select v from public.t_ids where k='e2'),'00000000-0000-0000-0000-00000000000c');
select public.t_as('B');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e2'))=0, 'uninvited cannot see private event');
select public.t_fails($$insert into public.rsvps(event_id) values ((select v from public.t_ids where k='e2'))$$, 'uninvited cannot RSVP');
select public.t_as('C');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e2'))=1, 'invited guest sees private event');

-- 5. friends-only events need a mutual follow
select public.t_as('A');
with x as (insert into public.events(title,starts_at,visibility) values ('Board game night', now()+interval '4 days','friends') returning id) insert into public.t_ids select 'e3', id from x;
insert into public.follows(follower,followee) values (auth.uid(),'00000000-0000-0000-0000-00000000000b');
select public.t_as('B');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e3'))=0, 'one-way follow is not enough');
insert into public.follows(follower,followee) values (auth.uid(),'00000000-0000-0000-0000-00000000000a');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e3'))=1, 'mutual follow sees friends event');

-- 6. deals: limited quantity, once per user, Plus-only, codes hidden
reset role;
insert into public.deals(id,biz_name,value,title,qty) values ('c1','Brick City Axe','2-for-1','Lanes',1);
insert into public.deal_codes values ('c1','AXE2FOR1');
insert into public.deals(id,biz_name,value,title,plus_only) values ('c9','Summit','$15','Day pass',true);
insert into public.deal_codes values ('c9','SUMMIT15');
insert into public.deals(id,biz_name,value,title,min_level) values ('c8','Lone Pine','$1','Tacos',3);
insert into public.deal_codes values ('c8','TACO1');
set role authenticated;
select public.t_as('B');
select public.t_fails($$select * from public.deal_codes$$, 'codes not readable directly');
select public.t_ok(public.claim_deal('c1')='AXE2FOR1', 'B claims limited deal');
select public.t_ok(public.claim_deal('c1')='AXE2FOR1', 'B re-opening claim gets same code, no double count');
select public.t_ok((select remaining from public.deal_stock where id='c1')=0, 'stock goes to 0');
select public.t_fails($$select public.claim_deal('c9')$$, 'free user blocked from Plus deal');
select public.t_fails($$select public.claim_deal('c8')$$, 'level gate works');
select public.t_as('C');
select public.t_fails($$select public.claim_deal('c1')$$, 'sold out for C');
select public.t_as('A');
select public.t_ok(public.claim_deal('c9')='SUMMIT15', 'Plus user claims Plus deal');

-- 7. posts + blocking
select public.t_as('A');
insert into public.posts(activity_id,note,visibility) values (101,'Hit the bullseye!','friends');
insert into public.posts(activity_id,note,visibility) values (101,'Public one','public');
select public.t_as('B');
select public.t_ok((select count(*) from public.posts)=2, 'friend sees friends + public posts');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts)=1, 'non-friend sees only public post');
insert into public.blocks(blocked) values ('00000000-0000-0000-0000-00000000000a');
select public.t_ok((select count(*) from public.posts)=0, 'blocking hides their posts');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e2'))=0, 'blocking hides their events too');

-- 8. anon (logged out) can browse the catalog and public events only
reset role; set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.activities)=1, 'anon reads catalog');
select public.t_ok((select count(*) from public.events)=0, 'anon sees no group/private/friends events');
reset role;

-- 8b. invite links
set role authenticated;
select public.t_as('B');
select set_config('my.fi', public.create_invite('friend'), false);
select public.t_ok(length(current_setting('my.fi'))=10, 'B gets a friend invite token');
select public.t_ok(public.create_invite('friend')=current_setting('my.fi'), 'same link comes back next time');
select public.t_fails($$select * from public.invite_links$$, 'invite tokens are not readable directly');
select public.t_fails($$select public.create_invite('event',(select v from public.t_ids where k='e3'))$$, 'only the host can share a friends-only event');
select public.t_fails($$select public.create_invite('group',(select v from public.t_ids where k='g2'))$$, 'only the leader can share a private group');
select set_config('my.gi', public.create_invite('group',(select v from public.t_ids where k='g1')), false);
reset role; set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((public.invite_preview(current_setting('my.fi'))->>'from')='Blake B', 'logged-out preview shows who sent it');
select public.t_ok(public.invite_preview('nope') is null, 'unknown link previews as nothing');
select public.t_fails($$select public.accept_invite(current_setting('my.fi'))$$, 'logged-out user cannot accept');
reset role; set role authenticated;
select public.t_as('C');
select public.t_ok((public.accept_invite(current_setting('my.fi'))->>'kind')='friend', 'C accepts B friend link');
select public.t_ok(public.are_friends('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000c'), 'B and C are now friends');
select public.t_ok((public.accept_invite(current_setting('my.gi'))->>'kind')='group', 'C accepts group link');
select public.t_ok(public.is_member((select v from public.t_ids where k='g1')), 'C is in the group');
select public.t_as('A');
select set_config('my.ei', public.create_invite('event',(select v from public.t_ids where k='e2')), false);
select set_config('my.ai', public.create_invite('friend'), false);
select set_config('my.pg', public.create_invite('group',(select v from public.t_ids where k='g2')), false);
select public.t_as('B');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e2'))=0, 'B cannot see private event yet');
select public.accept_invite(current_setting('my.ei'));
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e2'))=1, 'event link lets B see the private event');
insert into public.rsvps(event_id) values ((select v from public.t_ids where k='e2'));
select public.t_ok(true, 'B can RSVP after the link');
select public.t_as('C');
select public.t_fails($$select public.accept_invite(current_setting('my.ai'))$$, 'blocked user cannot use their links');
select public.t_fails($$select public.accept_invite(current_setting('my.pg'))$$, 'blocked user cannot join via their group link');

-- 8c. notifications
set role authenticated;
select public.t_as('B');
with x as (insert into public.posts(activity_id,note,visibility) values (101,'Tried axe throwing','public') returning id) insert into public.t_ids select 'pb', id from x;
select public.t_fails($$insert into public.notifications(user_id,kind,title) values (auth.uid(),'social','fake')$$, 'nobody can write notifications directly');
select public.t_fails($$select public.ns_notify(auth.uid(),'social','x',null,null,null,null)$$, 'ns_notify is server-only');
select public.t_as('C');
insert into public.comments(post_id,body) values ((select v from public.t_ids where k='pb'),'Nice!');
insert into public.post_props(post_id) values ((select v from public.t_ids where k='pb'));
delete from public.follows where follower=auth.uid() and followee='00000000-0000-0000-0000-00000000000b';
insert into public.follows(followee) values ('00000000-0000-0000-0000-00000000000b');
select public.t_ok((select count(*) from public.notifications)=0, 'C cannot see B''s inbox');
select public.t_as('B');
select public.t_ok((select count(*) from public.notifications where title like 'Casey commented%')=1, 'comment notifies the post owner');
select public.t_ok((select count(*) from public.notifications where title like 'Casey gave you props')=1, 'props notify the post owner');
select public.t_ok((select count(*) from public.notifications where title like 'Casey followed you back%')=1, 'follow-back says you are friends');
update public.notifications set read_at=now();
select public.t_ok((select count(*) from public.notifications where read_at is null)=0, 'B can mark inbox read');
select public.t_fails($$update public.notifications set title='hacked'$$, 'B cannot rewrite a notification');
with x as (insert into public.events(title,starts_at,visibility,place) values ('Pickleball meetup', now()+interval '23 hours 30 minutes','anyone','Meador Park') returning id) insert into public.t_ids select 'e5', id from x;
select public.t_as('C');
insert into public.rsvps(event_id) values ((select v from public.t_ids where k='e5'));
insert into public.push_prefs(social) values (false);
select public.t_as('B');
select public.t_ok((select count(*) from public.notifications where title='Casey is going to Pickleball meetup')=1, 'RSVP notifies the host');
with x as (insert into public.events(title,starts_at,group_id,visibility) values ('Bowling night', now()+interval '5 days',(select v from public.t_ids where k='g1'),'group') returning id) insert into public.t_ids select 'e6', id from x;
reset role;
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000a' and title like 'Blake B proposed an event in%' and body like 'Bowling night%')=1, 'group proposal notifies the leader');
select public.queue_reminders(); select public.queue_reminders();
select public.t_ok((select count(*) from public.notifications where title='Tomorrow: Pickleball meetup')=2, 'day-before reminder for guest and host, only once');
select public.t_ok((select body from public.notifications where title='Tomorrow: Pickleball meetup' limit 1) like '%Meador Park', 'reminder says where');
select public.ns_notify('00000000-0000-0000-0000-00000000000c','social','From A',null,null,'00000000-0000-0000-0000-00000000000a',null);
select public.t_ok((select count(*) from public.notifications where title='From A')=0, 'blocked people cannot notify you');
select public.ns_notify('00000000-0000-0000-0000-00000000000c','social','Social ping',null,null,null,'sp1');
select public.t_ok((select push from public.notifications where title='Social ping')=false, 'turning off social pushes keeps it in the inbox only');
set role authenticated;
select public.t_as('C');
select public.save_push_sub('https://fcm.googleapis.com/fcm/send/abc','key','auth','test');
select public.t_ok((select count(*) from public.push_subs)=1, 'C saved a device');
select public.t_fails($$select public.save_push_sub('http://evil','k','a')$$, 'push address must be https');
select public.t_fails($$select public.save_push_sub('https://evil.example/x','k','a')$$, 'push address must be a real push service');
select public.t_as('B');
select public.save_push_sub('https://fcm.googleapis.com/fcm/send/abc','key2','auth2','test');
select public.t_as('C');
select public.t_ok((select count(*) from public.push_subs)=0, 'a shared device moves to whoever signed in last');
reset role;

-- 8d. moderation
reset role;
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-00000000000d','d@x.com','{"name":"Dana"}');
insert into public.admins(user_id) values ('00000000-0000-0000-0000-00000000000d');
set role authenticated;
select public.t_as('C');
insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb'),'Spam');
select public.t_fails($$insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb'),'Spam again')$$, 'one report per person per thing');
select public.t_fails($$select public.mod_queue()$$, 'regular users cannot open the moderation queue');
select public.t_fails($$select public.mod_action('post',(select v::text from public.t_ids where k='pb'),'hide')$$, 'regular users cannot hide things');
select public.t_ok(public.mod_open_count()=0, 'open count is 0 for non-admins');
select public.t_as('D');
select public.t_ok((public.my_status()->>'admin')::boolean, 'D is an admin');
select public.t_ok(json_array_length(public.mod_queue())=1, 'admin sees one reported item');
select public.t_ok((public.mod_queue()->0->'target'->>'text')='Tried axe throwing', 'queue shows what was reported');
select public.t_ok((public.mod_queue()->0->'target'->>'author_name')='Blake B', 'queue shows who posted it');
select public.t_ok((select count(*) from public.notifications where kind='mod')=1, 'admin got an alert');
select public.mod_action('post',(select v::text from public.t_ids where k='pb'),'hide');
select public.t_ok(json_array_length(public.mod_queue())=0, 'handled report leaves the open queue');
select public.t_ok(json_array_length(public.mod_queue('done'))=1, 'and shows under handled');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb'))=0, 'hidden post is gone for others');
select public.t_as('B');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb'))=1, 'author still sees own hidden post');
update public.posts set hidden_at=null, note='Tried axe throwing!' where id=(select v from public.t_ids where k='pb');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb'))=0, 'author cannot unhide by editing');
select public.t_as('D');
select public.mod_action('post',(select v::text from public.t_ids where k='pb'),'unhide');
select public.mod_action('post',(select v::text from public.t_ids where k='pb'),'ban',7,'spam');
select public.t_as('B');
select public.t_ok(public.is_banned(), 'B is suspended');
select public.t_fails($$insert into public.posts(activity_id,note,visibility) values (101,'still here','public')$$, 'suspended user cannot post');
select public.t_fails($$insert into public.comments(post_id,body) values ((select v from public.t_ids where k='pb'),'hi')$$, 'suspended user cannot comment');
update public.profiles set banned_until=null where id=auth.uid();
select public.t_ok(public.is_banned(), 'suspended user cannot lift it themselves');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts where user_id='00000000-0000-0000-0000-00000000000b')=0, 'suspended user''s posts are hidden');
select public.t_as('D');
select public.t_fails($$select public.mod_action('user','00000000-0000-0000-0000-00000000000d','ban')$$, 'admins cannot be suspended here');
select public.mod_action('user','00000000-0000-0000-0000-00000000000b','unban');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb'))=1, 'unsuspend brings their posts back');
select public.t_as('B');
with x as (insert into public.posts(activity_id,note,visibility) values (101,'Back again','public') returning id) insert into public.t_ids select 'pb2', id from x;
select public.t_ok(true, 'B can post again after unsuspend');
reset role; select set_config('request.jwt.claims','',false); update public.profiles set created_at = now() - interval '7 days'; set role authenticated;
select public.t_as('A');
insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb2'),'Inappropriate');
select public.t_as('C');
insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb2'),'Inappropriate');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb2'))=1, 'two reports do not hide it');
select public.t_as('D');
insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb2'),'Harassment');
select public.t_as('C');
select public.t_ok((select count(*) from public.posts where id=(select v from public.t_ids where k='pb2'))=0, 'three different people auto-hide it');
reset role;
select public.t_ok((select count(*) from public.notifications where kind='mod' and title like 'Auto-hidden after 3%')=1, 'admin told about the auto-hide');
select public.t_ok((select count(*) from public.mod_log)>=4, 'every action is logged');

-- 8e. canceling an event
set role authenticated;
select public.t_as('B');
delete from public.events where id=(select v from public.t_ids where k='e5');
select public.t_ok((select count(*) from public.events where id=(select v from public.t_ids where k='e5'))=0, 'host can cancel their event');
select public.t_as('C');
select public.t_ok((select count(*) from public.notifications where title='Canceled: Pickleball meetup')=1, 'guests are told it was canceled');
reset role;

-- 8f. fixes from the security review
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-00000000000e','e@x.com','{"name":"Eli"}');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000d'),('00000000-0000-0000-0000-00000000000d','00000000-0000-0000-0000-00000000000b') on conflict do nothing;
insert into public.blocks(blocker,blocked) values ('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000e') on conflict do nothing;
select public.t_ok(ns_private.are_friends('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000d'), 'setup: B and D are friends');
set role authenticated;
-- permission checks with the modern claims setting
select public.t_as('C');
update public.profiles set plus_until='2099-01-01', is_business=true where id=auth.uid();
select public.t_ok((select plus_until is null and not is_business from public.profiles where id=auth.uid()), 'free user cannot give themselves Plus');
select public.t_fails($$insert into public.groups(name,visibility) values ('Free group','public')$$, 'free user cannot create a group');
with x as (insert into public.events(title,starts_at,host,status) values ('Mine', now()+interval '2 days','00000000-0000-0000-0000-00000000000b','pending') returning id) insert into public.t_ids select 'ec', id from x;
select public.t_ok((select host='00000000-0000-0000-0000-00000000000c' from public.events where id=(select v from public.t_ids where k='ec')), 'events are always hosted by whoever posts them');
update public.profiles set created_at = now() - interval '1 year' where id = auth.uid();
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select created_at > now() - interval '30 days' from public.profiles where id='00000000-0000-0000-0000-00000000000c'), 'people cannot backdate their own account');
update public.ns_config set value='off' where key='plus_required';
set role authenticated; select public.t_as('C');
with x as (insert into public.groups(name,visibility) values ('Free group ok','public') returning id) insert into public.t_ids select 'gfree', id from x;
select public.t_ok(true, 'before billing is live, anyone can start a group');
reset role; update public.ns_config set value='on' where key='plus_required'; set role authenticated; select public.t_as('C');
-- lookups only answer about yourself
select public.t_ok(not public.are_friends('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000d'), 'cannot look up other people''s friendships');
select public.t_ok(not public.is_blocked('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000e'), 'cannot look up who blocked whom');
select public.t_ok(not public.is_admin('00000000-0000-0000-0000-00000000000d'), 'cannot look up who is an admin');
select public.t_ok((select count(*) from public.events e where public.can_see_event(e,'00000000-0000-0000-0000-00000000000b') and e.host='00000000-0000-0000-0000-00000000000b' and e.status='pending')=0 and (select count(*) from public.events e where e.host='00000000-0000-0000-0000-00000000000b' and e.status='pending' and not e.hidden_at is not null)>=0, 'cannot ask what someone else can see');
select public.t_as('B');
select public.t_ok(public.are_friends('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000d'), 'can still check your own friendships');
select public.t_ok(public.is_blocked('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000e'), 'can still check your own blocks');
-- data checks
select public.t_fails($$insert into public.posts(activity_id,rating,visibility) values (101,'<img src=x onerror=alert(1)>','public')$$, 'rating cannot carry code');
select public.t_fails($$insert into public.posts(activity_id,photo_path,visibility) values (101,'x" onerror="alert(1)','public')$$, 'photo path must be a real upload path');
select public.t_fails($$insert into public.events(title,starts_at,cost) values ('Pricey', now()+interval '1 day', 9)$$, 'event cost must be 0 to 3');
-- reports
select public.t_as('C');
insert into public.reports(target_type,target_id,reason,status) values ('user','00000000-0000-0000-0000-00000000000e','Fake','actioned');
reset role;
select public.t_ok((select status from public.reports where reporter='00000000-0000-0000-0000-00000000000c' and target_id='00000000-0000-0000-0000-00000000000e')='open', 'reporters cannot mark their own report handled');
set role authenticated; select public.t_as('C');
select public.t_fails($$insert into public.reports(target_type,target_id,reason) values ('user','junk1','x')$$, 'reports must point at something real');
reset role;
set session_replication_role = replica;
insert into public.reports(reporter,target_type,target_id,reason) select '00000000-0000-0000-0000-00000000000c','post','seed'||g,'x' from generate_series(1,10) g;
set session_replication_role = default;
set role authenticated; select public.t_as('C');
select public.t_fails($$insert into public.reports(target_type,target_id,reason) values ('user','00000000-0000-0000-0000-00000000000b','x')$$, 'reports are rate-limited');
reset role; delete from public.reports where target_id like 'seed%'; set role authenticated;
-- auto-hide: brand-new accounts don't count, admins' posts are never auto-hidden
select public.t_as('B');
with x as (insert into public.posts(activity_id,note,visibility) values (101,'Third post','public') returning id) insert into public.t_ids select 'pb3', id from x;
select public.t_as('D');
with x as (insert into public.posts(activity_id,note,visibility) values (101,'Admin post','public') returning id) insert into public.t_ids select 'pd', id from x;
select public.t_as('A'); insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb3'),'x'),('post',(select v::text from public.t_ids where k='pd'),'x');
select public.t_as('C'); insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb3'),'x'),('post',(select v::text from public.t_ids where k='pd'),'x');
select public.t_as('E'); insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb3'),'x'),('post',(select v::text from public.t_ids where k='pd'),'x');
select public.t_as('B'); insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pd'),'x');
reset role;
select public.t_ok((select hidden_at is null from public.posts where id=(select v from public.t_ids where k='pb3')), 'a brand-new account''s report does not count toward auto-hide');
select public.t_ok((select hidden_at is null from public.posts where id=(select v from public.t_ids where k='pd')), 'an admin''s post is never auto-hidden');
set role authenticated; select public.t_as('D');
insert into public.reports(target_type,target_id,reason) values ('post',(select v::text from public.t_ids where k='pb3'),'x');
reset role;
select public.t_ok((select hidden_why='auto' from public.posts where id=(select v from public.t_ids where k='pb3')), 'three established accounts still auto-hide');
set role authenticated; select public.t_as('D');
select public.mod_action('post',(select v::text from public.t_ids where k='pb3'),'dismiss');
reset role;
select public.t_ok((select hidden_at is null from public.posts where id=(select v from public.t_ids where k='pb3')), 'dismissing the reports un-hides it');
-- suspensions
set session_replication_role = replica;
insert into public.events(id,title,starts_at,host,status) values ('00000000-0000-0000-0000-0000000000f1','Old meetup', now()-interval '5 days','00000000-0000-0000-0000-00000000000b','approved');
set session_replication_role = default;
set role authenticated; select public.t_as('B');
select public.create_invite('friend') as bantok \gset
select public.t_as('D');
select public.mod_action('user','00000000-0000-0000-0000-00000000000b','ban',7,'test');
reset role;
select public.t_ok((select hidden_at is not null from public.events where id='00000000-0000-0000-0000-0000000000f1'), 'a ban hides past events too');
set role authenticated; select public.t_as('B');
select public.t_fails($$update public.events set title='SPAM', starts_at=now()+interval '1 day' where id='00000000-0000-0000-0000-0000000000f1'$$, 'suspended user cannot edit an old event');
select public.t_fails($$update public.posts set note='SPAM' where id=(select v from public.t_ids where k='pb3')$$, 'suspended user cannot edit a post');
select public.t_fails($$update public.profiles set name='Offensive' where id=auth.uid()$$, 'suspended user cannot change their name');
select public.t_fails($$insert into public.reports(target_type,target_id,reason) values ('user','00000000-0000-0000-0000-00000000000c','x')$$, 'suspended user cannot file reports');
select public.t_ok(public.invite_preview(:'bantok') is null, 'a suspended person''s invite links stop working');
select public.t_as('D');
select public.mod_action('user','00000000-0000-0000-0000-00000000000b','unban');
-- invite links
select public.t_as('B');
select public.create_invite('friend') as tok \gset
reset role; update public.invite_links set created_at = now() - interval '31 days' where token = :'tok'; set role authenticated; select public.t_as('C');
select public.t_ok(public.invite_preview(:'tok') is null, 'expired invite links show nothing');
select public.t_fails(format('select public.accept_invite(%L)', :'tok'), 'expired invite links cannot be used');
select public.t_as('B');
select public.t_ok(public.create_invite('friend') <> :'tok', 'an expired link is replaced with a new one');
select public.create_invite('friend') as tok2 \gset
select public.t_ok(public.reset_invite('friend') <> :'tok2', 'reset gives a new link');
select public.t_ok(public.invite_preview(:'tok2') is null, 'the old link stops working after a reset');
-- time zones and reminders
select public.t_as('C');
insert into public.push_prefs(user_id,tz) values (auth.uid(),'Not/AZone') on conflict (user_id) do update set tz=excluded.tz;
select public.t_ok((select tz from public.push_prefs where user_id=auth.uid())='America/Chicago', 'a bad time zone is replaced');
reset role;
select public.t_ok(public.queue_reminders() >= 0, 'reminders still run');
-- businesses
insert into public.businesses(id,owner,name) values ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-00000000000c','Cafe');
set role authenticated; select public.t_as('C');
update public.businesses set name='Cafe Two', verified=true, tier='sponsor' where id='00000000-0000-0000-0000-0000000000b1';
reset role;
select public.t_ok((select name='Cafe' and not verified and tier='free' from public.businesses where id='00000000-0000-0000-0000-0000000000b1'), 'businesses cannot verify or upgrade themselves');
-- anonymous visitors
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok(not public.is_blocked('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000e'), 'logged-out visitors cannot look up blocks');
reset role; select set_config('request.jwt.claims','',false);
delete from public.businesses where id='00000000-0000-0000-0000-0000000000b1';
-- a suspended group leader can still delete their account
insert into public.groups(id,name,leader,visibility) values ('00000000-0000-0000-0000-0000000000e1','Eli''s group','00000000-0000-0000-0000-00000000000e','public');
insert into public.group_members(group_id,user_id) values ('00000000-0000-0000-0000-0000000000e1','00000000-0000-0000-0000-00000000000b');
select set_config('ns.mod','1',false); update public.profiles set banned_until = now() + interval '7 days' where id='00000000-0000-0000-0000-00000000000e'; select set_config('ns.mod','',false);
set role authenticated; select public.t_as('E');
select public.delete_account();
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select leader='00000000-0000-0000-0000-00000000000b' from public.groups where id='00000000-0000-0000-0000-0000000000e1'), 'a suspended leader can delete their account; the group passes on');
delete from public.groups where id='00000000-0000-0000-0000-0000000000e1';

-- 8g. business applications
set role authenticated; select public.t_as('C');
insert into public.biz_applications(biz_name,contact,email,tier,offer,status) values ('Cozy Cafe','Casey','Casey@Example.com','featured','Free cookie for first-timers','approved');
select public.t_ok((select status='new' and email='casey@example.com' from public.biz_applications where applicant=auth.uid()), 'applicants cannot approve themselves');
select public.t_ok((select count(*) from public.biz_applications)=1, 'applicants see their own application');
select public.t_fails($$insert into public.biz_applications(biz_name,contact,email) values ('Xyz Co','Y','not-an-email')$$, 'email must look real');
insert into public.biz_applications(biz_name,contact,email) values ('Two','Casey','c@x.com'),('Three','Casey','c@x.com');
select public.t_fails($$insert into public.biz_applications(biz_name,contact,email) values ('Four','Casey','c@x.com')$$, 'three applications a day at most');
select public.t_fails($$select public.biz_app_queue()$$, 'only admins see applications');
select public.t_as('B');
select public.t_ok((select count(*) from public.biz_applications)=0, 'others cannot see your application');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_fails($$insert into public.biz_applications(biz_name,contact,email) values ('Anon','A','a@x.com')$$, 'logged-out visitors must sign in to apply');
reset role; set role authenticated; select public.t_as('D');
select public.t_ok(json_array_length(public.biz_app_queue())=3, 'admin sees new applications');
select public.biz_app_decide((select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('all')) x where x->>'biz_name'='Cozy Cafe' union all select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('new')) x where x->>'biz_name'='Cozy Cafe' limit 1), true, 'welcome');
select public.biz_app_decide((select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('all')) x where x->>'biz_name'='Two' union all select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('new')) x where x->>'biz_name'='Two' limit 1), false, 'duplicate');
select public.t_fails($$select public.biz_app_decide((select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('all')) x where x->>'biz_name'='Two' union all select (x->>'id')::uuid from json_array_elements(public.biz_app_queue('new')) x where x->>'biz_name'='Two' limit 1), true)$$, 'a decision is final');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select verified and owner='00000000-0000-0000-0000-00000000000c' from public.businesses where name='Cozy Cafe'), 'approving creates a verified business owned by the applicant');
select public.t_ok((select is_business from public.profiles where id='00000000-0000-0000-0000-00000000000c'), 'the applicant is marked as a business');
select public.t_ok((select count(*) from public.notifications where kind='mod' and title like 'New business application%')=3, 'admin is told about each application');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000c' and title like 'You''re approved%')=1, 'applicant is told they''re approved');
delete from public.businesses where name='Cozy Cafe'; delete from public.biz_applications;

-- 8h. business deals
reset role; select set_config('request.jwt.claims','',false);
insert into public.businesses(id,owner,name,tier,verified) values
 ('00000000-0000-0000-0000-0000000000b2','00000000-0000-0000-0000-00000000000c','Casey''s Cafe','free',true),
 ('00000000-0000-0000-0000-0000000000b3','00000000-0000-0000-0000-00000000000b','Unapproved Co','free',false);
set role authenticated; select public.t_as('C');
select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Free cookie with any coffee', 'Free cookie', 'First visit only', '{1,2,3}', '2 PM', null, null, 50, 'cookie1', '123 Main St', 'food', true) as did \gset
select public.t_ok((select title='Free cookie with any coffee' and biz_name='Casey''s Cafe' from public.deals where id=:'did'), 'a verified owner can post a deal');
select public.t_ok((select json_array_length(public.my_businesses()->0->'deals'))=1 and (public.my_businesses()->0->'deals'->0->>'code')='COOKIE1', 'owners see their deals and codes');
select public.t_fails($$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Second deal', '$1 off', null, '{1}', null, null, null, null, 'TWO22', null, 'food', true)$$, 'the Free plan has one live deal');
select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Second deal', '$1 off', null, '{1}', null, null, null, null, 'TWO22', null, 'food', false);
select public.t_ok(true, 'a paused second deal is fine');
select public.t_fails($$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Bad code', '$1 off', null, '{1}', null, null, null, null, '<b>', null, 'food', false)$$, 'codes are letters and numbers only');
select public.t_fails($$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Old', '$1 off', null, '{1}', null, '2020-01-01', '2020-01-02', null, 'OLD123', null, 'food', false)$$, 'deals cannot end in the past');
select public.t_as('B');
select public.t_fails($$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', null, 'Hijack', '$9 off', null, '{1}', null, null, null, null, 'HIJACK', null, 'food', false)$$, 'only the owner can post deals for a business');
select public.t_fails($$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b3', null, 'Early', '$9 off', null, '{1}', null, null, null, null, 'EARLY1', null, 'food', false)$$, 'unapproved businesses cannot post deals');
update public.deals set value='FREE' where id=:'did';
select public.t_ok((select value from public.deals where id=:'did')='Free cookie', 'nobody edits deals directly');
select public.t_fails('select count(*) from public.deal_codes', 'codes stay hidden from customers');
select public.t_ok((select count(*) from public.deals where id=:'did')=1, 'customers see live deals');
select public.t_ok((select count(*) from public.deals where title='Second deal')=0, 'paused deals are hidden');
select public.t_ok(public.claim_deal(:'did')='COOKIE1', 'customers claim a business deal and get its code');
select public.t_as('C');
select public.t_fails(format($q$select public.biz_deal_save('00000000-0000-0000-0000-0000000000b2', %L, 'Free cookie with any coffee', 'Free cookie', null, '{1,2,3}', '2 PM', null, null, 50, 'NEWCODE', null, 'food', true)$q$, :'did'), 'a claimed deal keeps its code');
update public.businesses set name='Next Stop Official' where id='00000000-0000-0000-0000-0000000000b2';
select public.t_ok((select name from public.businesses where id='00000000-0000-0000-0000-0000000000b2')='Casey''s Cafe', 'owners cannot rename an approved business');
select public.t_as('B');
select public.t_as('D');
select public.mod_action('user','00000000-0000-0000-0000-00000000000c','ban',7,'test');
select public.t_as('B');
select public.t_ok((select count(*) from public.deals where id=:'did')=0, 'a suspended owner''s deals disappear');
select public.t_fails(format('select public.claim_deal(%L)', :'did'), 'and cannot be claimed');
select public.t_as('D');
select public.mod_action('user','00000000-0000-0000-0000-00000000000c','unban');
reset role; select set_config('request.jwt.claims','',false);
-- a business owner can still delete their account
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-00000000000f','f@x.com','{"name":"Fran"}');
update public.businesses set owner='00000000-0000-0000-0000-00000000000f' where id='00000000-0000-0000-0000-0000000000b3';
set role authenticated; select public.t_as('F');
select public.delete_account();
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select owner is null from public.businesses where id='00000000-0000-0000-0000-0000000000b3'), 'a business owner can delete their account');
delete from public.deals where business_id in ('00000000-0000-0000-0000-0000000000b2','00000000-0000-0000-0000-0000000000b3');
delete from public.businesses where id in ('00000000-0000-0000-0000-0000000000b2','00000000-0000-0000-0000-0000000000b3');

-- 8i. weekly "Your next stop" pick
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values
  ('00000000-0000-0000-0000-000000000071','w1@x.com','{"name":"Wes"}'),
  ('00000000-0000-0000-0000-000000000072','w2@x.com','{"name":"Kay"}');
update public.profiles set city='Springfield, MO', interests='{food}', level=1, budgets='{0,1}' where id='00000000-0000-0000-0000-000000000071';
update public.profiles set city='Tulsa, OK' where id='00000000-0000-0000-0000-000000000072';
insert into public.push_subs(endpoint,user_id,p256dh,auth) values
  ('https://fcm.googleapis.com/fcm/send/w1','00000000-0000-0000-0000-000000000071','k','a'),
  ('https://fcm.googleapis.com/fcm/send/w2','00000000-0000-0000-0000-000000000072','k','a');
select public.queue_weekly('2026-12-16 18:05 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id in ('00000000-0000-0000-0000-000000000071','00000000-0000-0000-0000-000000000072'))=0, 'no weekly pick on a Wednesday');
select public.queue_weekly('2026-12-17 17:55 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id in ('00000000-0000-0000-0000-000000000071','00000000-0000-0000-0000-000000000072'))=0, 'no weekly pick before 6 PM Thursday');
select public.queue_weekly('2026-12-17 18:05 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id in ('00000000-0000-0000-0000-000000000071','00000000-0000-0000-0000-000000000072'))=2, 'Thursday 6 PM: everyone with notifications on gets a pick');
select public.t_ok((select url like '?open=act:%' and title like 'Your next stop: %' and push from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000071'), 'Springfield gets a real idea');
select public.t_ok((select 'food' = any(i.interests) and i.cost in (0,1) and i.level <= 2 from public.notifications n join public.ns_ideas i on n.url='?open=act:'||i.id where n.kind='weekly' and n.user_id='00000000-0000-0000-0000-000000000071'), 'the idea matches their interests, budget and level');
select public.t_ok((select count(*) from public.notifications n join public.ns_ideas i on n.url='?open=act:'||i.id where n.kind='weekly' and i.season_from is not null)=0, 'nothing out of season in December');
select public.t_ok((select url = '?open=pick:week' from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000072'), 'other cities get a pick inside the app');
select public.queue_weekly('2026-12-17 18:45 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id in ('00000000-0000-0000-0000-000000000071','00000000-0000-0000-0000-000000000072'))=2, 'only once a week');
delete from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000071';
select public.queue_weekly('2026-12-17 18:50 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000071')=0, 'clearing the inbox does not bring a second pick');
select public.queue_weekly('2026-12-24 18:05 America/Chicago'::timestamptz);
select public.t_ok((select count(distinct idea_id) from public.ns_weekly_log where user_id='00000000-0000-0000-0000-000000000071')=2, 'next week is a different idea');
update public.push_prefs set tz='America/New_York' where user_id='00000000-0000-0000-0000-000000000072';
insert into public.push_prefs(user_id,tz) values ('00000000-0000-0000-0000-000000000072','America/New_York') on conflict (user_id) do update set tz=excluded.tz;
select public.queue_weekly('2026-12-31 17:05 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000072')=3, 'it follows each person''s own time zone');
select public.t_ok((select count(*) from public.ns_weekly_log where user_id='00000000-0000-0000-0000-000000000071')=2, 'and not anyone else''s');
insert into public.push_prefs(user_id,weekly) values ('00000000-0000-0000-0000-000000000071',false) on conflict (user_id) do update set weekly=false;
select public.queue_weekly('2026-12-31 18:05 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.ns_weekly_log where user_id='00000000-0000-0000-0000-000000000071')=2, 'turning Weekly pick off stops it');
delete from public.push_subs where endpoint='https://fcm.googleapis.com/fcm/send/w2';
select public.queue_weekly('2027-01-07 18:05 America/Chicago'::timestamptz);
select public.t_ok((select count(*) from public.notifications where kind='weekly' and user_id='00000000-0000-0000-0000-000000000072')=3, 'no device, no weekly pick');
-- "never suggest" answers and finished ideas are respected; nearby towns count as Springfield
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-000000000073','w3@x.com','{"name":"Nix"}');
update public.profiles set city='Nixa, MO', interests='{nightlife}', level=5, budgets='{}' where id='00000000-0000-0000-0000-000000000073';
insert into public.user_state(user_id,data) values ('00000000-0000-0000-0000-000000000073',
  jsonb_build_object('profile',jsonb_build_object('nos',jsonb_build_array('alcohol','heights','crowds','cold')),'done',(select jsonb_agg(jsonb_build_object('id',id)) from public.ns_ideas where id between 1 and 20)))
  on conflict (user_id) do update set data=excluded.data;
insert into public.push_subs(endpoint,user_id,p256dh,auth) values ('https://fcm.googleapis.com/fcm/send/w3','00000000-0000-0000-0000-000000000073','k','a');
select public.queue_weekly(('2027-01-07 18:05 America/Chicago'::timestamptz) + (g * interval '7 days')) from generate_series(0,9) g;
select public.t_ok((select count(*) from public.ns_weekly_log where user_id='00000000-0000-0000-0000-000000000073' and idea_id is not null)=10, 'Nixa gets real Springfield ideas');
select public.t_ok((select count(*) from public.ns_weekly_log l join public.ns_ideas i on i.id=l.idea_id where l.user_id='00000000-0000-0000-0000-000000000073' and (i.excl && '{alcohol,heights,crowds,cold}' or i.id<=20))=0, 'never something they ruled out or already did');
delete from auth.users where id='00000000-0000-0000-0000-000000000073';
set role authenticated; select public.t_as('A');
select public.t_fails('select public.queue_weekly()', 'people cannot run the weekly job themselves');
select public.t_fails('select count(*) from public.ns_ideas', 'the idea list is server only');
reset role; select set_config('request.jwt.claims','',false);
delete from auth.users where id in ('00000000-0000-0000-0000-000000000071','00000000-0000-0000-0000-000000000072');

-- 8j. social profiles: bio, photo, follower counts and lists
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values
  ('00000000-0000-0000-0000-000000000081','p1@x.com','{"name":"Pia"}'),('00000000-0000-0000-0000-000000000082','p2@x.com','{"name":"Quin"}'),('00000000-0000-0000-0000-000000000083','p3@x.com','{"name":"Rae"}');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-000000000082','00000000-0000-0000-0000-000000000081'),('00000000-0000-0000-0000-000000000083','00000000-0000-0000-0000-000000000081'),('00000000-0000-0000-0000-000000000081','00000000-0000-0000-0000-000000000082');
insert into public.posts(user_id,activity_id,note,visibility) values ('00000000-0000-0000-0000-000000000081',null,'public one','public'),('00000000-0000-0000-0000-000000000081',null,'friends one','friends'),('00000000-0000-0000-0000-000000000081',null,'just me','me');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
update public.profiles set bio='Trying one new thing a week.' where id='00000000-0000-0000-0000-000000000081';
select public.t_ok((select bio from public.profiles where id='00000000-0000-0000-0000-000000000081')='Trying one new thing a week.', 'I can write my bio');
select public.t_fails($$update public.profiles set bio=repeat('x',161) where id='00000000-0000-0000-0000-000000000081'$$, 'a bio is 160 characters at most');
update public.profiles set avatar_url='00000000-0000-0000-0000-000000000081/me.jpg' where id='00000000-0000-0000-0000-000000000081';
select public.t_ok((select avatar_url from public.profiles where id='00000000-0000-0000-0000-000000000081')='00000000-0000-0000-0000-000000000081/me.jpg', 'I can set my photo from my own folder');
select public.t_fails($$update public.profiles set avatar_url='00000000-0000-0000-0000-000000000082/them.jpg' where id='00000000-0000-0000-0000-000000000081'$$, 'my photo cannot point at someone else''s file');
select public.t_fails($$update public.profiles set avatar_url='https://evil.example/x.jpg' where id='00000000-0000-0000-0000-000000000081'$$, 'my photo cannot be an outside link');
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'posts')::int)=3, 'I see all my own posts counted');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000083"}',false);
select public.t_ok((select bio from public.public_profiles where id='00000000-0000-0000-0000-000000000081')='Trying one new thing a week.', 'others see my bio');
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'followers')::int)=2, 'follower count');
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'following')::int)=1, 'following count');
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'you_follow')::boolean), 'it knows I follow them');
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'posts')::int)=1, 'others only count posts they can see');
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','followers'))=0, 'other people''s lists stay private');
select public.t_fails($$update public.public_profiles set city='Owned' where id='00000000-0000-0000-0000-000000000082'$$, 'nobody can edit a profile through the public card');
select public.t_fails($$delete from public.public_profiles where id='00000000-0000-0000-0000-000000000082'$$, 'nobody can delete a profile through the public card');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','followers'))=2, 'my follower list');
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','following'))=1, 'my following list');
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','bogus'))=0, 'only followers or following');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000083"}',false);
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
insert into public.blocks(blocked) values ('00000000-0000-0000-0000-000000000083');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000083"}',false);
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'followers')::int)=0, 'someone who blocked me shows nothing');
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','followers'))=0, 'and no lists');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
select public.t_ok((select count(*) from public.follow_list('00000000-0000-0000-0000-000000000081','followers'))=1, 'people I blocked drop out of my list');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.profiles set banned_until=now()+interval '1 day' where id='00000000-0000-0000-0000-000000000082';
select set_config('ns.mod','',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
select public.t_ok((select (public.profile_stats('00000000-0000-0000-0000-000000000081')->>'followers')::int)=1, 'suspended accounts are not counted');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.profiles set banned_until=now()+interval '1 day' where id='00000000-0000-0000-0000-000000000081';
select set_config('ns.mod','',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000081"}',false);
select public.t_fails($$update public.profiles set bio='BUY FOLLOWERS' where id='00000000-0000-0000-0000-000000000081'$$, 'a suspended account cannot change its bio');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_fails($$select public.profile_stats('00000000-0000-0000-0000-000000000081')$$, 'logged-out visitors cannot read counts');
select public.t_fails($$update public.public_profiles set name='HACKED' where id='00000000-0000-0000-0000-000000000081'$$, 'logged-out visitors cannot edit the public card');
reset role; select set_config('request.jwt.claims','',false);
delete from auth.users where id in ('00000000-0000-0000-0000-000000000081','00000000-0000-0000-0000-000000000082','00000000-0000-0000-0000-000000000083');

-- 8k. plans with friends and event chat
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values
  ('00000000-0000-0000-0000-000000000091','q1@x.com','{"name":"Ana"}'),('00000000-0000-0000-0000-000000000092','q2@x.com','{"name":"Ben"}'),('00000000-0000-0000-0000-000000000093','q3@x.com','{"name":"Cy"}'),('00000000-0000-0000-0000-000000000094','q4@x.com','{"name":"Dot"}');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-000000000091','00000000-0000-0000-0000-000000000092'),('00000000-0000-0000-0000-000000000092','00000000-0000-0000-0000-000000000091'),('00000000-0000-0000-0000-000000000091','00000000-0000-0000-0000-000000000093'),('00000000-0000-0000-0000-000000000093','00000000-0000-0000-0000-000000000091'),('00000000-0000-0000-0000-000000000094','00000000-0000-0000-0000-000000000091');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000091"}',false);
create temp table if not exists t_plan(id uuid);
grant all on t_plan to authenticated;
insert into t_plan select public.make_plan('Cashew chicken at Leong''s', now()+interval '2 days', 'Leong''s Asian Diner', 'Lunch?', null, 'food',
  array['00000000-0000-0000-0000-000000000092','00000000-0000-0000-0000-000000000093','00000000-0000-0000-0000-000000000094']::uuid[]);
select public.t_ok((select is_plan and visibility='private' from public.events where id=(select id from t_plan)), 'a plan is a private event');
select public.t_ok((select count(*) from public.rsvps where event_id=(select id from t_plan) and user_id='00000000-0000-0000-0000-000000000091')=1, 'the planner is going');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.event_invites where event_id=(select id from t_plan))=2, 'only real friends get invited');
select public.t_ok((select count(*) from public.notifications where ref='plan:'||(select id from t_plan))=2, 'each friend gets an invite notification');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000094"}',false);
select public.t_ok((select count(*) from public.events where id=(select id from t_plan))=0, 'people not invited cannot see the plan');
select public.t_fails($$insert into public.event_messages(event_id,body) select id,'hi' from t_plan$$, 'or chat in it');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000092"}',false);
select public.t_ok((select count(*) from public.events where id=(select id from t_plan))=1, 'an invited friend sees the plan');
insert into public.rsvps(event_id,user_id) select id,'00000000-0000-0000-0000-000000000092' from t_plan;
select public.t_ok(true, 'an invited friend can say I''m in');
insert into public.event_messages(event_id,body) select id,'  I''m in! Noon?  ' from t_plan;
insert into public.event_messages(event_id,body) select id,'See you there' from t_plan;
select public.t_ok((select body from public.event_messages where user_id='00000000-0000-0000-0000-000000000092' order by id limit 1)='I''m in! Noon?', 'messages are trimmed');
select public.t_fails($$insert into public.event_messages(event_id,body) select id,'   ' from t_plan$$, 'no empty messages');
insert into public.event_messages(event_id,user_id,body) select id,'00000000-0000-0000-0000-000000000093','pretending' from t_plan;
select public.t_ok((select user_id from public.event_messages order by id desc limit 1)='00000000-0000-0000-0000-000000000092', 'you can only send as yourself');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000093"}',false);
select public.t_ok((select count(*) from public.event_messages where event_id=(select id from t_plan))=3, 'invited friends can read the chat before answering');
select public.t_ok((select count(*) from public.event_messages where user_id='00000000-0000-0000-0000-000000000092')>0, 'and see who wrote what');
delete from public.event_messages where user_id='00000000-0000-0000-0000-000000000092';
select public.t_ok((select count(*) from public.event_messages where user_id='00000000-0000-0000-0000-000000000092')=3, 'you cannot delete other people''s messages');
select public.t_fails($$select public.plan_invite((select id from t_plan), array['00000000-0000-0000-0000-000000000094']::uuid[])$$, 'only the planner can invite more people');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-000000000091' and ref like 'm:%')=1, 'chat notifies the planner once an hour, not every message');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-000000000091' and ref like 'r:%')=1, 'the planner hears who is in');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000091"}',false);
delete from public.event_messages where body='pretending';
select public.t_ok((select count(*) from public.event_messages where body='pretending')=0, 'the planner can remove messages');
update public.events set is_plan=false, visibility='anyone' where id=(select id from t_plan);
select public.t_ok((select is_plan and visibility='private' from public.events where id=(select id from t_plan)), 'a plan stays a private plan');
insert into public.events(title,starts_at,visibility,is_plan) values ('Sneaky', now()+interval '1 day', 'anyone', true);
select public.t_ok((select not is_plan from public.events where title='Sneaky'), 'nobody can mark their own event as a plan');
select public.t_fails($$insert into public.events(title,starts_at,visibility) values ('Secret', now()+interval '1 day', 'private')$$, 'plain private events still need Plus');
reset role; select set_config('request.jwt.claims','',false);
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-000000000091','00000000-0000-0000-0000-000000000094');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000091"}',false);
select public.t_ok(public.plan_invite((select id from t_plan), array['00000000-0000-0000-0000-000000000094','00000000-0000-0000-0000-000000000092']::uuid[])=1, 'the planner can add a new friend later');
select public.t_fails($$insert into public.event_invites(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000b' from t_plan$$, 'a planner cannot add strangers by hand');
select public.t_fails($$select public.make_plan('x', now()+interval '1 day')$$, 'a plan needs a real name');
select public.t_fails($$select public.make_plan('Old news', now()-interval '1 day')$$, 'a plan cannot be in the past');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000092"}',false);
select public.t_fails($$insert into public.event_messages(event_id,body) select id, 'm'||g from t_plan, generate_series(1,25) g$$, 'chat floods are slowed down');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.profiles set banned_until=now()+interval '1 day' where id='00000000-0000-0000-0000-000000000093';
select set_config('ns.mod','',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000093"}',false);
select public.t_fails($$insert into public.event_messages(event_id,body) select id,'spam' from t_plan$$, 'suspended accounts cannot chat');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000092"}',false);
select public.t_ok((select count(*) from public.event_messages where user_id='00000000-0000-0000-0000-000000000093')=0, 'a suspended account''s messages are hidden');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.events set hidden_at=now() where id=(select id from t_plan);
select set_config('ns.mod','',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-000000000092"}',false);
select public.t_ok((select count(*) from public.event_messages where event_id=(select id from t_plan))=0, 'a hidden plan''s chat goes quiet');
select public.t_fails($$insert into public.event_messages(event_id,body) select id,'still here?' from t_plan$$, 'and nobody can post in it');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_fails($$select count(*) from public.event_messages$$, 'logged-out visitors cannot read chats');
reset role; select set_config('request.jwt.claims','',false);
delete from public.events where title='Sneaky';
delete from auth.users where id in ('00000000-0000-0000-0000-000000000092','00000000-0000-0000-0000-000000000093','00000000-0000-0000-0000-000000000094');
delete from auth.users where id='00000000-0000-0000-0000-000000000091';

-- 8l. "Tonight" posts from businesses
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-0000000000e1','t1@x.com','{"name":"Owner"}'),('00000000-0000-0000-0000-0000000000e2','t2@x.com','{"name":"Other"}');
insert into public.businesses(id,owner,name,tier,verified) values ('00000000-0000-0000-0000-0000000000f1','00000000-0000-0000-0000-0000000000e1','Lindbergs Tavern','free',true),('00000000-0000-0000-0000-0000000000f2','00000000-0000-0000-0000-0000000000e2','Not Yet Bar','free',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e1"}',false);
select public.t_ok(public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date), '$5 cashew chicken sliders', 'The Pickers', '$5 cover', '8 PM') > 0, 'an approved owner can post tonight''s details');
select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date), '$4 drafts', 'The Pickers', 'No cover', '8 PM');
select public.t_ok((select count(*) from public.biz_tonight where business_id='00000000-0000-0000-0000-0000000000f1')=1, 'one post per night: saving again updates it');
select public.t_ok((select special from public.biz_tonight where business_id='00000000-0000-0000-0000-0000000000f1')='$4 drafts', 'and keeps the newest details');
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date) - 1, 'old')$$, 'no posts for days that already passed');
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date) + 20, 'far')$$, 'at most two weeks ahead');
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date), '  ', null)$$, 'a post needs a special or a performer');
select public.t_fails($$insert into public.biz_tonight(business_id,day,special) values ('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date)+1, 'sneaky')$$, 'no writing around the rules');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e2"}',false);
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date), 'not mine')$$, 'only the owner can post for a business');
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f2', ((now() at time zone 'America/Chicago')::date), 'not approved')$$, 'unapproved businesses cannot post');
select public.t_fails($$select public.biz_tonight_delete((select id from public.biz_tonight limit 1))$$, 'only the owner can delete a post');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.tonight_list(((now() at time zone 'America/Chicago')::date), ((now() at time zone 'America/Chicago')::date)+14) where biz_name='Lindbergs Tavern' and performer='The Pickers')=1, 'anyone can see tonight''s posts with the business name');
select public.t_fails($$select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f1', ((now() at time zone 'America/Chicago')::date), 'anon')$$, 'logged-out visitors cannot post');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.profiles set banned_until=now()+interval '1 day' where id='00000000-0000-0000-0000-0000000000e1';
select set_config('ns.mod','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.tonight_list(((now() at time zone 'America/Chicago')::date), ((now() at time zone 'America/Chicago')::date)+14) where biz_name='Lindbergs Tavern')=0, 'a suspended owner''s posts disappear');
reset role; select set_config('request.jwt.claims','',false);
select set_config('ns.mod','1',false);
update public.profiles set banned_until=null where id='00000000-0000-0000-0000-0000000000e1';
select set_config('ns.mod','',false);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e1"}',false);
select public.biz_tonight_delete((select id from public.biz_tonight where business_id='00000000-0000-0000-0000-0000000000f1'));
select public.t_ok((select count(*) from public.biz_tonight where business_id='00000000-0000-0000-0000-0000000000f1')=0, 'the owner can delete a post');
reset role; select set_config('request.jwt.claims','',false);
delete from public.businesses where id in ('00000000-0000-0000-0000-0000000000f1','00000000-0000-0000-0000-0000000000f2');
delete from auth.users where id in ('00000000-0000-0000-0000-0000000000e1','00000000-0000-0000-0000-0000000000e2');

-- 8m. deals & events notifications
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-0000000000e3','o3@x.com','{"name":"Shop Owner"}'),('00000000-0000-0000-0000-0000000000e4','u4@x.com','{"name":"Local One"}'),('00000000-0000-0000-0000-0000000000e5','u5@x.com','{"name":"Far Away"}');
update public.profiles set city='Portland, OR' where id='00000000-0000-0000-0000-0000000000e5';
insert into public.businesses(id,owner,name,tier,verified) values ('00000000-0000-0000-0000-0000000000f3','00000000-0000-0000-0000-0000000000e3','Big Breakfast','featured',true);
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
select public.biz_deal_save('00000000-0000-0000-0000-0000000000f3', null, 'Free coffee with any plate', 'Free coffee', null, '{0,1,2,3,4,5,6}', 'close', null, null, null, 'COFFEE1');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where kind='local')=0, 'saving a deal does not send alerts itself (they go out in batches)');
select public.t_ok(public.queue_deals()>0, 'the deal job sends the alerts');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local' and url like '?open=deal:%')=1, 'a new deal alerts people in the area');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e5' and kind='local')=0, 'people in other cities are not alerted');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e3' and kind='local')=0, 'the business owner is not alerted about their own deal');
delete from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local';
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
select public.biz_deal_save('00000000-0000-0000-0000-0000000000f3', null, 'Kids eat free', 'Kids free', null, '{0,1,2,3,4,5,6}', 'close', null, null, null, 'KIDS1');
reset role; select set_config('request.jwt.claims','',false);
select public.queue_deals();
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local')=0, 'at most one deal alert a day, even after clearing the inbox');
update public.push_prefs set local=false where user_id='00000000-0000-0000-0000-0000000000e4';
insert into public.push_prefs(user_id,local) values ('00000000-0000-0000-0000-0000000000e4',false) on conflict (user_id) do update set local=false;
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
select public.biz_tonight_save('00000000-0000-0000-0000-0000000000f3', ((now() at time zone 'America/Chicago')::date), 'Chicken and waffles', 'Live acoustic set', null, '9 AM');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.queue_tonight((((now() at time zone 'America/Chicago')::date)::timestamp + interval '10 hours') at time zone 'America/Chicago')=0, 'no tonight alert before 4 PM');
select public.t_ok(public.queue_tonight((((now() at time zone 'America/Chicago')::date)::timestamp + interval '17 hours') at time zone 'America/Chicago')>0, 'tonight alert goes out in the late afternoon');
select public.t_ok((select title from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local' and url like '?open=tonight:%') like 'Tonight: Live acoustic set at Big Breakfast%', 'it names who is playing and where');
select public.t_ok((select not push from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local' and url like '?open=tonight:%'), 'with Deals & events off it stays in the inbox without a push');
delete from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and kind='local';
select public.t_ok(public.queue_tonight((((now() at time zone 'America/Chicago')::date)::timestamp + interval '18 hours') at time zone 'America/Chicago')=0, 'only one tonight alert a day');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-0000000000e3','00000000-0000-0000-0000-0000000000e4'),('00000000-0000-0000-0000-0000000000e4','00000000-0000-0000-0000-0000000000e3'),('00000000-0000-0000-0000-0000000000e5','00000000-0000-0000-0000-0000000000e3');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e3' and url='?open=u:00000000-0000-0000-0000-0000000000e5')=1, 'a new follower sends a notification');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
insert into public.events(title,starts_at,visibility) values ('Saturday pancake meetup', now()+interval '3 days', 'anyone');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and title like 'Shop Owner is hosting:%')=1, 'friends hear when a friend hosts an event');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e5' and title like '%is hosting%')=0, 'one-way followers do not');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
insert into public.events(title,starts_at,visibility) values ('Second thing', now()+interval '3 days', 'anyone'),('Third thing', now()+interval '3 days', 'anyone'),('Fourth thing', now()+interval '3 days', 'anyone');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-0000000000e4' and title like 'Shop Owner is hosting:%')=3, 'at most 3 event alerts a day from one host');
delete from public.ns_deal_queue; delete from public.ns_local_log;
update public.deals set active=false where business_id='00000000-0000-0000-0000-0000000000f3';
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000e3"}',false);
select public.biz_deal_save('00000000-0000-0000-0000-0000000000f3', null, 'New Year pancakes', '2 for 1', null, '{0,1,2,3,4,5,6}', 'close', ((now() at time zone 'America/Chicago')::date)+5, null, null, 'NEWYR1');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.queue_deals()=0, 'a deal that starts days from now is not announced yet');
delete from public.events where host='00000000-0000-0000-0000-0000000000e3';
delete from public.businesses where id='00000000-0000-0000-0000-0000000000f3';
delete from auth.users where id in ('00000000-0000-0000-0000-0000000000e3','00000000-0000-0000-0000-0000000000e4','00000000-0000-0000-0000-0000000000e5');

-- 8n. friends going & admin stats
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-0000000000a1','f1@x.com','{"name":"Fran"}'),('00000000-0000-0000-0000-0000000000a2','f2@x.com','{"name":"Gus"}'),('00000000-0000-0000-0000-0000000000a3','f3@x.com','{"name":"Hal"}');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-0000000000a1','00000000-0000-0000-0000-0000000000a2'),('00000000-0000-0000-0000-0000000000a2','00000000-0000-0000-0000-0000000000a1'),('00000000-0000-0000-0000-0000000000a3','00000000-0000-0000-0000-0000000000a1');
select set_config('ns.quiet','1',false);
insert into public.events(id,host,title,starts_at,visibility) values ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a3','Open mic night', now()+interval '2 days','anyone'),('00000000-0000-0000-0000-0000000000b2','00000000-0000-0000-0000-0000000000a3','Secret thing', now()+interval '2 days','private');
select set_config('ns.quiet','',false);
insert into public.rsvps(event_id,user_id) values ('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a2'),('00000000-0000-0000-0000-0000000000b1','00000000-0000-0000-0000-0000000000a3'),('00000000-0000-0000-0000-0000000000b2','00000000-0000-0000-0000-0000000000a2');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000a1"}',false);
select public.t_ok((select count(*) from public.friends_going() where event_id='00000000-0000-0000-0000-0000000000b1' and name='Gus')=1, 'I see a friend who is going');
select public.t_ok((select count(*) from public.friends_going() where name='Hal')=0, 'one-way followers are not listed as friends going');
select public.t_ok((select count(*) from public.friends_going() where event_id='00000000-0000-0000-0000-0000000000b2')=0, 'private events I can''t see stay hidden');
select public.t_fails($$select public.admin_stats()$$, 'non-admins cannot see the dashboard');
reset role; select set_config('request.jwt.claims','',false);
insert into public.admins(user_id) values ('00000000-0000-0000-0000-0000000000a1');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000a1"}',false);
select public.t_ok((public.admin_stats()->>'users')::int>=3, 'admins see app-wide counts');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_fails($$select * from public.friends_going()$$, 'logged-out visitors cannot call friends_going');
reset role; select set_config('request.jwt.claims','',false);
delete from public.admins where user_id='00000000-0000-0000-0000-0000000000a1';
delete from auth.users where id in ('00000000-0000-0000-0000-0000000000a1','00000000-0000-0000-0000-0000000000a2','00000000-0000-0000-0000-0000000000a3');

-- 8o. "Around town" local events
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,raw_user_meta_data) values ('00000000-0000-0000-0000-0000000000c1','l1@x.com','{"name":"Admin Lee"}'),('00000000-0000-0000-0000-0000000000c2','l2@x.com','{"name":"Plain Pat"}');
insert into public.admins(user_id) values ('00000000-0000-0000-0000-0000000000c1');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000c1"}',false);
insert into public.local_events(title,starts_at,place,cat,url) values ('Test concert night', now()+interval '2 days','Test Hall','music','https://example.com/x');
select public.t_ok((select count(*) from public.local_events where title='Test concert night')=1, 'admins can add a local event');
select public.t_fails($$insert into public.local_events(title,starts_at,url) values ('Bad link', now()+interval '1 day','javascript:alert(1)')$$, 'links must be https');
select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-0000000000c2"}',false);
select public.t_fails($$insert into public.local_events(title,starts_at) values ('Spam event', now()+interval '1 day')$$, 'regular users cannot add local events');
delete from public.local_events where title='Test concert night';
select public.t_ok((select count(*) from public.local_events where title='Test concert night')=1, 'regular users cannot delete local events');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.local_events where title='Test concert night')=1, 'anyone can see upcoming local events');
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_events(title,starts_at,cat) values ('Old event long gone', now()-interval '3 days','social');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.local_events where title='Old event long gone')=0, 'past local events drop off');
reset role; select set_config('request.jwt.claims','',false);
delete from public.local_events where title in ('Test concert night','Old event long gone');
delete from public.admins where user_id='00000000-0000-0000-0000-0000000000c1';
delete from auth.users where id in ('00000000-0000-0000-0000-0000000000c1','00000000-0000-0000-0000-0000000000c2');

-- 8p. event feeds keep Around town filled
reset role; select set_config('request.jwt.claims','',false);
insert into public.ns_feeds(kind,url,source) values ('civic_rss','https://example.org/RSSFeed.aspx?test=1','Test City'),('ics','https://example.org/cal.ics','Test Venue');
do $t$ declare d text := to_char(now() + interval '3 days','FMMonth FMDD, YYYY'); d2 text := to_char(now() + interval '4 days','FMMonth FMDD, YYYY');
  f1 bigint := (select id from public.ns_feeds where url='https://example.org/RSSFeed.aspx?test=1');
  f2 bigint := (select id from public.ns_feeds where url='https://example.org/cal.ics');
  f3 bigint := (select id from public.ns_feeds where kind='ticketmaster');
  ds text := to_char(now() + interval '5 days','YYYYMMDD');
begin
  perform public.ns_feed_ingest(f1, '<?xml version="1.0"?><rss version="2.0" xmlns:calendarEvent="https://example.org/Calendar.aspx"><channel><item><title>Holiday Lights &amp; Music Walk</title><link>https://example.org/Calendar.aspx?EID=1</link><calendarEvent:EventDates>'||d||' - '||d2||'</calendarEvent:EventDates><calendarEvent:EventTimes>05:00 PM - 08:00 PM</calendarEvent:EventTimes><calendarEvent:Location>Park Central Square &lt;br&gt;100 Park Central Sq</calendarEvent:Location></item><item><title>Bad date thing</title><link>https://example.org/x</link><calendarEvent:EventDates>someday</calendarEvent:EventDates></item></channel></rss>');
  perform public.ns_feed_ingest(f2, E'BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:abc123\r\nSUMMARY:Trivia Night\\, Round 2\r\nDTSTART:'||ds||E'T190000\r\nLOCATION:Test Pub\\, 1 Main St\r\nURL:https://example.org/trivia\r\nEND:VEVENT\r\nEND:VCALENDAR');
  perform public.ns_feed_ingest(f3, '{"_embedded":{"events":[{"id":"TM1","name":"Big Band Concert","url":"https://www.ticketmaster.com/e/TM1","dates":{"start":{"dateTime":"'||to_char((now()+interval '6 days') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"')||'"}},"classifications":[{"segment":{"name":"Music"}}],"priceRanges":[{"min":25.5}],"_embedded":{"venues":[{"name":"Test Hall","address":{"line1":"5 Elm St"},"city":{"name":"Denver"},"state":{"stateCode":"CO"},"location":{"latitude":"39.7392","longitude":"-104.9903"}}]}}]}}');
end $t$;
select public.t_ok((select count(*) from public.local_events where title='Holiday Lights & Music Walk' and place='Park Central Square' and source='Test City' and extract(hour from starts_at at time zone 'America/Chicago')=17)=1, 'city RSS events are read with the right local time and place');
select public.t_ok((select count(*) from public.local_events where title='Bad date thing')=0, 'items with unreadable dates are skipped');
select public.t_ok((select count(*) from public.local_events where title='Trivia Night, Round 2' and place='Test Pub' and url='https://example.org/trivia')=1, 'iCal events are read');
select public.t_ok((select count(*) from public.local_events where title='Big Band Concert' and cat='music' and price_text='From $26' and city='Denver, CO')=1, 'Ticketmaster events are read with their city');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000b"}',false);
select public.t_ok((select count(*) from public.events_near(39.74,-104.99,40) where title='Big Band Concert')=1, 'someone in Denver sees Denver events');
select public.t_ok((select count(*) from public.events_near(39.74,-104.99,40) where title='Trivia Night, Round 2')=0, 'someone in Denver does not see Springfield events');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Trivia Night, Round 2')=1, 'someone in Springfield sees Springfield events');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Big Band Concert')=0, 'someone in Springfield does not see Denver events');
select public.t_fails($$select * from public.ns_event_areas$$, 'the list of areas is private');
select count(*) from generate_series(1,15) g, lateral public.events_near(30+g*0.5,-90,40);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select count(*) from public.events_near(45,-100,40);
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Trivia Night, Round 2')=1, 'logged-out visitors still see events');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.ns_event_areas where cell in ('39.5,-105','37,-93.5'))=2, 'looking at an area marks it to be kept up to date');
select public.t_ok((select count(*) from public.ns_event_areas where created_by='00000000-0000-0000-0000-00000000000b')<=10, 'one person can add at most 10 new areas a day');
select public.t_ok((select count(*) from public.ns_event_areas where cell='45,-100')=0, 'logged-out visitors cannot add areas');
delete from public.ns_event_areas;
do $t$ declare f2 bigint := (select id from public.ns_feeds where url='https://example.org/cal.ics'); ds text := to_char(now() + interval '5 days','YYYYMMDD');
begin perform public.ns_feed_ingest(f2, E'BEGIN:VEVENT\r\nUID:abc123\r\nSUMMARY:Trivia Night\\, Round 2\r\nDTSTART:'||ds||E'T193000\r\nEND:VEVENT'); end $t$;
select public.t_ok((select count(*) from public.local_events where title='Trivia Night, Round 2')=1 and (select extract(minute from starts_at at time zone 'America/Chicago') from public.local_events where title='Trivia Night, Round 2')=30, 'reading a feed again updates events instead of duplicating them');
set role authenticated; select set_config('request.jwt.claims','{"role":"authenticated","sub":"00000000-0000-0000-0000-00000000000b"}',false);
select public.t_fails($$select public.admin_feeds()$$, 'only admins can see event sources');
select public.t_fails($$select public.admin_set_tm_key('abcdefghijklmnop1234')$$, 'only admins can set the Ticketmaster key');
select public.t_fails($$select * from public.ns_feeds$$, 'event sources are not readable directly');
select public.t_fails($$select public.ns_feed_ingest(1,'x')$$, 'nobody can push fake feed data');
reset role; select set_config('request.jwt.claims','',false);
delete from public.local_events where feed_id in (select id from public.ns_feeds where url like 'https://example.org/%' or kind='ticketmaster');
delete from public.ns_feeds where url like 'https://example.org/%';
update public.ns_feeds set last_ok=null,last_count=null,last_error=null where kind='ticketmaster';

-- 8q. "I'm going" on Around town events, morning reminders, Weekend Drop
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_events(title,starts_at,place,cat,city) values ('Going Test Show', date_trunc('day', now() at time zone 'America/Chicago') at time zone 'America/Chicago' + interval '1 day 19 hours','Test Hall','music','Springfield, MO');
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-00000000000a','00000000-0000-0000-0000-00000000000b'),('00000000-0000-0000-0000-00000000000b','00000000-0000-0000-0000-00000000000a') on conflict do nothing;
set role authenticated; select public.t_as('B');
insert into public.local_going(event_id) select id from public.local_events where title='Going Test Show';
select public.t_fails($$insert into public.local_going(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000c' from public.local_events where title='Going Test Show'$$, 'nobody can mark someone else as going');
select public.t_fails($$insert into public.local_going(event_id) values (-1)$$, 'cannot mark going on an event that does not exist');
set role authenticated; select public.t_as('A');
select public.t_ok((select going from public.local_going_info(array[(select id from public.local_events where title='Going Test Show')]))=1, 'the going count shows how many are going');
select public.t_ok((select json_array_length(friends) from public.local_going_info(array[(select id from public.local_events where title='Going Test Show')]))=1, 'a friend sees their friend is going');
select public.t_ok((select count(*) from public.local_going)=0, 'people cannot read who else marked going');
reset role; select set_config('request.jwt.claims','',false);
delete from public.follows where (follower='00000000-0000-0000-0000-00000000000c' and followee='00000000-0000-0000-0000-00000000000b') or (follower='00000000-0000-0000-0000-00000000000b' and followee='00000000-0000-0000-0000-00000000000c');
set role authenticated; select public.t_as('C');
select public.t_ok((select json_array_length(friends) from public.local_going_info(array[(select id from public.local_events where title='Going Test Show')]))=0, 'non-friends do not see names, only the count');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select json_array_length(friends) from public.local_going_info(array[(select id from public.local_events where title='Going Test Show')]))=0, 'logged-out visitors see no names');
select public.t_fails($$select * from public.local_going$$, 'logged-out visitors cannot read going rows');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.queue_local_reminders((select starts_at from public.local_events where title='Going Test Show') - interval '10 hours')=1, 'the morning of, people going get one reminder');
select public.t_ok(public.queue_local_reminders((select starts_at from public.local_events where title='Going Test Show') - interval '9 hours')=0, 'the reminder is not sent twice');
select public.t_ok(public.queue_local_reminders((select starts_at from public.local_events where title='Going Test Show') - interval '3 hours')=0, 'no reminders in the afternoon');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and ref like 'lr:%')=1, 'the reminder lands under the bell');
select public.t_ok(public.queue_weekend_drop('2027-01-08 17:00:00-06')>0, 'Friday at 5 PM the Weekend Drop goes out');
select public.t_ok(public.queue_weekend_drop('2027-01-08 17:10:00-06')=0, 'the Weekend Drop goes out once');
select public.t_ok(public.queue_weekend_drop('2027-01-08 15:00:00-06')=0 and public.queue_weekend_drop('2027-01-07 17:00:00-06')=0, 'no Weekend Drop before Friday 4 PM');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.queue_weekend_drop()$$, 'people cannot send the Weekend Drop themselves');
delete from public.local_going where event_id=(select id from public.local_events where title='Going Test Show');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.local_going)=0, 'people can take back "going"');
delete from public.notifications where ref like 'lr:%' or ref like 'wd:%';
delete from public.local_events where title='Going Test Show';
delete from public.ns_local_log where kind='drop' or kind like 'lr:%';

-- 8r. ratings after Around town events
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_events(title,starts_at,place,cat,city) values ('Rate Test Night', now() - interval '20 hours','Rate Hall','music','Springfield, MO'),('Rate Test Night', now() + interval '6 days','Rate Hall','music','Springfield, MO');
insert into public.local_going(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000b' from public.local_events where title='Rate Test Night';
insert into public.local_going(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000d' from public.local_events where title='Rate Test Night' and starts_at < now();
select set_config('t.rid',(select id from public.local_events where title='Rate Test Night' and starts_at < now())::text,false);
set role authenticated; select public.t_as('B');
select public.t_ok((select count(*) from public.my_rate_queue())=1, 'after the event, it asks how it was');
select public.t_fails($$select public.rate_local_event((select id from public.local_events where title='Rate Test Night' and starts_at > now()),5,true)$$, 'cannot rate an event before it happens');
select public.t_fails($$select public.rate_local_event(current_setting('t.rid')::bigint,9,true)$$, 'stars must be 1 to 5');
select public.rate_local_event(current_setting('t.rid')::bigint,5,true);
select public.rate_local_event(current_setting('t.rid')::bigint,4,true);
select public.t_ok((select count(*) from public.local_ratings)=1 and (select stars from public.local_ratings)=4, 'rating again updates your rating instead of adding one');
select public.t_ok((select count(*) from public.my_rate_queue())=0, 'once rated, it stops asking');
select public.t_fails($$insert into public.local_ratings(event_id,stars,title_key,title) values (1,5,'x','x')$$, 'ratings can only be added through the rating step');
set role authenticated; select public.t_as('C');
select public.t_fails($$select public.rate_local_event(current_setting('t.rid')::bigint,1,false)$$, 'people who did not go cannot rate it');
select public.t_ok((select count(*) from public.local_ratings)=0, 'people cannot read other people''s ratings');
set role authenticated; select public.t_as('D');
insert into public.local_rate_skip(event_id) values (current_setting('t.rid')::bigint);
select public.t_ok((select count(*) from public.my_rate_queue())=0, 'skipping the question stops it asking');
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_ratings(event_id,user_id,stars,again,title_key,place_key,title,place) values
 (-1,'00000000-0000-0000-0000-00000000000c',5,true,'rate test night','rate hall','Rate Test Night','Rate Hall'),
 (-2,'00000000-0000-0000-0000-00000000000d',3,false,'rate test night','rate hall','Rate Test Night','Rate Hall');
insert into public.local_ratings(event_id,user_id,stars,again,title_key,place_key,title,place) values (-3,'00000000-0000-0000-0000-00000000000c',5,true,'rate test night','rate hall','Rate Test Night','Rate Hall');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select n from public.local_rating_summary(array[(select id from public.local_events where title='Rate Test Night' and starts_at > now())]))=3, 'the next date shows the rating from past dates of the same event');
select public.t_ok((select avg_stars from public.local_rating_summary(array[(select id from public.local_events where title='Rate Test Night' and starts_at > now())]))=4.0, 'one person rating many dates still counts once');
select public.t_ok((select avg_stars from public.local_rating_summary(array[(select id from public.local_events where title='Rate Test Night' and starts_at > now())]))=4.0, 'the average is right');
reset role; select set_config('request.jwt.claims','',false);
delete from public.local_ratings where event_id=-2;
insert into public.local_ratings(event_id,user_id,stars,again,title_key,place_key,title,place) values (-4,'00000000-0000-0000-0000-00000000000c',5,true,'rate test night','rate hall','Rate Test Night','Rate Hall');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.local_rating_summary(array[(select id from public.local_events where title='Rate Test Night' and starts_at > now())]))=0, 'ratings stay hidden until 3 people have rated');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_ratings()$$, 'only admins see the ratings dashboard');
reset role; select set_config('request.jwt.claims','',false);
delete from public.local_ratings; delete from public.local_rate_skip;
delete from public.local_events where title='Rate Test Night';

-- 8s. more city feeds; meetings and old long-running items are skipped
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.ns_feeds where city in ('Branson, MO','Kansas City, MO','Excelsior Springs, MO'))>=6, 'Branson and Kansas City calendars are listed');
do $t$ declare f public.ns_feeds; begin select * into f from public.ns_feeds where url like '%excelsiorcitizen%';
  perform public.ns_feed_upsert(f,'t:mtg','City Council Meeting',now()+interval '2 days',null,'City Hall',null,null,null,null);
  perform public.ns_feed_upsert(f,'t:old','Holiday Lights Walk',now()-interval '20 days',now()+interval '10 days','Park',null,null,null,null);
  perform public.ns_feed_upsert(f,'t:art','Artwork Session for Beginners',now()+interval '2 days',null,'Studio',null,null,null,null);
  perform public.ns_feed_upsert(f,'t:ok','Game Night at the Coffeeshop',now()+interval '2 days',null,'Other Trails',null,null,null,null); end $t$;
select public.t_ok((select count(*) from public.local_events where ext_id='t:mtg')=0, 'city council meetings are skipped');
select public.t_ok((select count(*) from public.local_events where ext_id='t:art')=1, 'an "Artwork Session" is not mistaken for a meeting');
select public.t_ok((select count(*) from public.local_events where ext_id='t:old')=0, 'things that started weeks ago are skipped');
select public.t_ok((select count(*) from public.local_events where ext_id='t:ok' and lat between 39 and 40)=1, 'Excelsior Springs events land near Kansas City');
select public.t_ok((select count(*) from public.events_near(39.10,-94.58,40) where title='Game Night at the Coffeeshop')=1, 'someone in Kansas City sees it');
delete from public.local_events where ext_id like 't:%';

-- 8t. group chat
reset role; select set_config('request.jwt.claims','',false);
insert into public.groups(id,name,leader) values ('00000000-0000-0000-0000-0000000000c7','Chat Test Crew','00000000-0000-0000-0000-00000000000a');
insert into public.group_members(group_id,user_id) values ('00000000-0000-0000-0000-0000000000c7','00000000-0000-0000-0000-00000000000b') on conflict do nothing;
set role authenticated; select public.t_as('B');
insert into public.group_messages(group_id,body) values ('00000000-0000-0000-0000-0000000000c7','  Who is in for trivia Friday?  ');
select public.t_ok((select body from public.group_messages where group_id='00000000-0000-0000-0000-0000000000c7')='Who is in for trivia Friday?', 'members can post in the group chat');
insert into public.group_messages(group_id,body,user_id) values ('00000000-0000-0000-0000-0000000000c7','spoof','00000000-0000-0000-0000-00000000000a');
select public.t_ok((select user_id from public.group_messages where body='spoof')='00000000-0000-0000-0000-00000000000b', 'nobody can post as someone else');
delete from public.group_messages where body='spoof';
reset role; select set_config('request.jwt.claims','',false);
select set_config('t.gmid',(select max(id) from public.group_messages)::text,false);
set role authenticated; select public.t_as('C');
select public.t_ok((select count(*) from public.group_messages where group_id='00000000-0000-0000-0000-0000000000c7')=0, 'non-members cannot read the chat');
select public.t_fails($$insert into public.group_messages(group_id,body) values ('00000000-0000-0000-0000-0000000000c7','hi')$$, 'non-members cannot post');
select public.t_fails($$insert into public.group_message_likes(message_id) values (current_setting('t.gmid')::bigint)$$, 'non-members cannot heart messages');
set role authenticated; select public.t_as('A');
select public.t_ok((select unread from public.my_group_chats() where group_id='00000000-0000-0000-0000-0000000000c7')=1, 'the chats list shows 1 unread');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000a' and ref like 'gm:%')=1, 'the other members get notified');
insert into public.group_message_likes(message_id) select id from public.group_messages where group_id='00000000-0000-0000-0000-0000000000c7';
select public.t_ok((select count(*) from public.group_message_likes)=1, 'members can heart a message');
select public.group_chat_read('00000000-0000-0000-0000-0000000000c7',(select max(id) from public.group_messages));
select public.t_ok((select unread from public.my_group_chats() where group_id='00000000-0000-0000-0000-0000000000c7')=0, 'opening the chat clears unread');
select public.group_chat_mute('00000000-0000-0000-0000-0000000000c7',true);
set role authenticated; select public.t_as('B');
insert into public.group_messages(group_id,body) values ('00000000-0000-0000-0000-0000000000c7','Second message');
reset role; select set_config('request.jwt.claims','',false);
delete from public.notifications where ref like 'gm:%';
set role authenticated; select public.t_as('B');
insert into public.group_messages(group_id,body) values ('00000000-0000-0000-0000-0000000000c7','Third message');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000a' and ref like 'gm:%')=0, 'muted chats do not notify');
set role authenticated; select public.t_as('A');
delete from public.group_messages where body='Second message';
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.group_messages where body='Second message')=0, 'the group leader can delete any message');
set role authenticated; select public.t_as('B');
delete from public.group_messages where group_id='00000000-0000-0000-0000-0000000000c7';
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.group_messages where group_id='00000000-0000-0000-0000-0000000000c7')=0, 'people can delete their own messages');
select set_config('ns.mod','1',false); update public.groups set hidden_at=now() where id='00000000-0000-0000-0000-0000000000c7'; select set_config('ns.mod','',false);
set role authenticated; select public.t_as('B');
select public.t_fails($$insert into public.group_messages(group_id,body) values ('00000000-0000-0000-0000-0000000000c7','still here?')$$, 'a hidden group has no working chat');
reset role; select set_config('request.jwt.claims','',false);
delete from public.notifications where ref like 'gm:%';
delete from public.groups where id='00000000-0000-0000-0000-0000000000c7';

-- 8u. polls in group chat
reset role; select set_config('request.jwt.claims','',false);
insert into public.groups(id,name,leader) values ('00000000-0000-0000-0000-0000000000c8','Poll Crew','00000000-0000-0000-0000-00000000000a');
insert into public.group_members(group_id,user_id) values ('00000000-0000-0000-0000-0000000000c8','00000000-0000-0000-0000-00000000000b') on conflict do nothing;
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.create_group_poll('00000000-0000-0000-0000-0000000000c8','Pick one',array['Only option'])$$, 'a poll needs at least 2 options');
select public.create_group_poll('00000000-0000-0000-0000-0000000000c8','Friday or Saturday?',array['Friday','Saturday','  ']);
select public.t_ok((select cardinality(options) from public.group_polls where question='Friday or Saturday?')=2, 'blank options are dropped');
select public.t_ok((select count(*) from public.group_messages where poll_id is not null and group_id='00000000-0000-0000-0000-0000000000c8')=1, 'the poll shows up in the chat');
select public.vote_group_poll((select id from public.group_polls where question='Friday or Saturday?'),1);
select public.vote_group_poll((select id from public.group_polls where question='Friday or Saturday?'),0);
select public.t_ok((select count(*) from public.group_poll_votes)=1 and (select choice from public.group_poll_votes)=0, 'changing your vote replaces it');
select public.t_fails($$select public.vote_group_poll((select id from public.group_polls where question='Friday or Saturday?'),5)$$, 'cannot vote for an option that is not there');
reset role; select set_config('request.jwt.claims','',false);
select set_config('t.pid',(select id from public.group_polls where question='Friday or Saturday?')::text,false);
set role authenticated; select public.t_as('C');
select public.t_fails($$select public.vote_group_poll(current_setting('t.pid')::bigint,0)$$, 'non-members cannot vote');
select public.t_ok((select count(*) from public.group_polls)=0, 'non-members cannot see polls');
select public.t_fails($$insert into public.group_poll_votes(poll_id,user_id,choice) values (current_setting('t.pid')::bigint,'00000000-0000-0000-0000-00000000000c',0)$$, 'votes only go through the voting step');
set role authenticated; select public.t_as('A');
select public.t_ok((select count(*) from public.group_poll_votes where poll_id=current_setting('t.pid')::bigint)=1, 'members see the votes');
select public.t_fails($$insert into public.group_messages(group_id,body,poll_id) values ('00000000-0000-0000-0000-0000000000c8','fake',current_setting('t.pid')::bigint)$$, 'nobody can re-post someone else''s poll');
reset role; select set_config('request.jwt.claims','',false);
delete from public.notifications where ref like 'gm:%';
delete from public.groups where id='00000000-0000-0000-0000-0000000000c8';

-- 8v. waitlist, invite rewards, usage stats
reset role; select set_config('request.jwt.claims','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.join_waitlist('Someone@Example.com','Springfield, MO','launch');
select public.join_waitlist('someone@example.com',null,null);
select public.t_fails($$select public.join_waitlist('not-an-email')$$, 'the waitlist checks the email');
select public.t_fails($$select * from public.waitlist$$, 'nobody can read the waitlist directly');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.waitlist where email='someone@example.com')=1, 'joining twice keeps one entry');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_waitlist()$$, 'only admins see the waitlist');
reset role; select set_config('request.jwt.claims','',false);
insert into auth.users(id,email,created_at) values ('00000000-0000-0000-0000-0000000000f1','new1@example.com',now()),('00000000-0000-0000-0000-0000000000f2','old@example.com',now()-interval '60 days');
insert into public.profiles(id,name) values ('00000000-0000-0000-0000-0000000000f1','New Person'),('00000000-0000-0000-0000-0000000000f2','Old Person') on conflict do nothing;
set role authenticated; select public.t_as('B');
select set_config('t.tok', public.create_invite('friend'), false);
select set_config('t.j0', (public.my_invite_stats()->>'joined'), false);
select set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000f1","role":"authenticated"}',false);
select public.accept_invite(current_setting('t.tok'));
select set_config('request.jwt.claims','{"sub":"00000000-0000-0000-0000-0000000000f2","role":"authenticated"}',false);
select public.accept_invite(current_setting('t.tok'));
select public.t_as('B');
select public.t_ok((select (public.my_invite_stats()->>'joined')::int)=current_setting('t.j0')::int+1, 'a brand-new friend counts toward invite rewards; an old account does not');
select public.log_use('spin'); select public.log_use('spin'); select public.log_use('nonsense_feature');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.usage_daily where feature='spin')=1, 'usage counts each person once a day');
select public.t_ok((select count(*) from public.usage_daily where feature='nonsense_feature')=0, 'unknown features are ignored');
select public.t_ok((select who from public.usage_daily limit 1) !~ '00000000', 'usage stats never store who it was');
set role authenticated; select public.t_as('B');
select public.t_fails($$select * from public.usage_daily$$, 'nobody can read raw usage');
select public.t_fails($$select public.admin_usage()$$, 'only admins see usage stats');
reset role; select set_config('request.jwt.claims','',false);
delete from public.waitlist; delete from public.usage_daily; delete from public.invite_joins;
delete from public.notifications where ref like 'inv:%';
delete from auth.users where id in ('00000000-0000-0000-0000-0000000000f1','00000000-0000-0000-0000-0000000000f2');

-- 8w. business events, comment replies/likes/mentions, hunts, feedback
reset role; select set_config('request.jwt.claims','',false);
insert into public.businesses(id,owner,name,verified,tier) values ('00000000-0000-0000-0000-0000000000b9','00000000-0000-0000-0000-00000000000c','Trivia Bar',true,'free');
set role authenticated; select public.t_as('C');
select set_config('t.bev', public.biz_event_save('00000000-0000-0000-0000-0000000000b9',null,'Trivia Night',now()+interval '1 day',null,'Trivia Bar','1 Main St','Springfield, MO',37.2,-93.29,'social','Free',null)::text, false);
select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',null,'Karaoke Night',now()+interval '2 days',null,null,null,'Springfield, MO',37.2,-93.29,'night',null,'https://example.com/k');
select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',null,'Open Mic',now()+interval '3 days',null,null,null,'Springfield, MO',37.2,-93.29,'music',null,null);
select public.t_fails($$select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',null,'Fourth Thing',now()+interval '4 days',null,null,null,'Springfield, MO',37.2,-93.29,'music',null,null)$$, 'free plan has 3 upcoming events');
select public.t_fails($$select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',current_setting('t.bev')::bigint,'Trivia Night',now()+interval '1 day',null,null,null,null,37.2,-93.29,'social',null,'javascript:alert(1)')$$, 'event links must be https');
select public.t_fails($$select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',current_setting('t.bev')::bigint,'Trivia Night',now()+interval '90 days',null,null,null,null,37.2,-93.29,'social',null,null)$$, 'events must be within 60 days');
select public.t_ok(json_array_length(public.my_biz_events('00000000-0000-0000-0000-0000000000b9'))=3, 'the owner sees their events');
select public.t_as('B');
select public.t_fails($$select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',null,'Hijack',now()+interval '1 day',null,null,null,null,37.2,-93.29,'social',null,null)$$, 'only the owner posts for a business');
select public.t_fails($$select public.biz_event_delete(current_setting('t.bev')::bigint)$$, 'only the owner deletes a business event');
select public.t_ok(json_array_length(public.my_biz_events('00000000-0000-0000-0000-0000000000b9'))=0, 'others cannot list a business''s events');
select public.t_fails($$insert into public.local_events(title,starts_at,lat,lng,business_id) values ('Sneaky',now()+interval '1 day',37.2,-93.29,'00000000-0000-0000-0000-0000000000b9')$$, 'people cannot add events directly');
reset role; select set_config('request.jwt.claims','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.events_near(37.2,-93.29,40) e where e.business_id='00000000-0000-0000-0000-0000000000b9' and not e.featured)=3, 'business events show in Around town');
select public.t_ok((select count(*) from public.events_near(37.2,-93.29,40) e where e.created_by is not null)=0, 'Around town never shows who added an event');
reset role; select set_config('request.jwt.claims','',false);
update public.businesses set verified=false where id='00000000-0000-0000-0000-0000000000b9';
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.events_near(37.2,-93.29,40) e where e.business_id='00000000-0000-0000-0000-0000000000b9')=0, 'an unapproved business''s events are hidden');
select public.t_ok((select count(*) from public.local_events where business_id='00000000-0000-0000-0000-0000000000b9')=0, 'and hidden from direct reads too');
reset role; select set_config('request.jwt.claims','',false);
update public.businesses set verified=true, tier='featured' where id='00000000-0000-0000-0000-0000000000b9';
set role authenticated; select public.t_as('C');
select public.biz_event_save('00000000-0000-0000-0000-0000000000b9',current_setting('t.bev')::bigint,'Trivia Night!',now()+interval '1 day',null,null,null,null,37.2,-93.29,'social',null,null);
select public.t_ok((select featured and title='Trivia Night!' from public.local_events where id=current_setting('t.bev')::bigint), 'featured businesses get the Featured tag');
select public.biz_event_delete(current_setting('t.bev')::bigint);
select public.t_ok((select count(*) from public.local_events where id=current_setting('t.bev')::bigint)=0, 'the owner can delete their event');

reset role; select set_config('request.jwt.claims','',false);
insert into public.posts(user_id,activity_id,note,visibility) values ('00000000-0000-0000-0000-00000000000d',101,'Comment test post','public');
insert into public.t_ids select 'cp', id from public.posts where note='Comment test post';
set role authenticated; select public.t_as('B');
with x as (insert into public.comments(post_id,body,user_id) values ((select v from public.t_ids where k='cp'),'Nice one','00000000-0000-0000-0000-00000000000a') returning id) insert into public.t_ids select 'c1', id from x;
select public.t_ok((select user_id='00000000-0000-0000-0000-00000000000b' from public.comments where id=(select v from public.t_ids where k='c1')), 'a comment is always from the person posting it');
reset role; select set_config('request.jwt.claims','',false);
insert into public.follows(follower,followee) values ('00000000-0000-0000-0000-00000000000a','00000000-0000-0000-0000-00000000000d') on conflict do nothing;
set role authenticated; select public.t_as('D');
with x as (insert into public.comments(post_id,parent_id,body,mentions) values ((select v from public.t_ids where k='cp'),(select v from public.t_ids where k='c1'),'@Avery come with us',
   array['00000000-0000-0000-0000-00000000000a'::uuid,'00000000-0000-0000-0000-0000000000ff'::uuid,'00000000-0000-0000-0000-00000000000d'::uuid]) returning id) insert into public.t_ids select 'c2', id from x;
with x as (insert into public.comments(post_id,parent_id,body) values ((select v from public.t_ids where k='cp'),(select v from public.t_ids where k='c2'),'reply to a reply') returning id) insert into public.t_ids select 'c3', id from x;
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select mentions='{00000000-0000-0000-0000-00000000000a}' from public.comments where id=(select v from public.t_ids where k='c2')), 'mentions keep only real people who can see the post');
select public.t_ok((select parent_id=(select v from public.t_ids where k='c1') from public.comments where id=(select v from public.t_ids where k='c3')), 'replies stay one level deep');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and ref like 'cr:%')>=1, 'the comment author hears about replies');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000a' and ref like 'cm:%')=1, 'mentioned people get a notification');
set role authenticated; select public.t_as('A');
insert into public.comment_likes(comment_id) values ((select v from public.t_ids where k='c1'));
select public.t_fails($$insert into public.comment_likes(comment_id,user_id) values ((select v from public.t_ids where k='c1'),'00000000-0000-0000-0000-00000000000c')$$, 'you can only like as yourself');
select public.t_ok((select count(*) from public.comment_likes where comment_id=(select v from public.t_ids where k='c1'))=1, 'likes are visible');
select public.t_as('C');
delete from public.comment_likes where comment_id=(select v from public.t_ids where k='c1');
select public.t_as('B');
select public.t_fails($$update public.comments set body='edited' where id=(select v from public.t_ids where k='c1')$$, 'comments cannot be edited');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.comment_likes where comment_id=(select v from public.t_ids where k='c1'))=1, 'others cannot remove your like');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and ref like 'cl:%')=1, 'the comment author hears about a like');

set role authenticated; select public.t_as('D');
select set_config('t.h', public.admin_hunt_save(null,'Downtown Hunt','Find all three','Springfield, MO',37.209,-93.292,'Free coffee at Trivia Bar',true,null)::text, false);
select set_config('t.s1', public.admin_hunt_spot_save(current_setting('t.h')::bigint,null,'The fountain','Where the water dances',37.2090,-93.2920,75)::text, false);
select set_config('t.s2', public.admin_hunt_spot_save(current_setting('t.h')::bigint,null,'The mural','Colors on brick',37.2150,-93.2900,75)::text, false);
select set_config('t.h9', public.admin_hunt_save(null,'Badge Hunt',null,'Springfield, MO',37.209,-93.292,null,true,null)::text, false);
select set_config('t.s9', public.admin_hunt_spot_save(current_setting('t.h9')::bigint,null,'The square',null,37.2090,-93.2920,75)::text, false);
select public.t_ok(json_array_length(public.admin_hunts())>=2, 'admins see their hunts with codes');
select public.t_as('B');
select public.t_fails($$select public.admin_hunt_save(null,'Fake Hunt',null,null,37.2,-93.29,null,true,null)$$, 'only admins make hunts');
select public.t_fails($$select * from public.hunt_spots$$, 'nobody reads hunt spots (or codes) directly');
reset role; select set_config('request.jwt.claims','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok(json_array_length(public.hunts_near(37.2,-93.29,40))=2, 'hunts nearby are listed');
select public.t_ok(public.hunts_near(37.2,-93.29,40)::text not like '%'||(current_setting('t.s2')::json->>'code')||'%', 'spot codes are never shown');
select public.t_fails($$select public.hunt_checkin((current_setting('t.s1')::json->>'id')::bigint,37.209,-93.292,null)$$, 'signed-out people cannot check in');
reset role; select set_config('request.jwt.claims','',false);
set role authenticated; select public.t_as('C');
select public.t_fails($$select public.hunt_checkin((current_setting('t.s1')::json->>'id')::bigint,37.20901,-93.29201,null)$$, 'reward hunts need the spot code, not just GPS');
select public.t_ok((public.hunt_checkin((current_setting('t.s1')::json->>'id')::bigint,null,null,current_setting('t.s1')::json->>'code')->>'how')='code', 'the spot code checks you in');
select public.t_ok((public.hunt_checkin((current_setting('t.s9')::json->>'id')::bigint,37.25,-93.29,null)->>'hint')='cold', 'too far away does not count and gives only a rough hint');
select public.t_ok((public.hunt_checkin((current_setting('t.s9')::json->>'id')::bigint,37.20901,-93.29201,null)->>'how')='gps', 'on a no-reward hunt, being there checks you in');
select public.t_fails($$select public.hunt_checkin((current_setting('t.s2')::json->>'id')::bigint,null,null,'ZZZZZZ')$$, 'a wrong code does not count');
select set_config('t.hr', public.hunt_checkin((current_setting('t.s2')::json->>'id')::bigint,null,null,lower(current_setting('t.s2')::json->>'code'))::text, false);
select public.t_ok((current_setting('t.hr')::json->>'done')='true' and (current_setting('t.hr')::json->>'reward_code') like 'NS-%', 'finishing a hunt earns the reward');
select public.t_ok((select (x->>'done')::boolean from json_array_elements(public.hunts_near(37.2,-93.29,40)) x where x->>'title'='Downtown Hunt'), 'the hunt shows as done');

reset role; select set_config('request.jwt.claims','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.send_feedback('bug','The map will not load on my phone','map','iPhone');
select public.t_fails($$select public.send_feedback('idea','x')$$, 'feedback needs a few words');
select public.t_fails($$select * from public.feedback$$, 'nobody reads feedback directly');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000d' and ref like 'fb:%')=1, 'admins hear about new feedback');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_feedback()$$, 'only admins read feedback');
select public.t_as('D');
select public.t_ok((public.admin_feedback()->>'open')::int=1, 'admins see open feedback');
select public.admin_feedback_set((select (x->>'id')::bigint from json_array_elements(public.admin_feedback()->'recent') x limit 1),'done');
select public.t_ok((public.admin_feedback()->>'open')::int=0, 'admins can mark feedback done');
reset role; select set_config('request.jwt.claims','',false);
delete from public.follows where follower='00000000-0000-0000-0000-00000000000a' and followee='00000000-0000-0000-0000-00000000000d';
delete from public.feedback; delete from public.hunts; delete from public.hunt_tries;
delete from public.posts where id=(select v from public.t_ids where k='cp');
delete from public.local_events where business_id='00000000-0000-0000-0000-0000000000b9';
delete from public.businesses where id='00000000-0000-0000-0000-0000000000b9';
delete from public.notifications where ref like 'fb:%' or ref like 'cr:%' or ref like 'cm:%' or ref like 'cl:%';

-- 8x. one-time Christmas week push
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.queue_xmas_push(timestamptz '2026-12-23 17:00 America/Chicago')=0, 'the Christmas push waits until 5:30 PM');
select public.t_ok(public.queue_xmas_push(timestamptz '2026-12-23 17:40 America/Chicago')>0, 'the Christmas push goes out Wednesday evening');
select public.t_ok(public.queue_xmas_push(timestamptz '2026-12-23 17:50 America/Chicago')=0, 'and only once per person');
select public.t_ok(public.queue_xmas_push(timestamptz '2026-12-24 17:40 America/Chicago')=0, 'and never on another day');
delete from public.notifications where ref='xmas26'; delete from public.ns_local_log where kind='xmas26';

-- 8y. ages on events
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.ns_guess_ages('Comedy Night (21+)')='21+' and public.ns_guess_ages('Live Music - 18 and over')='18+'
  and public.ns_guess_ages('All Ages Show')='all' and public.ns_guess_ages('Kids Craft Hour')='family'
  and public.ns_guess_ages('Trivia Night') is null and public.ns_guess_ages('Route 21 Cleanup') is null
  and public.ns_guess_ages('Kid Rock') is null and public.ns_guess_ages('Sly & the Family Stone') is null and public.ns_guess_ages('Family Guy Live') is null
  and public.ns_guess_ages('Family Fun Night') = 'family', 'ages are read from event titles');
insert into public.local_events(title,starts_at,lat,lng) values ('Family Storytime at the Library',now()+interval '1 day',37.2,-93.29);
select public.t_ok((select ages from public.local_events where title='Family Storytime at the Library')='family', 'new events get their ages filled in');
delete from public.local_events where title='Family Storytime at the Library';
insert into public.businesses(id,owner,name,verified,tier) values ('00000000-0000-0000-0000-0000000000b8','00000000-0000-0000-0000-00000000000c','Late Bar',true,'free');
set role authenticated; select public.t_as('C');
select set_config('t.bage', public.biz_event_save('00000000-0000-0000-0000-0000000000b8',null,'Late Show',now()+interval '1 day',null,null,null,'Springfield, MO',37.2,-93.29,'night',null,null,'21+')::text, false);
select public.t_ok((select x->>'ages' from json_array_elements(public.my_biz_events('00000000-0000-0000-0000-0000000000b8')) x limit 1)='21+', 'businesses set the ages');
reset role; select set_config('request.jwt.claims','',false);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select ages from public.events_near(37.2,-93.29,40) where id=current_setting('t.bage')::bigint)='21+', 'Around town shows the ages');
reset role; select set_config('request.jwt.claims','',false);
delete from public.businesses where id='00000000-0000-0000-0000-0000000000b8';

-- 8z. SeatGeek
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.ns_feed_ingest((select id from public.ns_feeds where kind='seatgeek'), $j${"events":[
  {"id":9001,"title":"Comedy Night Live","type":"comedy","datetime_utc":"2030-01-01T02:00:00","datetime_local":"2029-12-31T20:00:00","time_tbd":false,"datetime_tbd":false,
   "url":"https://seatgeek.com/e/9001","stats":{"lowest_price":25},
   "venue":{"name":"The Pageant","address":"6161 Delmar Blvd","extended_address":"St. Louis, MO 63112","city":"St. Louis","state":"MO","timezone":"America/Chicago","location":{"lat":38.655,"lon":-90.298}}},
  {"id":9002,"title":"Maybe Someday","type":"concert","datetime_tbd":true,"venue":{"name":"X","location":{"lat":38.6,"lon":-90.2}}}]}$j$)=0,
  'SeatGeek events wait for the date filter (2030 is past 120 days)');
update public.ns_config set value=value where false;
select public.t_ok(public.ns_feed_ingest((select id from public.ns_feeds where kind='seatgeek'),
  replace(replace($j${"events":[{"id":9003,"title":"Comedy Night Live","type":"comedy","datetime_utc":"TS","time_tbd":false,"url":"https://seatgeek.com/e/9003","stats":{"lowest_price":25},
   "venue":{"name":"The Pageant","address":"6161 Delmar Blvd","extended_address":"St. Louis, MO 63112","city":"St. Louis","state":"MO","timezone":"America/Chicago","location":{"lat":38.655,"lon":-90.298}}},
   {"id":9004,"title":"Maybe Someday","type":"concert","datetime_tbd":true,"venue":{"name":"X","location":{"lat":38.6,"lon":-90.2}}}]}$j$,
   'TS', to_char((now()+interval '3 days') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS')), 'XX','XX'))=1, 'SeatGeek events are read (and to-be-announced dates skipped)');
select public.t_ok((select cat='art' and price_text='From $25' and city='St. Louis, MO' and abs(lat-38.655)<0.001 and place='The Pageant'
  from public.local_events where ext_id='sg:9003'), 'SeatGeek details are kept: category, price, place, city, map spot');
select public.t_ok((select last_ok is not null from public.ns_feeds where kind='seatgeek'), 'the SeatGeek source shows as working');
insert into public.local_events(title,starts_at,place,lat,lng) values ('Big Band Concert (TM)', date_trunc('minute',now())+interval '5 days', 'The Pageant', 38.655, -90.298);
select public.t_ok(public.ns_feed_ingest((select id from public.ns_feeds where kind='seatgeek'),
  replace($j${"events":[{"id":9005,"title":"Big Band Concert","type":"concert","datetime_utc":"TS","venue":{"name":"the pageant","location":{"lat":38.655,"lon":-90.298}}},
   {"id":9007,"title":"Bad Spot Show","type":"concert","datetime_utc":"TS","venue":{"name":"Venue Three","location":{"lat":"oops","lon":1}}},
   {"id":9006,"title":"Other Show","type":"concert","datetime_utc":"TS","venue":{"name":"Venue Two","location":{"lat":38.6,"lon":-90.2}}}]}$j$,'TS',
   to_char((date_trunc('minute',now())+interval '5 days 10 minutes') at time zone 'UTC','YYYY-MM-DD"T"HH24:MI:SS'))
   )=1, 'same show from another source is skipped, and a bad map spot skips only that event');
delete from public.local_events where title='Big Band Concert (TM)';
select public.t_ok(public.ns_feed_ingest((select id from public.ns_feeds where kind='seatgeek'), 'not json')=0, 'a bad SeatGeek answer is ignored');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_set_sg_key('abcdefghijklmnop')$$, 'only admins set the SeatGeek Client ID');
select public.t_as('D');
select public.t_fails($$select public.admin_set_sg_key('bad key!')$$, 'the SeatGeek Client ID is checked');
select public.admin_set_sg_key('MjM0NTY3ODl8MTYwOTQ1');
select public.t_ok((select (x->>'has_key')::boolean and (x->>'active')::boolean from json_array_elements(public.admin_feeds()) x where x->>'kind'='seatgeek'), 'the dashboard shows SeatGeek is on');
select public.t_fails($$select * from public.ns_config$$, 'nobody reads the keys directly');
reset role; select set_config('request.jwt.claims','',false);
delete from public.ns_config where key='sg_key'; update public.ns_feeds set active=false where kind='seatgeek';
delete from public.local_events where ext_id like 'sg:%';

-- 8za. St. Louis calendars
select public.t_ok((select count(*) from public.ns_feeds where city='St. Louis, MO' and lat between 38.5 and 38.7)=5, 'St. Louis calendars are set up at St. Louis, not Springfield');

-- 8zb. Mapbox token for the map
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.map_token() is null, 'no Mapbox token: the app keeps the plain map');
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_set_map_token('pk.eyJ1IjoibmV4dHN0b3AiLCJhIjoiY2x0ZXN0MTIzIn0.abcdefghijklmnop12')$$, 'only admins set the Mapbox token');
select public.t_as('D');
select public.t_fails($$select public.admin_set_map_token('sk.eyJ1IjoibmV4dHN0b3AiLCJhIjoiY2x0ZXN0MTIzIn0.abcdefghijklmnop12')$$, 'a secret Mapbox token is refused');
select public.t_fails($$select public.admin_set_map_token('hello there')$$, 'the Mapbox token is checked');
select public.admin_set_map_token('  pk.eyJ1IjoibmV4dHN0b3AiLCJhIjoiY2x0ZXN0MTIzIn0.abcdefghijklmnop12 ');
reset role;
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok(public.map_token()='pk.eyJ1IjoibmV4dHN0b3AiLCJhIjoiY2x0ZXN0MTIzIn0.abcdefghijklmnop12', 'the app can read the public token, trimmed');
select public.t_fails($$select public.admin_set_map_token('')$$, 'logged-out users cannot change the token');
reset role; select set_config('request.jwt.claims','',false);
set role authenticated; select public.t_as('D');
select public.admin_set_map_token('');
reset role; select set_config('request.jwt.claims','',false);
select public.t_ok(public.map_token() is null, 'clearing the token goes back to the plain map');

-- 8zc. all-day events stay up for the whole day
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_events(title, starts_at, place, cat, city, lat, lng) values
  ('AllDay Today', (date_trunc('day', now() at time zone 'America/Chicago')) at time zone 'America/Chicago', 'Arena', 'active', 'Springfield, MO', 37.21, -93.29),
  ('AllDay Yesterday', (date_trunc('day', now() at time zone 'America/Chicago') - interval '1 day') at time zone 'America/Chicago', 'Arena', 'active', 'Springfield, MO', 37.21, -93.29),
  ('Over Already', now() - interval '3 hours 7 minutes 13 seconds', 'Arena', 'active', 'Springfield, MO', 37.21, -93.29);
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='AllDay Today')=1, 'an all-day event shows until the day is over');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title in ('AllDay Yesterday','Over Already'))=0, 'yesterday''s all-day event and finished events are gone');
reset role; select set_config('request.jwt.claims','',false);
delete from public.local_events where title in ('AllDay Today','AllDay Yesterday','Over Already');

-- 8zd. honest event times
reset role; select set_config('request.jwt.claims','',false);
create temp table hd as select ((now() at time zone 'America/Chicago')::date + 6) as d;
grant select on hd to public;
do $t$ declare f bigint; ds text := to_char((select hd.d from hd),'YYYYMMDD'); begin
  insert into public.ns_feeds(kind,url,source,city,cat,lat,lng) values ('ics','https://hd.example.org/?ical=1','HD Museum','Springfield, MO','social',37.21,-93.29) returning id into f;
  perform public.ns_feed_ingest(f, E'BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:h1\r\nSUMMARY:Big Eve Party\r\nDTSTART;VALUE=DATE:'||ds||E'\r\nURL:https://hd.example.org/event/eve/\r\nEND:VEVENT\r\n'
    ||E'BEGIN:VEVENT\r\nUID:h2\r\nSUMMARY:Midnight Listed Expo\r\nDTSTART;TZID=America/Chicago:'||ds||E'T000000\r\nDTEND;TZID=America/Chicago:'||ds||E'T235959\r\nEND:VEVENT\r\n'
    ||E'BEGIN:VEVENT\r\nUID:h3\r\nSUMMARY:Morning Yoga Nine\r\nDTSTART;TZID=America/Chicago:'||ds||E'T090000\r\nEND:VEVENT\r\n'
    ||E'BEGIN:VEVENT\r\nUID:h4\r\nSUMMARY:Eastern Show\r\nDTSTART;TZID=America/New_York:'||ds||E'T200000\r\nEND:VEVENT\r\n'
    ||E'BEGIN:VEVENT\r\nUID:h5\r\nSUMMARY:Rained Out Fair\r\nSTATUS:CANCELLED\r\nDTSTART:'||ds||E'T150000\r\nEND:VEVENT\r\nEND:VCALENDAR');
end $t$;
create function pg_temp.lt(p text) returns text language sql as $$ select to_char(starts_at at time zone 'America/Chicago','HH24:MI')||case when time_tba then ' tba' else '' end from public.local_events where title = p $$;
select public.t_ok(pg_temp.lt('Big Eve Party')='21:00 tba', 'a date with no time is marked unknown, not 9 AM');
select public.t_ok(pg_temp.lt('Midnight Listed Expo')='21:00 tba', 'midnight to midnight is marked unknown, not 12 AM');
select public.t_ok(pg_temp.lt('Morning Yoga Nine')='09:00', 'a real 9 AM stays 9 AM');
select public.t_ok(pg_temp.lt('Eastern Show')='19:00', 'calendar time zones are respected');
select public.t_ok((select status from public.local_events where title='Rained Out Fair')='cancelled', 'a cancelled calendar event is marked');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Rained Out Fair')=0, 'cancelled events leave the list');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Big Eve Party' and time_tba and checked_at is not null and time_src is null)=1, 'the app gets the unknown-time flag and last checked');
-- the page reader
create function pg_temp.pr(h text) returns text language sql as $$ select coalesce(to_char(o_start at time zone 'America/Chicago','HH24:MI'),'-')||'/'||coalesce(to_char(o_end at time zone 'America/Chicago','HH24:MI'),'-')||'/'||coalesce(o_status,'-') from public.ns_page_read(h, date '2026-12-31', 'New Year''s Eve Party') $$;
select public.t_ok(pg_temp.pr('<h1>Events</h1><h2>More Upcoming Events</h2><p>Hours 10am - 8pm</p><h1>New Year&#8217;s Eve Party</h1><h1>December 31</h1> Buy Tickets <h3>Thursday, December 31 from 5pm&#8211;9pm</h3><p>Balloon Drop at 8pm</p>')='17:00/21:00/-', 'reads 5pm-9pm under the title, ignoring building hours');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">{"@graph":[{"@type":["Event"],"name":"New Year''s Eve Party","startDate":"2026-12-31T20:00:00-06:00","endDate":"2027-01-01T01:00:00-06:00"}]}</script>')='20:00/01:00/-', 'reads the hidden event data');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">{"@type":"MusicEvent","name":"New Year''s Eve Party","startDate":"2026-12-31T20:00:00","eventStatus":"https://schema.org/EventCancelled"}</script>')='20:00/-/cancelled', 'reads a cancellation');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">[{"@type":"Event","name":"New Year''s Eve Party","startDate":"2026-12-31T14:00:00","eventStatus":"EventCancelled"},{"@type":"Event","name":"New Year''s Eve Party","startDate":"2026-12-31T20:00:00"}]</script>')='-/-/-', 'one showing cancelled is not the whole event');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">{"@type":"Event","name":"New Year''s Eve Fireworks","startDate":"2026-12-31T20:00:00","eventStatus":"https://schema.org/EventCancelled"}</script>')='-/-/-', 'ignores a similarly named event');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">{"@type":"Event","name":"New Year''s Eve Party","startDate":"2026-12-31T19:00:00+00:00"}</script>')='-/-/-', 'does not trust a missing time zone');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 at 7pm. Also December 31 at 9pm.')='-/-/-', 'two different times: does not guess');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 2025 at 7pm')='-/-/-', 'last year''s page is ignored');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 | Doors 7pm')='-/-/-', 'door times are not start times');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 6:00 PM Doors / 7:00 PM Show')='-/-/-', 'doors then show: does not guess');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Registration closes Dec 31, 5 PM. Party starts at 8.')='-/-/-', 'a deadline is not a start time');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 2 PM & 7 PM')='-/-/-', 'two showings: does not guess');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Last updated December 31, 2026 at 8:14 AM')='-/-/-', 'a page''s update stamp is not a start time');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31: 8 Amazing bands')='-/-/-', 'a number is not a time');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 8 amazing bands')='-/-/-', '8 amazing is not 8 AM');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 <h2>Related Events</h2><h3>Comedy Night</h3>December 31 at 8:00 pm')='-/-/-', 'another event''s time is ignored');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 <h3>Comedy Night</h3>December 31, 8:00 pm')='-/-/-', 'another event under its own heading is ignored');
select public.t_ok(pg_temp.pr('<h1>Our calendar</h1>December 31 at 8pm')='-/-/-', 'no title on the page: nothing');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Dec. 31st, 2026 from 11 - 2pm')='11:00/14:00/-', 'a range that crosses noon');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1><h2>Date and Time</h2>Dec 31, 2026 | 8:30 p.m.')='20:30/-/-', 'time after the year');
select public.t_ok(pg_temp.pr(repeat('<style>a</script>', 60000))='-/-/-' and pg_temp.pr(repeat('<h1>December 31 ', 60000))='-/-/-' and pg_temp.pr('<h1>New Year''s Eve Party</h1>'||repeat('December 31, 7 ', 60000))='-/-/-', 'huge messy pages finish quickly');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>You may also like: Comedy Night, December 31 at 8:00 pm')='-/-/-', 'not a start time: something you may also like');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Holiday hours: December 31, 10am - 4pm')='-/-/-', 'not a start time: holiday hours');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Vendor setup: December 31 at 7am')='-/-/-', 'not a start time: vendor setup');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Balloon Drop: December 31 at 8pm')='-/-/-', 'not a start time: one moment of the party');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1><h3>Balloon Drop: December 31 at 8pm</h3>')='-/-/-', 'not a start time: one moment of the party in a heading');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>Parking lot opens December 31 at 3 PM. Show at 7.')='-/-/-', 'not a start time: parking');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1><p>Come party.</p> December 31 at 8pm')='-/-/-', 'not a start time: words before the date');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1><p>When: Thu, December 31 at 8pm</p>')='20:00/-/-', 'When: line under the title');
select public.t_ok(pg_temp.pr('<script type="application/ld+json">{"@type":"Event","name":"New Year''s Eve Party After Dark 21+","startDate":"2026-12-31T21:00:00","eventStatus":"EventCancelled"}</script><h1>New Year''s Eve Party After Dark 21+</h1>December 31 at 9pm')='-/-/-', 'a sister event with a longer name is a different event');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 10am - 4pm (holiday hours)')='-/-/-', 'not a start time: a label after the time');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 at 8pm: Balloon Drop')='-/-/-', 'not a start time: a moment after the time');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31, 3 PM cutoff for online orders')='-/-/-', 'not a start time: a cutoff');
select public.t_ok(pg_temp.pr('<h1>New Year&#8217;s Eve Party</h1>December 31 at 5pm for members, 7pm for everyone')='-/-/-', 'not a start time: member entry');
-- robots.txt
select public.t_ok(public.ns_robots_ok(E'User-agent: *\nDisallow: /wp-admin/\nAllow: /wp-admin/admin-ajax.php','/event/x/'), 'robots: allowed path');
select public.t_ok(not public.ns_robots_ok(E'User-agent: Googlebot\nAllow: /\n\nUser-agent: *\nDisallow: /event/','/event/x/'), 'robots: blocked path');
select public.t_ok(public.ns_robots_ok(E'User-agent: BadBot\nDisallow: /\nUser-agent: *\nDisallow:','/event/x/'), 'robots: another bot''s rules are not ours');
select public.t_ok(not public.ns_robots_ok(E'User-agent: *\nDisallow: /*?ical','/e/?ical=1') and public.ns_robots_ok('', '/a'), 'robots: wildcards and an empty file');
-- a found time sticks, people going hear about it, and the calendar can't undo it
insert into public.local_going(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000b' from public.local_events where title in ('Big Eve Party','Morning Yoga Nine');
select public.t_ok(public.ns_page_apply((select id from public.local_events where title='Big Eve Party'), '<h1>Big Eve Party</h1>'||(select to_char(d,'FMMonth FMDD') from hd)||' from 5pm-9pm')='time found' and pg_temp.lt('Big Eve Party')='17:00', 'the page''s time is used');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and title='Time added: Big Eve Party')=1, 'people going are told the time');
do $t$ declare f bigint := (select id from public.ns_feeds where url='https://hd.example.org/?ical=1'); ds text := to_char((select d from hd),'YYYYMMDD'); begin
  perform public.ns_feed_ingest(f, E'BEGIN:VEVENT\r\nUID:h1\r\nSUMMARY:Big Eve Party\r\nDTSTART;VALUE=DATE:'||ds||E'\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:h3\r\nSUMMARY:Morning Yoga Nine\r\nSTATUS:CANCELLED\r\nDTSTART:'||ds||E'T090000\r\nEND:VEVENT'); end $t$;
select public.t_ok(pg_temp.lt('Big Eve Party')='17:00', 'a calendar with no time does not erase the found time');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and title='Cancelled: Morning Yoga Nine')=1, 'people going are told it is cancelled');
set role authenticated; select public.t_as('B');
select public.t_ok((select count(*) from public.events_near(37.21,-93.29,40) where title='Morning Yoga Nine' and status='cancelled')=1, 'someone who is going still sees the cancelled event');
select public.t_fails($$select public.admin_event_fix(1, now()+interval '1 day', false, null)$$, 'only admins fix times');
select public.t_fails($$select time_src from public.local_events limit 1$$, 'where a time came from stays private');
select public.t_fails($$select public.pages_run()$$, 'the page reader is not callable');
select public.t_as('D');
select public.admin_event_fix((select id from public.local_events where title='Big Eve Party'), ((select d from hd) + time '18:30') at time zone 'America/Chicago', false, null);
reset role; select set_config('request.jwt.claims','',false);
do $t$ declare f bigint := (select id from public.ns_feeds where url='https://hd.example.org/?ical=1'); ds text := to_char((select d from hd),'YYYYMMDD'); begin
  perform public.ns_feed_ingest(f, E'BEGIN:VEVENT\r\nUID:h1\r\nSUMMARY:Big Eve Party\r\nDTSTART:'||ds||E'T100000\r\nEND:VEVENT'); end $t$;
select public.t_ok(pg_temp.lt('Big Eve Party')='18:30', 'a time fixed by an admin always wins');
do $t$ declare f bigint := (select id from public.ns_feeds where url='https://hd.example.org/?ical=1'); ds text := to_char((select hd.d from hd),'YYYYMMDD'); begin
  perform public.ns_feed_ingest(f, E'BEGIN:VEVENT\r\nUID:h1\r\nSUMMARY:Big Eve Party\r\nSTATUS:CANCELLED\r\nDTSTART:'||ds||E'T100000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:h3\r\nSUMMARY:Morning Yoga Nine\r\nDTSTART:'||ds||E'T090000\r\nEND:VEVENT\r\n'
    ||E'BEGIN:VEVENT\r\nUID:h6\r\nSUMMARY:Cancelled With Tana Live Podcast\r\nDTSTART:'||ds||E'T190000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:h7\r\nSUMMARY:Winter Fair - Canceled\r\nDTSTART:'||ds||E'T190000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:h8\r\nSUMMARY:POSTPONED: Craft Day\r\nDTSTART;TZID=Etc/GMT+6:'||ds||E'T190000\r\nEND:VEVENT'); end $t$;
select public.t_ok((select status from public.local_events where title='Big Eve Party')='cancelled', 'an admin time fix does not hide a later cancellation');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and title='Back on: Morning Yoga Nine')=1, 'people going are told it is back on');
select public.t_ok((select string_agg(coalesce(status,'on'),',' order by title) from public.local_events where title in ('Cancelled With Tana Live Podcast','Winter Fair - Canceled','POSTPONED: Craft Day'))='on,postponed,cancelled', 'only a cancelled label counts, not a word in a name');
do $t$ declare f bigint := (select id from public.ns_feeds where kind='civic_rss' limit 1); d text := to_char((select hd.d from hd),'FMMonth FMDD, YYYY'); x text; begin
  foreach x in array array['','07:00 PM - 09:00 PM','08:00 PM - 09:00 PM'] loop
    perform public.ns_feed_ingest(f, '<rss><channel><item><title>City Tree Night</title><link>https://city.example.org/e/1</link><c:EventDates xmlns:c="x">'||d||'</c:EventDates><c:EventTimes xmlns:c="x">'||x||'</c:EventTimes></item></channel></rss>');
  end loop; end $t$;
select public.t_ok((select count(*) from public.local_events where title='City Tree Night')=1 and pg_temp.lt('City Tree Night')='20:00', 'a changed time updates the city event instead of copying it');
do $t$ declare f bigint := (select id from public.ns_feeds where url='https://hd.example.org/?ical=1'); ds text := to_char((select hd.d from hd),'YYYYMMDD'); b text := E'BEGIN:VEVENT\r\nUID:s1\r\nSUMMARY:Storytime Twin\r\nLOCATION:North\r\nDTSTART:'; begin
  perform public.ns_feed_ingest(f, b||ds||E'T100000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:s2\r\nSUMMARY:Storytime Twin\r\nLOCATION:South\r\nDTSTART:'||ds||E'T110000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:s3\r\nSUMMARY:Storytime Twin\r\nLOCATION:north\r\nDTSTART:'||ds||E'T120000\r\nEND:VEVENT');
  insert into public.local_going(event_id,user_id) select id,'00000000-0000-0000-0000-00000000000b' from public.local_events where title='Storytime Twin' and place in ('South','north');
  for i in 1..4 loop perform public.ns_feed_ingest(f, E'BEGIN:VEVENT\r\nUID:s2\r\nSUMMARY:Storytime Twin\r\nLOCATION:South\r\nDTSTART:'||ds||'T1'||i||E'3000\r\nEND:VEVENT'); end loop;
  perform public.ns_feed_ingest(f, E'BEGIN:VEVENT\r\nUID:s2\r\nSUMMARY:Storytime Twin\r\nLOCATION:South\r\nSTATUS:CANCELLED\r\nDTSTART:'||ds||E'T100000\r\nEND:VEVENT\r\nBEGIN:VEVENT\r\nUID:s3\r\nSUMMARY:Storytime Twin\r\nLOCATION:north\r\nDTSTART:'||ds||E'T100000\r\nEND:VEVENT');
end $t$;
select public.t_ok((select string_agg(place||':'||(select count(*) from public.local_going g where g.event_id=e.id), ',' order by place collate "C") from public.local_events e where title='Storytime Twin')='North:1,South:1', 'same place merges, a different place stays its own event');
select public.t_ok((select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and title='New time: Storytime Twin')=3
  and (select count(*) from public.notifications where user_id='00000000-0000-0000-0000-00000000000b' and title='Cancelled: Storytime Twin')=1, 'three time changes a day at most, but a cancellation always gets through');
delete from public.ns_feeds where url='https://hd.example.org/?ical=1';
delete from public.local_events where title in ('Big Eve Party','Midnight Listed Expo','Morning Yoga Nine','Eastern Show','Rained Out Fair','Cancelled With Tana Live Podcast','Winter Fair - Canceled','POSTPONED: Craft Day','City Tree Night','Storytime Twin');

-- 8ze. page reader notes
reset role; select set_config('request.jwt.claims','',false);
insert into public.local_events(title,starts_at,place,cat,city,lat,lng,time_tba) values ('Notes Night', now()+interval '9 days','X','social','Springfield, MO',37.21,-93.29,true);
select public.t_ok(public.ns_page_apply((select id from public.local_events where title='Notes Night'),'<html>Checking your browser</html>') like 'event name not on the page%'
  and (select checked_at is null from public.local_events where title='Notes Night'), 'a security check page does not count as checked');
select public.t_ok(public.ns_page_apply((select id from public.local_events where title='Notes Night'),'<h1>Notes&nbsp;Night</h1>')='no time on page', 'the real page counts');
select public.t_ok(public.ns_page_apply((select id from public.local_events where title='Notes Night'),'<h1>Notes <em>Ni</em>ght</h1>')='no time on page' and public.ns_unescape('New Year&#8217;s &#038; You')='New Year’s & You', 'formatting and number codes in names are handled');
delete from public.local_events where title='Notes Night';
set role authenticated; select public.t_as('B');
select public.t_fails($$select public.admin_page_checks()$$, 'only admins see page notes');
select public.t_fails($$select public.admin_pages_recheck()$$, 'only admins ask for a recheck');
select public.t_as('D'); select public.t_ok(json_typeof(public.admin_page_checks())='array' and public.admin_pages_recheck()>=0, 'admins see page notes');
reset role;

-- 8zf. real pages have scripts, styles and other data all through them
select public.t_ok((select o_start = timestamptz '2026-12-31 17:00-06' and o_end = timestamptz '2026-12-31 21:00-06' from public.ns_page_read(
  '<html><head><script>var a=1;</script><style>x{}</style><script type="application/ld+json">{"@type":"WebSite","name":"X"}</script>'||
  '<script type="application/ld+json" class="yoast">{"@graph":[{"@type":"Event","name":"New Year&#8217;s Eve Party","startDate":"2026-12-31T00:00:00-06:00","endDate":"2026-12-31T23:59:59-06:00"}]}</script></head>'||
  '<body><noscript>a</noscript><span class="current">New Year&#8217;s Eve Party</span><h1 class="t" >
	New Year&#8217;s Eve Party</h1> <div>December 31</div> <a>Buy Tickets</a><script>b()</script><h3>Thursday, December 31 from 5pm–9pm</h3><p>Face painting</p><p>Countdown and Balloon Drop at 8pm</p><style>y{}</style>'||
  '<h4> Today''s Hours </h4>10am – 8pm<noscript>b</noscript><script>c()</script></body></html>', date '2026-12-31', 'New Year’s Eve Party')), 'a page with scripts before, between and after still reads 5 to 9 PM');
select public.t_ok((select o_start = timestamptz '2026-12-31 19:30-06' from public.ns_page_read(
  '<script>1</script><script type="application/ld+json">{"@type":"WebSite"}</script><script type="application/ld+json">{"@type":"Event","name":"Two Block Show","startDate":"2026-12-31T19:30:00-06:00"}</script><p>x</p><script>2</script>', date '2026-12-31', 'Two Block Show')), 'event data is found in the second of several data blocks');
select public.t_ok((select bool_and(r.o_start is null and r.o_status is null) from unnest(array[
  '<h1>Hidden Show</h1><!-- <script type="application/ld+json">{"@type":"Event","name":"Hidden Show","startDate":"2026-12-31T15:00:00-06:00","eventStatus":"https://schema.org/EventCancelled"}</script> --><p>x</p>',
  '<h1>Hidden Show</h1><!-- <p>December 31, 3pm</p> --><p>December 31. Time to be announced.</p>',
  '<h1>Hidden Show</h1><p><s>December 31, 3pm</s> Time to be announced</p>',
  '<h1>Hidden Show</h1><template><h3>December 31 at 1pm</h3></template><p>x</p>',
  '<script type="application/ld+json">[{"@type":"Event","name":"Hidden Show","startDate":"2026-12-31T14:00:00-06:00","eventStatus":"https://schema.org/EventCancelled"},{"@type":"Event","name":"Hidden Show","startDate":"2026-12-31","eventStatus":"https://schema.org/EventScheduled"}]</script>'
 ]) h, public.ns_page_read(h, date '2026-12-31', 'Hidden Show') r), 'hidden or crossed-out text, and a cancelled showing''s time, are not used');
do $t$ declare t0 timestamptz := clock_timestamp(); begin
  perform public.ns_page_read(repeat('<script>var a="<b>";</script><p>words <b>x</b></p><style>q{}</style>', 20000), date '2026-12-31', 'Big Page');
  perform public.ns_page_read(repeat('<script ', 100000), date '2026-12-31', 'Big Page');
  perform public.ns_page_read(repeat('<script>', 100000), date '2026-12-31', 'Big Page');
  raise notice 'big pages: %', clock_timestamp()-t0;
  perform public.t_ok(clock_timestamp()-t0 < interval '20 seconds', 'big or broken pages do not hang the reader');
end $t$;

-- 9. delete my account: groups pass to a member (or go away), my data is gone, others' isn't
reset role;
select public.t_ok((select count(*) from public.groups where leader='00000000-0000-0000-0000-00000000000a')>0, 'A leads a group before deleting');
set role authenticated; select public.t_as('A');
select public.delete_account();
reset role;
select public.t_ok((select count(*) from auth.users where id='00000000-0000-0000-0000-00000000000a')=0, 'delete_account removes the login');
select public.t_ok((select count(*) from public.profiles where id='00000000-0000-0000-0000-00000000000a')=0, 'delete_account removes the profile');
select public.t_ok((select count(*) from public.posts where user_id='00000000-0000-0000-0000-00000000000a')=0, 'delete_account removes their posts');
select public.t_ok((select count(*) from public.groups where leader='00000000-0000-0000-0000-00000000000a')=0, 'no group is left with a deleted leader');
select public.t_ok((select count(*) from auth.users)=3, 'other accounts untouched');
set role anon; select set_config('request.jwt.claims','{"role":"anon"}',false);
select public.t_fails('select public.delete_account()', 'logged-out user cannot call delete_account');
reset role;
select 'ALL TESTS PASSED' as result;
