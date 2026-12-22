-- Run only in Ibiza. Rolls back all test records and uses no external services.
BEGIN;
SET LOCAL ROLE service_role;
DO $$
DECLARE req uuid:=gen_random_uuid(); em text:='checkout-'||req::text||'@example.test'; lines jsonb; addr jsonb:='{"street":"Voorbeeldstraat 10","postcode":"1234 AB","city":"Voorbeeldstad","country":"NL"}'; price integer; total integer; before_stock bigint; after_stock bigint; res jsonb; doc jsonb; n text;
BEGIN
 IF has_function_privilege('anon','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_shop02_create_draft(uuid,text,text,jsonb,jsonb)','EXECUTE') THEN RAISE EXCEPTION 'test checkout exposed'; END IF;
 SELECT price_cents INTO STRICT price FROM public.ibiza_products WHERE sku='IBIZA-PAPERBACK' AND active;
 SELECT coalesce(sum(m.delta),0) INTO before_stock FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 lines:=jsonb_build_array(jsonb_build_object('sku','IBIZA-PAPERBACK','quantity',1,'unit_price_cents',price));total:=price+495;
 res:=public.ibiza_shop02_create_draft(req,'Robin Voorbeeld',em,lines,addr);n:=res->>'order_no';
 IF (res->>'gross_cents')::integer IS DISTINCT FROM total OR (res->>'is_test')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'test amount'; END IF;
 IF public.ibiza_shop02_create_draft(req,'Robin Voorbeeld',em,lines,addr) IS DISTINCT FROM res THEN RAISE EXCEPTION 'test duplicate'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_orders o JOIN public.ibiza_customers c ON c.id=o.customer_id WHERE o.shop_request_id=req AND o.is_test AND o.customer_email=em AND o.shipping_address=addr AND c.email LIKE '%@example.invalid') OR EXISTS(SELECT 1 FROM public.ibiza_customers WHERE email=em) THEN RAISE EXCEPTION 'test customer separation'; END IF;
 res:=public.ibiza_mollie01_prepare(req);IF (res->>'amount_cents')::integer IS DISTINCT FROM total THEN RAISE EXCEPTION 'test prepare'; END IF;
 PERFORM public.ibiza_mollie01_apply(req,'tr_TESTCHECKOUT'||replace(req::text,'-',''),total,'paid');
 SELECT payload INTO STRICT doc FROM public.ibiza_test_documents WHERE request_id=req;
 IF doc->>'customer_email' IS DISTINCT FROM em OR doc->'address' IS DISTINCT FROM addr OR (doc->>'is_test')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'test document data'; END IF;
 SELECT coalesce(sum(m.delta),0) INTO after_stock FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
 IF after_stock IS DISTINCT FROM before_stock THEN RAISE EXCEPTION 'production stock changed'; END IF;
END $$;
RESET ROLE;
SELECT 'GROEN: testcheckout, normale gegevens, veilige klantkoppeling, testbetaling en proeffactuur; rollback volgt' AS testcheckout01_check;
ROLLBACK;
