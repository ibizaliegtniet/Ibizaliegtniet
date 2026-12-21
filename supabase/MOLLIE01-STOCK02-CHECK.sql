-- Run separately after migration. Fictitious orders and payment transitions are rolled back.
BEGIN;
SET LOCAL ROLE service_role;
DO $$
DECLARE req uuid:=gen_random_uuid(); req2 uuid:=gen_random_uuid(); r jsonb; p jsonb; before_qty bigint; after_qty bigint; price integer; pid text:='tr_TESTCHECK'||replace(gen_random_uuid()::text,'-',''); pid2 text:='tr_TESTCHECK'||replace(gen_random_uuid()::text,'-',''); actual_before bigint; actual_after bigint; caught boolean:=false;
BEGIN
 IF has_function_privilege('anon','public.ibiza_mollie01_apply(uuid,text,bigint,text)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_mollie01_apply(uuid,text,bigint,text)','EXECUTE') THEN RAISE EXCEPTION 'apply exposed'; END IF;
 SELECT price_cents INTO STRICT price FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK' AND active;
 SELECT (x->>'stock')::bigint INTO STRICT before_qty FROM jsonb_array_elements(public.ibiza_shop01_catalog()) x WHERE x->>'sku'='IBIZA-PAPERBACK';
 IF before_qty<2 THEN RAISE EXCEPTION 'Need two available test books'; END IF;
 SELECT coalesce(sum(m.delta),0) INTO actual_before FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 r:=public.ibiza_shop01_create_draft(req,'Test CHECK','check-'||req::text||'@example.invalid',jsonb_build_array(jsonb_build_object('sku','IBIZA-PAPERBACK','quantity',1,'unit_price_cents',price)),jsonb_build_object('street','Teststraat 1','postcode','1234 AB','city','Teststad','country','NL'));
 p:=public.ibiza_mollie01_prepare(req);
 IF p->>'state'<>'creating' OR (p->>'amount_cents')::bigint<>price THEN RAISE EXCEPTION 'bad reservation'; END IF;
 PERFORM public.ibiza_mollie01_prepare(req);
 SELECT (x->>'stock')::bigint INTO after_qty FROM jsonb_array_elements(public.ibiza_shop01_catalog()) x WHERE x->>'sku'='IBIZA-PAPERBACK';
 IF after_qty<>before_qty-1 THEN RAISE EXCEPTION 'reservation duplicated or missing'; END IF;
 BEGIN PERFORM public.ibiza_mollie01_apply(req,pid,price+1,'paid'); EXCEPTION WHEN raise_exception THEN caught:=true; END;
 IF NOT caught THEN RAISE EXCEPTION 'wrong amount accepted'; END IF;
 PERFORM public.ibiza_mollie01_apply(req,pid,price,'open');
 p:=public.ibiza_mollie01_apply(req,pid,price,'paid');
 IF p->>'state'<>'paid' OR p->>'paid_at' IS NULL OR jsonb_array_length(p->'lines')<>1 THEN RAISE EXCEPTION 'payment or invoice snapshot missing'; END IF;
 PERFORM public.ibiza_mollie01_apply(req,pid,price,'paid');
 PERFORM public.ibiza_mollie01_apply(req,pid,price,'open');
 SELECT (x->>'stock')::bigint INTO after_qty FROM jsonb_array_elements(public.ibiza_shop01_catalog()) x WHERE x->>'sku'='IBIZA-PAPERBACK';
 IF after_qty<>before_qty-1 THEN RAISE EXCEPTION 'double debit'; END IF;
 r:=public.ibiza_shop01_create_draft(req2,'Test CHECK','check-'||req2::text||'@example.invalid',jsonb_build_array(jsonb_build_object('sku','IBIZA-PAPERBACK','quantity',1,'unit_price_cents',price)),jsonb_build_object('street','Teststraat 1','postcode','1234 AB','city','Teststad','country','NL'));
 PERFORM public.ibiza_mollie01_prepare(req2);
 PERFORM public.ibiza_mollie01_apply(req2,pid2,price,'expired');
 SELECT (x->>'stock')::bigint INTO after_qty FROM jsonb_array_elements(public.ibiza_shop01_catalog()) x WHERE x->>'sku'='IBIZA-PAPERBACK';
 IF after_qty<>before_qty-1 THEN RAISE EXCEPTION 'expiration did not release'; END IF;
 SELECT coalesce(sum(m.delta),0) INTO actual_after FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 IF actual_after<>actual_before OR EXISTS(SELECT 1 FROM public.ibiza_orders WHERE shop_request_id IN(req,req2) AND (status<>'draft' OR paid_at IS NOT NULL)) THEN RAISE EXCEPTION 'real stock or revenue contaminated'; END IF;
END $$;
RESET ROLE;
SELECT 'GROEN: reservering, betaalstatus, bedrag, idempotency, vrijgave en fysieke voorraad; rollback volgt' AS stock02_check;
ROLLBACK;
