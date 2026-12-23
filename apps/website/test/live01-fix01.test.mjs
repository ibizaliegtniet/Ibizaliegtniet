import {test} from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import worker from '../src/worker.mjs';
const origin='https://testboek.nl';
const read=p=>readFileSync(new URL('../public/'+p,import.meta.url),'utf8');
test('live checkout redirects old routes, preserves return query and disables caching',async()=>{
 for(const path of ['/afrekenen','/afrekenen/','/afrekenen/index.html'])for(const method of ['GET','HEAD']){
  const r=await worker.fetch(new Request(origin+path+'?betaling=terug',{method}),{SHOP_ORIGIN:origin,SHOP_TEST_MODE:'false',ASSETS:{fetch:async()=>{throw Error('must redirect instead of serving legacy HTML');}}});
  assert.equal(r.status,302);assert.equal(r.headers.get('location'),origin+'/live-afrekenen/?betaling=terug');assert.equal(r.headers.get('cache-control'),'no-store');
 }
});
test('test checkout stays separate in test mode',async()=>{
 const r=await worker.fetch(new Request(origin+'/afrekenen/'),{SHOP_ORIGIN:origin,SHOP_TEST_MODE:'true',ASSETS:{fetch:async()=>new Response('test checkout')}});assert.equal(r.status,200);assert.equal(await r.text(),'test checkout');
});
test('live page is normal checkout with Cookiebot and CSP nonce',async()=>{
 const r=await worker.fetch(new Request(origin+'/live-afrekenen/'),{SHOP_ORIGIN:origin,SHOP_TEST_MODE:'false',ASSETS:{fetch:async()=>new Response(read('live-afrekenen/index.html'),{headers:{'content-type':'text/html'}})}});
 assert.equal(r.status,200);const h=await r.text();assert.match(h,/<h1>Afrekenen<\/h1>/);assert.doesNotMatch(h,/<h1>Testafrekening/);assert.match(h,/<script nonce="[a-f0-9]+" id="Cookiebot"/);
});
test('homepage retains footer withdrawal link only',()=>{const h=read('index.html');assert.equal((h.match(/href="\/herroepen\/"/g)||[]).length,1);assert.match(h,/<nav class="legal-nav"[^>]*>[^\n]*href="\/herroepen\/"/);});
test('production cart uses live route and legacy client redirects without enabling checkout',()=>{const js=read('assets/clone.js');assert.match(js,/link\.href='\/live-afrekenen\/'/);assert.match(js,/location\.replace\('\/live-afrekenen\/'\+location\.search\)/);assert.match(js,/enabled=d\.checkout_enabled===true&&shippingRate===495/);});
test('live catalog fails closed if SQL, Mollie or Resend not configured',async()=>{
 const original=globalThis.fetch;try{
 const base={SHOP_ORIGIN:origin,SHOP_TEST_MODE:'false',LIVE_CHECKOUT_ENABLED:'true',RESEND_LIVE_ENABLED:'true',LEGAL_LIVE_ENABLED:'true',MOLLIE_LIVE_API_KEY:'live_mock',RESEND_API_KEY:'re_mock',RESEND_LIVE_FROM:'account@testboek.nl',SUPABASE_URL:'https://testproject.supabase.co',SUPABASE_SHOP_SECRET_KEY:'sb_secret_mock',SHOP_LIMIT:{limit:async()=>({success:true})}};
 for(const [ready,overrides,expected] of [[true,{},true],[false,{},false],[true,{MOLLIE_LIVE_API_KEY:''},false],[true,{RESEND_LIVE_FROM:''},false],[true,{LEGAL_LIVE_ENABLED:'false'},false]]){
 globalThis.fetch=async (url)=>{assert.match(String(url),/\/rpc\/ibiza_production02_catalog$/);return Response.json({ready,products:[{sku:'IBIZA-PAPERBACK',available:true,price_cents:1999,stock:1000}]});};
 const r=await worker.fetch(new Request(origin+'/api/shop/catalog'),{...base,...overrides});assert.equal(r.status,200);const d=await r.json();assert.equal(d.production_mode,true);assert.equal(d.checkout_enabled,expected);
 }
 }finally{globalThis.fetch=original;}
});
