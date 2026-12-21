const SID='__Host-ibiza-session', INV='__Host-ibiza-invite';
const publicFiles=new Set(['/login.js','/login.css','/ibiza.webp']);
const loginPages=new Set(['/login','/activate','/first-time','/help','/mfa/setup','/mfa/verify']);
const common={'Cache-Control':'private, no-store','X-Robots-Tag':'noindex, nofollow','X-Content-Type-Options':'nosniff','X-Frame-Options':'DENY','Referrer-Policy':'no-referrer','Permissions-Policy':'camera=(), microphone=(), geolocation=()','Content-Security-Policy':"default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' https://fonts.gstatic.com; img-src 'self' data:; connect-src 'self'; object-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"};
class Failure extends Error{constructor(status,message){super(message);this.status=status;}}
const fail=(s,m)=>{throw new Failure(s,m)};
function response(data,status=200,cookies=[]){const h=new Headers({...common,'Content-Type':'application/json; charset=utf-8'});for(const c of cookies)h.append('Set-Cookie',c);return new Response(JSON.stringify(data),{status,headers:h})}
const clear=n=>`${n}=; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=0`;
const set=(n,t,sec)=>`${n}=${t}; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=${sec}`;
function cookie(req,name){return (req.headers.get('Cookie')||'').split(';').map(x=>x.trim()).find(x=>x.startsWith(name+'='))?.slice(name.length+1)||''}
function claims(t){try{const p=t.split('.')[1];return JSON.parse(atob(p.replace(/-/g,'+').replace(/_/g,'/').padEnd(Math.ceil(p.length/4)*4,'=')))}catch{return {}}}
function configured(e){return /^https:\/\/[a-z0-9]+\.supabase\.co$/.test(e.SUPABASE_URL||'')&&typeof e.SUPABASE_PUBLISHABLE_KEY==='string'&&!!e.SUPABASE_PUBLISHABLE_KEY&&typeof e.AUTH_LIMIT?.limit==='function'}
// Only fixed route names, numeric HTTP status and fixed error categories are logged.
// Never log URLs with query strings, response bodies, headers, tokens or passwords.
function upstreamStage(path){const p=path.split('?')[0];if(p==='/auth/v1/verify')return 'invite-verify';if(p==='/auth/v1/user')return 'user';if(p==='/auth/v1/token')return 'password-login';if(p==='/rest/v1/ibiza_dashboard_access')return 'dashboard-access';if(p==='/auth/v1/logout')return 'logout';if(p.endsWith('/challenge'))return 'mfa-challenge';if(p.startsWith('/auth/v1/factors'))return 'mfa-factor';return 'other'}
function authDiagnostic(stage,category,status){console.warn(JSON.stringify({event:'IBIZA_AUTH_UPSTREAM',stage,category,...(Number.isInteger(status)?{status}:{})}))}
async function upstream(e,path,{method='GET',token,body}={}){const stage=upstreamStage(path);const h={apikey:e.SUPABASE_PUBLISHABLE_KEY,Accept:'application/json'};if(token)h.Authorization='Bearer '+token;if(body!==undefined)h['Content-Type']='application/json';let r;try{r=await fetch(e.SUPABASE_URL+path,{method,headers:h,body:body===undefined?undefined:JSON.stringify(body),redirect:'manual',signal:AbortSignal.timeout(12000)})}catch(err){const category=err?.name==='TimeoutError'||err?.name==='AbortError'?'timeout':'fetch-failed';authDiagnostic(stage,category);fail(503,'De authenticatieservice is tijdelijk niet beschikbaar.')}if(r.status>=300&&r.status<400){authDiagnostic(stage,'unexpected-redirect',r.status);fail(503,'De authenticatieservice is tijdelijk niet beschikbaar.')}if(!r.ok){authDiagnostic(stage,'http-error',r.status);if(r.status===429)fail(429,'Te veel pogingen. Probeer het later opnieuw.');if(r.status>=500)fail(503,'De authenticatieservice is tijdelijk niet beschikbaar.');fail(401,'De gegevens zijn onjuist, verlopen of niet toegestaan.')}if(r.status===204)return {};let data;try{data=await r.json()}catch{authDiagnostic(stage,'invalid-json',r.status);fail(503,'De authenticatieservice is tijdelijk niet beschikbaar.')}if(stage==='invite-verify')authDiagnostic(stage,'verified',r.status);return data}
async function userSession(e,t){if(!t||t.length>3800)return null;let u;try{u=await upstream(e,'/auth/v1/user',{token:t})}catch(err){if(err.status===401)return null;throw err}const c=claims(t);if(!u.id||c.sub!==u.id||!u.email_confirmed_at||!u.email||!c.exp||c.exp<=Date.now()/1000)return null;const email=u.email.toLowerCase();const rows=await upstream(e,'/rest/v1/ibiza_dashboard_access?select=email,active&email=eq.'+encodeURIComponent(email),{token:t});if(!Array.isArray(rows)||!rows.some(x=>x.email===email&&x.active===true))return null;const factors=Array.isArray(u.factors)?u.factors:[];const verified=factors.filter(f=>f.status==='verified');const totp=verified.filter(f=>f.factor_type==='totp');return {token:t,email,factors,verified,totp,aal:c.aal,ready:c.aal==='aal2'&&totp.length>0}}
function state(s){return !s?'login':s.ready?'ready':s.verified.length?'verify':'enroll'}
function tokenFrom(d){const t=d.access_token;if(typeof t!=='string'||t.length>3800||!/^[-_A-Za-z0-9]+\.[-_A-Za-z0-9]+\.[-_A-Za-z0-9]+$/.test(t))fail(503,'Geen geldige sessie ontvangen.');return t}
function sessionCookie(n,t,max=3600){const sec=Math.min(max,Math.floor((claims(t).exp||0)-Date.now()/1000));if(sec<1)fail(401,'Sessie verlopen.');return set(n,t,sec)}
// GoTrue returns raw SVG generated by SVGo, including an XML declaration and comment.
// Serve it only as a percent-encoded image URL, never as inline markup or a remote URL.
function normalizeTotpQr(value){
 if(typeof value!=='string'||value.length>1000000)fail(503,'Ongeldige QR-code ontvangen.');
 const clean=value.trim();
 if(/^data:image\/png;base64,[A-Za-z0-9+/]+={0,2}$/.test(clean))return clean;
 let svg=clean;
 const data=/^data:image\/svg\+xml(?:;(?:charset=utf-8|utf-8|utf8))?,([\s\S]*)$/i.exec(clean);
 if(data){svg=data[1];if(!svg.trimStart().startsWith('<')){try{svg=decodeURIComponent(svg)}catch{fail(503,'Ongeldige QR-code ontvangen.')}}}
 // Strip only leading XML declarations and XML comments (and whitespace/BOM).
 svg=svg.trim().replace(/^<\?xml\s+[^?]*\?>\s*/i,'').trim();
 while(svg.startsWith('<!--')){const end=svg.indexOf('-->');if(end<0)fail(503,'Ongeldige QR-code ontvangen.');svg=svg.slice(end+3).trim();}
 if(!/^<svg(?:\s|\/?>)/.test(svg)||!/(?:<\/svg\s*>|\/>)$/.test(svg)){
  authDiagnostic('mfa-factor','qr-format-invalid');fail(503,'Ongeldige QR-code ontvangen.');
 }
 return 'data:image/svg+xml;charset=utf-8,'+encodeURIComponent(svg);
}
function uuid(x){return typeof x==='string'&&/^[a-f0-9-]{36}$/i.test(x)}
async function asset(req,e,path){const a=await e.ASSETS.fetch(new Request(new URL(path,req.url),{method:req.method}));const h=new Headers(a.headers);for(const [k,v] of Object.entries(common))h.set(k,v);return new Response(a.body,{status:a.status,headers:h})}
async function handle(req,e){const u=new URL(req.url),p=u.pathname;if(u.origin!==e.APP_ORIGIN)return response({error:'Onbekende omgeving.'},404);if(req.method==='GET'||req.method==='HEAD'){
 if(publicFiles.has(p))return asset(req,e,p);
 if(loginPages.has(p))return asset(req,e,'/login.html');
 if(p==='/auth/state'){if(!configured(e))return response({state:'unconfigured'});const s=await userSession(e,cookie(req,SID));if(s)return response({state:state(s),...(s.ready?{email:s.email}:{})});const inv=await userSession(e,cookie(req,INV));return response({state:inv&&!inv.verified.length?'password':'login'})}
 if(p==='/'||p==='/index.html'||p==='/dashboard'){if(configured(e)){const s=await userSession(e,cookie(req,SID));if(s?.ready)return asset(req,e,'/index.html')}return new Response(null,{status:303,headers:{...common,Location:'/login'}})}
 return response({error:'Niet gevonden.'},404);
 }
 if(req.method!=='POST'||!p.startsWith('/auth/'))return response({error:'Niet toegestaan.'},405);
 if(req.headers.get('Origin')!==e.APP_ORIGIN||!req.headers.get('Content-Type')?.startsWith('application/json'))fail(403,'Ongeldige aanvraag.');
 if(!configured(e))fail(503,'De beheeromgeving wordt nog ingericht.');
 const rate=await e.AUTH_LIMIT.limit({key:req.headers.get('CF-Connecting-IP')||'local'});if(!rate.success)fail(429,'Te veel pogingen. Probeer het over een minuut opnieuw.');
 const raw=await req.text();if(raw.length>4096)fail(400,'Ongeldige aanvraag.');let b;try{b=JSON.parse(raw)}catch{fail(400,'Ongeldige aanvraag.')}if(!b||typeof b!=='object'||Array.isArray(b))fail(400,'Ongeldige aanvraag.');
 if(p==='/auth/login'){const email=typeof b.email==='string'?b.email.trim().toLowerCase():'';if(!email||email.length>254||typeof b.password!=='string'||b.password.length>128||!b.password)fail(400,'Vul je e-mailadres en wachtwoord in.');const d=await upstream(e,'/auth/v1/token?grant_type=password',{method:'POST',body:{email,password:b.password}});const t=tokenFrom(d),s=await userSession(e,t);if(!s)fail(401,'De gegevens zijn onjuist, verlopen of niet toegestaan.');return response({state:state(s)},200,[sessionCookie(SID,t),clear(INV)])}
 if(p==='/auth/invite'){if(typeof b.token_hash!=='string'||!/^[-_A-Za-z0-9]{20,300}$/.test(b.token_hash))fail(400,'Uitnodiging ongeldig.');const d=await upstream(e,'/auth/v1/verify',{method:'POST',body:{type:'invite',token_hash:b.token_hash}});const t=tokenFrom(d),s=await userSession(e,t);if(!s||s.verified.length)fail(401,'Uitnodiging ongeldig of al gebruikt.');return response({state:'password'},200,[sessionCookie(INV,t,900),clear(SID)])}
 if(p==='/auth/password'){const s=await userSession(e,cookie(req,INV));if(!s||s.verified.length)fail(401,'Open eerst je uitnodiging.');if(typeof b.password!=='string'||b.password.length<12||b.password.length>128)fail(400,'Kies een wachtwoord met 12 tot 128 tekens.');await upstream(e,'/auth/v1/user',{method:'PUT',token:s.token,body:{password:b.password}});try{await upstream(e,'/auth/v1/logout?scope=local',{method:'POST',token:s.token})}catch{}return response({state:'login'},200,[clear(INV),clear(SID)])}
 if(p==='/auth/logout'){for(const name of [SID,INV]){const t=cookie(req,name);if(t){try{await upstream(e,'/auth/v1/logout?scope=local',{method:'POST',token:t})}catch{}}}return response({state:'login'},200,[clear(SID),clear(INV)])}
 const s=await userSession(e,cookie(req,SID));if(!s)fail(401,'Log eerst opnieuw in.');
 if(p==='/auth/enroll'){if(s.verified.length||s.ready)fail(403,'Er is al een verificatiemethode ingesteld.');for(const f of s.factors.filter(f=>f.status==='unverified'&&f.factor_type==='totp'&&uuid(f.id)))await upstream(e,'/auth/v1/factors/'+f.id,{method:'DELETE',token:s.token});const d=await upstream(e,'/auth/v1/factors',{method:'POST',token:s.token,body:{factor_type:'totp',friendly_name:'Ibiza dashboard',issuer:'Ibiza liegt niet'}});if(!uuid(d.id)||typeof d.totp?.secret!=='string'||typeof d.totp?.qr_code!=='string')fail(503,'Geen QR-code ontvangen.');const qr=normalizeTotpQr(d.totp.qr_code);return response({id:d.id,secret:d.totp.secret,qr})}
 if(p==='/auth/verify'){if(typeof b.code!=='string'||!/^\d{6}$/.test(b.code))fail(400,'Vul de zescijferige code in.');const f=s.verified.length?s.totp[0]:s.factors.find(f=>f.id===b.factor_id&&f.status==='unverified'&&f.factor_type==='totp');if(!f||!uuid(f.id))fail(403,'Geen geschikte authenticator gevonden.');const path='/auth/v1/factors/'+f.id;const ch=await upstream(e,path+'/challenge',{method:'POST',token:s.token,body:{}});if(!uuid(ch.id))fail(503,'Geen verificatiechallenge ontvangen.');const d=await upstream(e,path+'/verify',{method:'POST',token:s.token,body:{challenge_id:ch.id,code:b.code}});const t=tokenFrom(d),next=await userSession(e,t);if(!next?.ready)fail(403,'De tweede factor is nog niet bevestigd.');return response({state:'ready'},200,[sessionCookie(SID,t)])}
 return response({error:'Niet gevonden.'},404)
}
export default{async fetch(req,e){try{return await handle(req,e)}catch(err){return response({error:err instanceof Failure?err.message:'Er is een technische fout opgetreden.'},err instanceof Failure?err.status:503)}}};
