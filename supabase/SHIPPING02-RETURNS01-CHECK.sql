-- Run only in Ibiza. Rolls back all records, number allocations and stock. No external API requests.
BEGIN;
DO $$ BEGIN PERFORM set_config('ibiza.check_actor',coalesce((SELECT u.id::text FROM auth.users u JOIN public.ibiza_dashboard_access a ON lower(u.email)=a.email WHERE a.active LIMIT 1),''),true); END $$;
SET LOCAL ROLE service_role;
DO $$
DECLARE req uuid:=gen_random_uuid(); m text:='tr_'||replace(gen_random_uuid()::text,'-',''); re text:='re_'||replace(gen_random_uuid()::text,'-',''); p public.ibiza_products%rowtype; a jsonb; r jsonb; oid uuid; batch uuid; qty_before bigint; serial_before bigint; actor uuid:=nullif(current_setting('ibiza.check_actor',true),'')::uuid; addr jsonb:='{"street":"Teststraat 1","postcode":"1234AB","city":"Teststad","country":"NL"}';
BEGIN
 IF actor IS NULL THEN RAISE EXCEPTION 'Active dashboard user required'; END IF;
 IF has_function_privilege('anon','public.ibiza_returns01_apply(uuid,text,text,bigint,text)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_returns01_apply(uuid,text,text,bigint,text)','EXECUTE') OR has_table_privilege('authenticated','public.ibiza_live_returns','UPDATE') THEN RAISE EXCEPTION 'return_privileges'; END IF;
 SELECT * INTO STRICT p FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK';
 SELECT coalesce(sum(delta),0) INTO qty_before FROM public.ibiza_stock_moves WHERE product_id=p.id;
 SELECT last_no INTO STRICT serial_before FROM public.ibiza_invoice_counter WHERE series='IBZ8800';
 a:=public.ibiza_production01_reserve(req,'Technische rollbackcontrole','returns-'||req::text||'@qa.example.net',p.price_cents,addr);oid:=(a->>'order_id')::uuid;
 PERFORM public.ibiza_production01_link(req,m,p.price_cents+495,'EUR','live');
 PERFORM public.ibiza_production01_apply(req,m,p.price_cents+495,'EUR','live','paid');
 PERFORM public.ibiza_bulkship01_claim(oid,'{"cc":"NL","person":"Test Klant","street":"Teststraat","number":"1","postal_code":"1234AB","city":"Teststad"}');
 UPDATE public.ibiza_live_shipments SET state='ready',provider_id=(9000000000000+floor(random()*100000000)::bigint),barcode='3S'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,12)) WHERE order_id=oid;
 IF EXISTS(SELECT 1 FROM public.ibiza_fulfillment_mail WHERE order_id=oid AND kind='shipping') THEN RAISE EXCEPTION 'mail_before_print'; END IF;
 batch:=public.ibiza_bulkship01_batch(ARRAY[oid]);
 PERFORM public.ibiza_bulkship01_confirm(batch);PERFORM public.ibiza_bulkship01_confirm(batch);
 IF (SELECT count(*) FROM public.ibiza_fulfillment_mail WHERE order_id=oid AND kind='shipping')<>1 THEN RAISE EXCEPTION 'shipping_mail_missing_or_duplicate'; END IF;
 IF (public.ibiza_fulfillment02_claim(oid,'shipping')->>'claimed') IS DISTINCT FROM 'true' OR (public.ibiza_fulfillment02_claim(oid,'shipping')->>'claimed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'shipping_claim_duplicate'; END IF;
 PERFORM public.ibiza_fulfillment02_finish(oid,'shipping',gen_random_uuid());
 PERFORM public.ibiza_returns01_receive(oid,actor,'Rollbackcontrole',true);PERFORM public.ibiza_returns01_receive(oid,actor,'Rollbackcontrole',true);
 IF (SELECT count(*) FROM public.ibiza_stock_moves WHERE return_order_id=oid)<>1 OR (SELECT coalesce(sum(delta),0) FROM public.ibiza_stock_moves WHERE product_id=p.id)<>qty_before THEN RAISE EXCEPTION 'return_stock_duplicate_or_missing'; END IF;
 IF (public.ibiza_returns01_context(oid,true)->>'claimed') IS DISTINCT FROM 'true' OR (public.ibiza_returns01_context(oid,true)->>'claimed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'refund_claim_duplicate'; END IF;
 BEGIN
  PERFORM public.ibiza_returns01_apply(oid,re,m,p.price_cents+494,'refunded');RAISE EXCEPTION 'wrong_refund_amount_accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'refund_mismatch' THEN RAISE; END IF; END;
 PERFORM public.ibiza_returns01_apply(oid,re,m,p.price_cents+495,'pending');
 IF (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800')<>serial_before+1 THEN RAISE EXCEPTION 'credit_before_refund'; END IF;
 r:=public.ibiza_returns01_apply(oid,re,m,p.price_cents+495,'refunded');PERFORM public.ibiza_returns01_apply(oid,re,m,p.price_cents+495,'refunded');
 IF (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800')<>serial_before+2 OR r->>'credit_no' IS NULL OR (SELECT count(*) FROM public.ibiza_fulfillment_mail WHERE order_id=oid AND kind='credit')<>1 THEN RAISE EXCEPTION 'credit_missing_or_duplicate'; END IF;
 IF (public.ibiza_fulfillment02_claim(oid,'credit')->>'claimed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'credit_mail_before_pdf'; END IF;
 PERFORM public.ibiza_fulfillment02_store_credit(oid,'JVBERi0'||repeat('A',120));
 IF (public.ibiza_fulfillment02_claim(oid,'credit')->>'claimed') IS DISTINCT FROM 'true' OR (public.ibiza_fulfillment02_claim(oid,'credit')->>'claimed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'credit_claim_duplicate'; END IF;
 PERFORM public.ibiza_fulfillment02_finish(oid,'credit',gen_random_uuid());
END $$;
SELECT 'GROEN: verzendmail, retourvoorraad, unieke refund, IBZ8800-credit, PDF-mailclaim en rollback' AS returns01_check;
ROLLBACK;
