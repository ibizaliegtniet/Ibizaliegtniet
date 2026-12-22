-- Ibiza only. Drafts, opt-in and withdrawal intake. No external calls or live sales.
BEGIN;
DO $$ BEGIN IF to_regclass('public.ibiza_live_invoices') IS NULL OR to_regclass('public.ibiza_live_payments') IS NULL OR to_regclass('public.ibiza_live_shipments') IS NULL OR to_regclass('public.ibiza_live_documents') IS NULL THEN RAISE EXCEPTION 'Ibiza production schema missing'; END IF; END $$;
CREATE TABLE IF NOT EXISTS public.ibiza_news_subscribers (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), email text UNIQUE NOT NULL CHECK(email=lower(btrim(email)) AND length(email) BETWEEN 3 AND 150),
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','active','unsubscribed')),
 consent_version text NOT NULL, requested_at timestamptz NOT NULL DEFAULT now(), confirmed_at timestamptz, unsubscribed_at timestamptz,
 confirm_hash text, unsubscribe_token uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
 CHECK(state<>'active' OR confirmed_at IS NOT NULL)
);
CREATE TABLE IF NOT EXISTS public.ibiza_news_consent_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), subscriber_id uuid NOT NULL REFERENCES public.ibiza_news_subscribers(id),
 state text NOT NULL CHECK(state IN ('pending','active','unsubscribed')), consent_version text NOT NULL, recorded_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.ibiza_news_consent_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_news_consent_events FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON public.ibiza_news_consent_events TO service_role;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_consent_event() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 IF TG_OP='INSERT' THEN INSERT INTO public.ibiza_news_consent_events(subscriber_id,state,consent_version) VALUES(NEW.id,NEW.state,NEW.consent_version);
 ELSIF NEW.state IS DISTINCT FROM OLD.state OR NEW.requested_at IS DISTINCT FROM OLD.requested_at THEN INSERT INTO public.ibiza_news_consent_events(subscriber_id,state,consent_version) VALUES(NEW.id,NEW.state,NEW.consent_version); END IF; RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS ibiza_comm01_consent_event ON public.ibiza_news_subscribers;
CREATE TRIGGER ibiza_comm01_consent_event AFTER INSERT OR UPDATE ON public.ibiza_news_subscribers FOR EACH ROW EXECUTE FUNCTION public.ibiza_comm01_consent_event();
CREATE TABLE IF NOT EXISTS public.ibiza_news_campaigns (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), subject text NOT NULL CHECK(length(btrim(subject)) BETWEEN 1 AND 150),
 body text NOT NULL CHECK(length(btrim(body)) BETWEEN 1 AND 10000), kind text NOT NULL CHECK(kind IN ('newsletter','marketing')),
 state text NOT NULL DEFAULT 'draft' CHECK(state IN ('draft','queued','finished')),
 created_at timestamptz NOT NULL DEFAULT now(), started_at timestamptz, actor text NOT NULL
);
CREATE TABLE IF NOT EXISTS public.ibiza_news_deliveries (
 campaign_id uuid NOT NULL REFERENCES public.ibiza_news_campaigns(id), subscriber_id uuid NOT NULL REFERENCES public.ibiza_news_subscribers(id),
 state text NOT NULL DEFAULT 'pending' CHECK(state IN ('pending','sending','accepted','review','skipped')),
 claimed_at timestamptz, mail_id uuid UNIQUE, PRIMARY KEY(campaign_id,subscriber_id), CHECK((state='accepted')=(mail_id IS NOT NULL))
);
CREATE TABLE IF NOT EXISTS public.ibiza_withdrawals (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(), order_ref text NOT NULL, email text NOT NULL, order_id uuid REFERENCES public.ibiza_orders(id),
 received_at timestamptz NOT NULL DEFAULT now(), state text NOT NULL DEFAULT 'new' CHECK(state IN ('new','processed')),
 mail_state text NOT NULL DEFAULT 'pending' CHECK(mail_state IN ('pending','sending','accepted','review')), mail_id uuid UNIQUE,
 UNIQUE(order_ref,email), CHECK((mail_state='accepted')=(mail_id IS NOT NULL))
);
ALTER TABLE public.ibiza_news_subscribers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_news_campaigns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_news_deliveries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ibiza_withdrawals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_news_subscribers,public.ibiza_news_campaigns,public.ibiza_news_deliveries,public.ibiza_withdrawals FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT,UPDATE ON public.ibiza_news_subscribers,public.ibiza_news_campaigns,public.ibiza_news_deliveries,public.ibiza_withdrawals TO service_role;
ALTER TABLE public.ibiza_live_payments ADD COLUMN IF NOT EXISTS legal_version text;
ALTER TABLE public.ibiza_live_payments ADD COLUMN IF NOT EXISTS legal_accepted_at timestamptz;
-- Existing rows remain unchanged. Version is fixed by the new checkout route; no retroactive evidence.
CREATE OR REPLACE FUNCTION public.ibiza_legal01_accept() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN NEW.legal_version:='IBIZA-2026-12-22-v1'; NEW.legal_accepted_at:=now(); RETURN NEW; END $$;
DROP TRIGGER IF EXISTS ibiza_legal01_accept ON public.ibiza_live_payments;
CREATE TRIGGER ibiza_legal01_accept BEFORE INSERT ON public.ibiza_live_payments FOR EACH ROW EXECUTE FUNCTION public.ibiza_legal01_accept();
CREATE OR REPLACE FUNCTION public.ibiza_comm01_subscribe(p_email text,p_hash text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE s public.ibiza_news_subscribers%rowtype;
BEGIN
 IF p_email IS NULL OR length(p_email)>150 OR p_email<>lower(btrim(p_email)) OR p_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' OR p_hash IS NULL OR p_hash !~ '^[a-f0-9]{64}$' THEN RAISE EXCEPTION 'invalid_subscription'; END IF;
 INSERT INTO public.ibiza_news_subscribers(email,consent_version,confirm_hash) VALUES(p_email,'NEWS-2026-12-22-v1',p_hash)
 ON CONFLICT(email) DO UPDATE SET state='pending',consent_version=excluded.consent_version,confirm_hash=excluded.confirm_hash,requested_at=now(),confirmed_at=NULL,unsubscribed_at=NULL
 WHERE ibiza_news_subscribers.state<>'active' AND ibiza_news_subscribers.requested_at<now()-interval '24 hours' RETURNING * INTO s;
 RETURN jsonb_build_object('send',FOUND);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_confirm(p_hash text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_news_subscribers SET state='active',confirmed_at=now(),confirm_hash=NULL WHERE state='pending' AND confirm_hash=p_hash AND requested_at>now()-interval '48 hours';
 RETURN jsonb_build_object('confirmed',FOUND);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_unsubscribe(p_token uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_news_subscribers SET state='unsubscribed',unsubscribed_at=coalesce(unsubscribed_at,now()),confirm_hash=NULL WHERE unsubscribe_token=p_token;
 RETURN jsonb_build_object('done',true);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_overview() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT jsonb_build_object('counts',jsonb_build_object('active',(SELECT count(*) FROM public.ibiza_news_subscribers WHERE state='active'),'pending',(SELECT count(*) FROM public.ibiza_news_subscribers WHERE state='pending'),'unsubscribed',(SELECT count(*) FROM public.ibiza_news_subscribers WHERE state='unsubscribed')),
 'subscribers',coalesce((SELECT jsonb_agg(to_jsonb(s)) FROM (SELECT id,email,state,requested_at,confirmed_at,unsubscribed_at FROM public.ibiza_news_subscribers ORDER BY requested_at DESC LIMIT 200)s),'[]'::jsonb),
 'campaigns',coalesce((SELECT jsonb_agg(to_jsonb(c)) FROM (SELECT c.id,c.subject,c.kind,c.body,c.state,c.created_at,c.started_at,(SELECT count(*) FROM public.ibiza_news_deliveries d WHERE d.campaign_id=c.id) AS recipients,(SELECT count(*) FROM public.ibiza_news_deliveries d WHERE d.campaign_id=c.id AND d.state='accepted') AS accepted,(SELECT count(*) FROM public.ibiza_news_deliveries d WHERE d.campaign_id=c.id AND d.state IN ('review','sending')) AS review FROM public.ibiza_news_campaigns c ORDER BY c.created_at DESC LIMIT 100)c),'[]'::jsonb),
 'withdrawals',coalesce((SELECT jsonb_agg(to_jsonb(w)) FROM (SELECT id,order_ref,email,order_id,received_at,state,mail_state FROM public.ibiza_withdrawals ORDER BY received_at DESC LIMIT 200)w),'[]'::jsonb));
$$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_draft(p_subject text,p_body text,p_kind text,p_actor text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ DECLARE v uuid; BEGIN
 INSERT INTO public.ibiza_news_campaigns(subject,body,kind,actor) VALUES(btrim(p_subject),btrim(p_body),p_kind,p_actor) RETURNING id INTO v; RETURN jsonb_build_object('id',v);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_launch(p_id uuid,p_expected integer) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ DECLARE c public.ibiza_news_campaigns%rowtype; n integer; BEGIN
 SELECT * INTO STRICT c FROM public.ibiza_news_campaigns WHERE id=p_id FOR UPDATE;
 IF c.state<>'draft' THEN RAISE EXCEPTION 'already_launched'; END IF;
 INSERT INTO public.ibiza_news_deliveries(campaign_id,subscriber_id) SELECT p_id,id FROM public.ibiza_news_subscribers WHERE state='active' ORDER BY id;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>p_expected OR n<1 OR n>5000 THEN RAISE EXCEPTION 'audience_changed_or_limit'; END IF;
 UPDATE public.ibiza_news_campaigns SET state='queued',started_at=now() WHERE id=p_id; RETURN jsonb_build_object('queued',n);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_claim() RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ DECLARE d public.ibiza_news_deliveries%rowtype; c public.ibiza_news_campaigns%rowtype; s public.ibiza_news_subscribers%rowtype; BEGIN
 -- Suppressed recipients never become pending again; re-check opt-in for each send.
 UPDATE public.ibiza_news_deliveries d0 SET state='skipped' FROM public.ibiza_news_subscribers s0,public.ibiza_news_campaigns c0 WHERE d0.subscriber_id=s0.id AND d0.campaign_id=c0.id AND d0.state='pending' AND (s0.state<>'active' OR s0.confirmed_at>c0.started_at);
 UPDATE public.ibiza_news_campaigns c0 SET state='finished' WHERE c0.state='queued' AND NOT EXISTS(SELECT 1 FROM public.ibiza_news_deliveries d0 WHERE d0.campaign_id=c0.id AND d0.state='pending');
 SELECT d0.* INTO d FROM public.ibiza_news_deliveries d0 JOIN public.ibiza_news_campaigns c0 ON c0.id=d0.campaign_id WHERE d0.state='pending' AND c0.state='queued' ORDER BY c0.started_at,d0.subscriber_id LIMIT 1 FOR UPDATE OF d0 SKIP LOCKED;
 IF NOT FOUND THEN RETURN jsonb_build_object('claimed',false); END IF;
 SELECT * INTO STRICT s FROM public.ibiza_news_subscribers WHERE id=d.subscriber_id FOR UPDATE;
 SELECT * INTO STRICT c FROM public.ibiza_news_campaigns WHERE id=d.campaign_id;
 IF s.state<>'active' OR s.confirmed_at>c.started_at THEN UPDATE public.ibiza_news_deliveries SET state='skipped' WHERE campaign_id=d.campaign_id AND subscriber_id=d.subscriber_id; RETURN jsonb_build_object('claimed',false); END IF;
 UPDATE public.ibiza_news_deliveries SET state='sending',claimed_at=now() WHERE campaign_id=d.campaign_id AND subscriber_id=d.subscriber_id;
 RETURN jsonb_build_object('claimed',true,'campaign_id',c.id,'subscriber_id',s.id,'email',s.email,'unsubscribe_token',s.unsubscribe_token,'subject',c.subject,'body',c.body);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_comm01_finish(p_campaign uuid,p_subscriber uuid,p_mail_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_news_deliveries SET state=CASE WHEN p_mail_id IS NULL THEN 'review' ELSE 'accepted' END,mail_id=p_mail_id WHERE campaign_id=p_campaign AND subscriber_id=p_subscriber AND state='sending'; RETURN jsonb_build_object('done',FOUND);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_withdraw(p_ref text,p_email text) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ DECLARE w public.ibiza_withdrawals%rowtype; oid uuid; BEGIN
 IF p_ref IS NULL OR length(p_ref) NOT BETWEEN 1 AND 100 OR p_email IS NULL OR length(p_email)>150 OR p_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' THEN RAISE EXCEPTION 'invalid_request'; END IF;
 SELECT o.id INTO oid FROM public.ibiza_orders o LEFT JOIN public.ibiza_live_invoices i ON i.order_id=o.id WHERE NOT o.is_test AND lower(o.customer_email)=lower(p_email) AND (upper(o.order_no)=upper(p_ref) OR i.invoice_no=upper(p_ref)) LIMIT 1 FOR UPDATE OF o;
 INSERT INTO public.ibiza_withdrawals(order_ref,email,order_id) VALUES(upper(btrim(p_ref)),lower(btrim(p_email)),oid) ON CONFLICT(order_ref,email) DO NOTHING;
 SELECT * INTO STRICT w FROM public.ibiza_withdrawals WHERE order_ref=upper(btrim(p_ref)) AND email=lower(btrim(p_email));
 RETURN jsonb_build_object('id',w.id,'received_at',w.received_at,'order_ref',w.order_ref);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_claim_receipt(p_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ DECLARE w public.ibiza_withdrawals%rowtype; BEGIN
 -- Only mail addresses matched to real orders. Unmatched requests stay visible for manual follow-up.
 UPDATE public.ibiza_withdrawals SET mail_state='sending' WHERE id=p_id AND order_id IS NOT NULL AND mail_state='pending' RETURNING * INTO w;
 IF NOT FOUND THEN RETURN jsonb_build_object('claimed',false); END IF;
 RETURN jsonb_build_object('claimed',true,'id',w.id,'email',w.email,'order_ref',w.order_ref,'received_at',w.received_at);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_finish_receipt(p_id uuid,p_mail_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 UPDATE public.ibiza_withdrawals SET mail_state=CASE WHEN p_mail_id IS NULL THEN 'review' ELSE 'accepted' END,mail_id=p_mail_id WHERE id=p_id AND mail_state='sending'; RETURN jsonb_build_object('done',FOUND);
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_processed(p_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN UPDATE public.ibiza_withdrawals SET state='processed' WHERE id=p_id; RETURN jsonb_build_object('done',FOUND); END $$;
-- Never dispatch a known withdrawn order. Existing provider IDs are retained for manual cancellation.
CREATE OR REPLACE FUNCTION public.ibiza_legal01_ship_hold() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.ibiza_withdrawals WHERE order_id=NEW.order_id) THEN RAISE EXCEPTION 'withdrawal_shipping_hold'; END IF; RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS ibiza_legal01_ship_hold ON public.ibiza_live_shipments;
CREATE TRIGGER ibiza_legal01_ship_hold BEFORE INSERT ON public.ibiza_live_shipments FOR EACH ROW EXECUTE FUNCTION public.ibiza_legal01_ship_hold();
CREATE OR REPLACE FUNCTION public.ibiza_legal01_order_hold() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$ BEGIN
 IF NEW.fulfillment='shipped' AND OLD.fulfillment IS DISTINCT FROM NEW.fulfillment AND EXISTS(SELECT 1 FROM public.ibiza_withdrawals WHERE order_id=NEW.id) THEN RAISE EXCEPTION 'withdrawal_shipping_hold'; END IF; RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS ibiza_legal01_order_hold ON public.ibiza_orders;
CREATE TRIGGER ibiza_legal01_order_hold BEFORE UPDATE OF fulfillment ON public.ibiza_orders FOR EACH ROW WHEN (NEW.fulfillment='shipped' AND OLD.fulfillment IS DISTINCT FROM NEW.fulfillment) EXECUTE FUNCTION public.ibiza_legal01_order_hold();
-- Exclude withdrawals from the production bulk queue, not merely from the UI.
CREATE OR REPLACE FUNCTION public.ibiza_bulkship01_queue() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.paid_at,q.id),'[]'::jsonb) FROM (
 SELECT o.id,o.order_no,o.customer_name,o.shipping_address,o.paid_at,
 (SELECT coalesce(sum(l.quantity),0) FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical') AS physical_qty,
 (SELECT coalesce(sum(l.quantity),0) FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical' AND l.sku='IBIZA-PAPERBACK') AS paperback_qty,
 coalesce(s.state,'new') AS state,s.provider_id,s.barcode
 FROM public.ibiza_orders o LEFT JOIN public.ibiza_live_shipments s ON s.order_id=o.id
 WHERE o.status='paid' AND o.paid_at IS NOT NULL AND NOT o.is_test AND o.fulfillment='to_ship' AND o.channel='webshop'
 AND NOT EXISTS(SELECT 1 FROM public.ibiza_withdrawals w WHERE w.order_id=o.id)
 AND EXISTS(SELECT 1 FROM public.ibiza_order_lines l WHERE l.order_id=o.id AND l.kind='physical') ORDER BY o.paid_at,o.id LIMIT 20) q;
$$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_ready() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT jsonb_build_object('ready',EXISTS(SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid='public.ibiza_live_payments'::regclass AND tgname='ibiza_legal01_accept' AND tgenabled IN ('O','A')) AND EXISTS(SELECT 1 FROM pg_catalog.pg_trigger WHERE tgrelid='public.ibiza_orders'::regclass AND tgname='ibiza_legal01_order_hold' AND tgenabled IN ('O','A'))); $$;
CREATE OR REPLACE FUNCTION public.ibiza_legal01_pending() RETURNS jsonb LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$ SELECT coalesce(jsonb_agg(id),'[]'::jsonb) FROM (SELECT id FROM public.ibiza_withdrawals WHERE order_id IS NOT NULL AND mail_state='pending' ORDER BY received_at LIMIT 3) w; $$;
-- Explicit role grants for all new RPC/trigger functions.
DO $$ DECLARE f record; BEGIN FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND (p.proname LIKE 'ibiza_comm01_%' OR p.proname LIKE 'ibiza_legal01_%') LOOP EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC,anon,authenticated',f.sig); EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role',f.sig); END LOOP; END $$;
NOTIFY pgrst,'reload schema';
COMMIT;
SELECT has_function_privilege('anon','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') anon_launch,has_function_privilege('authenticated','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') auth_launch,has_function_privilege('service_role','public.ibiza_comm01_launch(uuid,integer)','EXECUTE') server_launch;
