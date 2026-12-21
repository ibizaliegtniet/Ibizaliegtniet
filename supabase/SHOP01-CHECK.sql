-- Run separately after SHOP01.sql. All fixture data is rolled back.
BEGIN;
DO $$ BEGIN
 IF has_function_privilege('anon','public.ibiza_shop01_catalog()','EXECUTE') OR has_function_privilege('anon','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') OR NOT has_function_privilege('service_role','public.ibiza_shop01_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') THEN RAISE EXCEPTION 'shop_acl_failed'; END IF;
 IF EXISTS(SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname IN ('ibiza_products','ibiza_customers','ibiza_orders','ibiza_order_lines','ibiza_stock_moves','ibiza_costs') AND NOT c.relrowsecurity) THEN RAISE EXCEPTION 'rls_failed'; END IF;
END $$;
-- Ensure e-book active and known price in this temporary transaction; rollback restores original values.
UPDATE public.ibiza_products SET active=true,price_cents=1299 WHERE sku='IBIZA-EBOOK';
UPDATE public.ibiza_products SET active=false WHERE sku='IBIZA-PAPERBACK';
SET LOCAL ROLE service_role;
DO $$ DECLARE rid uuid:=gen_random_uuid(); em text:='shopcheck-'||replace(rid::text,'-','')||'@example.invalid'; a jsonb; b jsonb; l jsonb:='[{"sku":"IBIZA-EBOOK","quantity":2,"unit_price_cents":1299}]'::jsonb; BEGIN
 IF EXISTS(SELECT 1 FROM jsonb_array_elements(public.ibiza_shop01_catalog()) j WHERE j->>'sku'='IBIZA-PAPERBACK') THEN RAISE EXCEPTION 'inactive_product_exposed'; END IF;
 a:=public.ibiza_shop01_create_draft(rid,'TEST SHOP01',em,l,NULL);
 b:=public.ibiza_shop01_create_draft(rid,'TEST SHOP01',em,l,NULL);
 IF a IS DISTINCT FROM b OR (a->>'gross_cents')::bigint<>2598 THEN RAISE EXCEPTION 'shop_idempotency_failed'; END IF;
 IF (SELECT count(*) FROM public.ibiza_orders WHERE shop_request_id=rid AND status='draft' AND is_test AND paid_at IS NULL AND fulfillment='not_released')<>1 THEN RAISE EXCEPTION 'shop_draft_failed'; END IF;
 IF (SELECT count(*) FROM public.ibiza_order_lines WHERE order_id=(SELECT id FROM public.ibiza_orders WHERE shop_request_id=rid))<>1 THEN RAISE EXCEPTION 'shop_lines_failed'; END IF;
 BEGIN
  PERFORM public.ibiza_shop01_create_draft(gen_random_uuid(),'TEST SHOP01',em,'[{"sku":"IBIZA-EBOOK","quantity":1,"unit_price_cents":1}]'::jsonb,NULL);
  RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='wrong_price_accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL; END;
 BEGIN
  PERFORM public.ibiza_shop01_create_draft(rid,'DIFFERENT',em,l,NULL);
  RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='changed_idempotency_accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL; END;
 BEGIN
  PERFORM public.ibiza_shop01_create_draft(gen_random_uuid(),'TEST SHOP01',em,'[{"sku":"IBIZA-PAPERBACK","quantity":1,"unit_price_cents":1999}]'::jsonb,jsonb_build_object('street','Teststraat 1','postcode','1234 AB','city','Teststad','country','NL'));
  RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='inactive_product_accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL; END;
END $$;
RESET ROLE;
SELECT 'GROEN: server-only RPC, RLS, actuele prijs, concept en idempotency; rollback volgt' AS shop01_check;
ROLLBACK;
