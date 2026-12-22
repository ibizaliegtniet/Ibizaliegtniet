-- Ibiza only. Production queue; never touches test orders, payment or inventory.
BEGIN;
DO $$ BEGIN IF to_regclass('public.ibiza_test_documents') IS NULL OR to_regclass('public.ibiza_order_lines') IS NULL OR to_regclass('public.ibiza_dashboard_access') IS NULL THEN RAISE EXCEPTION 'Ibiza schema missing'; END IF; END $$;
CREATE TABLE IF NOT EXISTS public.ibiza_live_shipments (
 order_id uuid PRIMARY KEY REFERENCES public.ibiza_orders(id),
 state text NOT NULL CHECK(state IN ('creating','linked','ready','review','shipped')),
 recipient jsonb NOT NULL,
 provider_id bigint UNIQUE CHECK(provider_id > 0 AND provider_id <= 9007199254740991),
 barcode text UNIQUE,
 created_at timestamptz NOT NULL DEFAULT now(),
 shipped_at timestamptz,
 CHECK(state NOT IN ('linked','ready','shipped') OR provider_id IS NOT NULL),
 CHECK(state NOT IN ('ready','shipped') OR barcode IS NOT NULL),
 CHECK((state='shipped')=(shipped_at IS NOT NULL))
);
CREATE TABLE IF NOT EXISTS public.ibiza_shipping_batches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 order_ids uuid[] NOT NULL CHECK(cardinality(order_ids) BETWEEN 1 AND 20),
 created_at timestamptz NOT NULL DEFAULT now(),
 confirmed_at timestamptz
);
ALTER TABLE public.ibiza_live_shipments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_shipping_batches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_live_shipments,public.ibiza_shipping_batches FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_live_shipments,public.ibiza_shipping_batches TO service_role;
GRANT SELECT ON public.ibiza_orders,public.ibiza_order_lines TO service_role;
GRANT UPDATE(fulfillment) ON public.ibiza_orders TO service_role;
CREATE OR REPLACE FUNCTION public.ibiza_bulkship01_queue() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.paid_at,q.id),'[]'::jsonb) FROM (
 SELECT o.id,o.order_no,o.customer_name,o.shipping_address,o.paid_at,
 (SELECT coalesce(sum(l.quantity),0) FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical') AS physical_qty,
 (SELECT coalesce(sum(l.quantity),0) FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical' AND l.sku='IBIZA-PAPERBACK') AS paperback_qty,
 coalesce(s.state,'new') AS state,s.provider_id,s.barcode
 FROM public.ibiza_orders o LEFT JOIN public.ibiza_live_shipments s ON s.order_id=o.id
 WHERE o.status='paid' AND o.paid_at IS NOT NULL AND NOT o.is_test AND o.fulfillment='to_ship' AND o.channel='webshop'
 AND EXISTS(SELECT 1 FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical')
 ORDER BY o.paid_at,o.id LIMIT 20) q;
$$;
-- Claim once before contacting provider. Unknown outcomes never automatically create a second shipment.
CREATE OR REPLACE FUNCTION public.ibiza_bulkship01_claim(p_id uuid,p_recipient jsonb) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE o public.ibiza_orders%rowtype; s public.ibiza_live_shipments%rowtype;
BEGIN
 SELECT * INTO o FROM public.ibiza_orders WHERE id=p_id AND status='paid' AND paid_at IS NOT NULL AND NOT is_test AND fulfillment='to_ship' AND channel='webshop' FOR UPDATE;
 IF NOT FOUND OR (SELECT coalesce(sum(quantity),0) FROM public.ibiza_order_lines WHERE order_id=p_id AND kind='physical')<>1 OR NOT EXISTS(SELECT 1 FROM public.ibiza_order_lines WHERE order_id=p_id AND kind='physical' AND sku='IBIZA-PAPERBACK' AND quantity=1) OR o.shipping_address->>'country' IS DISTINCT FROM 'NL' THEN RAISE EXCEPTION 'order_not_eligible'; END IF;
 IF p_recipient IS NULL OR jsonb_typeof(p_recipient)<>'object' THEN RAISE EXCEPTION 'recipient_invalid'; END IF;
 INSERT INTO public.ibiza_live_shipments(order_id,state,recipient) VALUES(p_id,'creating',p_recipient) ON CONFLICT(order_id) DO NOTHING RETURNING * INTO s;
 IF FOUND THEN RETURN jsonb_build_object('created',true,'state',s.state,'order_no',o.order_no,'recipient',s.recipient); END IF;
 SELECT * INTO STRICT s FROM public.ibiza_live_shipments WHERE order_id=p_id;
 RETURN jsonb_build_object('created',false,'state',s.state,'order_no',o.order_no,'recipient',s.recipient,'provider_id',s.provider_id,'barcode',s.barcode);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_bulkship01_batch(p_ids uuid[]) RETURNS uuid LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE b uuid;
BEGIN
 IF p_ids IS NULL OR cardinality(p_ids) NOT BETWEEN 1 AND 20 OR (SELECT count(DISTINCT x) FROM unnest(p_ids) x)<>cardinality(p_ids) THEN RAISE EXCEPTION 'batch_invalid'; END IF;
 IF (SELECT count(*) FROM public.ibiza_live_shipments s JOIN public.ibiza_orders o ON o.id=s.order_id WHERE s.order_id=ANY(p_ids) AND s.state='ready' AND o.status='paid' AND NOT o.is_test AND o.fulfillment='to_ship')<>cardinality(p_ids) THEN RAISE EXCEPTION 'batch_not_ready'; END IF;
 INSERT INTO public.ibiza_shipping_batches(order_ids) VALUES(p_ids) RETURNING id INTO b; RETURN b;
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_bulkship01_confirm(p_batch uuid) RETURNS integer LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE b public.ibiza_shipping_batches%rowtype; n integer;
BEGIN
 SELECT * INTO b FROM public.ibiza_shipping_batches WHERE id=p_batch FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'batch_missing'; END IF;
 IF b.confirmed_at IS NOT NULL THEN RETURN cardinality(b.order_ids); END IF;
 PERFORM 1 FROM public.ibiza_orders WHERE id=ANY(b.order_ids) ORDER BY id FOR UPDATE;
 IF (SELECT count(*) FROM public.ibiza_live_shipments s JOIN public.ibiza_orders o ON o.id=s.order_id WHERE s.order_id=ANY(b.order_ids) AND o.status='paid' AND NOT o.is_test AND ((s.state='ready' AND o.fulfillment='to_ship') OR (s.state='shipped' AND o.fulfillment='shipped')))<>cardinality(b.order_ids) THEN RAISE EXCEPTION 'batch_changed'; END IF;
 UPDATE public.ibiza_orders SET fulfillment='shipped' WHERE id=ANY(b.order_ids) AND fulfillment='to_ship' AND status='paid' AND NOT is_test;
 UPDATE public.ibiza_live_shipments SET state='shipped',shipped_at=now() WHERE order_id=ANY(b.order_ids) AND state='ready';
 UPDATE public.ibiza_shipping_batches SET confirmed_at=now() WHERE id=p_batch;
 RETURN cardinality(b.order_ids);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_bulkship01_queue(),public.ibiza_bulkship01_claim(uuid,jsonb),public.ibiza_bulkship01_batch(uuid[]),public.ibiza_bulkship01_confirm(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_bulkship01_queue(),public.ibiza_bulkship01_claim(uuid,jsonb),public.ibiza_bulkship01_batch(uuid[]),public.ibiza_bulkship01_confirm(uuid) TO service_role;
NOTIFY pgrst,'reload schema';
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_bulkship01_confirm(uuid)','EXECUTE') AS anon_confirm,has_function_privilege('authenticated','public.ibiza_bulkship01_confirm(uuid)','EXECUTE') AS auth_confirm,has_function_privilege('service_role','public.ibiza_bulkship01_confirm(uuid)','EXECUTE') AS server_confirm;
