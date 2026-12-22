-- Ibiza only. Transactional test; no external emails or lasting data.
BEGIN;
DO $$
DECLARE a text:='comm-a-'||replace(gen_random_uuid()::text,'-','')||'@example.invalid'; b text:='comm-b-'||replace(gen_random_uuid()::text,'-','')||'@example.invalid'; h1 text:=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''); h2 text:=replace(gen_random_uuid()::text,'-','')||replace(gen_random_uuid()::text,'-',''); c uuid; sid uuid; tok uuid; d jsonb; w jsonb; ref text:='IBZ-CHECK-'||replace(gen_random_uuid()::text,'-','');
BEGIN
 IF has_function_privilege('anon','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') OR has_function_privilege('authenticated','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') OR NOT has_function_privilege('service_role','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') THEN RAISE EXCEPTION 'ACL'; END IF;
 IF has_table_privilege('anon','public.ibiza_news_subscribers','SELECT') OR has_table_privilege('authenticated','public.ibiza_withdrawals','SELECT') THEN RAISE EXCEPTION 'ACL table'; END IF;
 IF (SELECT count(*) FROM pg_class WHERE oid IN ('public.ibiza_news_subscribers'::regclass,'public.ibiza_news_campaigns'::regclass,'public.ibiza_news_deliveries'::regclass,'public.ibiza_news_consent_events'::regclass,'public.ibiza_withdrawals'::regclass) AND relrowsecurity)<>5 THEN RAISE EXCEPTION 'RLS missing'; END IF;
 -- Isolate fixtures inside the rollback transaction; no existing records are permanently changed.
 UPDATE public.ibiza_news_subscribers SET state='unsubscribed' WHERE state='active';
 UPDATE public.ibiza_news_campaigns SET state='finished' WHERE state='queued';
 IF (public.ibiza_comm01_subscribe(a,h1)->>'send')<>'true' THEN RAISE EXCEPTION 'opt in'; END IF;
 IF (public.ibiza_comm01_subscribe(a,h1)->>'send')<>'false' THEN RAISE EXCEPTION 'opt in rate'; END IF;
 IF (public.ibiza_comm01_subscribe(b,h2)->>'send')<>'true' THEN RAISE EXCEPTION 'second opt in'; END IF;
 IF (public.ibiza_comm01_confirm(h1)->>'confirmed')<>'true' THEN RAISE EXCEPTION 'confirm'; END IF;
 IF (public.ibiza_comm01_confirm(h1)->>'confirmed')<>'false' THEN RAISE EXCEPTION 'confirm one time'; END IF;
 IF (SELECT count(*) FROM public.ibiza_news_subscribers WHERE state='active')<>1 THEN RAISE EXCEPTION 'unconfirmed excluded'; END IF;
 c:=(public.ibiza_comm01_draft('Technische controle','Geen echte mail.','newsletter','SQL-CHECK')->>'id')::uuid;
 IF (public.ibiza_comm01_launch(c,1)->>'queued')<>'1' THEN RAISE EXCEPTION 'launch'; END IF;
 d:=public.ibiza_comm01_claim();IF d->>'claimed'<>'true' OR d->>'email'<>a OR d->>'campaign_id'<>c::text THEN RAISE EXCEPTION 'claim'; END IF;
 sid:=(d->>'subscriber_id')::uuid;tok:=(d->>'unsubscribe_token')::uuid;
 PERFORM public.ibiza_comm01_finish(c,sid,NULL);IF (public.ibiza_comm01_claim()->>'claimed')<>'false' THEN RAISE EXCEPTION 'duplicate'; END IF;
 PERFORM public.ibiza_comm01_unsubscribe(tok);
 IF (SELECT state FROM public.ibiza_news_subscribers WHERE id=sid)<>'unsubscribed' OR (SELECT count(*) FROM public.ibiza_news_consent_events WHERE subscriber_id=sid)<>3 THEN RAISE EXCEPTION 'consent trail'; END IF;
 w:=public.ibiza_legal01_withdraw(ref,a);IF w->>'id' IS NULL OR w->>'received_at' IS NULL OR w->>'order_ref' IS DISTINCT FROM upper(btrim(ref)) THEN RAISE EXCEPTION 'withdrawal'; END IF;
 IF (public.ibiza_legal01_withdraw(upper(ref),upper(a))->>'id') IS DISTINCT FROM (w->>'id') THEN RAISE EXCEPTION 'duplicate withdrawal'; END IF;
 IF (public.ibiza_legal01_claim_receipt((w->>'id')::uuid)->>'claimed')<>'false' THEN RAISE EXCEPTION 'unmatched address mail'; END IF;
 IF (public.ibiza_legal01_ready()->>'ready')<>'true' THEN RAISE EXCEPTION 'legal readiness'; END IF;
END $$;
SELECT 'GROEN: RLS, opt-in, toestemming, campagneclaim, afmelding, herroeping, legal gates; rollback volgt' AS communication01_check;
ROLLBACK;
