import test from 'node:test';
import assert from 'node:assert/strict';
import worker from '../src/worker.mjs';
const origin='https://dashboard.testboek.nl';
const env={APP_ORIGIN:origin,SUPABASE_URL:'https://testproject.supabase.co',SUPABASE_PUBLISHABLE_KEY:'test-private-marker',AUTH_LIMIT:{limit:async()=>({success:true})}};
const token='synthetic-invite-token-not-real-1234567890';
const req=()=>new Request(origin+'/auth/invite',{method:'POST',headers:{Origin:origin,'Content-Type':'application/json'},body:JSON.stringify({token_hash:token})});
test('safe diagnostic for upstream failures: status and stage only, no secrets',async()=>{
 const original=globalThis.fetch, warn=console.warn; const messages=[];console.warn=(m)=>messages.push(m);
 try{
  const cases=[
   [async()=>new Response('private-response-marker',{status:500}),503,'http-error',500],
   [async()=>new Response('private-response-marker',{status:403}),401,'http-error',403],
   [async()=>new Response(null,{status:302,headers:{Location:'https://example.invalid/?secret=private-response-marker'}}),503,'unexpected-redirect',302],
   [async()=>{throw new Error('private-response-marker')},503,'fetch-failed',undefined],
   [async()=>new Response('private-response-marker',{status:200}),503,'invalid-json',200]
  ];
  for(const [stub,status,category,upstreamStatus] of cases){globalThis.fetch=stub;const r=await worker.fetch(req(),env);assert.equal(r.status,status);const log=JSON.parse(messages.at(-1));assert.equal(log.event,'IBIZA_AUTH_UPSTREAM');assert.equal(log.stage,'invite-verify');assert.equal(log.category,category);assert.equal(log.status,upstreamStatus);}
  for(const value of [token,env.SUPABASE_PUBLISHABLE_KEY,'private-response-marker'])assert.ok(!messages.join('\n').includes(value));
 }finally{globalThis.fetch=original;console.warn=warn}
});
