-- Test-only, Ibiza project. Never touches physical stock or production orders.
BEGIN;
DO $$ BEGIN IF to_regclass('public.ibiza_test_payments') IS NULL OR to_regclass('public.ibiza_dashboard_access') IS NULL THEN RAISE EXCEPTION 'Wrong project or STOCK02 missing'; END IF; END $$;
CREATE TABLE IF NOT EXISTS public.ibiza_test_documents (
 order_id uuid PRIMARY KEY REFERENCES public.ibiza_test_payments(order_id),
 request_id uuid NOT NULL UNIQUE,
 payload jsonb NOT NULL,
 invoice_pdf text,
 mail_state text NOT NULL DEFAULT 'disabled' CHECK(mail_state IN ('disabled','sending','accepted','review')),
 mail_id text,
 label_state text NOT NULL DEFAULT 'new' CHECK(label_state IN ('new','creating','ready','review')),
 label_pdf text,
 barcode text,
 CHECK ((label_state='ready')=(label_pdf IS NOT NULL AND barcode IS NOT NULL)),
 CHECK ((mail_state='accepted')=(mail_id IS NOT NULL))
);
ALTER TABLE public.ibiza_test_documents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_test_documents FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_test_documents TO service_role;
-- Invoker trigger: payment transitions are already server-only under STOCK02.
CREATE OR REPLACE FUNCTION public.ibiza_test_document_enqueue() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
BEGIN
 IF NEW.state='paid' THEN
 INSERT INTO public.ibiza_test_documents(order_id,request_id,payload)
 SELECT NEW.order_id,NEW.request_id,jsonb_build_object('order_id',NEW.order_id,'order_no',NEW.order_no,'paid_at',NEW.paid_at,'amount_cents',NEW.amount_cents,'physical_qty',NEW.physical_qty,'lines',NEW.lines,'customer_name',o.customer_name,'customer_email',o.customer_email,'address',o.shipping_address,'is_test',true)
 FROM public.ibiza_orders o WHERE o.id=NEW.order_id AND o.is_test AND o.channel='webshop' AND o.customer_email LIKE '%@example.invalid'
 ON CONFLICT(order_id) DO NOTHING;
 END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.ibiza_test_document_enqueue() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_test_document_enqueue() TO service_role;
DROP TRIGGER IF EXISTS ibiza_test_document_paid ON public.ibiza_test_payments;
CREATE TRIGGER ibiza_test_document_paid AFTER INSERT OR UPDATE OF state ON public.ibiza_test_payments FOR EACH ROW EXECUTE FUNCTION public.ibiza_test_document_enqueue();
-- Backfill existing confirmed test payments. No external actions from SQL.
INSERT INTO public.ibiza_test_documents(order_id,request_id,payload)
 SELECT t.order_id,t.request_id,jsonb_build_object('order_id',t.order_id,'order_no',t.order_no,'paid_at',t.paid_at,'amount_cents',t.amount_cents,'physical_qty',t.physical_qty,'lines',t.lines,'customer_name',o.customer_name,'customer_email',o.customer_email,'address',o.shipping_address,'is_test',true)
 FROM public.ibiza_test_payments t JOIN public.ibiza_orders o ON o.id=t.order_id WHERE t.state='paid' AND o.is_test AND o.channel='webshop' AND o.customer_email LIKE '%@example.invalid' ON CONFLICT(order_id) DO NOTHING;
COMMIT;
SELECT has_table_privilege('anon','public.ibiza_test_documents','SELECT') AS anon_read,has_table_privilege('authenticated','public.ibiza_test_documents','UPDATE') AS auth_write,has_table_privilege('service_role','public.ibiza_test_documents','UPDATE') AS server_write;
