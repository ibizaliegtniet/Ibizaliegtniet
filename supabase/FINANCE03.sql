-- Ibiza only. Fixed per-order rates, captured at confirmed live sale. No external API calls.
BEGIN;
LOCK TABLE public.ibiza_live_invoices IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE public.ibiza_costs IN SHARE ROW EXCLUSIVE MODE;
ALTER TABLE public.ibiza_costs ADD COLUMN IF NOT EXISTS cost_scope text NOT NULL DEFAULT 'once' CHECK(cost_scope IN ('once','order_rate'));
DO $$
DECLARE r record; n integer;
BEGIN
 FOR r IN SELECT * FROM (VALUES ('shipping','PostNL - MyParcel',474),('payment','IDEAL - per bestelling',32),('packaging','Verpakking per stuk',13)) AS t(category,description,cents) LOOP
  SELECT count(*) INTO n FROM public.ibiza_costs WHERE category=r.category AND lower(btrim(description))=lower(r.description) AND net_cents=r.cents AND incurred_on=date '2026-12-22';
  IF n<>1 THEN RAISE EXCEPTION 'FINANCE03: expected exactly one original rate for %, found %; no changes committed',r.description,n; END IF;
  UPDATE public.ibiza_costs SET cost_scope='order_rate' WHERE category=r.category AND lower(btrim(description))=lower(r.description) AND net_cents=r.cents AND incurred_on=date '2026-12-22';
 END LOOP;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS ibiza_one_order_rate_category ON public.ibiza_costs(category) WHERE cost_scope='order_rate';
ALTER TABLE public.ibiza_costs DROP CONSTRAINT IF EXISTS ibiza_finance03_rate_category;
ALTER TABLE public.ibiza_costs ADD CONSTRAINT ibiza_finance03_rate_category CHECK(cost_scope='once' OR category IN ('shipping','payment','packaging'));
DROP POLICY IF EXISTS finance03_only_once_insert ON public.ibiza_costs;
CREATE POLICY finance03_only_once_insert ON public.ibiza_costs AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK(cost_scope='once');
GRANT SELECT ON public.ibiza_costs TO service_role;
CREATE TABLE IF NOT EXISTS public.ibiza_live_order_costs (
 order_id uuid NOT NULL REFERENCES public.ibiza_live_invoices(order_id),
 category text NOT NULL CHECK(category IN ('shipping','payment','packaging')),
 source_rate_id uuid NOT NULL REFERENCES public.ibiza_costs(id),
 description text NOT NULL, net_cents integer NOT NULL CHECK(net_cents>0),
 incurred_on date NOT NULL, PRIMARY KEY(order_id,category)
);
ALTER TABLE public.ibiza_live_order_costs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ibiza_live_order_costs FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON public.ibiza_live_order_costs TO service_role;
GRANT SELECT ON public.ibiza_live_order_costs TO authenticated;
DROP POLICY IF EXISTS finance03_read ON public.ibiza_live_order_costs;
CREATE POLICY finance03_read ON public.ibiza_live_order_costs FOR SELECT TO authenticated USING ((SELECT auth.uid()) IS NOT NULL AND (SELECT auth.jwt()->>'aal')='aal2' AND coalesce((SELECT auth.jwt()->>'is_anonymous'),'false')='false' AND EXISTS(SELECT 1 FROM public.ibiza_dashboard_access a WHERE a.active AND a.email=lower(coalesce((SELECT auth.jwt()->>'email'),''))));
-- Do not retrospectively assign current tariffs to older sales.
DO $$ BEGIN
 IF EXISTS(SELECT 1 FROM public.ibiza_live_invoices i WHERE NOT EXISTS(SELECT 1 FROM public.ibiza_live_order_costs c WHERE c.order_id=i.order_id)) THEN RAISE EXCEPTION 'FINANCE03: existing production invoices require separate cost reconciliation'; END IF;
END $$;
CREATE OR REPLACE FUNCTION public.ibiza_finance03_capture() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path='' AS $$
DECLARE n integer;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.ibiza_orders o WHERE o.id=NEW.order_id AND o.status='paid' AND NOT o.is_test AND o.channel='webshop') THEN RAISE EXCEPTION 'finance03_not_live_paid'; END IF;
 -- PRODUCTION01 only permits a single NL paperback and uses iDEAL as the expected payment cost. These are estimated direct costs, not supplier invoices.
 IF NEW.payload->>'physical_qty' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'finance03_unsupported_order'; END IF;
 INSERT INTO public.ibiza_live_order_costs(order_id,category,source_rate_id,description,net_cents,incurred_on)
 SELECT NEW.order_id,c.category,c.id,c.description,c.net_cents,(NEW.issued_at AT TIME ZONE 'Europe/Amsterdam')::date
 FROM public.ibiza_costs c WHERE c.cost_scope='order_rate';
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>3 THEN RAISE EXCEPTION 'finance03_missing_rates'; END IF;
 RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.ibiza_finance03_capture() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.ibiza_finance03_capture() TO service_role;
DROP TRIGGER IF EXISTS ibiza_finance03_capture ON public.ibiza_live_invoices;
CREATE TRIGGER ibiza_finance03_capture AFTER INSERT ON public.ibiza_live_invoices FOR EACH ROW EXECUTE FUNCTION public.ibiza_finance03_capture();
create or replace function public.ibiza_db01_snapshot(p_days integer default 30) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare since_date date; today date := (now() at time zone 'Europe/Amsterdam')::date; v_result jsonb;
begin
 if (select auth.jwt()->>'aal') is distinct from 'aal2' or not exists(select 1 from public.ibiza_dashboard_access where active) then raise insufficient_privilege; end if;
 if p_days is null or p_days not in (7,30,0) then raise exception 'period_invalid'; end if;
 since_date:=case when p_days=0 then date '1900-01-01' else today-p_days+1 end;
 with paid as (select o.id from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 lines as (select l.* from public.ibiza_order_lines l join paid p on p.id=l.order_id),
 ship as (select coalesce(sum(o.shipping_cents),0) gross,coalesce(sum(round(o.shipping_cents::numeric*100/109)::bigint),0) net from public.ibiza_orders o join paid p on p.id=o.id),
 sums as (select coalesce(sum(gross_cents),0) gross,coalesce(sum(net_cents),0) net,coalesce(sum(quantity::bigint*unit_cost_cents),0) cogs,count(*) filter(where unit_cost_cents is null) missing_cost from lines),
 expenses as (select coalesce(sum(net_cents),0) expense from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today),
 order_expenses as (select coalesce(sum(c.net_cents),0) expense from public.ibiza_live_order_costs c join paid p on p.id=c.order_id),
 selected_orders as (select o.* from public.ibiza_orders o where (o.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by created_at desc,id limit 200),
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents,(select i.invoice_no from public.ibiza_live_invoices i where i.order_id=o.id) invoice_no,coalesce(sum(l.gross_cents),0)+o.shipping_cents gross_cents,coalesce(sum(l.net_cents),0)+round(o.shipping_cents::numeric*100/109)::bigint net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,o.is_test,o.shipping_address,o.shipping_cents),
 prod as (select p.*,case when p.kind='physical' then coalesce((select sum(m.delta) from public.ibiza_stock_moves m where m.product_id=p.id),0) else null end stock from public.ibiza_products p order by name,id limit 200),
 sales as (select sku,product_name,sum(quantity) quantity,sum(net_cents) net_cents from lines group by sku,product_name order by sum(quantity) desc limit 10),
 daily as (select (o.paid_at at time zone 'Europe/Amsterdam')::date AS "day",sum(coalesce((select sum(l.net_cents) from public.ibiza_order_lines l where l.order_id=o.id),0)+round(o.shipping_cents::numeric*100/109)::bigint) net_cents,count(*) orders from public.ibiza_orders o where o.status='paid' and not o.is_test and (o.paid_at at time zone 'Europe/Amsterdam')::date between greatest(since_date,today-29) and today group by 1 order by 1)
 select jsonb_build_object('period_days',p_days,'today',today,'summary',jsonb_build_object('gross_cents',s.gross+sh.gross,'net_cents',s.net+sh.net,'shipping_gross_cents',sh.gross,'shipping_net_cents',sh.net,'vat_cents',s.gross+sh.gross-s.net-sh.net,'cogs_cents',s.cogs,'cost_cents',x.expense+y.expense,'one_off_cost_cents',x.expense,'order_cost_cents',y.expense,'result_cents',case when s.missing_cost=0 then s.net+sh.net-s.cogs-x.expense-y.expense else null end,'missing_cost',s.missing_cost,'order_count',(select count(*) from public.ibiza_orders where not is_test and (created_at at time zone 'Europe/Amsterdam')::date between since_date and today),'paid_count',(select count(*) from paid),'to_ship',(select count(*) from public.ibiza_orders where status='paid' and not is_test and fulfillment='to_ship'),'product_count',(select count(*) from public.ibiza_products),'customer_count',(select count(*) from public.ibiza_customers),'cost_count',(select count(*) from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today),'draft_count',(select count(*) from public.ibiza_orders where status='draft')),
 'live_payments',coalesce((select jsonb_agg(to_jsonb(t) order by t.created_at desc) from (select t.order_id,o.order_no,t.state,t.amount_cents,t.paid_at,t.created_at from public.ibiza_live_payments t join public.ibiza_orders o on o.id=t.order_id where (t.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by t.created_at desc limit 200)t),'[]'::jsonb),
 'live_reserved',coalesce((select sum(quantity) from public.ibiza_live_payments where state in ('creating','open','pending','authorized')),0),
 'live_invoices',coalesce((select jsonb_agg(to_jsonb(i) order by i.serial_no desc) from (select i.order_id,i.serial_no,i.invoice_no,i.issued_at,i.gross_cents,i.net_cents from public.ibiza_live_invoices i where (i.issued_at at time zone 'Europe/Amsterdam')::date between since_date and today order by i.serial_no desc limit 200)i),'[]'::jsonb),
 'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc,o.id) from order_json o),'[]'::jsonb),
 'products',coalesce((select jsonb_agg(to_jsonb(p) order by p.name,p.id) from prod p),'[]'::jsonb),
 'customers',coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc,c.id) from (select * from public.ibiza_customers order by created_at desc,id limit 200)c),'[]'::jsonb),
 'moves',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id) from (select m.id,m.product_id,m.delta,m.reason,m.created_at,p.name from public.ibiza_stock_moves m join public.ibiza_products p on p.id=m.product_id order by m.created_at desc,m.id limit 200)m),'[]'::jsonb),
 'order_cost_rates',coalesce((select jsonb_agg(to_jsonb(c) order by c.category) from public.ibiza_costs c where c.cost_scope='order_rate'),'[]'::jsonb),
 'order_costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.order_id,c.category) from (select c.*,o.order_no from public.ibiza_live_order_costs c join paid p on p.id=c.order_id join public.ibiza_orders o on o.id=c.order_id order by c.incurred_on desc,c.order_id,c.category limit 200)c),'[]'::jsonb),
 'costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.id) from (select * from public.ibiza_costs where cost_scope='once' and incurred_on between since_date and today order by incurred_on desc,id limit 200)c),'[]'::jsonb),
 'sales',coalesce((select jsonb_agg(to_jsonb(sales)) from sales),'[]'::jsonb),'daily',coalesce((select jsonb_agg(to_jsonb(daily) order by daily."day") from daily),'[]'::jsonb)) into v_result from sums s cross join expenses x cross join order_expenses y cross join ship sh;
 return v_result;
end $$;
revoke all on function public.ibiza_db01_snapshot(integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_snapshot(integer) to authenticated;


NOTIFY pgrst,'reload schema';
COMMIT;
SELECT category,description,net_cents,cost_scope FROM public.ibiza_costs WHERE cost_scope='order_rate' ORDER BY category;
