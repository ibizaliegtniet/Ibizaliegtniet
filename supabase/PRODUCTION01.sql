-- Ibiza only. Production ledger foundation. Does not enable real checkout or call external APIs.
BEGIN;
DO $$ BEGIN
 IF to_regclass('public.ibiza_live_shipments') IS NULL OR to_regclass('public.ibiza_test_payments') IS NULL OR to_regprocedure('public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)') IS NULL THEN RAISE EXCEPTION 'Ibiza SHIPPING01/BULKSHIP01 schema missing'; END IF;
END $$;
CREATE TABLE IF NOT EXISTS public.ibiza_live_payments (
 order_id uuid PRIMARY KEY REFERENCES public.ibiza_orders(id), request_id uuid NOT NULL UNIQUE,
 amount_cents bigint NOT NULL CHECK(amount_cents>0), product_id uuid NOT NULL REFERENCES public.ibiza_products(id),
 quantity integer NOT NULL CHECK(quantity=1), state text NOT NULL CHECK(state IN ('creating','open','pending','authorized','paid','failed','canceled','expired')),
 mollie_id text UNIQUE CHECK(mollie_id IS NULL OR mollie_id ~ '^tr_[A-Za-z0-9]+$'), created_at timestamptz NOT NULL DEFAULT now(), paid_at timestamptz,
 CHECK(state='creating' OR mollie_id IS NOT NULL), CHECK((state='paid')=(paid_at IS NOT NULL))
);
CREATE TABLE IF NOT EXISTS public.ibiza_invoice_counter (series text PRIMARY KEY CHECK(series='IBZ8800'), last_no bigint NOT NULL CHECK(last_no>=0));
INSERT INTO public.ibiza_invoice_counter VALUES('IBZ8800',0) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS public.ibiza_live_invoices (
 order_id uuid PRIMARY KEY REFERENCES public.ibiza_orders(id), serial_no bigint NOT NULL UNIQUE CHECK(serial_no>0),
 invoice_no text GENERATED ALWAYS AS ('IBZ8800-' || lpad(serial_no::text,greatest(3,length(serial_no::text)),'0')) STORED UNIQUE,
 issued_at timestamptz NOT NULL DEFAULT now(), gross_cents bigint NOT NULL CHECK(gross_cents>0), net_cents bigint NOT NULL CHECK(net_cents>=0 AND net_cents<=gross_cents),
 payload jsonb NOT NULL CHECK(jsonb_typeof(payload)='object')
);
ALTER TABLE public.ibiza_live_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_invoice_counter ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_live_invoices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_live_payments,public.ibiza_invoice_counter,public.ibiza_live_invoices FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_live_payments TO service_role;
GRANT SELECT,UPDATE ON public.ibiza_invoice_counter TO service_role;
GRANT SELECT,INSERT ON public.ibiza_live_invoices TO service_role;
GRANT SELECT ON public.ibiza_live_invoices,public.ibiza_live_payments TO authenticated;
DROP POLICY IF EXISTS production01_read ON public.ibiza_live_invoices;
CREATE POLICY production01_read ON public.ibiza_live_invoices FOR SELECT TO authenticated USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS(SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))));
DROP POLICY IF EXISTS production01_read ON public.ibiza_live_payments;
CREATE POLICY production01_read ON public.ibiza_live_payments FOR SELECT TO authenticated USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS(SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))));
ALTER TABLE public.ibiza_orders DROP CONSTRAINT IF EXISTS ibiza_shop01_test_guard;
ALTER TABLE public.ibiza_orders ADD CONSTRAINT ibiza_shop01_test_guard CHECK(shop_request_id IS NULL OR (channel='webshop' AND shop_request_hash IS NOT NULL AND ((is_test AND status IN ('draft','cancelled') AND fulfillment='not_released' AND paid_at IS NULL) OR (NOT is_test AND ((status IN ('draft','pending','cancelled') AND fulfillment='not_released' AND paid_at IS NULL) OR (status='paid' AND paid_at IS NOT NULL AND fulfillment IN ('to_ship','shipped','delivered')))))));
ALTER TABLE public.ibiza_orders DROP CONSTRAINT IF EXISTS ibiza_shipping01_guard;
ALTER TABLE public.ibiza_orders ADD CONSTRAINT ibiza_shipping01_guard CHECK(shipping_cents=0 OR (shipping_cents=495 AND channel='webshop' AND (shipping_address->>'country') IS NOT DISTINCT FROM 'NL' AND shop_request_id IS NOT NULL));
ALTER TABLE public.ibiza_stock_moves ADD COLUMN IF NOT EXISTS live_order_id uuid REFERENCES public.ibiza_orders(id);
ALTER TABLE public.ibiza_stock_moves ALTER COLUMN actor DROP NOT NULL;
ALTER TABLE public.ibiza_stock_moves DROP CONSTRAINT IF EXISTS ibiza_production01_actor;
ALTER TABLE public.ibiza_stock_moves ADD CONSTRAINT ibiza_production01_actor CHECK((actor IS NOT NULL AND live_order_id IS NULL) OR (actor IS NULL AND live_order_id IS NOT NULL AND delta=-1));
CREATE UNIQUE INDEX IF NOT EXISTS ibiza_live_stock_once ON public.ibiza_stock_moves(live_order_id) WHERE live_order_id IS NOT NULL;
GRANT UPDATE(status,paid_at,fulfillment) ON public.ibiza_orders TO service_role;
GRANT INSERT(product_id,delta,reason,actor,live_order_id) ON public.ibiza_stock_moves TO service_role;
-- Shared lock with stock book. Pending production reservations cannot be consumed by manual negative adjustments.
CREATE OR REPLACE FUNCTION public.ibiza_db01_stock_guard() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE k text; current_qty bigint; reserved bigint;
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(new.product_id::text,9387));
 SELECT kind INTO k FROM public.ibiza_products WHERE id=new.product_id;
 IF k IS DISTINCT FROM 'physical' THEN RAISE EXCEPTION 'stock_physical_only'; END IF;
 SELECT coalesce(sum(delta),0) INTO current_qty FROM public.ibiza_stock_moves WHERE product_id=new.product_id;
 SELECT coalesce(sum(quantity),0) INTO reserved FROM public.ibiza_live_payments WHERE product_id=new.product_id AND state IN ('creating','open','pending','authorized');
 IF current_qty+new.delta<reserved THEN RAISE EXCEPTION 'stock_negative'; END IF;
 RETURN new;
END $$;
-- Reserve only one NL paperback, in line with current shipping support. No ebook payment.
CREATE OR REPLACE FUNCTION public.ibiza_production01_reserve(p_request_id uuid,p_name text,p_email text,p_price integer,p_address jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE p public.ibiza_products%rowtype; o public.ibiza_orders%rowtype; t public.ibiza_live_payments%rowtype; cid uuid; oid uuid; h text; stock bigint; reserved bigint; addr jsonb;
BEGIN
 IF p_request_id IS NULL OR coalesce(length(btrim(p_name)),0) NOT BETWEEN 1 AND 100 OR p_email IS NULL OR p_email<>lower(btrim(p_email)) OR length(p_email)>150 OR p_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' OR p_email LIKE '%.invalid' OR p_email LIKE '%@example.%' OR p_price IS NULL OR p_price<=0 OR jsonb_typeof(p_address) IS DISTINCT FROM 'object' OR p_address->>'country' IS DISTINCT FROM 'NL' OR coalesce(length(btrim(p_address->>'street')),0) NOT BETWEEN 1 AND 150 OR coalesce(length(btrim(p_address->>'city')),0) NOT BETWEEN 1 AND 100 OR coalesce(upper(replace(p_address->>'postcode',' ','')),'') !~ '^[1-9][0-9]{3}[A-Z]{2}$' THEN RAISE EXCEPTION 'live_order_invalid'; END IF;
 addr:=jsonb_build_object('street',btrim(p_address->>'street'),'postcode',upper(replace(p_address->>'postcode',' ','')),'city',btrim(p_address->>'city'),'country','NL');
 h:=encode(sha256(convert_to(jsonb_build_object('name',btrim(p_name),'email',p_email,'price',p_price,'address',addr)::text,'UTF8')),'hex');
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text,8800));
 SELECT * INTO o FROM public.ibiza_orders WHERE shop_request_id=p_request_id;
 IF FOUND THEN
  IF o.is_test OR o.shop_request_hash IS DISTINCT FROM h THEN RAISE EXCEPTION 'live_request_conflict'; END IF;
  SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE order_id=o.id;
  RETURN to_jsonb(t)||jsonb_build_object('order_no',o.order_no,'reused',true);
 END IF;
 SELECT * INTO STRICT p FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK';
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p.id::text,9387));
 SELECT * INTO STRICT p FROM public.ibiza_products WHERE id=p.id;
 IF NOT p.active OR p.kind<>'physical' OR p.vat_bps<>900 OR p.price_cents<>p_price THEN RAISE EXCEPTION 'live_price_changed'; END IF;
 SELECT coalesce(sum(delta),0) INTO stock FROM public.ibiza_stock_moves WHERE product_id=p.id;
 SELECT coalesce(sum(quantity),0) INTO reserved FROM public.ibiza_live_payments WHERE product_id=p.id AND state IN ('creating','open','pending','authorized');
 IF stock-reserved<1 THEN RAISE EXCEPTION 'live_stock_unavailable'; END IF;
 INSERT INTO public.ibiza_customers(name,email) VALUES(btrim(p_name),p_email) ON CONFLICT(email) DO NOTHING RETURNING id INTO cid;
 IF cid IS NULL THEN SELECT id INTO STRICT cid FROM public.ibiza_customers WHERE email=p_email; END IF;
 INSERT INTO public.ibiza_orders(customer_id,customer_name,customer_email,channel,is_test,shipping_address,shop_request_id,shop_request_hash,shipping_cents,status) VALUES(cid,btrim(p_name),p_email,'webshop',false,addr,p_request_id,h,495,'pending') RETURNING id,order_no INTO oid,o.order_no;
 INSERT INTO public.ibiza_order_lines(order_id,product_id,sku,product_name,kind,quantity,unit_price_cents,unit_cost_cents,vat_bps) VALUES(oid,p.id,p.sku,p.name,p.kind,1,p.price_cents,p.cost_cents,900);
 INSERT INTO public.ibiza_live_payments(order_id,request_id,amount_cents,product_id,quantity,state) VALUES(oid,p_request_id,p_price+495,p.id,1,'creating') RETURNING * INTO t;
 RETURN to_jsonb(t)||jsonb_build_object('order_no',o.order_no,'reused',false);
END $$;
-- Only a trusted backend, after GET payment at Mollie, may attach payment id.
CREATE OR REPLACE FUNCTION public.ibiza_production01_link(p_request_id uuid,p_mollie_id text,p_amount bigint,p_currency text,p_mode text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE t public.ibiza_live_payments%rowtype;
BEGIN
 SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE request_id=p_request_id FOR UPDATE;
 IF p_mode IS DISTINCT FROM 'live' OR p_currency IS DISTINCT FROM 'EUR' OR p_amount IS DISTINCT FROM t.amount_cents OR p_mollie_id IS NULL OR p_mollie_id !~ '^tr_[A-Za-z0-9]+$' OR (t.mollie_id IS NOT NULL AND t.mollie_id<>p_mollie_id) THEN RAISE EXCEPTION 'live_payment_mismatch'; END IF;
 IF t.mollie_id IS NULL THEN UPDATE public.ibiza_live_payments SET mollie_id=p_mollie_id,state='open' WHERE order_id=t.order_id RETURNING * INTO t; END IF;
 RETURN to_jsonb(t);
END $$;
-- Settlement is atomic. Caller must independently retrieve and verify actual Mollie payment.
CREATE OR REPLACE FUNCTION public.ibiza_production01_apply(p_request_id uuid,p_mollie_id text,p_amount bigint,p_currency text,p_mode text,p_state text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE t public.ibiza_live_payments%rowtype; o public.ibiza_orders%rowtype; inv public.ibiza_live_invoices%rowtype; n bigint; net bigint; gross bigint; lines jsonb; p_isbn text;
BEGIN
 SELECT * INTO STRICT t FROM public.ibiza_live_payments WHERE request_id=p_request_id FOR UPDATE;
 IF p_mode IS DISTINCT FROM 'live' OR p_currency IS DISTINCT FROM 'EUR' OR p_amount IS DISTINCT FROM t.amount_cents OR t.mollie_id IS NULL OR p_mollie_id IS DISTINCT FROM t.mollie_id OR p_state IS NULL OR p_state NOT IN ('open','pending','authorized','paid','failed','canceled','expired') THEN RAISE EXCEPTION 'live_payment_mismatch'; END IF;
 IF t.state='paid' THEN SELECT * INTO STRICT inv FROM public.ibiza_live_invoices WHERE order_id=t.order_id; RETURN jsonb_build_object('state','paid','invoice_no',inv.invoice_no,'order_id',t.order_id); END IF;
 IF t.state IN ('failed','canceled','expired') THEN IF p_state<>t.state THEN RAISE EXCEPTION 'live_terminal_review'; END IF; RETURN jsonb_build_object('state',t.state,'order_id',t.order_id); END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(t.product_id::text,9387));
 SELECT * INTO STRICT o FROM public.ibiza_orders WHERE id=t.order_id FOR UPDATE;
 IF o.is_test OR o.status<>'pending' OR o.channel<>'webshop' THEN RAISE EXCEPTION 'live_order_state'; END IF;
 IF p_state IN ('failed','canceled','expired') THEN UPDATE public.ibiza_live_payments SET state=p_state WHERE order_id=t.order_id; UPDATE public.ibiza_orders SET status='cancelled' WHERE id=o.id; RETURN jsonb_build_object('state',p_state,'order_id',o.id); END IF;
 IF p_state<>'paid' THEN UPDATE public.ibiza_live_payments SET state=p_state WHERE order_id=t.order_id; RETURN jsonb_build_object('state',p_state,'order_id',o.id); END IF;
 SELECT isbn INTO p_isbn FROM public.ibiza_products WHERE id=t.product_id;
 SELECT sum(l.gross_cents)+o.shipping_cents,sum(l.net_cents)+round(o.shipping_cents::numeric*100/109)::bigint,jsonb_agg(jsonb_build_object('sku',l.sku,'name',l.product_name,'isbn',p_isbn,'quantity',l.quantity,'gross_cents',l.gross_cents,'net_cents',l.net_cents,'vat_bps',l.vat_bps,'unit_price_cents',l.unit_price_cents) ORDER BY l.id) INTO gross,net,lines FROM public.ibiza_order_lines l WHERE l.order_id=o.id;
 IF gross IS DISTINCT FROM t.amount_cents OR jsonb_array_length(lines) IS DISTINCT FROM 1 OR lines->0->>'sku' IS DISTINCT FROM 'IBIZA-PAPERBACK' OR (lines->0->>'quantity')::integer<>1 OR (lines->0->>'vat_bps')::integer<>900 OR o.shipping_cents<>495 THEN RAISE EXCEPTION 'live_order_mismatch'; END IF;
 lines:=lines||jsonb_build_array(jsonb_build_object('sku','IBIZA-SHIPPING','name','Verzendkosten','quantity',1,'gross_cents',495,'net_cents',round(495::numeric*100/109)::bigint,'vat_bps',900,'unit_price_cents',495));
 UPDATE public.ibiza_live_payments SET state='paid',paid_at=now() WHERE order_id=t.order_id;
 INSERT INTO public.ibiza_stock_moves(product_id,delta,reason,actor,live_order_id) VALUES(t.product_id,-1,'Verkoop '||o.order_no,NULL,o.id);
 UPDATE public.ibiza_orders SET status='paid',paid_at=now(),fulfillment='to_ship' WHERE id=o.id;
 UPDATE public.ibiza_invoice_counter SET last_no=last_no+1 WHERE series='IBZ8800' RETURNING last_no INTO n;
 IF n IS NULL THEN RAISE EXCEPTION 'invoice_counter_missing'; END IF;
 INSERT INTO public.ibiza_live_invoices(order_id,serial_no,gross_cents,net_cents,payload) VALUES(o.id,n,gross,net,jsonb_build_object('order_id',o.id,'order_no',o.order_no,'customer_name',o.customer_name,'customer_email',o.customer_email,'address',o.shipping_address,'paid_at',now(),'lines',lines,'amount_cents',gross,'physical_qty',1,'is_test',false,'supplier',jsonb_build_object('name','Destination Known B.V.','street','Zuiderweg 7','postcode','1456 NC','city','Wijdewormer','country','Nederland','kvk','66766931','vat','NL856689804B01','iban','NL96RABO0312482760','email','adm@destination-known.eu','phone','0620076439','website','www.destination-known.eu'))) RETURNING * INTO inv;
 RETURN jsonb_build_object('state','paid','order_id',o.id,'invoice_no',inv.invoice_no);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_production01_reserve(uuid,text,text,integer,jsonb),public.ibiza_production01_link(uuid,text,bigint,text,text),public.ibiza_production01_apply(uuid,text,bigint,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_production01_reserve(uuid,text,text,integer,jsonb),public.ibiza_production01_link(uuid,text,bigint,text,text),public.ibiza_production01_apply(uuid,text,bigint,text,text,text) TO service_role;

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
 expenses as (select coalesce(sum(net_cents),0) expense from public.ibiza_costs where incurred_on between since_date and today),
 selected_orders as (select o.* from public.ibiza_orders o where (o.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by created_at desc,id limit 200),
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents,(select i.invoice_no from public.ibiza_live_invoices i where i.order_id=o.id) invoice_no,coalesce(sum(l.gross_cents),0)+o.shipping_cents gross_cents,coalesce(sum(l.net_cents),0)+round(o.shipping_cents::numeric*100/109)::bigint net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents),
 prod as (select p.*,case when p.kind='physical' then coalesce((select sum(m.delta) from public.ibiza_stock_moves m where m.product_id=p.id),0) else null end stock from public.ibiza_products p order by name,id limit 200),
 sales as (select sku,product_name,sum(quantity) quantity,sum(net_cents) net_cents from lines group by sku,product_name order by sum(quantity) desc limit 10),
 daily as (select (o.paid_at at time zone 'Europe/Amsterdam')::date AS "day",sum(coalesce((select sum(l.net_cents) from public.ibiza_order_lines l where l.order_id=o.id),0)+round(o.shipping_cents::numeric*100/109)::bigint) net_cents,count(*) orders from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between greatest(since_date,today-29) and today group by 1 order by 1)
 select jsonb_build_object('period_days',p_days,'today',today,'summary',jsonb_build_object('gross_cents',s.gross+sh.gross,'net_cents',s.net+sh.net,'shipping_gross_cents',sh.gross,'shipping_net_cents',sh.net,'vat_cents',s.gross+sh.gross-s.net-sh.net,'cogs_cents',s.cogs,'cost_cents',x.expense,'result_cents',case when s.missing_cost=0 then s.net+sh.net-s.cogs-x.expense else null end,'missing_cost',s.missing_cost,'order_count',(select count(*) from public.ibiza_orders where not is_test and (created_at at time zone 'Europe/Amsterdam')::date between since_date and today),'paid_count',(select count(*) from paid),'to_ship',(select count(*) from public.ibiza_orders where status='paid' and not is_test and fulfillment='to_ship'),'product_count',(select count(*) from public.ibiza_products),'customer_count',(select count(*) from public.ibiza_customers),'cost_count',(select count(*) from public.ibiza_costs where incurred_on between since_date and today),'draft_count',(select count(*) from public.ibiza_orders where status='draft')),
 'live_payments',coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at desc) from (select t.order_id,o.order_no,t.state,t.amount_cents,t.paid_at,t.created_at from public.ibiza_live_payments t join public.ibiza_orders o on o.id=t.order_id where (t.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by t.created_at desc limit 200)t),'[]'::jsonb),
 'live_reserved',coalesce((select sum(quantity) from public.ibiza_live_payments where state in ('creating','open','pending','authorized')),0),
 'live_invoices',coalesce((select jsonb_agg(to_jsonb(i) order by i.serial_no desc) from (select i.order_id,i.serial_no,i.invoice_no,i.issued_at,i.gross_cents,i.net_cents from public.ibiza_live_invoices i where (i.issued_at at time zone 'Europe/Amsterdam')::date between since_date and today order by i.serial_no desc limit 200)i),'[]'::jsonb),
 'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc,o.id) from order_json o),'[]'::jsonb),
 'products',coalesce((select jsonb_agg(to_jsonb(p) order by p.name,p.id) from prod p),'[]'::jsonb),
 'customers',coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc,c.id) from (select * from public.ibiza_customers order by created_at desc,id limit 200)c),'[]'::jsonb),
 'moves',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id) from (select m.id,m.product_id,m.delta,m.reason,m.created_at,p.name from public.ibiza_stock_moves m join public.ibiza_products p on p.id=m.product_id order by m.created_at desc,m.id limit 200)m),'[]'::jsonb),
 'costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.id) from (select * from public.ibiza_costs where incurred_on between since_date and today order by incurred_on desc,id limit 200)c),'[]'::jsonb),
 'sales',coalesce((select jsonb_agg(to_jsonb(sales)) from sales),'[]'::jsonb),'daily',coalesce((select jsonb_agg(to_jsonb(daily) order by daily."day") from daily),'[]'::jsonb)) into v_result from sums s cross join expenses x cross join ship sh;
 return v_result;
end $$;
revoke all on function public.ibiza_db01_snapshot(integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_snapshot(integer) to authenticated;

NOTIFY pgrst,'reload schema';
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_production01_apply(uuid,text,bigint,text,text,text)','EXECUTE') AS anon_apply,has_function_privilege('authenticated','public.ibiza_production01_apply(uuid,text,bigint,text,text,text)','EXECUTE') AS auth_apply,has_function_privilege('service_role','public.ibiza_production01_apply(uuid,text,bigint,text,text,text)','EXECUTE') AS server_apply;
