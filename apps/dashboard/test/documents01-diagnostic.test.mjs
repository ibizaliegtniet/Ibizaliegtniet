import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/worker.mjs';
const origin='https://dashboard.testboek.nl',uid='00000000-0000-4000-8000-000000000001',id='00000000-0000-4000-8000-000000000002',email='randy@example.invalid';
const token=aal=>'e30.'+Buffer.from(JSON.stringify({sub:uid,aal,exp:Math.floor(Date.now()/1000)+3600})).toString('base64url')+'.mock';
const env={APP_ORIGIN:origin,SUPABASE_URL:'https://testproject.supabase.co',SUPABASE_PUBLISHABLE_KEY:'test-key',SUPABASE_SHOP_SECRET_KEY:'sb_secret_mock',AUTH_LIMIT:{limit:async()=>({success:true})}};
let upstream, calls,logs;const old=globalThis.fetch,oldWarn=console.warn;
test.beforeEach(()=>{calls=0;logs=[];console.warn=(...v)=>logs.push(v.join(' '));upstream=()=>Response.json([{order_id:id,payload:{physical_qty:1},invoice_pdf:null,mail_state:'disabled',label_state:'new'}]);globalThis.fetch=async(u,o)=>{const a=new URL(u);assert.equal(a.hostname,'testproject.supabase.co');if(a.pathname==='/auth/v1/user')return Response.json({id:uid,email,email_confirmed_at:'2026-01-01',factors:[{id,status:'verified',factor_type:'totp'}]});if(a.pathname==='/rest/v1/ibiza_dashboard_access')return Response.json([{email,active:true}]);assert.equal(a.pathname,'/rest/v1/ibiza_test_documents');assert.equal(o.method,'GET');calls++;return upstream();};});
test.afterEach(()=>{globalThis.fetch=old;console.warn=oldWarn;});
const req=(e={},aal='aal2')=>worker.fetch(new Request(origin+'/api/documents/'+id,{headers:{Cookie:'__Host-ibiza-session='+token(aal)}}),{...env,...e});
async function expectCode(code,e={}){const r=await req(e);assert.equal(r.status,503);assert.match((await r.json()).error,new RegExp('^'+code+':'));assert.ok(!logs.join(' ').includes('sb_secret_mock'));assert.ok(!logs.join(' ').includes('PRIVATE_BODY'));}
test('missing secret distinguished',async()=>{await expectCode('DOC-KEY-MISSING',{SUPABASE_SHOP_SECRET_KEY:''});assert.equal(calls,0);});
test('invalid secret format distinguished',async()=>{await expectCode('DOC-KEY-FORMAT',{SUPABASE_SHOP_SECRET_KEY:'wrong'});assert.equal(calls,0);});
for(const [status,code] of [[401,'DOC-401'],[403,'DOC-403'],[404,'DOC-404'],[429,'DOC-429'],[500,'DOC-5XX'],[302,'DOC-REDIRECT'],[400,'DOC-HTTP']])test('upstream status '+status+' safe diagnosis',async()=>{upstream=()=>new Response('PRIVATE_BODY',{status});await expectCode(code);assert.equal(calls,1);assert.ok(logs[0].includes('"status":'+status));});
test('network and timeout distinguished',async()=>{upstream=()=>{throw Error('PRIVATE_BODY')};await expectCode('DOC-NETWORK');upstream=()=>{throw new DOMException('PRIVATE_BODY','TimeoutError')};await expectCode('DOC-TIMEOUT');});
test('invalid JSON or non-array response distinguished',async()=>{upstream=()=>new Response('PRIVATE_BODY');await expectCode('DOC-RESPONSE');upstream=()=>Response.json({error:'PRIVATE_BODY'});await expectCode('DOC-RESPONSE');});
test('missing document remains a 404, not secret failure',async()=>{upstream=()=>Response.json([]);const r=await req();assert.equal(r.status,404);assert.match((await r.json()).error,/^DOC-NO-ROW:/);});
test('MFA remains mandatory',async()=>{const r=await req({},'aal1');assert.equal(r.status,401);assert.equal(calls,0);});
test('valid status works, no payload disclosed',async()=>{const r=await req();assert.equal(r.status,200);assert.equal(calls,1);assert.equal('payload' in (await r.json()),false);});

test('MFA status reports only MyParcel booleans without secret values',async()=>{const key='private-test-key-123';const r=await req({MYPARCEL_API_KEY:key,MYPARCEL_WEIGHT_GRAMS:'350 gram',MYPARCEL_TEST_LABEL_ENABLED:'true'});assert.equal(r.status,200);const d=await r.json();assert.deepEqual(d.myparcel_checks,{enabled:true,key_format:true,weight:false});assert.equal(d.myparcel_enabled,false);assert.ok(!JSON.stringify(d).includes(key));assert.equal(calls,1);});
