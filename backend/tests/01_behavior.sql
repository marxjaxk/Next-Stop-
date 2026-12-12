\set ON_ERROR_STOP 1
-- users: A has Plus, B and C are free
insert into auth.users(id,email,raw_user_meta_data) values
 ('00000000-0000-0000-0000-00000000000a','a@x.com','{"name":"Avery"}'),
 ('00000000-0000-0000-0000-00000000000b','b@x.com','{"name":"Blake"}'),
 ('00000000-0000-0000-0000-00000000000c','c@x.com','{"name":"Casey"}');
update public.profiles set plus_until = now() + interval '30 days' where id='00000000-0000-0000-0000-00000000000a';
insert into public.activities(id,title,cat) values (101,'Throw axes','active');
create table public.t_ids(k text primary key, v uuid);  grant all on public.t_ids to authenticated;

create or replace function public.t_as(u text) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', case u when 'A' then '00000000-0000-0000-0000-00000000000a'
     when 'B' then '00000000-0000-0000-0000-00000000000b' when 'C' then '00000000-0000-0000-0000-00000000000c' when 'D' then '00000000-0000-0000-0000-00000000000d' else '' end, false);
  perform set_config('request.jwt.claim.role', 'authenticated', false);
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
reset role; set role anon; select set_config('request.jwt.claim.sub','',false); select set_config('request.jwt.claim.role','anon',false);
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
reset role; set role anon; select set_config('request.jwt.claim.sub','',false); select set_config('request.jwt.claim.role','anon',false);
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
select public.save_push_sub('https://push.example/abc','key','auth','test');
select public.t_ok((select count(*) from public.push_subs)=1, 'C saved a device');
select public.t_fails($$select public.save_push_sub('http://evil','k','a')$$, 'push address must be https');
select public.t_as('B');
select public.save_push_sub('https://push.example/abc','key2','auth2','test');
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
set role anon; select set_config('request.jwt.claim.sub','',false);
select public.t_fails('select public.delete_account()', 'logged-out user cannot call delete_account');
reset role;
select 'ALL TESTS PASSED' as result;
