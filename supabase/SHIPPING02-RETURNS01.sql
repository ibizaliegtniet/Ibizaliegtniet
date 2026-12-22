-- Ibiza only. Production shipment mail outbox and full physical returns.
BEGIN;
DO $$ BEGIN
 IF to_regclass('public.ibiza_live_documents') IS NULL OR to_regclass('public.ibiza_live_order_costs') IS NULL OR to_regclass('public.ibiza_live_shipments') IS NULL OR to_regclass('public.ibiza_invoice_counter') IS NULL THEN RAISE EXCEPTION 'IBIZA PRODUCTION02, FINANCE03 and BULKSHIP01 required'; END IF;
END $$;
CREATE TABLE IF NOT EXISTS public.ibiza_live_returns (
 order_id uuid PRIMARY KEY REFERENCES public.ibiza_live_invoices(order_id),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 1 AND 300),
 received_at timestamptz NOT NULL DEFAULT now(), received_by uuid NOT NULL REFERENCES auth.users(id),
 restocked boolean NOT NULL,
 refund_state text NOT NULL DEFAULT 'received' CHECK(refund_state IN ('received','creating','review','queued','pending','processing','failed','canceled','refunded')),
 refund_id text UNIQUE CHECK(refund_id IS NULL OR refund_id ~ '^re_[A-Za-z0-9]{1,100}$'),
 amount_cents bigint NOT NULL CHECK(amount_cents>0),
 net_cents bigint NOT NULL CHECK(net_cents>=0 AND net_cents<=amount_cents),
 credit_serial bigint UNIQUE CHECK(credit_serial>0),
 credit_no text GENERATED ALWAYS AS ('IBZ8800-' || lpad(credit_serial::text,greatest(3,length(credit_serial::text)),'0')) STORED UNIQUE,
 credited_at timestamptz,
 credit_pdf text CHECK(credit_pdf IS NULL OR (length(credit_pdf) BETWEEN 100 AND 2000000 AND credit_pdf LIKE 'JVBERi0%')),
 CHECK((refund_state='refunded')=(credit_serial IS NOT NULL)),
 CHECK((credit_serial IS NOT NULL)=(credited_at IS NOT NULL)),
 CHECK(refund_state IN ('received','creating','review') OR refund_id IS NOT NULL)
);
CREATE TABLE IF NOT EXISTS public.ibiza_fulfillment_mail (
 order_id uuid NOT NULL REFERENCES public.ibiza_live_invoices(order_id), kind text NOT NULL CHECK(kind IN ('shipping','credit')),
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','sending','accepted','review')),
 mail_id uuid UNIQUE, created_at timestamptz NOT NULL DEFAULT now(), claimed_at timestamptz, accepted_at timestamptz,
 PRIMARY KEY(order_id,kind), CHECK((state='accepted')=(mail_id IS NOT NULL)), CHECK((state='accepted')=(accepted_at IS NOT NULL))
);
ALTER TABLE public.ibiza_live_returns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_fulfillment_mail ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_live_returns,public.ibiza_fulfillment_mail FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_live_returns,public.ibiza_fulfillment_mail TO service_role;
GRANT SELECT ON public.ibiza_live_returns,public.ibiza_fulfillment_mail TO authenticated;
DROP POLICY IF EXISTS fulfillment02_read ON public.ibiza_live_returns;
CREATE POLICY fulfillment02_read ON public.ibiza_live_returns FOR SELECT TO authenticated USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS(SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))));
DROP POLICY IF EXISTS fulfillment02_read ON public.ibiza_fulfillment_mail;
CREATE POLICY fulfillment02_read ON public.ibiza_fulfillment_mail FOR SELECT TO authenticated USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS(SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))));
ALTER TABLE public.ibiza_stock_moves ADD COLUMN IF NOT EXISTS return_order_id uuid REFERENCES public.ibiza_live_returns(order_id);
CREATE UNIQUE INDEX IF NOT EXISTS ibiza_return_stock_once ON public.ibiza_stock_moves(return_order_id) WHERE return_order_id IS NOT NULL;
ALTER TABLE public.ibiza_stock_moves DROP CONSTRAINT IF EXISTS ibiza_return_stock_guard;
ALTER TABLE public.ibiza_stock_moves ADD CONSTRAINT ibiza_return_stock_guard CHECK(return_order_id IS NULL OR (live_order_id IS NULL AND actor IS NOT NULL AND delta=1));
GRANT INSERT(product_id,delta,reason,actor,return_order_id) ON public.ibiza_stock_moves TO service_role;
-- Shipping is confirmed by the operator after printing. Do not claim carrier pickup.
CREATE OR REPLACE FUNCTION public.ibiza_shipping02_enqueue() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 IF NEW.state='shipped' AND OLD.state IS DISTINCT FROM 'shipped' THEN
   IF NOT EXISTS(SELECT 1 FROM public.ibiza_orders o JOIN public.ibiza_live_payments p ON p.order_id=o.id WHERE o.id=NEW.order_id AND o.status='paid' AND NOT o.is_test AND p.state='paid') THEN RAISE EXCEPTION 'shipment_not_live_paid'; END IF;
   INSERT INTO public.ibiza_fulfillment_mail(order_id,kind) VALUES(NEW.order_id,'shipping') ON CONFLICT DO NOTHING;
 END IF; RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS ibiza_shipping02_enqueue ON public.ibiza_live_shipments;
CREATE TRIGGER ibiza_shipping02_enqueue AFTER UPDATE OF state ON public.ibiza_live_shipments FOR EACH ROW EXECUTE FUNCTION public.ibiza_shipping02_enqueue();
-- Registration means the actual book has been received; never restock a damaged book.
CREATE OR REPLACE FUNCTION public.ibiza_returns01_receive(p_id uuid,p_actor uuid,p_reason text,p_restock boolean) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE o public.ibiza_orders%rowtype; i public.ibiza_live_invoices%rowtype; t public.ibiza_live_payments%rowtype; r public.ibiza_live_returns%rowtype;
BEGIN
 IF p_actor IS NULL OR p_restock IS NULL OR coalesce(length(btrim(p_reason)),0) NOT BETWEEN 1 AND 300 THEN RAISE EXCEPTION 'return_input_invalid'; END IF;
 SELECT * INTO o FROM public.ibiza_orders WHERE id=p_id AND NOT is_test AND status='paid' AND fulfillment IN ('shipped','delivered') AND channel='webshop' FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'return_not_eligible'; END IF;
 SELECT * INTO STRICT i FROM public.ibiza_live_invoices WHERE order_id=p_id;
 SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE order_id=p_id AND state='paid' AND mollie_id IS NOT NULL;
 IF t.amount_cents<>i.gross_cents OR t.quantity<>1 OR (SELECT count(*) FROM public.ibiza_order_lines WHERE order_id=p_id)<>1 OR NOT EXISTS(SELECT 1 FROM public.ibiza_order_lines WHERE order_id=p_id AND product_id=t.product_id AND sku='IBIZA-PAPERBACK' AND kind='physical' AND quantity=1) OR NOT EXISTS(SELECT 1 FROM public.ibiza_stock_moves WHERE live_order_id=p_id AND product_id=t.product_id AND delta=-1) THEN RAISE EXCEPTION 'return_not_eligible'; END IF;
 SELECT * INTO r FROM public.ibiza_live_returns WHERE order_id=p_id;
 IF FOUND THEN RETURN to_jsonb(r)-'credit_pdf'; END IF;
 INSERT INTO public.ibiza_live_returns(order_id,reason,received_by,restocked,amount_cents,net_cents) VALUES(p_id,btrim(p_reason),p_actor,p_restock,i.gross_cents,i.net_cents) RETURNING * INTO r;
 UPDATE public.ibiza_fulfillment_mail SET state='review' WHERE order_id=p_id AND kind='shipping' AND state='pending';
 IF p_restock THEN INSERT INTO public.ibiza_stock_moves(product_id,delta,reason,actor,return_order_id) VALUES(t.product_id,1,'Retour '||o.order_no,p_actor,p_id); END IF;
 RETURN to_jsonb(r)-'credit_pdf';
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_returns01_context(p_id uuid,p_claim boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE r public.ibiza_live_returns%rowtype; t public.ibiza_live_payments%rowtype; won boolean:=false;
BEGIN
 SELECT * INTO STRICT r FROM public.ibiza_live_returns WHERE order_id=p_id FOR UPDATE;
 SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE order_id=p_id AND state='paid';
 IF p_claim AND r.refund_state='received' THEN UPDATE public.ibiza_live_returns SET refund_state='creating' WHERE order_id=p_id RETURNING * INTO r; won:=true; END IF;
 RETURN (to_jsonb(r)-'credit_pdf')||jsonb_build_object('claimed',won,'mollie_id',t.mollie_id,'request_id',t.request_id);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_returns01_review(p_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_live_returns SET refund_state='review' WHERE order_id=p_id AND refund_state='creating'; RETURN jsonb_build_object('review',true);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_returns01_apply(p_id uuid,p_refund text,p_payment text,p_amount bigint,p_state text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE r public.ibiza_live_returns%rowtype; t public.ibiza_live_payments%rowtype; n bigint;
BEGIN
 SELECT * INTO STRICT r FROM public.ibiza_live_returns WHERE order_id=p_id FOR UPDATE;
 SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE order_id=p_id AND state='paid';
 IF p_refund IS NULL OR p_refund !~ '^re_[A-Za-z0-9]{1,100}$' OR p_payment IS DISTINCT FROM t.mollie_id OR p_amount IS DISTINCT FROM r.amount_cents OR p_state IS NULL OR p_state NOT IN ('queued','pending','processing','failed','canceled','refunded') OR (r.refund_id IS NOT NULL AND r.refund_id<>p_refund) OR r.refund_state='received' THEN RAISE EXCEPTION 'refund_mismatch'; END IF;
 IF r.refund_state='refunded' THEN RETURN to_jsonb(r)-'credit_pdf'; END IF;
 IF r.refund_state IN ('failed','canceled') THEN RETURN to_jsonb(r)-'credit_pdf'; END IF;
 IF p_state='refunded' THEN
  UPDATE public.ibiza_invoice_counter SET last_no=last_no+1 WHERE series='IBZ8800' RETURNING last_no INTO n;
  IF n IS NULL THEN RAISE EXCEPTION 'invoice_counter_missing'; END IF;
  UPDATE public.ibiza_live_returns SET refund_id=p_refund,refund_state=p_state,credit_serial=n,credited_at=now() WHERE order_id=p_id RETURNING * INTO r;
  INSERT INTO public.ibiza_fulfillment_mail(order_id,kind) VALUES(p_id,'credit') ON CONFLICT DO NOTHING;
 ELSE UPDATE public.ibiza_live_returns SET refund_id=p_refund,refund_state=p_state WHERE order_id=p_id RETURNING * INTO r; END IF;
 RETURN to_jsonb(r)-'credit_pdf';
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_fulfillment02_pending() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT jsonb_build_object('mail',coalesce((SELECT jsonb_agg(to_jsonb(x)) FROM (SELECT order_id,kind FROM public.ibiza_fulfillment_mail WHERE state='pending' ORDER BY created_at LIMIT 10)x),'[]'::jsonb),'refunds',coalesce((SELECT jsonb_agg(order_id) FROM (SELECT order_id FROM public.ibiza_live_returns WHERE refund_state IN ('queued','pending','processing') AND refund_id IS NOT NULL ORDER BY received_at LIMIT 10)x),'[]'::jsonb));
$$;
CREATE OR REPLACE FUNCTION public.ibiza_fulfillment02_document(p_id uuid,p_kind text) RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT jsonb_build_object('payload',i.payload||jsonb_build_object('invoice_no',i.invoice_no,'issued_at',i.issued_at),'kind',m.kind,'state',m.state,'barcode',s.barcode,'credit_no',r.credit_no,'credited_at',r.credited_at,'credit_pdf',r.credit_pdf) FROM public.ibiza_fulfillment_mail m JOIN public.ibiza_live_invoices i USING(order_id) LEFT JOIN public.ibiza_live_shipments s USING(order_id) LEFT JOIN public.ibiza_live_returns r USING(order_id) WHERE m.order_id=p_id AND m.kind=p_kind AND ((p_kind='shipping' AND s.state='shipped' AND s.barcode IS NOT NULL) OR (p_kind='credit' AND r.refund_state='refunded'));
$$;
CREATE OR REPLACE FUNCTION public.ibiza_fulfillment02_store_credit(p_id uuid,p_pdf text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 IF p_pdf IS NULL OR length(p_pdf) NOT BETWEEN 100 AND 2000000 OR p_pdf NOT LIKE 'JVBERi0%' THEN RAISE EXCEPTION 'credit_pdf_invalid'; END IF;
 UPDATE public.ibiza_live_returns SET credit_pdf=p_pdf WHERE order_id=p_id AND refund_state='refunded' AND credit_pdf IS NULL;
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_live_returns WHERE order_id=p_id AND credit_pdf IS NOT NULL) THEN RAISE EXCEPTION 'credit_missing'; END IF;
 RETURN jsonb_build_object('stored',true);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_fulfillment02_claim(p_id uuid,p_kind text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_fulfillment_mail SET state='sending',claimed_at=now() WHERE order_id=p_id AND kind=p_kind AND state='pending' AND (p_kind='shipping' OR EXISTS(SELECT 1 FROM public.ibiza_live_returns WHERE order_id=p_id AND credit_pdf IS NOT NULL));
 IF NOT FOUND THEN RETURN jsonb_build_object('claimed',false); END IF;
 RETURN public.ibiza_fulfillment02_document(p_id,p_kind)||jsonb_build_object('claimed',true);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_fulfillment02_finish(p_id uuid,p_kind text,p_mail uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_fulfillment_mail SET state=CASE WHEN p_mail IS NULL THEN 'review' ELSE 'accepted' END,mail_id=p_mail,accepted_at=CASE WHEN p_mail IS NOT NULL THEN now() END WHERE order_id=p_id AND kind=p_kind AND state='sending'; RETURN jsonb_build_object('done',true);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_shipping02_enqueue(),public.ibiza_returns01_receive(uuid,uuid,text,boolean),public.ibiza_returns01_context(uuid,boolean),public.ibiza_returns01_review(uuid),public.ibiza_returns01_apply(uuid,text,text,bigint,text),public.ibiza_fulfillment02_pending(),public.ibiza_fulfillment02_document(uuid,text),public.ibiza_fulfillment02_store_credit(uuid,text),public.ibiza_fulfillment02_claim(uuid,text),public.ibiza_fulfillment02_finish(uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_shipping02_enqueue(),public.ibiza_returns01_receive(uuid,uuid,text,boolean),public.ibiza_returns01_context(uuid,boolean),public.ibiza_returns01_review(uuid),public.ibiza_returns01_apply(uuid,text,text,bigint,text),public.ibiza_fulfillment02_pending(),public.ibiza_fulfillment02_document(uuid,text),public.ibiza_fulfillment02_store_credit(uuid,text),public.ibiza_fulfillment02_claim(uuid,text),public.ibiza_fulfillment02_finish(uuid,text,uuid) TO service_role;

create or replace function public.ibiza_db01_snapshot(p_days integer default 30) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare since_date date; today date := (now() at time zone 'Europe/Amsterdam')::date; v_result jsonb;
begin
 if (select auth.jwt()->>'aal') is distinct from 'aal2' or not exists(select 1 from public.ibiza_dashboard_access where active) then raise insufficient_privilege; end if;
 if p_days is null or p_days not in (7,30,0) then raise exception 'period_invalid'; end if;
 since_date:=case when p_days=0 then date '1900-01-01' else today-p_days+1 end;
 with paid as (select o.id from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 lines as (select l.* from public.ibiza_order_lines l join paid p on p.id=l.order_id),
 ship as (select coalesce(sum(o.shipping_cents),0) gross,coalesce(sum(round(o.shipping_cents::numeric*100/109)::bigint),0) net from public.ibiza_orders o join paid p on p.id=o.id),
 sums as (select coalesce(sum(gross_cents),0) gross,coalesce(sum(net_cents),0) net,coalesce(sum(quantity::bigint*unit_cost_cents),0) cogs,count(*) filter(where unit_cost_cents is null) missing_cost from lines),
 expenses as (select coalesce(sum(net_cents),0) expense from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today),
 order_expenses as (select coalesce(sum(c.net_cents),0) expense from public.ibiza_live_order_costs c join paid p on p.id=c.order_id),
 credits as (select coalesce(sum(amount_cents),0) gross,coalesce(sum(net_cents),0) net from public.ibiza_live_returns where refund_state='refunded' and (credited_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 restocks as (select coalesce(sum(l.unit_cost_cents),0) cogs,count(*) filter(where l.unit_cost_cents is null) missing_cost from public.ibiza_live_returns r join public.ibiza_order_lines l on l.order_id=r.order_id where r.restocked and (r.received_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 selected_orders as (select o.* from public.ibiza_orders o where (o.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by created_at desc,id limit 200),
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents,(select i.invoice_no from public.ibiza_live_invoices i where i.order_id=o.id) invoice_no,coalesce(sum(l.gross_cents),0)+o.shipping_cents gross_cents,coalesce(sum(l.net_cents),0)+round(o.shipping_cents::numeric*100/109)::bigint net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents),
 prod as (select p.*,case when p.kind='physical' then coalesce((select sum(m.delta) from public.ibiza_stock_moves m where m.product_id=p.id),0) else null end stock from public.ibiza_products p order by name,id limit 200),
 sales as (select sku,product_name,sum(quantity) quantity,sum(net_cents) net_cents from lines group by sku,product_name order by sum(quantity) desc limit 10),
 daily as (select (o.paid_at at time zone 'Europe/Amsterdam')::date AS "day",sum(coalesce((select sum(l.net_cents) from public.ibiza_order_lines l where l.order_id=o.id),0)+round(o.shipping_cents::numeric*100/109)::bigint) net_cents,count(*) orders from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between greatest(since_date,today-29) and today group by 1 order by 1)
 select jsonb_build_object('period_days',p_days,'today',today,'summary',jsonb_build_object('gross_cents',s.gross+sh.gross-cr.gross,'net_cents',s.net+sh.net-cr.net,'sales_gross_cents',s.gross+sh.gross,'sales_net_cents',s.net+sh.net,'credit_gross_cents',cr.gross,'credit_net_cents',cr.net,'credit_vat_cents',cr.gross-cr.net,'restocked_cogs_cents',rr.cogs,'shipping_gross_cents',sh.gross,'shipping_net_cents',sh.net,'vat_cents',s.gross+sh.gross-s.net-sh.net-cr.gross+cr.net,'cogs_cents',s.cogs-rr.cogs,'cost_cents',x.expense+y.expense,'one_off_cost_cents',x.expense,'order_cost_cents',y.expense,'result_cents',case when s.missing_cost+rr.missing_cost=0 then s.net+sh.net-cr.net-s.cogs+rr.cogs-x.expense-y.expense else null end,'missing_cost',s.missing_cost+rr.missing_cost,'order_count',(select count(*) from public.ibiza_orders where not is_test and (created_at at time zone 'Europe/Amsterdam')::date between since_date and today),'paid_count',(select count(*) from paid),'to_ship',(select count(*) from public.ibiza_orders where status='paid' and not is_test and fulfillment='to_ship'),'product_count',(select count(*) from public.ibiza_products),'customer_count',(select count(*) from public.ibiza_customers),'cost_count',(select count(*) from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today),'draft_count',(select count(*) from public.ibiza_orders where status='draft')),
 'live_payments',coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at desc) from (select t.order_id,o.order_no,t.state,t.amount_cents,t.paid_at,t.created_at from public.ibiza_live_payments t join public.ibiza_orders o on o.id=t.order_id where (t.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by t.created_at desc limit 200)t),'[]'::jsonb),
 'live_reserved',coalesce((select sum(quantity) from public.ibiza_live_payments where state in ('creating','open','pending','authorized')),0),
 'live_invoices',coalesce((select jsonb_agg(to_jsonb(i) order by i.serial_no desc) from (select i.order_id,i.serial_no,i.invoice_no,i.issued_at,i.gross_cents,i.net_cents,(d.invoice_pdf IS NOT NULL) pdf_ready,coalesce(d.mail_state,'review') mail_state from public.ibiza_live_invoices i left join public.ibiza_live_documents d on d.order_id=i.order_id where (i.issued_at at time zone 'Europe/Amsterdam')::date between since_date and today order by i.serial_no desc limit 200)i),'[]'::jsonb),
 'returns',coalesce((select jsonb_agg(to_jsonb(r) order by r.received_at desc) from (select r.order_id,o.order_no,r.received_at,r.reason,r.restocked,r.refund_state,r.refund_id,r.amount_cents,r.credit_no,r.credited_at,(r.credit_pdf IS NOT NULL) pdf_ready,coalesce(m.state,'pending') mail_state from public.ibiza_live_returns r join public.ibiza_orders o on o.id=r.order_id left join public.ibiza_fulfillment_mail m on m.order_id=r.order_id and m.kind='credit' order by r.received_at desc limit 200)r),'[]'::jsonb),
 'shipping_mail',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc) from (select order_id,state,created_at from public.ibiza_fulfillment_mail where kind='shipping' order by created_at desc limit 200)m),'[]'::jsonb),
 'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc,o.id) from order_json o),'[]'::jsonb),
 'products',coalesce((select jsonb_agg(to_jsonb(p) order by p.name,p.id) from prod p),'[]'::jsonb),
 'customers',coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc,c.id) from (select * from public.ibiza_customers order by created_at desc,id limit 200)c),'[]'::jsonb),
 'moves',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id) from (select m.id,m.product_id,m.delta,m.reason,m.created_at,p.name from public.ibiza_stock_moves m join public.ibiza_products p on p.id=m.product_id order by m.created_at desc,m.id limit 200)m),'[]'::jsonb),
 'order_cost_rates',coalesce((select jsonb_agg(to_jsonb(c) order by c.category) from public.ibiza_costs c where c.cost_scope='order_rate'),'[]'::jsonb),
 'order_costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.order_id,c.category) from (select c.*,o.order_no from public.ibiza_live_order_costs c join paid p on p.id=c.order_id join public.ibiza_orders o on o.id=c.order_id order by c.incurred_on desc,c.order_id,c.category limit 200)c),'[]'::jsonb),
 'costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.id) from (select * from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today order by incurred_on desc,id limit 200)c),'[]'::jsonb),
 'sales',coalesce((select jsonb_agg(to_jsonb(sales)) from sales),'[]'::jsonb),'daily',coalesce((select jsonb_agg(to_jsonb(daily) order by daily."day") from daily),'[]'::jsonb)) into v_result from sums s cross join expenses x cross join order_expenses y cross join ship sh cross join credits cr cross join restocks rr;
 return v_result;
end $$;
revoke all on function public.ibiza_db01_snapshot(integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_snapshot(integer) to authenticated;


NOTIFY pgrst,'reload schema';
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_returns01_apply(uuid,text,text,bigint,text)','EXECUTE') AS anon_apply,has_function_privilege('authenticated','public.ibiza_returns01_apply(uuid,text,text,bigint,text)','EXECUTE') AS auth_apply,has_function_privilege('service_role','public.ibiza_returns01_apply(uuid,text,text,bigint,text)','EXECUTE') AS server_apply;
