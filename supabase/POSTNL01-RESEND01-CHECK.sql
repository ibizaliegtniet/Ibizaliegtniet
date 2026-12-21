-- Read-only verification. No external mail or shipment, no changed orders.
DO $$ BEGIN
 IF has_table_privilege('anon','public.ibiza_test_documents','SELECT') OR has_table_privilege('authenticated','public.ibiza_test_documents','SELECT') OR has_table_privilege('authenticated','public.ibiza_test_documents','UPDATE') OR NOT has_table_privilege('service_role','public.ibiza_test_documents','UPDATE') THEN RAISE EXCEPTION 'permissions incorrect'; END IF;
 IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.ibiza_test_documents'::regclass) THEN RAISE EXCEPTION 'RLS missing'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_test_documents d JOIN public.ibiza_test_payments t USING(order_id) WHERE t.state<>'paid' OR d.payload->>'is_test'<>'true' OR (d.payload->>'amount_cents')::bigint<>t.amount_cents) THEN RAISE EXCEPTION 'invalid document'; END IF;
 IF EXISTS(SELECT 1 FROM public.ibiza_test_payments t JOIN public.ibiza_orders o ON o.id=t.order_id WHERE t.state='paid' AND o.is_test AND o.channel='webshop' AND o.customer_email LIKE '%@example.invalid' AND NOT EXISTS(SELECT 1 FROM public.ibiza_test_documents d WHERE d.order_id=t.order_id)) THEN RAISE EXCEPTION 'missing document'; END IF;
END $$;
SELECT 'GROEN: RLS, server-only documenten, betaalde testorders en backfill' AS document_check, count(*) AS testdocumenten FROM public.ibiza_test_documents;
