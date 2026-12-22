-- Only apply while live checkout is disabled, on the Ibiza database.
BEGIN;
LOCK TABLE public.ibiza_live_payments IN ACCESS EXCLUSIVE MODE;
DO $$ BEGIN
 IF EXISTS (SELECT 1 FROM public.ibiza_live_payments) THEN RAISE EXCEPTION 'LEGAL02: live betaalrecords aanwezig; stop voor versiebeheer'; END IF;
 IF to_regprocedure('public.ibiza_legal01_accept()') IS NULL THEN RAISE EXCEPTION 'LEGAL01 ontbreekt'; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_accept() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN NEW.legal_version:='IBIZA-2026-12-22-v2'; NEW.legal_accepted_at:=now(); RETURN NEW; END $$;
REVOKE ALL ON FUNCTION public.ibiza_legal01_accept() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_legal01_accept() TO service_role;
COMMIT;
SELECT pg_get_functiondef('public.ibiza_legal01_accept()'::regprocedure) LIKE '%IBIZA-2026-12-22-v2%' AS legal_v2, has_function_privilege('anon','public.ibiza_legal01_accept()','EXECUTE') AS anon_execute, has_function_privilege('authenticated','public.ibiza_legal01_accept()','EXECUTE') AS auth_execute;
