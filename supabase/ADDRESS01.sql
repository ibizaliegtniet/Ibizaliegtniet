-- ADDRESS01, targeted replacement of the existing production reservation function.
-- Run only in ibizaliegtniet. No order changes, no payment or mail calls.
BEGIN;
DO $patch$
DECLARE d text; anchor text := $anchor$ addr:=jsonb_build_object('street',btrim(p_address->>'street'),'postcode',upper(replace(p_address->>'postcode',' ','')),'city',btrim(p_address->>'city'),'country','NL');$anchor$; addition text := $addition$ 
 -- IBIZA_ADDRESS01: preserve printable street and separate label fields; retain legacy request hashes.
 IF (p_name || (p_address->>'street') || (p_address->>'city')) ~ '[[:cntrl:]]' THEN RAISE EXCEPTION 'live_order_invalid'; END IF;
 IF p_address ? 'number' OR p_address ? 'street_name' OR p_address ? 'number_suffix' THEN
  IF coalesce(length(btrim(p_address->>'street_name')),0) NOT BETWEEN 1 AND 100
   OR coalesce(p_address->>'number','') !~ '^[1-9][0-9]{0,4}$'
   OR coalesce(p_address->>'number_suffix','') !~ '^[A-Za-z0-9-]{0,6}$'
   OR (p_address->>'street_name') ~ '[[:cntrl:]]'
   OR btrim(p_address->>'street') IS DISTINCT FROM btrim(p_address->>'street_name')||' '||(p_address->>'number')||CASE WHEN coalesce(p_address->>'number_suffix','')<>'' THEN ' '||(p_address->>'number_suffix') ELSE '' END
   THEN RAISE EXCEPTION 'live_order_invalid'; END IF;
  addr:=addr||jsonb_build_object('street_name',btrim(p_address->>'street_name'),'number',p_address->>'number','number_suffix',coalesce(p_address->>'number_suffix',''));
 ELSE
  IF NOT (btrim(p_address->>'street') ~ '^.{1,100}[[:space:]]+[1-9][0-9]{0,4}([[:space:]]*[A-Za-z])?$') THEN RAISE EXCEPTION 'live_order_invalid'; END IF;
 END IF;$addition$;
BEGIN
 IF to_regclass('public.ibiza_live_payments') IS NULL OR to_regclass('public.ibiza_dashboard_access') IS NULL THEN RAISE EXCEPTION 'Wrong project or missing prerequisites'; END IF;
 SELECT pg_get_functiondef('public.ibiza_production01_reserve(uuid,text,text,integer,jsonb)'::regprocedure) INTO d;
 IF position('IBIZA_ADDRESS01' in d)>0 THEN RAISE NOTICE 'ADDRESS01 already present'; RETURN; END IF;
 IF (length(d)-length(replace(d,anchor,'')))/length(anchor)<>1 THEN RAISE EXCEPTION 'Unexpected reservation source; no change applied'; END IF;
 IF position('SECURITY DEFINER' in upper(d))>0 THEN RAISE EXCEPTION 'Unexpected SECURITY DEFINER'; END IF;
 EXECUTE replace(d,anchor,anchor||addition);
END $patch$;
DO $rights$
BEGIN
 IF has_function_privilege('anon','public.ibiza_production01_reserve(uuid,text,text,integer,jsonb)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_production01_reserve(uuid,text,text,integer,jsonb)','EXECUTE') OR NOT has_function_privilege('service_role','public.ibiza_production01_reserve(uuid,text,text,integer,jsonb)','EXECUTE') THEN RAISE EXCEPTION 'Unexpected reservation permissions'; END IF;
END $rights$;
COMMIT;
SELECT 'GROEN: ADDRESS01 installed; existing permissions retained' AS address01;
