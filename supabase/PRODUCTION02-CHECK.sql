-- Rollback-only: no real payments, messages, labels or permanent numbers.
BEGIN;
SET LOCAL ROLE service_role;
DO $$
DECLARE req uuid:=gen_random_uuid(); req2 uuid:=gen_random_uuid(); m text:='tr_'||replace(gen_random_uuid()::text,'-',''); m2 text:='tr_'||replace(gen_random_uuid()::text,'-',''); p public.ibiza_products%rowtype; a jsonb; b jsonb; r jsonb; r2 jsonb; oid uuid; qty_before bigint; serial_before bigint; expected text; claim jsonb; addr jsonb:='{"street":"Teststraat 1","postcode":"1234AB","city":"Teststad","country":"NL"}';
BEGIN
 IF has_function_privilege('anon','public.ibiza_production01_apply(uuid,text,bigint,text,text,text)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_production01_apply(uuid,text,bigint,text,text,text)','EXECUTE') OR has_table_privilege('authenticated','public.ibiza_live_invoices','INSERT') THEN RAISE EXCEPTION 'production_privilege'; END IF;
 SELECT * INTO STRICT p FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK';
 SELECT coalesce(sum(delta),0) INTO qty_before FROM public.ibiza_stock_moves WHERE product_id=p.id;
 SELECT last_no INTO STRICT serial_before FROM public.ibiza_invoice_counter WHERE series='IBZ8800';
 expected:='IBZ8800-'||lpad((serial_before+1)::text,greatest(3,length((serial_before+1)::text)),'0');
 a:=public.ibiza_production01_reserve(req,'Technische rollbackcontrole','prod-'||req::text||'@qa.example.net',p.price_cents,addr);
 oid:=(a->>'order_id')::uuid;
 b:=public.ibiza_production01_reserve(req,'Technische rollbackcontrole','prod-'||req::text||'@qa.example.net',p.price_cents,addr);
 IF (b->>'order_id')::uuid<>oid OR (a->>'amount_cents')::bigint<>p.price_cents+495 THEN RAISE EXCEPTION 'reserve_or_shipping_mismatch'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_live_invoices WHERE order_id=oid) OR (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800')<>serial_before THEN RAISE EXCEPTION 'invoice_before_payment'; END IF;
 PERFORM public.ibiza_production01_link(req,m,p.price_cents+495,'EUR','live');
 BEGIN
  PERFORM public.ibiza_production01_apply(req,m,p.price_cents+494,'EUR','live','paid');
  RAISE EXCEPTION 'wrong_amount_accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'live_payment_mismatch' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.ibiza_production01_apply(req,m,p.price_cents+495,'EUR','test','paid');
  RAISE EXCEPTION 'test_mode_accepted';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'live_payment_mismatch' THEN RAISE; END IF; END;
 r:=public.ibiza_production01_apply(req,m,p.price_cents+495,'EUR','live','paid');
 r2:=public.ibiza_production01_apply(req,m,p.price_cents+495,'EUR','live','paid');
 IF r->>'invoice_no' IS DISTINCT FROM expected OR r2 IS DISTINCT FROM r THEN RAISE EXCEPTION 'invoice_sequence_or_replay'; END IF;
 IF (SELECT count(*) FROM public.ibiza_stock_moves WHERE live_order_id=oid AND delta=-1)<>1 OR (SELECT coalesce(sum(delta),0) FROM public.ibiza_stock_moves WHERE product_id=p.id)<>qty_before-1 THEN RAISE EXCEPTION 'stock_mismatch'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_orders WHERE id=oid AND status='paid' AND NOT is_test AND fulfillment='to_ship') THEN RAISE EXCEPTION 'fulfillment_mismatch'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_live_invoices WHERE order_id=oid AND gross_cents=p.price_cents+495 AND net_cents=round(p.price_cents::numeric*100/109)::bigint+round(495::numeric*100/109)::bigint) THEN RAISE EXCEPTION 'vat_mismatch'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_live_documents WHERE order_id=oid AND mail_state='pending' AND invoice_pdf IS NULL) THEN RAISE EXCEPTION 'outbox_missing'; END IF;
 IF (SELECT count(*) FROM public.ibiza_live_order_costs WHERE order_id=oid)<>3 THEN RAISE EXCEPTION 'order_rates_missing'; END IF;
 IF (public.ibiza_production02_claim_mail(oid)->>'claimed')::boolean THEN RAISE EXCEPTION 'claim_without_pdf'; END IF;
 PERFORM public.ibiza_production02_store_pdf(oid,'JVBERi0'||repeat('A',120));
 claim:=public.ibiza_production02_claim_mail(oid);
 IF claim->>'claimed' IS DISTINCT FROM 'true' OR claim->'payload'->>'invoice_no' IS DISTINCT FROM expected OR (public.ibiza_production02_claim_mail(oid)->>'claimed')::boolean THEN RAISE EXCEPTION 'claim_duplicate_or_invoice'; END IF;
 PERFORM public.ibiza_production02_finish_mail(oid,gen_random_uuid());
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_live_documents WHERE order_id=oid AND mail_state='accepted' AND mail_id IS NOT NULL) THEN RAISE EXCEPTION 'mail_state_missing'; END IF;
 IF has_function_privilege('anon','public.ibiza_production02_claim_mail(uuid)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_production02_claim_mail(uuid)','EXECUTE') OR has_table_privilege('authenticated','public.ibiza_live_documents','UPDATE') THEN RAISE EXCEPTION 'document_privilege'; END IF;
 PERFORM public.ibiza_production01_reserve(req2,'Technische rollbackcontrole','prod-'||req2::text||'@qa.example.net',p.price_cents,addr);
 PERFORM public.ibiza_production01_link(req2,m2,p.price_cents+495,'EUR','live');
 PERFORM public.ibiza_production01_apply(req2,m2,p.price_cents+495,'EUR','live','canceled');
 IF (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800')<>serial_before+1 OR (SELECT coalesce(sum(delta),0) FROM public.ibiza_stock_moves WHERE product_id=p.id)<>qty_before-1 THEN RAISE EXCEPTION 'cancellation_consumed_stock_or_number'; END IF;
END $$;
SELECT 'GROEN: productiebetaling, voorraad, IBZ8800, orderkosten, PDF-outbox, mailclaim en rollback' AS production02_check;
ROLLBACK;
