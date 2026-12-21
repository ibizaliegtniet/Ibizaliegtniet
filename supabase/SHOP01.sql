-- IBIZA-PRODUCT01 & SHOP01. ONLY ibizaliegtniet. Additive migration; no test sales paid.
BEGIN;
ALTER TABLE public.ibiza_products ADD COLUMN IF NOT EXISTS shop_image text CHECK (shop_image IS NULL OR shop_image IN ('mockup7','mockup8'));
GRANT UPDATE(shop_image) ON public.ibiza_products TO authenticated;
ALTER TABLE public.ibiza_orders ADD COLUMN IF NOT EXISTS is_test boolean NOT NULL DEFAULT false;
ALTER TABLE public.ibiza_orders ADD COLUMN IF NOT EXISTS shipping_address jsonb;
ALTER TABLE public.ibiza_orders ADD COLUMN IF NOT EXISTS shop_request_id uuid;
ALTER TABLE public.ibiza_orders ADD COLUMN IF NOT EXISTS shop_request_hash text;
CREATE UNIQUE INDEX IF NOT EXISTS ibiza_shop01_request_unique ON public.ibiza_orders(shop_request_id) WHERE shop_request_id IS NOT NULL;
ALTER TABLE public.ibiza_orders DROP CONSTRAINT IF EXISTS ibiza_shop01_test_guard;
ALTER TABLE public.ibiza_orders ADD CONSTRAINT ibiza_shop01_test_guard CHECK (shop_request_id IS NULL OR (is_test AND channel='webshop' AND status IN ('draft','cancelled') AND fulfillment='not_released' AND paid_at IS NULL AND shop_request_hash IS NOT NULL));
-- Imported reference prices. VAT 9% is a provisional test setting, check before production. No stock invented.
INSERT INTO public.ibiza_products(sku,name,kind,price_cents,cost_cents,vat_bps,active) VALUES
 ('IBIZA-EBOOK','E-book','digital',1299,NULL,900,true),('IBIZA-PAPERBACK','Paperback','physical',1999,NULL,900,true)
ON CONFLICT(sku) DO NOTHING;
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.ibiza_products WHERE (sku='IBIZA-EBOOK' AND kind<>'digital') OR (sku='IBIZA-PAPERBACK' AND kind<>'physical')) THEN RAISE EXCEPTION 'shop01_sku_conflict'; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_shop01_slot_guard() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF OLD.sku IN ('IBIZA-EBOOK','IBIZA-PAPERBACK') AND (NEW.sku<>OLD.sku OR NEW.kind<>OLD.kind) THEN RAISE EXCEPTION 'shop01_slot_locked'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.ibiza_shop01_slot_guard() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS ibiza_shop01_slot_guard ON public.ibiza_products;
CREATE TRIGGER ibiza_shop01_slot_guard BEFORE UPDATE ON public.ibiza_products FOR EACH ROW EXECUTE FUNCTION public.ibiza_shop01_slot_guard();
-- Server-only API. No direct anon grants. Uses isolated Ibiza secret key, never exposed in browser.
GRANT SELECT ON public.ibiza_products,public.ibiza_stock_moves,public.ibiza_customers,public.ibiza_orders,public.ibiza_order_lines TO service_role;
GRANT INSERT ON public.ibiza_customers,public.ibiza_orders,public.ibiza_order_lines TO service_role;
CREATE OR REPLACE FUNCTION public.ibiza_shop01_catalog() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('sku',p.sku,'name',p.name,'kind',p.kind,'price_cents',p.price_cents,'shop_image',p.shop_image,'stock',CASE WHEN p.kind='physical' THEN s.qty ELSE NULL END,'available',p.kind='digital' OR s.qty>0) ORDER BY p.sku),'[]'::jsonb)
 FROM public.ibiza_products p CROSS JOIN LATERAL (SELECT coalesce(sum(m.delta),0) AS qty FROM public.ibiza_stock_moves m WHERE m.product_id=p.id) s
 WHERE p.active AND p.sku IN ('IBIZA-EBOOK','IBIZA-PAPERBACK');
$$;
REVOKE ALL ON FUNCTION public.ibiza_shop01_catalog() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_shop01_catalog() TO service_role;
CREATE OR REPLACE FUNCTION public.ibiza_shop01_create_draft(p_request_id uuid,p_name text,p_email text,p_lines jsonb,p_address jsonb DEFAULT NULL) RETURNS jsonb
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
   IF existing.shop_request_hash IS DISTINCT FROM v_hash OR existing.status<>'draft' THEN RAISE EXCEPTION 'shop_request_conflict'; END IF;
   SELECT coalesce(sum(gross_cents),0) INTO total FROM public.ibiza_order_lines WHERE order_id=existing.id;
   RETURN jsonb_build_object('order_no',existing.order_no,'gross_cents',total,'is_test',true);
 END IF;
 FOR l IN SELECT value FROM jsonb_array_elements(p_lines) ORDER BY value->>'sku' LOOP
  IF jsonb_typeof(l) IS DISTINCT FROM 'object' OR coalesce(l->>'sku','') NOT IN ('IBIZA-EBOOK','IBIZA-PAPERBACK') OR jsonb_typeof(l->'quantity') IS DISTINCT FROM 'number' OR jsonb_typeof(l->'unit_price_cents') IS DISTINCT FROM 'number' OR coalesce(l->>'quantity','') !~ '^[0-9]{1,2}$' OR coalesce(l->>'unit_price_cents','') !~ '^[0-9]{1,8}$' THEN RAISE EXCEPTION 'shop_invalid'; END IF;
  q:=(l->>'quantity')::integer; IF q NOT BETWEEN 1 AND 20 THEN RAISE EXCEPTION 'shop_invalid'; END IF;
  SELECT * INTO p FROM public.ibiza_products WHERE sku=l->>'sku' AND active;
  IF NOT FOUND OR p.price_cents<>(l->>'unit_price_cents')::integer THEN RAISE EXCEPTION 'shop_price_or_availability_changed'; END IF;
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
 INSERT INTO public.ibiza_orders(customer_id,customer_name,customer_email,channel,is_test,shipping_address,shop_request_id,shop_request_hash)
 VALUES(cid,btrim(p_name),p_email,'webshop',true,p_address,p_request_id,v_hash) RETURNING id,order_no INTO oid,n;
 FOR l IN SELECT value FROM jsonb_array_elements(v_lines) LOOP
  INSERT INTO public.ibiza_order_lines(order_id,product_id,sku,product_name,kind,quantity,unit_price_cents,unit_cost_cents,vat_bps)
  VALUES(oid,(l->>'id')::uuid,l->>'sku',l->>'name',l->>'kind',(l->>'quantity')::integer,(l->>'price')::integer,(l->>'cost')::integer,(l->>'vat')::integer);
 END LOOP;
 RETURN jsonb_build_object('order_no',n,'gross_cents',total,'is_test',true);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb) TO service_role;

-- Backwards compatible snapshot; test orders explicitly visible and excluded from paid metrics.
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
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,coalesce(sum(l.gross_cents),0) gross_cents,coalesce(sum(l.net_cents),0) net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address),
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
COMMIT;
SELECT sku,name,kind,price_cents,active FROM public.ibiza_products WHERE sku IN ('IBIZA-EBOOK','IBIZA-PAPERBACK') ORDER BY sku;
SELECT has_function_privilege('anon','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS anon_checkout,has_function_privilege('authenticated','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS auth_checkout,has_function_privilege('service_role','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') AS server_checkout;
