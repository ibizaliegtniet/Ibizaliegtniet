-- SHIPPING01; only Ibiza project. No changes to historical invoices or stock.
BEGIN;
DO $$ BEGIN
 IF to_regclass('public.ibiza_test_documents') IS NULL OR to_regprocedure('public.ibiza_mollie01_prepare(uuid)') IS NULL THEN RAISE EXCEPTION 'Ibiza schema missing'; END IF;
END $$;
ALTER TABLE public.ibiza_orders ADD COLUMN IF NOT EXISTS shipping_cents integer NOT NULL DEFAULT 0;
ALTER TABLE public.ibiza_orders DROP CONSTRAINT IF EXISTS ibiza_shipping01_guard;
ALTER TABLE public.ibiza_orders ADD CONSTRAINT ibiza_shipping01_guard CHECK (shipping_cents=0 OR (shipping_cents=495 AND is_test AND channel='webshop' AND (shipping_address->>'country') IS NOT DISTINCT FROM 'NL' AND shop_request_id IS NOT NULL));
CREATE OR REPLACE FUNCTION public.ibiza_shop02_create_draft(p_request_id uuid,p_name text,p_email text,p_lines jsonb,p_address jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE v_hash text; existing public.ibiza_orders%rowtype; p public.ibiza_products%rowtype; l jsonb; cid uuid; oid uuid; n text; total bigint:=0; q integer; qty_available bigint; v_lines jsonb:='[]'::jsonb; physical boolean:=false;
BEGIN
 IF p_request_id IS NULL OR p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 1 AND 100 OR p_email IS NULL OR length(p_email)>150 OR p_email<>lower(p_email) OR p_email !~ '^[a-z0-9._+\-]+@example\.invalid$' THEN RAISE EXCEPTION 'shop_invalid'; END IF;
 IF jsonb_typeof(p_lines) IS DISTINCT FROM 'array' THEN RAISE EXCEPTION 'shop_invalid'; END IF;
 IF jsonb_array_length(p_lines) NOT BETWEEN 1 AND 2 THEN RAISE EXCEPTION 'shop_invalid'; END IF;
 IF (SELECT count(DISTINCT value->>'sku') FROM jsonb_array_elements(p_lines))<>jsonb_array_length(p_lines) THEN RAISE EXCEPTION 'shop_invalid'; END IF;
 SELECT encode(sha256(convert_to(jsonb_build_object('name',p_name,'email',p_email,'lines',p_lines,'address',p_address)::text,'UTF8')),'hex') INTO v_hash;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text,21002));
 SELECT * INTO existing FROM public.ibiza_orders WHERE shop_request_id=p_request_id;
 IF FOUND THEN
   IF existing.shop_request_hash IS DISTINCT FROM v_hash OR existing.status<>'draft' OR existing.shipping_cents<>(CASE WHEN EXISTS(SELECT 1 FROM jsonb_array_elements(p_lines) AS item(value) WHERE item.value->>'sku'='IBIZA-PAPERBACK') THEN 495 ELSE 0 END) THEN RAISE EXCEPTION 'shop_request_conflict'; END IF;
   SELECT coalesce(sum(gross_cents),0) INTO total FROM public.ibiza_order_lines WHERE order_id=existing.id;
   RETURN jsonb_build_object('order_no',existing.order_no,'gross_cents',total+existing.shipping_cents,'shipping_cents',existing.shipping_cents,'is_test',true);
 END IF;
 FOR l IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'sku' LOOP
  IF jsonb_typeof(l) IS DISTINCT FROM 'object' OR coalesce(l->>'sku','') NOT IN ('IBIZA-EBOOK','IBIZA-PAPERBACK') OR jsonb_typeof(l->'quantity') IS DISTINCT FROM 'number' OR jsonb_typeof(l->'unit_price_cents') IS DISTINCT FROM 'number' OR coalesce(l->>'quantity','') !~ '^[0-9]{1,2}$' OR coalesce(l->>'unit_price_cents','') !~ '^[0-9]{1,8}$' THEN RAISE EXCEPTION 'shop_invalid'; END IF;
  q:=(l->>'quantity')::integer; IF q NOT BETWEEN 1 AND 20 THEN RAISE EXCEPTION 'shop_invalid'; END IF;
  SELECT * INTO p FROM public.ibiza_products WHERE sku=l->>'sku' AND active;
  IF NOT FOUND OR p.price_cents<>(l->>'unit_price_cents')::integer OR p.vat_bps<>900 THEN RAISE EXCEPTION 'shop_price_or_availability_changed'; END IF;
  IF p.kind='physical' THEN
   physical:=true;
   SELECT coalesce(sum(delta),0) INTO qty_available FROM public.ibiza_stock_moves WHERE product_id=p.id;
   IF qty_available<q THEN RAISE EXCEPTION 'shop_stock_unavailable'; END IF;
  END IF;
  total:=total+p.price_cents::bigint*q;
  v_lines:=v_lines||jsonb_build_array(jsonb_build_object('id',p.id,'sku',p.sku,'name',p.name,'kind',p.kind,'quantity',q,'price',p.price_cents,'cost',p.cost_cents,'vat',p.vat_bps));
 END LOOP;
 IF physical THEN
  IF jsonb_typeof(p_address) IS DISTINCT FROM 'object' OR coalesce(p_address->>'country','')<>'NL' OR coalesce(length(btrim(p_address->>'street')),0) NOT BETWEEN 1 AND 150 OR coalesce(length(btrim(p_address->>'postcode')),0) NOT BETWEEN 1 AND 12 OR coalesce(length(btrim(p_address->>'city')),0) NOT BETWEEN 1 AND 100 THEN RAISE EXCEPTION 'shop_address_invalid'; END IF;
  p_address:=jsonb_build_object('street',p_address->>'street','postcode',p_address->>'postcode','city',p_address->>'city','country','NL');
 ELSE p_address:=NULL; END IF;
 INSERT INTO public.ibiza_customers(name,email) VALUES(btrim(p_name),p_email) ON CONFLICT(email) DO NOTHING RETURNING id INTO cid;
 IF cid IS NULL THEN SELECT id INTO STRICT cid FROM public.ibiza_customers WHERE email=p_email; END IF;
 INSERT INTO public.ibiza_orders(customer_id,customer_name,customer_email,channel,is_test,shipping_address,shop_request_id,shop_request_hash,shipping_cents)
 VALUES(cid,btrim(p_name),p_email,'webshop',true,p_address,p_request_id,v_hash,CASE WHEN physical THEN 495 ELSE 0 END) RETURNING id,order_no INTO oid,n;
 FOR l IN SELECT value FROM jsonb_array_elements(v_lines) LOOP
  INSERT INTO public.ibiza_order_lines(order_id,product_id,sku,product_name,kind,quantity,unit_price_cents,unit_cost_cents,vat_bps)
  VALUES(oid,(l->>'id')::uuid,l->>'sku',l->>'name',l->>'kind',(l->>'quantity')::integer,(l->>'price')::integer,(l->>'cost')::integer,(l->>'vat')::integer);
 END LOOP;
 RETURN jsonb_build_object('order_no',n,'gross_cents',total+CASE WHEN physical THEN 495 ELSE 0 END,'shipping_cents',CASE WHEN physical THEN 495 ELSE 0 END,'is_test',true);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.ibiza_mollie01_prepare(p_request_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE o public.ibiza_orders%rowtype; t public.ibiza_test_payments%rowtype; total bigint; physical integer; stock bigint; reserved bigint; ls jsonb;
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(21003,1);
 SELECT * INTO o FROM public.ibiza_orders WHERE shop_request_id=p_request_id AND is_test AND channel='webshop' AND status='draft' AND customer_email LIKE '%@example.invalid';
 IF NOT FOUND THEN RAISE EXCEPTION 'test_order_not_found'; END IF;
 SELECT * INTO t FROM public.ibiza_test_payments WHERE request_id=p_request_id;
 IF FOUND THEN RETURN to_jsonb(t); END IF;
 SELECT coalesce(sum(l.gross_cents),0),coalesce(sum(l.quantity) FILTER(WHERE l.kind='physical'),0),jsonb_agg(jsonb_build_object('sku',l.sku,'name',l.product_name,'isbn',p.isbn,'quantity',l.quantity,'gross_cents',l.gross_cents,'net_cents',l.net_cents,'vat_bps',l.vat_bps,'unit_price_cents',l.unit_price_cents) ORDER BY l.id)
 INTO total,physical,ls FROM public.ibiza_order_lines l JOIN public.ibiza_products p ON p.id=l.product_id WHERE l.order_id=o.id;
 IF total<=0 OR ls IS NULL OR physical>20 OR EXISTS(SELECT 1 FROM public.ibiza_order_lines l JOIN public.ibiza_products p ON p.id=l.product_id WHERE l.order_id=o.id AND (NOT p.active OR p.price_cents<>l.unit_price_cents OR p.vat_bps<>l.vat_bps OR p.sku<>l.sku OR p.kind<>l.kind OR (l.kind='physical' AND l.sku<>'IBIZA-PAPERBACK'))) THEN RAISE EXCEPTION 'test_order_invalid_or_price_changed'; END IF;
 IF physical>0 THEN
  SELECT coalesce(sum(m.delta),0) INTO stock FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
  SELECT coalesce(sum(physical_qty),0) INTO reserved FROM public.ibiza_test_payments WHERE state IN ('creating','open','pending','authorized','paid');
  IF stock-reserved<physical THEN RAISE EXCEPTION 'test_stock_unavailable'; END IF;
 END IF;
 IF o.shipping_cents<>0 THEN
  IF physical<1 OR o.shipping_cents<>495 THEN RAISE EXCEPTION 'shipping_invalid'; END IF;
  total:=total+o.shipping_cents;
  ls:=ls||jsonb_build_array(jsonb_build_object('sku','IBIZA-SHIPPING','name','Verzendkosten','isbn',NULL,'quantity',1,'gross_cents',o.shipping_cents,'net_cents',round(o.shipping_cents::numeric*100/109)::bigint,'vat_bps',900,'unit_price_cents',o.shipping_cents));
 END IF;
 INSERT INTO public.ibiza_test_payments(request_id,order_id,order_no,amount_cents,physical_qty,lines) VALUES(p_request_id,o.id,o.order_no,total,physical,ls) RETURNING * INTO t;
 RETURN to_jsonb(t);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_mollie01_prepare(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_mollie01_prepare(uuid) TO service_role;
create or replace function public.ibiza_db01_snapshot(p_days integer default 30) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare since_date date; today date := (now() at time zone 'Europe/Amsterdam')::date; v_result jsonb;
begin
 if (select auth.jwt()->>'aal') is distinct from 'aal2' or not exists(select 1 from public.ibiza_dashboard_access where active) then raise insufficient_privilege; end if;
 if p_days is null or p_days not in (7,30,0) then raise exception 'period_invalid'; end if;
 since_date:=case when p_days=0 then date '1900-01-01' else today-p_days+1 end;
 with paid as (select o.id from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 lines as (select l.* from public.ibiza_order_lines l join paid p on p.id=l.order_id),
 sums as (select coalesce(sum(gross_cents),0) gross,coalesce(sum(net_cents),0) net,coalesce(sum(quantity::bigint*unit_cost_cents),0) cogs,count(*) filter(where unit_cost_cents is null) missing_cost from lines),
 expenses as (select coalesce(sum(net_cents),0) expense from public.ibiza_costs where incurred_on between since_date and today),
 selected_orders as (select o.* from public.ibiza_orders o where (o.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by created_at desc,id limit 200),
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents,coalesce(sum(l.gross_cents),0)+o.shipping_cents gross_cents,coalesce(sum(l.net_cents),0)+round(o.shipping_cents::numeric*100/109)::bigint net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents),
 prod as (select p.*,case when p.kind='physical' then coalesce((select sum(m.delta) from public.ibiza_stock_moves m where m.product_id=p.id),0) else null end stock from public.ibiza_products p order by name,id limit 200),
 sales as (select sku,product_name,sum(quantity) quantity,sum(net_cents) net_cents from lines group by sku,product_name order by sum(quantity) desc limit 10),
 daily as (select (o.paid_at at time zone 'Europe/Amsterdam')::date AS "day",sum(l.net_cents) net_cents,count(distinct o.id) orders from public.ibiza_orders o join public.ibiza_order_lines l on l.order_id=o.id where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between greatest(since_date,today-29) and today group by 1 order by 1)
 select jsonb_build_object('period_days',p_days,'today',today,'summary',jsonb_build_object('gross_cents',s.gross,'net_cents',s.net,'cogs_cents',s.cogs,'cost_cents',x.expense,'result_cents',case when s.missing_cost=0 then s.net-s.cogs-x.expense else null end,'missing_cost',s.missing_cost,'order_count',(select count(*) from public.ibiza_orders where (created_at at time zone 'Europe/Amsterdam')::date between since_date and today),'paid_count',(select count(*) from paid),'to_ship',(select count(*) from public.ibiza_orders where status='paid' and not is_test and fulfillment='to_ship'),'product_count',(select count(*) from public.ibiza_products),'customer_count',(select count(*) from public.ibiza_customers),'cost_count',(select count(*) from public.ibiza_costs where incurred_on between since_date and today),'draft_count',(select count(*) from public.ibiza_orders where status='draft')),
 'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc,o.id) from order_json o),'[]'::jsonb),
 'products',coalesce((select jsonb_agg(to_jsonb(p) order by p.name,p.id) from prod p),'[]'::jsonb),
 'customers',coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc,c.id) from (select * from public.ibiza_customers order by created_at desc,id limit 200)c),'[]'::jsonb),
 'moves',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id) from (select m.id,m.product_id,m.delta,m.reason,m.created_at,p.name from public.ibiza_stock_moves m join public.ibiza_products p on p.id=m.product_id order by m.created_at desc,m.id limit 200)m),'[]'::jsonb),
 'costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.id) from (select * from public.ibiza_costs where incurred_on between since_date and today order by incurred_on desc,id limit 200)c),'[]'::jsonb),
 'sales',coalesce((select jsonb_agg(to_jsonb(sales)) from sales),'[]'::jsonb),'daily',coalesce((select jsonb_agg(to_jsonb(daily) order by daily."day") from daily),'[]'::jsonb)) into v_result from sums s cross join expenses x;
 return v_result;
end $$;
revoke all on function public.ibiza_db01_snapshot(integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_snapshot(integer) to authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS anon_checkout,has_function_privilege('authenticated','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS auth_checkout,has_function_privilege('service_role','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS server_checkout;
