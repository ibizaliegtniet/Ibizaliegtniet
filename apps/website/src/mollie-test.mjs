// Test-only adapter; live keys deliberately rejected. No customer data sent to Mollie.
const idOK=v=>typeof v==='string'&&/^tr_[A-Za-z0-9]{1,100}$/.test(v);
const uuidOK=v=>typeof v==='string'&&/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(v);
const states=new Set(['open','pending','authorized','paid','failed','canceled','expired']);
const key=e=>typeof e.MOLLIE_TEST_API_KEY==='string'?e.MOLLIE_TEST_API_KEY.trim():'';
export const mollieEnabled=e=>e.SHOP_TEST_MODE==='true'&&/^test_[A-Za-z0-9_-]+$/.test(key(e));
function fail(){throw Error('mollie-test-unavailable')}
const decimal=c=>`${Math.floor(c/100)}.${String(c%100).padStart(2,'0')}`;
export function verifiedPayment(p){
 if(!p||p.resource!=='payment'||p.mode!=='test'||!idOK(p.id)||!uuidOK(p.metadata?.ibiza_test_request)||p.metadata?.integration!=='IBIZA-MOLLIE01'||p.amount?.currency!=='EUR'||typeof p.amount.value!=='string'||!/^\d{1,8}\.\d{2}$/.test(p.amount.value)||!states.has(p.status))fail();
 const cents=Number(p.amount.value.replace('.',''));if(!Number.isSafeInteger(cents)||cents<=0)fail();
 return {p_request_id:p.metadata.ibiza_test_request,p_mollie_id:p.id,p_amount_cents:cents,p_state:p.status};
}
async function api(e,id,body,idem){if(!mollieEnabled(e)||id&&!idOK(id))fail();const r=await fetch('https://api.mollie.com/v2/payments'+(id?'/'+id:''),{method:body?'POST':'GET',headers:{Authorization:'Bearer '+key(e),Accept:'application/json',...(body?{'Content-Type':'application/json','Idempotency-Key':idem}:{})},body:body?JSON.stringify(body):undefined,redirect:'manual',signal:AbortSignal.timeout(15000)});if(!r.ok)fail();return r.json()}
async function persist(e,p,rpc){const v=verifiedPayment(p);const r=await rpc(e,'ibiza_mollie01_apply',v);if(r.status!==200||r.data?.mollie_id!==p.id)fail();return r.data}
export async function beginTestPayment(e,requestId,rpc){
 if(!mollieEnabled(e)||!uuidOK(requestId))fail();
 const r=await rpc(e,'ibiza_mollie01_prepare',{p_request_id:requestId});if(r.status!==200||r.data?.request_id!==requestId||!Number.isSafeInteger(r.data.amount_cents)||r.data.amount_cents<=0)fail();const t=r.data;
 if(['paid','failed','canceled','expired'].includes(t.state))return {state:t.state};
 let p;if(t.mollie_id){p=await api(e,t.mollie_id)}else{
 // A retry is only permitted well within Mollie's one-hour idempotency window.
 const age=Date.now()-Date.parse(t.created_at);if(!Number.isFinite(age)||age< -60000||age>30*60000)fail();
 const origin=e.SHOP_ORIGIN||'https://testboek.nl';if(origin!=='https://testboek.nl')fail();
 p=await api(e,null,{amount:{currency:'EUR',value:decimal(t.amount_cents)},description:'IBIZA TEST '+t.order_no,redirectUrl:origin+'/afrekenen/?mollie=return',webhookUrl:origin+'/api/shop/mollie/webhook',metadata:{integration:'IBIZA-MOLLIE01',ibiza_test_request:requestId}},requestId);
 }
 const v=verifiedPayment(p);if(v.p_request_id!==requestId||v.p_amount_cents!==t.amount_cents||(t.mollie_id&&v.p_mollie_id!==t.mollie_id))fail();const saved=await persist(e,p,rpc);
 if(['paid','failed','canceled','expired'].includes(saved.state))return {state:saved.state};
 let u;try{u=new URL(p._links?.checkout?.href)}catch{fail()};if(u.protocol!=='https:'||u.username||u.password||u.port||!(u.hostname==='mollie.com'||u.hostname.endsWith('.mollie.com')))fail();
 return {state:saved.state,checkout_url:u.href};
}
export async function receiveTestWebhook(e,id,rpc){if(!mollieEnabled(e)||!idOK(id))fail();const p=await api(e,id);if(p.id!==id)fail();await persist(e,p,rpc);}
