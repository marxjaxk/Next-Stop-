/* ===================== NEXT STOP BACKEND LINK (Supabase) =====================
   Works with no extra libraries: plain fetch against Supabase's REST, Auth and
   Storage APIs. If NEXTSTOP_CONFIG has no URL/key, the app stays in local mode
   exactly as before. All security is enforced on the server (Row Level Security). */
(function(){
const CFG=window.NEXTSTOP_CONFIG||{};
const URL_=(CFG.supabaseUrl||"").replace(/\/$/,""),AKEY=CFG.supabaseAnonKey||"";
const SKEY="ns_session",SYNC="ns_sync";
const api={on:!!(URL_&&AKEY),user:null,status:"local",srvEvents:new Set(),srvGroups:new Set(),err:null};
window.NSAPI=api;
if(!api.on)return;

/* ---------- session ---------- */
let ses=null;try{ses=JSON.parse(localStorage.getItem(SKEY)||"null")}catch(e){}
const keep=s=>{ses=s;try{s?localStorage.setItem(SKEY,JSON.stringify(s)):localStorage.removeItem(SKEY)}catch(e){};api.user=s&&s.user||null};
keep(ses);
let syncMeta={};try{syncMeta=JSON.parse(localStorage.getItem(SYNC)||"{}")}catch(e){}
const keepMeta=()=>{try{localStorage.setItem(SYNC,JSON.stringify(syncMeta))}catch(e){}};
const uid=()=>api.user&&api.user.id;

async function refresh(){
  if(!ses||!ses.refresh_token)return false;
  const r=await fetch(URL_+"/auth/v1/token?grant_type=refresh_token",{method:"POST",headers:{apikey:AKEY,"Content-Type":"application/json"},body:JSON.stringify({refresh_token:ses.refresh_token})});
  if(!r.ok){keep(null);return false}
  const j=await r.json();keep({...j,expires_at:Date.now()/1e3+(j.expires_in||3600)});return true;
}
async function req(path,o={}){
  if(ses&&ses.expires_at&&ses.expires_at-60<Date.now()/1e3)await refresh();
  const h={apikey:AKEY,...(o.headers||{})};
  h.Authorization="Bearer "+(ses&&ses.access_token||AKEY);
  if(o.body!==undefined&&!(o.body instanceof Blob)){h["Content-Type"]="application/json"}
  const go=()=>fetch(URL_+path,{method:o.method||"GET",headers:h,body:o.body===undefined?undefined:(o.body instanceof Blob?o.body:JSON.stringify(o.body))});
  let r=await go();
  if(r.status===401&&ses&&await refresh()){h.Authorization="Bearer "+ses.access_token;r=await go()}
  const txt=await r.text();let j=null;try{j=txt?JSON.parse(txt):null}catch(e){j=txt}
  if(!r.ok){const m=(j&&(j.message||j.msg||j.error_description||j.error))||("Request failed ("+r.status+")");const e=new Error(m);e.status=r.status;throw e}
  return j;
}
const rest=(t,q="",o={})=>req("/rest/v1/"+t+(q?"?"+q:""),o);
const rpc=(fn,args)=>req("/rest/v1/rpc/"+fn,{method:"POST",body:args||{}});
api.req=req;api.rest=rest;api.rpc=rpc;

/* ---------- auth ---------- */
api.sendCode=async(target)=>{
  const body=target.includes("@")?{email:target.trim(),create_user:true}:{phone:normPhone(target),create_user:true};
  await req("/auth/v1/otp",{method:"POST",body});return true;
};
api.verifyCode=async(target,token)=>{
  const email=target.includes("@");
  const j=await req("/auth/v1/verify",{method:"POST",body:email?{type:"email",email:target.trim(),token:token.trim()}:{type:"sms",phone:normPhone(target),token:token.trim()}});
  keep({...j,expires_at:Date.now()/1e3+(j.expires_in||3600)});await api.pull();return j.user;
};
api.oauth=(provider)=>{
  const back=location.href.split("#")[0];
  if(!/^https?:/.test(back)){throw new Error("Sign in with "+(provider==="apple"?"Apple":"Google")+" isn't hooked up in the phone app yet. Use your phone number or email for now.")}
  location.href=URL_+"/auth/v1/authorize?provider="+provider+"&redirect_to="+encodeURIComponent(back);
};
api.signOut=async()=>{try{await req("/auth/v1/logout",{method:"POST",body:{}})}catch(e){}keep(null);api.status="local";syncMeta={};keepMeta();render()};
function normPhone(p){let d=String(p).replace(/[^\d+]/g,"");if(!d.startsWith("+")){d=d.replace(/^1/,"");d="+1"+d}return d}
// returning from Google/Apple on the web
(function(){const m=location.hash.match(/access_token=([^&]+)/);if(!m)return;const p=new URLSearchParams(location.hash.slice(1));
  keep({access_token:p.get("access_token"),refresh_token:p.get("refresh_token"),expires_at:Date.now()/1e3+ +(p.get("expires_in")||3600),user:null});
  history.replaceState(null,"",location.pathname+location.search);
  req("/auth/v1/user").then(u=>{keep({...ses,user:u});api.pull()}).catch(e=>console.warn(e))})();

/* ---------- pull: server -> app ---------- */
const FRC=["#F43F5E","#0EA5E9","#F59E0B","#10B981","#8B5CF6","#14935F","#64748B"];
const hkey=id=>id===uid()?"me":"u_"+String(id).slice(0,8);
function person(id,p){const k=hkey(id);if(k!=="me"&&!FR[k])FR[k]={n:(p&&p.name)||"Member",c:FRC[parseInt(String(id).slice(0,2),16)%FRC.length],lv:(p&&p.level)||1};return k}
const loc=iso=>{const d=new Date(iso),z=n=>String(n).padStart(2,"0");return d.getFullYear()+"-"+z(d.getMonth()+1)+"-"+z(d.getDate())+"T"+z(d.getHours())+":"+z(d.getMinutes())};
const stripState=()=>{const c=JSON.parse(JSON.stringify(S));(c.myPosts||[]).forEach(p=>{if(p.photo&&String(p.photo).startsWith("data:"))p.photo=null});
  c.events=(c.events||[]).filter(e=>!api.srvEvents.has(e.id));if(c.grp){c.grp.mine=(c.grp.mine||[]).filter(g=>!api.srvGroups.has(g.id))}delete c.plus;return c};

api.pull=async()=>{
  if(!uid())return;api.status="syncing";
  try{
    const [prof]=await rest("profiles","id=eq."+uid()+"&select=*");
    const st=await rest("user_state","user_id=eq."+uid()+"&select=data,updated_at");
    const remote=st&&st[0]&&st[0].data||{};
    if(remote.profile&&(!syncMeta.pushedAt||Date.parse(st[0].updated_at)>syncMeta.pushedAt)){
      const keepLocal={tourSeen:S.tourSeen,look:S.look};Object.keys(S).forEach(k=>delete S[k]);Object.assign(S,remote,keepLocal);
    }else if(S.profile){await pushState(true)}
    if(prof){
      S.plus=prof.plus_until&&Date.parse(prof.plus_until)>Date.now()?{until:Date.parse(prof.plus_until),server:1}:null;
      if(S.profile&&prof.name&&!S.profile.name)S.profile.name=prof.name;
    }
    await hydrate();api.status="synced";api.err=null;
  }catch(e){api.status="error";api.err=e.message;console.warn("NSAPI pull",e)}
  try{localStorage.setItem(KEY,JSON.stringify(S))}catch(e){}
  render();
};

async function hydrate(){
  const me=uid();
  // events I can see (RLS decides)
  const since=new Date(Date.now()-3*36e5).toISOString();
  const evs=await rest("events","select=*,rsvps(count)&starts_at=gte."+since+"&order=starts_at.asc&limit=300");
  const ids=[...new Set(evs.map(e=>e.host))];
  const people=ids.length?await rest("public_profiles","id=in.("+ids.join(",")+")&select=id,name,level"):[];
  const P=Object.fromEntries(people.map(p=>[p.id,p]));
  const mine=await rest("rsvps","user_id=eq."+me+"&select=event_id");
  const myR=new Set(mine.map(r=>r.event_id));
  for(let i=SEED_EVENTS.length-1;i>=0;i--)if(SEED_EVENTS[i].srv)SEED_EVENTS.splice(i,1);
  S.events=(S.events||[]).filter(e=>!api.srvEvents.has(e.id));
  api.srvEvents=new Set();
  ensureGroups();
  Object.keys(S.grp.queue||{}).forEach(k=>S.grp.queue[k]=(S.grp.queue[k]||[]).filter(e=>!e.srv));
  const gmap={};
  evs.forEach(e=>{
    const ev={id:e.id,srv:1,host:person(e.host,P[e.host]),t:e.title,d:e.descr||"",when:loc(e.starts_at),place:e.place||"",c:e.cost||0,cat:e.cat||"social",
      open:e.visibility==="friends"?"friends":"anyone",vis:(e.visibility==="anyone"||e.visibility==="friends")?"public":e.visibility,group:e.group_id||undefined,
      status:e.status,going:(e.rsvps&&e.rsvps[0]&&e.rsvps[0].count)||0,price:e.price_text||"",photo:e.photo_path?publicUrl(e.photo_path):undefined};
    api.srvEvents.add(e.id);
    if(e.status==="pending"&&e.group_id&&e.host!==me){(S.grp.queue[e.group_id]=S.grp.queue[e.group_id]||[]).push(ev)}
    else SEED_EVENTS.push(ev);
    S.rsvp[e.id]=myR.has(e.id);gmap[e.id]=e.status;
  });
  syncMeta.rsvp=Object.fromEntries([...myR].map(k=>[k,1]));syncMeta.evStatus=gmap;
  // groups I can see + my memberships
  const gs=await rest("groups","select=*,group_members(count)&order=created_at.desc&limit=200");
  const mem=await rest("group_members","user_id=eq."+me+"&select=group_id");
  const lp=gs.map(g=>g.leader).filter(x=>!P[x]);
  if(lp.length){(await rest("public_profiles","id=in.("+[...new Set(lp)].join(",")+")&select=id,name,level")).forEach(p=>P[p.id]=p)}
  for(let i=GROUPS_SEED.length-1;i>=0;i--)if(GROUPS_SEED[i].srv)GROUPS_SEED.splice(i,1);
  S.grp.mine=(S.grp.mine||[]).filter(g=>!api.srvGroups.has(g.id));api.srvGroups=new Set();
  const joined=new Set(mem.map(m=>m.group_id));
  for(const g of gs){
    const lead=g.leader===me;
    const gg={id:g.id,srv:1,n:g.name,d:g.descr||"",cat:g.cat,vis:g.visibility,leader:lead?"me":person(g.leader,P[g.leader]),members:(g.group_members&&g.group_members[0]&&g.group_members[0].count)||1};
    if(lead&&g.visibility==="private"){try{gg.code=await rpc("group_join_code",{p_group:g.id})}catch(e){}}
    api.srvGroups.add(g.id);GROUPS_SEED.push(gg);
    if(joined.has(g.id))S.grp.joined[g.id]=1;else delete S.grp.joined[g.id];
  }
  syncMeta.joined=Object.fromEntries([...joined].map(k=>[k,1]));keepMeta();
}
const publicUrl=p=>URL_+"/storage/v1/object/public/photos/"+p;

/* ---------- push: app -> server (runs after every save) ---------- */
let tmr=null,busy=false;
async function pushState(now){
  if(!uid()||!S.profile)return;
  const p=S.profile;
  await rest("profiles","id=eq."+uid(),{method:"PATCH",body:{name:(p.name||"").slice(0,60),city:p.city||null,level:Math.min(5,Math.max(1,p.level||1)),interests:p.interests||[],budgets:p.budgets||[0,1,2],max_drive_min:p.dist||45,mode:p.mode||"solo"},headers:{Prefer:"return=minimal"}});
  await rest("user_state","on_conflict=user_id",{method:"POST",body:{user_id:uid(),data:stripState()},headers:{Prefer:"resolution=merge-duplicates,return=minimal"}});
  syncMeta.pushedAt=Date.now();keepMeta();
}
async function dataURLtoBlob(d){return (await fetch(d)).blob()}
async function upload(dataUrl){
  const b=await dataURLtoBlob(dataUrl);const path=uid()+"/"+Date.now()+"-"+Math.random().toString(36).slice(2,7)+".jpg";
  await req("/storage/v1/object/photos/"+path,{method:"POST",body:b,headers:{"Content-Type":b.type||"image/jpeg","x-upsert":"true"}});
  return path;
}
async function pushChanges(){
  if(busy||!uid())return;busy=true;let changed=false;
  try{
    // 1) events I just hosted
    for(const e of [...(S.events||[])]){
      if(api.srvEvents.has(e.id)||e.sample||e.host!=="me"||syncMeta["ev_"+e.id])continue;
      const vis=e.vis==="group"?"group":e.vis==="private"?"private":e.open==="friends"?"friends":"anyone";
      const g=e.group&&api.srvGroups.has(e.group)?e.group:null;
      try{
        const photo=e.photo&&String(e.photo).startsWith("data:")?await upload(e.photo):null;
        const [row]=await rest("events","select=id,status",{method:"POST",headers:{Prefer:"return=representation"},body:{
          title:e.t,descr:e.d||null,starts_at:new Date(e.when).toISOString(),place:e.place||null,cat:e.cat||"social",cost:e.c||0,price_text:e.price||null,
          visibility:(vis==="group"&&!g)?"anyone":vis,group_id:g,photo_path:photo}});
        syncMeta["ev_"+e.id]=row.id;S.rsvp[row.id]=true;delete S.rsvp[e.id];
        S.events=S.events.filter(x=>x!==e);
        await rest("rsvps","",{method:"POST",body:{event_id:row.id},headers:{Prefer:"return=minimal"}}).catch(()=>{});
        changed=true;
      }catch(err){toast(esc(err.message));S.events=S.events.filter(x=>x!==e);changed=true}
    }
    // 2) RSVPs on server events
    const want=Object.keys(S.rsvp||{}).filter(k=>S.rsvp[k]&&api.srvEvents.has(k)),had=syncMeta.rsvp||{};
    for(const k of want)if(!had[k]){try{await rest("rsvps","",{method:"POST",body:{event_id:k},headers:{Prefer:"return=minimal"}});had[k]=1}catch(err){S.rsvp[k]=false;toast(esc(err.message));changed=true}}
    for(const k of Object.keys(had))if(!S.rsvp[k]&&api.srvEvents.has(k)){await rest("rsvps","event_id=eq."+k+"&user_id=eq."+uid(),{method:"DELETE"}).catch(()=>{});delete had[k]}
    syncMeta.rsvp=had;
    // 3) groups I just created
    for(const g of [...(S.grp&&S.grp.mine||[])]){
      if(api.srvGroups.has(g.id)||syncMeta["g_"+g.id])continue;
      try{
        const [row]=await rest("groups","select=id",{method:"POST",headers:{Prefer:"return=representation"},body:{name:g.n,descr:g.d||null,cat:g.cat||"social",visibility:g.vis==="private"?"private":"public"}});
        syncMeta["g_"+g.id]=row.id;S.grp.mine=S.grp.mine.filter(x=>x!==g);delete S.grp.queue[g.id];changed=true;
      }catch(err){toast(esc(err.message));S.grp.mine=S.grp.mine.filter(x=>x!==g);changed=true}
    }
    // 4) joining / leaving server groups
    const jw=Object.keys(S.grp&&S.grp.joined||{}).filter(k=>S.grp.joined[k]&&api.srvGroups.has(k)),jh=syncMeta.joined||{};
    for(const k of jw)if(!jh[k]){try{await rpc("join_group",{p_group:k});jh[k]=1}catch(err){delete S.grp.joined[k];toast(esc(err.message));changed=true}}
    for(const k of Object.keys(jh))if(!(S.grp.joined||{})[k]&&api.srvGroups.has(k)){const g=GROUPS_SEED.find(x=>x.id===k);if(!(g&&g.leader==="me")){await rest("group_members","group_id=eq."+k+"&user_id=eq."+uid(),{method:"DELETE"}).catch(()=>{});delete jh[k]}}
    syncMeta.joined=jh;
    // 5) leader decisions on proposals
    const st=syncMeta.evStatus||{};
    for(const e of [...(S.events||[]),...Object.values(S.grp&&S.grp.queue||{}).flat()]){
      if(!e||!api.srvEvents.has(e.id)||st[e.id]!=="pending"||e.status==="pending")continue;
      try{await rpc("review_event",{p_event:e.id,p_approve:e.status==="approved"});st[e.id]=e.status}catch(err){toast(esc(err.message))}
    }
    // 6) check-in posts
    for(const p of (S.myPosts||[]).slice(0,20)){
      if(!p.a||p.srv||syncMeta["p_"+p.ts])continue;
      try{const photo=p.photo&&String(p.photo).startsWith("data:")?await upload(p.photo):null;
        await rest("posts","",{method:"POST",headers:{Prefer:"return=minimal"},body:{activity_id:typeof p.a==="number"?p.a:null,note:p.note||null,rating:p.rate||null,photo_path:photo,visibility:"friends"}});
        await rest("completions","",{method:"POST",headers:{Prefer:"resolution=ignore-duplicates,return=minimal"},body:{activity_id:p.a}}).catch(()=>{});
        syncMeta["p_"+p.ts]=1}catch(err){console.warn("post",err)}
    }
    // 7) deal claims: the server checks limits and hands back the real code
    for(const id of Object.keys(S.wallet||{})){
      const w=S.wallet[id];if(!w||w.srvCode||syncMeta["d_"+id])continue;
      try{const code=await rpc("claim_deal",{p_deal:id});w.srvCode=code;w.code=code;syncMeta["d_"+id]=1;changed=true}
      catch(err){if(/no longer available|not found/i.test(err.message)){syncMeta["d_"+id]=1;continue}delete S.wallet[id];toast(esc(err.message));changed=true}
    }
    keepMeta();
    if(changed){try{localStorage.setItem(KEY,JSON.stringify(S))}catch(e){};await hydrate();render()}
    await pushState();api.status="synced";api.err=null;
  }catch(e){api.status="error";api.err=e.message;console.warn("NSAPI push",e)}
  busy=false;
}
api.push=pushChanges;
const _save=save;
save=function(){_save.apply(this,arguments);if(!uid())return;clearTimeout(tmr);tmr=setTimeout(pushChanges,900)};

/* ---------- safety tools ---------- */
api.report=(type,id,reason)=>rest("reports","",{method:"POST",body:{target_type:type,target_id:String(id),reason:String(reason).slice(0,500)},headers:{Prefer:"return=minimal"}});
api.block=(userId)=>rest("blocks","",{method:"POST",body:{blocked:userId},headers:{Prefer:"return=minimal"}});

/* ---------- sign-in sheet (phone or email code) ---------- */
api.codeSheet=(mode,done)=>{
  const isEmail=mode==="email";
  const bg=sheet(`<h3>${isEmail?"Sign in with email":"Continue with your phone"}</h3><small>We'll send a 6-digit code. No passwords.</small>
    <form class="form" id="nsA" style="margin:12px 0 0;padding:0">
      <input name="t" ${isEmail?'type="email" placeholder="you@email.com" autocomplete="email"':'type="tel" placeholder="(417) 555-0123" autocomplete="tel"'} required>
      <button class="sub" type="submit">Send code</button></form>
    <form class="form" id="nsB" style="margin:12px 0 0;padding:0;display:none">
      <input name="c" inputmode="numeric" autocomplete="one-time-code" placeholder="6-digit code" maxlength="8" required>
      <button class="sub" type="submit">Verify</button><small id="nsBack" style="text-decoration:underline;cursor:pointer">Use a different ${isEmail?"email":"number"}</small></form>`);bg.classList.add("nsauth");
  const A=bg.querySelector("#nsA"),B=bg.querySelector("#nsB");let target="";
  A.onsubmit=async ev=>{ev.preventDefault();target=A.elements.t.value;const b=A.querySelector("button");b.disabled=true;b.textContent="Sending…";
    try{await api.sendCode(target);A.style.display="none";B.style.display="";B.elements.c.focus()}catch(e){toast(esc(e.message))}b.disabled=false;b.textContent="Send code"};
  B.querySelector("#nsBack").onclick=()=>{B.style.display="none";A.style.display=""};
  B.onsubmit=async ev=>{ev.preventDefault();const b=B.querySelector("button");b.disabled=true;b.textContent="Checking…";
    try{await api.verifyCode(target,B.elements.c.value);bg.remove();toast("You're signed in");done&&done()}catch(e){toast(esc(e.message))}b.disabled=false;b.textContent="Verify"};
};

/* welcome screen buttons use real sign-in when the backend is on */
document.addEventListener("click",e=>{
  const b=e.target.closest&&e.target.closest("[data-auth]");if(!b||window.__wlPreview)return;
  e.preventDefault();e.stopImmediatePropagation();
  const via=b.dataset.auth;S.authVia=via;
  const cont=()=>{if(S.profile){clearInterval(window.__wlT);render()}else{step++;renderOb()}};
  if(via==="phone")api.codeSheet("phone",cont);
  else if(via==="signin")api.codeSheet("email",cont);
  else{try{api.oauth(via)}catch(err){toast(esc(err.message))}}
},true);

/* account card on the You tab */
const _you=youView;
youView=function(){
  const h=_you.apply(this,arguments);const u=api.user;
  const who=u?(u.email||u.phone||"your account"):"";
  const card=u?`<div class="nsacct"><div><b>Signed in</b><small>${esc(who)} · ${api.status==="error"?"Sync problem: "+esc(api.err||""):api.status==="syncing"?"Syncing…":"Saved to your account"}</small></div><button data-nsout>Sign out</button></div><button class="nsdel" data-nsdel>Delete my account</button>`
    :`<div class="nsacct"><div><b>Save your progress</b><small>Sign in so your stamps, plans and groups follow you to any phone.</small></div><button data-nsin>Sign in</button></div>`;
  return h.replace(/(<div class="prof">[\s\S]*?<\/div><\/div>)/,"$1"+card);
};
document.addEventListener("click",e=>{
  if(e.target.closest&&e.target.closest("[data-nsin]")){e.preventDefault();api.codeSheet("phone",()=>render())}
  if(e.target.closest&&e.target.closest("[data-nsdel]")){e.preventDefault();
    const bg=sheet(`<h3>Delete your account?</h3><p style="color:var(--ink2);line-height:1.5">This permanently deletes your account, profile, posts, plans and RSVPs. Groups you lead pass to the longest-standing member. This can't be undone.</p><label style="display:block;margin:14px 0 6px;font-weight:700">Type DELETE to confirm</label><input id="nsDelIn" autocomplete="off" autocapitalize="characters" style="width:100%;padding:12px;border-radius:10px;border:1px solid var(--line);background:var(--surface);color:var(--ink);font-size:16px"><button id="nsDelGo" disabled style="width:100%;margin-top:14px;padding:14px;border-radius:999px;background:#C0392B;color:#fff;font-weight:800;opacity:.5">Delete forever</button>`);
    const inp=bg.querySelector("#nsDelIn"),go=bg.querySelector("#nsDelGo");
    inp.addEventListener("input",()=>{const ok=inp.value.trim().toUpperCase()==="DELETE";go.disabled=!ok;go.style.opacity=ok?1:.5});
    go.addEventListener("click",async()=>{go.disabled=true;go.textContent="Deleting…";
      try{await rpc("delete_account");}catch(err){go.disabled=false;go.textContent="Delete forever";toast("Couldn't delete: "+esc(err.message));return}
      try{localStorage.clear()}catch(e){}
      toast("Your account was deleted.");setTimeout(()=>location.reload(),1200)});
  }
  if(e.target.closest&&e.target.closest("[data-nsout]")){e.preventDefault();api.signOut().then(()=>toast("Signed out. Your data is safe in your account."))}
});
const st=document.createElement("style");st.textContent=`.sheet-bg.nsauth{z-index:200}#toast{z-index:300}.nsacct{text-align:left;display:flex;align-items:center;gap:12px;justify-content:space-between;margin:12px 16px;padding:12px 14px;border:1px solid var(--line);border-radius:12px;background:var(--surface)}.nsacct small{display:block;color:var(--ink2);font-size:12.5px;margin-top:2px}.nsdel{display:block;margin:-4px 16px 8px auto;padding:4px 2px;background:none;color:var(--ink2);font-size:12.5px;text-decoration:underline}.nsacct button{flex:none;padding:8px 14px;border-radius:999px;background:var(--brand);color:#fff;font-weight:800;font-size:13px}`;document.head.appendChild(st);

/* boot */
if(uid())api.pull();
})();
