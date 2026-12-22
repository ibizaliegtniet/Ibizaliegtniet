-- FINAL01: only run in the Ibiza project. Read-only inspection; no test sales.
BEGIN TRANSACTION READ ONLY;
DO $$
DECLARE n text; f text; obj regclass; fn regprocedure; c jsonb;
BEGIN
 IF to_regclass('public.ibiza_dashboard_access') IS NULL OR to_regclass('public.ibiza_products') IS NULL THEN RAISE EXCEPTION 'Verkeerd project of IBIZA basismigratie ontbreekt'; END IF;
 FOREACH n IN ARRAY ARRAY['ibiza_orders','ibiza_products','ibiza_stock_moves','ibiza_test_payments','ibiza_test_documents','ibiza_live_payments','ibiza_invoice_counter','ibiza_live_invoices','ibiza_live_documents','ibiza_live_order_costs','ibiza_live_shipments','ibiza_shipping_batches','ibiza_live_returns','ibiza_fulfillment_mail','ibiza_news_subscribers','ibiza_news_campaigns','ibiza_news_deliveries','ibiza_news_consent_events','ibiza_withdrawals'] LOOP
  obj:=to_regclass('public.'||n);
  IF obj IS NULL THEN RAISE EXCEPTION 'Tabel ontbreekt: %',n; END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=obj AND relrowsecurity) THEN RAISE EXCEPTION 'RLS ontbreekt: %',n; END IF;
  IF has_table_privilege('anon',obj,'SELECT') OR has_table_privilege('anon',obj,'INSERT') OR has_table_privilege('anon',obj,'UPDATE') OR has_table_privilege('anon',obj,'DELETE') THEN RAISE EXCEPTION 'Anonieme tabelrechten: %',n; END IF;
 END LOOP;
 FOREACH f IN ARRAY ARRAY['ibiza_production01_reserve(uuid,text,text,integer,jsonb)','ibiza_production01_apply(uuid,text,bigint,text,text,text)','ibiza_production02_claim_mail(uuid)','ibiza_bulkship01_confirm(uuid)','ibiza_returns01_receive(uuid,uuid,text,boolean)','ibiza_returns01_apply(uuid,text,text,bigint,text)','ibiza_comm01_launch(uuid,integer)','ibiza_legal01_withdraw(text,text)'] LOOP
  fn:=to_regprocedure('public.'||f);
  IF fn IS NULL THEN RAISE EXCEPTION 'Productiefunctie ontbreekt: %',f; END IF;
  IF has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE') OR NOT has_function_privilege('service_role',fn,'EXECUTE') THEN RAISE EXCEPTION 'Onjuiste RPC-rechten: %',f; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM (VALUES ('ibiza_live_invoices','ibiza_finance03_capture'),('ibiza_live_invoices','ibiza_production02_enqueue'),('ibiza_live_shipments','ibiza_shipping02_enqueue'),('ibiza_live_payments','ibiza_legal01_accept'),('ibiza_orders','ibiza_legal01_order_hold'),('ibiza_live_shipments','ibiza_legal01_ship_hold')) v(tab,trg) WHERE NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid=to_regclass('public.'||v.tab) AND tgname=v.trg AND tgenabled IN ('O','A'))) THEN RAISE EXCEPTION 'Productietrigger ontbreekt of is uitgeschakeld'; END IF;
 IF (SELECT count(*) FROM public.ibiza_costs WHERE cost_scope='order_rate')<>3 OR (SELECT coalesce(sum(net_cents),0) FROM public.ibiza_costs WHERE cost_scope='order_rate')<>519 OR NOT EXISTS(SELECT 1 FROM public.ibiza_costs WHERE cost_scope='order_rate' AND category='shipping' AND net_cents=474) OR NOT EXISTS(SELECT 1 FROM public.ibiza_costs WHERE cost_scope='order_rate' AND category='payment' AND net_cents=32) OR NOT EXISTS(SELECT 1 FROM public.ibiza_costs WHERE cost_scope='order_rate' AND category='packaging' AND net_cents=13) THEN RAISE EXCEPTION 'FINANCE03: orderkosten wijken af van overeengekomen tarieven'; END IF;
 c:=public.ibiza_production02_catalog();
 IF c->>'ready' IS DISTINCT FROM 'true' OR public.ibiza_legal01_ready()->>'ready' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'Productiecatalogus of juridische registratie niet gereed'; END IF;
 IF NOT EXISTS(SELECT 1 FROM jsonb_array_elements(c->'products') p WHERE p->>'sku'='IBIZA-PAPERBACK' AND p->>'price_cents'='1999' AND p->>'available'='true') OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(c->'products') p WHERE p->>'sku'='IBIZA-EBOOK' AND p->>'available'='false') THEN RAISE EXCEPTION 'Paperback niet beschikbaar of prijs/EPUB-status wijkt af'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_live_invoices i JOIN public.ibiza_orders o ON o.id=i.order_id WHERE o.is_test) OR EXISTS(SELECT 1 FROM public.ibiza_live_payments p JOIN public.ibiza_orders o ON o.id=p.order_id WHERE o.is_test) THEN RAISE EXCEPTION 'Testorder in productieadministratie'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_live_payments p WHERE p.state='paid' AND (NOT EXISTS(SELECT 1 FROM public.ibiza_live_invoices i WHERE i.order_id=p.order_id) OR NOT EXISTS(SELECT 1 FROM public.ibiza_stock_moves m WHERE m.live_order_id=p.order_id))) THEN RAISE EXCEPTION 'Betaalde productieorder mist factuur of voorraadmutatie'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_live_invoices i WHERE NOT EXISTS(SELECT 1 FROM public.ibiza_live_documents d WHERE d.order_id=i.order_id)) THEN RAISE EXCEPTION 'Factuur mist documentregistratie'; END IF;
END $$;
SELECT 'GROEN: schema, RLS, RPC-rechten, triggers, catalogus, orderkosten en scheiding test/productie' AS final01_check,
 (SELECT last_no FROM public.ibiza_invoice_counter WHERE series='IBZ8800') AS laatste_factuurnummer,
 (SELECT count(*) FROM public.ibiza_orders WHERE is_test) AS testorders,
 (SELECT count(*) FROM public.ibiza_live_payments WHERE state='paid') AS betaalde_productieorders;
ROLLBACK;
