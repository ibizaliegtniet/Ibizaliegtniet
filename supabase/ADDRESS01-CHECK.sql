-- Rollback-only: no real payments, permanent orders, invoices, stock movements or mail.
BEGIN;
SET LOCAL ROLE service_role;
DO $check$
DECLARE rid uuid:=gen_random_uuid(); badid uuid:=gen_random_uuid(); result jsonb; addr jsonb; price integer; bad jsonb; before_no bigint;
BEGIN
 SELECT price_cents INTO STRICT price FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK';
 SELECT last_no INTO STRICT before_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800';
 addr:='{"street":"Voorbeeldstraat 12 B2","street_name":"Voorbeeldstraat","number":"12","number_suffix":"B2","postcode":"1234AB","city":"Teststad","country":"NL"}'::jsonb;
 FOR bad IN SELECT x FROM jsonb_array_elements(jsonb_build_array(addr||'{"number":""}'::jsonb,addr||'{"street":"Voorbeeldstraat"}'::jsonb,addr||'{"number_suffix":"?"}'::jsonb,'{"street":"Voorbeeldstraat","postcode":"1234AB","city":"Teststad","country":"NL"}'::jsonb)) t(x) LOOP
  BEGIN
   PERFORM public.ibiza_production01_reserve(badid,'Technische controle','address-'||badid::text||'@qa.example.net',price,bad);
   RAISE EXCEPTION 'invalid address accepted';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'live_order_invalid' THEN RAISE; END IF; END;
 END LOOP;
 IF EXISTS(SELECT 1 FROM public.ibiza_orders WHERE shop_request_id=badid) THEN RAISE EXCEPTION 'invalid order persisted'; END IF;
 result:=public.ibiza_production01_reserve(rid,'Technische controle','address-'||rid::text||'@qa.example.net',price,addr);
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_orders WHERE id=(result->>'order_id')::uuid AND shipping_address @> addr) THEN RAISE EXCEPTION 'address fields lost'; END IF;
 IF (public.ibiza_production01_reserve(rid,'Technische controle','address-'||rid::text||'@qa.example.net',price,addr)->>'order_id') IS DISTINCT FROM result->>'order_id' THEN RAISE EXCEPTION 'idempotency'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_live_invoices WHERE order_id=(result->>'order_id')::uuid) OR (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800')<>before_no THEN RAISE EXCEPTION 'invoice before payment'; END IF;
END $check$;
SELECT 'GROEN: required address, structured persistence, idempotency, no invoice before payment; rollback follows' AS address01_check;
ROLLBACK;
