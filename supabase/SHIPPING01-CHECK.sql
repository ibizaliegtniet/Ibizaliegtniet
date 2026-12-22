-- Run separately, only on Ibiza. No external API or permanent changes.
BEGIN;
SET LOCAL ROLE service_role;
DO $$
DECLARE req uuid; result jsonb; pay jsonb; lines jsonb; address jsonb; qty integer; book_price integer; ebook_price integer; expected integer; fee integer; scenario integer; pid text; stock_before bigint; stock_after bigint; doc jsonb;
BEGIN
 IF has_function_privilege('anon','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') THEN RAISE EXCEPTION 'checkout exposed'; END IF;
 SELECT price_cents INTO STRICT book_price FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK' AND active;
 SELECT price_cents INTO STRICT ebook_price FROM public.ibiza_products WHERE sku='IBIZA-EBOOK' AND active;
 SELECT coalesce(sum(m.delta),0) INTO stock_before FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 FOR scenario IN 1..3 LOOP
  req:=gen_random_uuid(); qty:=CASE scenario WHEN 1 THEN 1 WHEN 2 THEN 2 ELSE 0 END; fee:=CASE WHEN qty>0 THEN 495 ELSE 0 END;
  lines:='[]'::jsonb; address:=NULL; expected:=fee;
  IF qty>0 THEN
   lines:=lines||jsonb_build_array(jsonb_build_object('sku','IBIZA-PAPERBACK','quantity',qty,'unit_price_cents',book_price));
   address:=jsonb_build_object('street','Teststraat 1','postcode','1234 AB','city','Teststad','country','NL');
   expected:=expected+qty*book_price;
  END IF;
  IF scenario IN (2,3) THEN lines:=lines||jsonb_build_array(jsonb_build_object('sku','IBIZA-EBOOK','quantity',1,'unit_price_cents',ebook_price)); expected:=expected+ebook_price; END IF;
  result:=public.ibiza_shop02_create_draft(req,'Test CHECK','shipping-'||req::text||'@example.invalid',lines,address);
  IF (result->>'gross_cents')::integer IS DISTINCT FROM expected OR (result->>'shipping_cents')::integer IS DISTINCT FROM fee THEN RAISE EXCEPTION 'checkout total wrong'; END IF;
  IF public.ibiza_shop02_create_draft(req,'Test CHECK','shipping-'||req::text||'@example.invalid',lines,address) IS DISTINCT FROM result THEN RAISE EXCEPTION 'duplicate draft changed'; END IF;
  pay:=public.ibiza_mollie01_prepare(req);
  IF (pay->>'amount_cents')::integer IS DISTINCT FROM expected OR (pay->>'physical_qty')::integer IS DISTINCT FROM qty THEN RAISE EXCEPTION 'payment total or physical quantity wrong'; END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(pay->'lines') l WHERE l->>'sku'='IBIZA-SHIPPING')<>(CASE WHEN fee>0 THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'shipping snapshot wrong'; END IF;
  IF EXISTS(SELECT 1 FROM jsonb_array_elements(pay->'lines') l WHERE l->>'sku'='IBIZA-SHIPPING' AND ((l->>'gross_cents')::integer<>495 OR (l->>'net_cents')::integer<>454 OR (l->>'vat_bps')::integer<>900)) THEN RAISE EXCEPTION 'shipping vat wrong'; END IF;
  pid:='tr_SHIPPINGCHECK'||replace(req::text,'-','');
  pay:=public.ibiza_mollie01_apply(req,pid,expected,'paid');
  SELECT payload INTO STRICT doc FROM public.ibiza_test_documents WHERE request_id=req;
  IF (doc->>'amount_cents')::integer IS DISTINCT FROM expected OR doc->'lines' IS DISTINCT FROM pay->'lines' THEN RAISE EXCEPTION 'document snapshot wrong'; END IF;
 END LOOP;
 SELECT coalesce(sum(m.delta),0) INTO stock_after FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 IF stock_after IS DISTINCT FROM stock_before THEN RAISE EXCEPTION 'physical stock changed'; END IF;
END $$;
RESET ROLE;
SELECT 'GROEN: verzending eenmaal, gemengd en digitaal, betaalbedrag, 9% btw, document, fysieke voorraad; rollback volgt' AS shipping01_check;
ROLLBACK;
