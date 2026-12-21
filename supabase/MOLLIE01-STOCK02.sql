-- ONLY the ibizaliegtniet project. Test payments never affect production revenue or stock.
BEGIN;
DO $$ BEGIN
 IF to_regclass('public.ibiza_products') IS NULL OR to_regprocedure('public.ibiza_shop01_catalog()') IS NULL THEN RAISE EXCEPTION 'Wrong project or SHOP01 missing'; END IF;
END $$;
ALTER TABLE public.ibiza_products ADD COLUMN IF NOT EXISTS isbn text CHECK (isbn IS NULL OR isbn ~ '^[0-9]{13}$');
UPDATE public.ibiza_products SET isbn='9789083661506' WHERE sku='IBIZA-PAPERBACK' AND isbn IS NULL;
GRANT UPDATE(isbn) ON public.ibiza_products TO authenticated;
CREATE TABLE IF NOT EXISTS public.ibiza_test_payments (
 request_id uuid PRIMARY KEY,
 order_id uuid NOT NULL UNIQUE REFERENCES public.ibiza_orders(id),
 order_no text NOT NULL,
 amount_cents bigint NOT NULL CHECK(amount_cents>0),
 physical_qty integer NOT NULL CHECK(physical_qty BETWEEN 0 AND 20),
 lines jsonb NOT NULL,
 state text NOT NULL DEFAULT 'creating' CHECK(state IN ('creating','open','pending','authorized','paid','failed','canceled','expired')),
 mollie_id text UNIQUE CHECK(mollie_id IS NULL OR mollie_id ~ '^tr_[A-Za-z0-9]+$'),
 created_at timestamptz NOT NULL DEFAULT now(),
 paid_at timestamptz,
 CHECK ((state='paid')=(paid_at IS NOT NULL))
);
ALTER TABLE public.ibiza_test_payments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_test_payments FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.ibiza_test_payments TO authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_test_payments TO service_role;
DROP POLICY IF EXISTS ibiza_test_payment_read ON public.ibiza_test_payments;
CREATE POLICY ibiza_test_payment_read ON public.ibiza_test_payments FOR SELECT TO authenticated USING (
 (SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS (SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),'')))
);
-- Prevent authenticated staff from injecting order lines into frozen webshop drafts.
ALTER POLICY db01_line_insert ON public.ibiza_order_lines WITH CHECK (
 (SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS (SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))) AND EXISTS (SELECT 1 FROM public.ibiza_orders o WHERE o.id=order_id AND o.status='draft' AND o.channel='manual')
);
-- A single serialization lock for test reservations and transitions; real stock remains unchanged.
CREATE OR REPLACE FUNCTION public.ibiza_mollie01_prepare(p_request_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE o public.ibiza_orders%rowtype; t public.ibiza_test_payments%rowtype; total bigint; physical integer; stock bigint; reserved bigint; ls jsonb;
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(21003,1);
 SELECT * INTO o FROM public.ibiza_orders WHERE shop_request_id=p_request_id AND is_test AND channel='webshop' AND status='draft' AND customer_email LIKE '%@example.invalid';
 IF NOT FOUND THEN RAISE EXCEPTION 'test_order_not_found'; END IF;
 SELECT * INTO t FROM public.ibiza_test_payments WHERE request_id=p_request_id;
 IF FOUND THEN RETURN to_jsonb(t); END IF;
 SELECT coalesce(sum(l.gross_cents),0),coalesce(sum(l.quantity) FILTER(WHERE l.kind='physical'),0),jsonb_agg(jsonb_build_object('sku',l.sku,'name',l.product_name,'isbn',p.isbn,'quantity',l.quantity,'gross_cents',l.gross_cents,'net_cents',l.net_cents,'vat_bps',l.vat_bps,'unit_price_cents',l.unit_price_cents) ORDER BY l.id)
 INTO total,physical,ls FROM public.ibiza_order_lines l JOIN public.ibiza_products p ON p.id=l.product_id WHERE l.order_id=o.id;
 IF total<=0 OR ls IS NULL OR physical>20 OR EXISTS(SELECT 1 FROM public.ibiza_order_lines l JOIN public.ibiza_products p ON p.id=l.product_id WHERE l.order_id=o.id AND (NOT p.active OR p.price_cents<>l.unit_price_cents OR p.vat_bps<>l.vat_bps OR p.sku<>l.sku OR p.kind<>l.kind OR (l.kind='physical' AND l.sku<>'IBIZA-PAPERBACK'))) THEN RAISE EXCEPTION 'test_order_invalid_or_price_changed'; END IF;
 IF physical>0 THEN
  SELECT coalesce(sum(m.delta),0) INTO stock FROM public.ibiza_stock_moves m JOIN public.ibiza_products p ON p.id=m.product_id WHERE p.sku='IBIZA-PAPERBACK';
  SELECT coalesce(sum(physical_qty),0) INTO reserved FROM public.ibiza_test_payments WHERE state IN ('creating','open','pending','authorized','paid');
  IF stock-reserved<physical THEN RAISE EXCEPTION 'test_stock_unavailable'; END IF;
 END IF;
 INSERT INTO public.ibiza_test_payments(request_id,order_id,order_no,amount_cents,physical_qty,lines) VALUES(p_request_id,o.id,o.order_no,total,physical,ls) RETURNING * INTO t;
 RETURN to_jsonb(t);
END $$;
-- Called only by the server after retrieving the authoritative Mollie test payment.
CREATE OR REPLACE FUNCTION public.ibiza_mollie01_apply(p_request_id uuid,p_mollie_id text,p_amount_cents bigint,p_state text) RETURNS jsonb
LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE t public.ibiza_test_payments%rowtype;
BEGIN
 PERFORM pg_catalog.pg_advisory_xact_lock(21003,1);
 SELECT * INTO t FROM public.ibiza_test_payments WHERE request_id=p_request_id FOR UPDATE;
 IF NOT FOUND OR p_amount_cents IS DISTINCT FROM t.amount_cents OR p_mollie_id IS NULL OR p_mollie_id !~ '^tr_[A-Za-z0-9]+$' OR p_state IS NULL OR p_state NOT IN ('open','pending','authorized','paid','failed','canceled','expired') OR (t.mollie_id IS NOT NULL AND t.mollie_id<>p_mollie_id) THEN RAISE EXCEPTION 'test_payment_mismatch'; END IF;
 IF t.state IN ('paid','failed','canceled','expired') THEN
  IF p_state=t.state OR p_state IN ('open','pending','authorized') THEN RETURN to_jsonb(t); END IF;
  RAISE EXCEPTION 'test_terminal_state_conflict';
 END IF;
 UPDATE public.ibiza_test_payments SET mollie_id=p_mollie_id,state=p_state,paid_at=CASE WHEN p_state='paid' THEN now() ELSE NULL END WHERE request_id=p_request_id RETURNING * INTO t;
 RETURN to_jsonb(t);
END $$;
REVOKE ALL ON FUNCTION public.ibiza_mollie01_prepare(uuid),public.ibiza_mollie01_apply(uuid,text,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_mollie01_prepare(uuid),public.ibiza_mollie01_apply(uuid,text,bigint,text) TO service_role;
-- Catalog stock is test-available stock. Actual stock ledger is never debited by test payments.
CREATE OR REPLACE FUNCTION public.ibiza_shop01_catalog() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(jsonb_build_object('sku',p.sku,'name',p.name,'kind',p.kind,'price_cents',p.price_cents,'shop_image',p.shop_image,'stock',CASE WHEN p.kind='physical' THEN s.qty ELSE NULL END,'available',p.kind='digital' OR s.qty>0) ORDER BY p.sku),'[]'::jsonb)
 FROM public.ibiza_products p CROSS JOIN LATERAL (SELECT greatest(0,coalesce((SELECT sum(m.delta) FROM public.ibiza_stock_moves m WHERE m.product_id=p.id),0)-CASE WHEN p.sku='IBIZA-PAPERBACK' THEN coalesce((SELECT sum(physical_qty) FROM public.ibiza_test_payments WHERE state IN ('creating','open','pending','authorized','paid')),0) ELSE 0 END) AS qty) s
 WHERE p.active AND p.sku IN ('IBIZA-EBOOK','IBIZA-PAPERBACK');
$$;
REVOKE ALL ON FUNCTION public.ibiza_shop01_catalog() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_shop01_catalog() TO service_role;
-- Dashboard gets only test data permitted by its existing MFA and allowlist.
CREATE OR REPLACE FUNCTION public.ibiza_stock02_snapshot() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT jsonb_build_object('payments',coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM (SELECT order_id,order_no,state,amount_cents,physical_qty,lines,paid_at FROM public.ibiza_test_payments ORDER BY created_at DESC LIMIT 200)t),'[]'::jsonb),'reserved',coalesce(sum(physical_qty) FILTER(WHERE state IN ('creating','open','pending','authorized')),0),'sold',coalesce(sum(physical_qty) FILTER(WHERE state='paid'),0)) FROM public.ibiza_test_payments;
$$;
REVOKE ALL ON FUNCTION public.ibiza_stock02_snapshot() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_stock02_snapshot() TO authenticated;
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_mollie01_apply(uuid,text,bigint,text)','EXECUTE') AS anon_apply,has_function_privilege('authenticated','public.ibiza_mollie01_apply(uuid,text,bigint,text)','EXECUTE') AS auth_apply,has_function_privilege('service_role','public.ibiza_mollie01_apply(uuid,text,bigint,text)','EXECUTE') AS server_apply;
