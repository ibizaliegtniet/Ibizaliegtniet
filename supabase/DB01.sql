-- IBIZA-DB01 | uitsluitend ibizaliegtniet, NOOIT BESTEMD. Geen demodata.
begin;
-- Bestaande AUTH01-tabel en policy blijven ongewijzigd.
create table public.ibiza_products (
 id uuid primary key default gen_random_uuid(), sku text not null unique check (sku ~ '^[A-Z0-9][A-Z0-9_-]{0,39}$'),
 name text not null check (length(btrim(name)) between 1 and 200), kind text not null check (kind in ('physical','digital')),
 price_cents integer not null check (price_cents between 0 and 10000000),
 cost_cents integer check (cost_cents between 0 and 10000000), vat_bps integer not null check (vat_bps between 0 and 10000),
 active boolean not null default false, created_at timestamptz not null default now()
);
create table public.ibiza_customers (
 id uuid primary key default gen_random_uuid(), name text not null check (length(btrim(name)) between 1 and 200),
 email text not null unique check (email=lower(btrim(email)) and length(email) between 3 and 254 and position('@' in email)>1),
 created_at timestamptz not null default now()
);
create table public.ibiza_stock_moves (
 id uuid primary key default gen_random_uuid(), product_id uuid not null references public.ibiza_products(id),
 delta integer not null check (delta between -100000 and 100000 and delta<>0), reason text not null check (length(btrim(reason)) between 1 and 300),
 created_at timestamptz not null default now(), actor uuid not null default auth.uid() references auth.users(id)
);
create index ibiza_stock_moves_product on public.ibiza_stock_moves(product_id);
create table public.ibiza_orders (
 id uuid primary key default gen_random_uuid(), order_no text not null unique default ('IBZ-'||upper(replace(gen_random_uuid()::text,'-',''))),
 customer_id uuid not null references public.ibiza_customers(id), customer_name text not null, customer_email text not null,
 status text not null default 'draft' check (status in ('draft','pending','paid','cancelled')),
 fulfillment text not null default 'not_released' check (fulfillment in ('not_released','to_ship','shipped','delivered','digital')),
 channel text not null default 'manual' check (channel in ('manual','webshop','bol_history','other_history')),
 created_at timestamptz not null default now(), paid_at timestamptz,
 check ((status='paid' and paid_at is not null) or (status<>'paid' and paid_at is null))
);
create index ibiza_orders_created on public.ibiza_orders(created_at desc);
create index ibiza_orders_paid on public.ibiza_orders(paid_at) where status='paid';
create table public.ibiza_order_lines (
 id uuid primary key default gen_random_uuid(), order_id uuid not null references public.ibiza_orders(id), product_id uuid not null references public.ibiza_products(id),
 sku text not null, product_name text not null, kind text not null check(kind in ('physical','digital')),
 quantity integer not null check(quantity between 1 and 1000), unit_price_cents integer not null check(unit_price_cents between 0 and 10000000),
 unit_cost_cents integer check(unit_cost_cents between 0 and 10000000), vat_bps integer not null check(vat_bps between 0 and 10000),
 gross_cents bigint generated always as (quantity::bigint*unit_price_cents) stored,
 net_cents bigint generated always as (round(quantity::numeric*unit_price_cents*10000/(10000+vat_bps))::bigint) stored
);
create index ibiza_order_lines_order on public.ibiza_order_lines(order_id);
create table public.ibiza_costs (
 id uuid primary key default gen_random_uuid(), incurred_on date not null, description text not null check(length(btrim(description)) between 1 and 300),
 category text not null check(category in ('shipping','packaging','payment','marketing','other')),
 net_cents integer not null check(net_cents between 1 and 100000000), created_at timestamptz not null default now()
);
-- Iedere nieuwe tabel: alleen actieve, niet-anonieme Ibiza-beheerders met AAL2.
-- Geen SECURITY DEFINER, geen service role in dashboard.
do $$ declare t text; gate text := $g$(select auth.uid()) is not null and (select auth.jwt()->>'aal')='aal2' and coalesce((select auth.jwt()->>'is_anonymous'),'false')='false' and exists (select 1 from public.ibiza_dashboard_access a where a.active and a.email=lower(coalesce((select auth.jwt()->>'email'),'')))$g$;
begin
 foreach t in array array['ibiza_products','ibiza_customers','ibiza_stock_moves','ibiza_orders','ibiza_order_lines','ibiza_costs'] loop
  execute format('alter table public.%I enable row level security',t);
  execute format('revoke all on public.%I from public, anon, authenticated',t);
  execute format('grant select on public.%I to authenticated',t);
  execute format('create policy db01_read on public.%I for select to authenticated using (%s)',t,gate);
 end loop;
 foreach t in array array['ibiza_products','ibiza_customers','ibiza_costs'] loop
  execute format('grant insert on public.%I to authenticated',t);
  execute format('create policy db01_insert on public.%I for insert to authenticated with check (%s)',t,gate);
 end loop;
 -- Updates alleen op product-/klantvelden; geen deletes.
 foreach t in array array['ibiza_products','ibiza_customers'] loop
  execute format('create policy db01_update on public.%I for update to authenticated using (%s) with check (%s)',t,gate,gate);
 end loop;
 execute format('create policy db01_stock_insert on public.ibiza_stock_moves for insert to authenticated with check ((%s) and actor=(select auth.uid()))',gate);
 execute format('create policy db01_draft_insert on public.ibiza_orders for insert to authenticated with check ((%s) and status=''draft'' and fulfillment=''not_released'' and channel=''manual'' and paid_at is null)',gate);
 execute format('create policy db01_line_insert on public.ibiza_order_lines for insert to authenticated with check ((%s) and exists(select 1 from public.ibiza_orders o where o.id=order_id and o.status=''draft''))',gate);
end $$;
grant update(sku,name,kind,price_cents,cost_cents,vat_bps,active) on public.ibiza_products to authenticated;
grant update(name,email) on public.ibiza_customers to authenticated;
grant insert(product_id,delta,reason) on public.ibiza_stock_moves to authenticated;
grant insert(customer_id,customer_name,customer_email) on public.ibiza_orders to authenticated;
grant insert(order_id,product_id,sku,product_name,kind,quantity,unit_price_cents,unit_cost_cents,vat_bps) on public.ibiza_order_lines to authenticated;
-- Voorraadboek: alleen append, fysieke producten, geen negatieve voorraad.
-- Een transactionele advisory lock serialiseert mutaties voor hetzelfde product.
create function public.ibiza_db01_stock_guard() returns trigger language plpgsql security invoker set search_path='' as $$
declare k text; current_qty bigint;
begin
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(new.product_id::text, 9387));
 select kind into k from public.ibiza_products where id=new.product_id;
 if k is distinct from 'physical' then raise exception 'stock_physical_only'; end if;
 select coalesce(sum(delta),0) into current_qty from public.ibiza_stock_moves where product_id=new.product_id;
 if current_qty+new.delta<0 then raise exception 'stock_negative'; end if;
 return new;
end $$;
revoke all on function public.ibiza_db01_stock_guard() from public, anon, authenticated;
create trigger ibiza_db01_stock_guard before insert on public.ibiza_stock_moves for each row execute function public.ibiza_db01_stock_guard();
-- Producttype niet wijzigen wanneer voorraadmutaties of orderregels bestaan.
create function public.ibiza_db01_product_guard() returns trigger language plpgsql security invoker set search_path='' as $$
begin
 perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(old.id::text,9387));
 if new.kind<>old.kind and (exists(select 1 from public.ibiza_stock_moves where product_id=old.id) or exists(select 1 from public.ibiza_order_lines where product_id=old.id)) then raise exception 'product_kind_locked'; end if;
 return new;
end $$;
revoke all on function public.ibiza_db01_product_guard() from public, anon, authenticated;
create trigger ibiza_db01_product_guard before update on public.ibiza_products for each row execute function public.ibiza_db01_product_guard();
-- Conceptbestelling met vaste productprijs en klantgegevens. Geen betaling, factuur of voorraadmutatie.
create function public.ibiza_db01_create_draft(p_customer uuid,p_product uuid,p_quantity integer) returns uuid
language plpgsql security invoker set search_path='' as $$
declare c public.ibiza_customers%rowtype; p public.ibiza_products%rowtype; oid uuid;
begin
 if (select auth.jwt()->>'aal') is distinct from 'aal2' or not exists(select 1 from public.ibiza_dashboard_access where active) then raise insufficient_privilege; end if;
 if p_quantity is null or p_quantity not between 1 and 1000 then raise exception 'quantity_invalid'; end if;
 select * into strict c from public.ibiza_customers where id=p_customer;
 select * into strict p from public.ibiza_products where id=p_product;
 insert into public.ibiza_orders(customer_id,customer_name,customer_email) values(c.id,c.name,c.email) returning id into oid;
 insert into public.ibiza_order_lines(order_id,product_id,sku,product_name,kind,quantity,unit_price_cents,unit_cost_cents,vat_bps)
 values(oid,p.id,p.sku,p.name,p.kind,p_quantity,p.price_cents,p.cost_cents,p.vat_bps);
 return oid;
end $$;
revoke all on function public.ibiza_db01_create_draft(uuid,uuid,integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_create_draft(uuid,uuid,integer) to authenticated;
-- Overzicht: database rekent alle cijfers uit. Lijsten maximaal 200, totalen onafhankelijk van limiet.
create function public.ibiza_db01_snapshot(p_days integer default 30) returns jsonb
language plpgsql stable security invoker set search_path='' as $$
declare since_date date; today date := (now() at time zone 'Europe/Amsterdam')::date; v_result jsonb;
begin
 if (select auth.jwt()->>'aal') is distinct from 'aal2' or not exists(select 1 from public.ibiza_dashboard_access where active) then raise insufficient_privilege; end if;
 if p_days is null or p_days not in (7,30,0) then raise exception 'period_invalid'; end if;
 since_date:=case when p_days=0 then date '1900-01-01' else today-p_days+1 end;
 with paid as (select o.id from public.ibiza_orders o where o.status='paid' and (o.paid_at at time zone 'Europe/Amsterdam')::date between since_date and today),
 lines as (select l.* from public.ibiza_order_lines l join paid p on p.id=l.order_id),
 sums as (select coalesce(sum(gross_cents),0) gross,coalesce(sum(net_cents),0) net,coalesce(sum(quantity::bigint*unit_cost_cents),0) cogs,count(*) filter(where unit_cost_cents is null) missing_cost from lines),
 expenses as (select coalesce(sum(net_cents),0) expense from public.ibiza_costs where incurred_on between since_date and today),
 selected_orders as (select o.* from public.ibiza_orders o where (o.created_at at time zone 'Europe/Amsterdam')::date between since_date and today order by created_at desc,id limit 200),
 order_json as (select o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at,coalesce(sum(l.gross_cents),0) gross_cents,coalesce(sum(l.net_cents),0) net_cents,coalesce(string_agg(l.product_name,' · ' order by l.id),'') products,coalesce(sum(l.quantity),0) quantity from selected_orders o left join public.ibiza_order_lines l on l.order_id=o.id group by o.id,o.order_no,o.customer_name,o.status,o.fulfillment,o.channel,o.created_at),
 prod as (select p.*,case when p.kind='physical' then coalesce((select sum(m.delta) from public.ibiza_stock_moves m where m.product_id=p.id),0) else null end stock from public.ibiza_products p order by name,id limit 200),
 sales as (select sku,product_name,sum(quantity) quantity,sum(net_cents) net_cents from lines group by sku,product_name order by sum(quantity) desc limit 10),
 daily as (select (o.paid_at at time zone 'Europe/Amsterdam')::date day,sum(l.net_cents) net_cents,count(distinct o.id) orders from public.ibiza_orders o join public.ibiza_order_lines l on l.order_id=o.id where o.status='paid' and (o.paid_at at time zone 'Europe/Amsterdam')::date between greatest(since_date,today-29) and today group by 1 order by 1)
 select jsonb_build_object('period_days',p_days,'today',today,'summary',jsonb_build_object('gross_cents',s.gross,'net_cents',s.net,'cogs_cents',s.cogs,'cost_cents',x.expense,'result_cents',case when s.missing_cost=0 then s.net-s.cogs-x.expense else null end,'missing_cost',s.missing_cost,'order_count',(select count(*) from public.ibiza_orders where (created_at at time zone 'Europe/Amsterdam')::date between since_date and today),'paid_count',(select count(*) from paid),'to_ship',(select count(*) from public.ibiza_orders where status='paid' and fulfillment='to_ship'),'product_count',(select count(*) from public.ibiza_products),'customer_count',(select count(*) from public.ibiza_customers),'cost_count',(select count(*) from public.ibiza_costs where incurred_on between since_date and today),'draft_count',(select count(*) from public.ibiza_orders where status='draft')),
 'orders',coalesce((select jsonb_agg(to_jsonb(o) order by o.created_at desc,o.id) from order_json o),'[]'::jsonb),
 'products',coalesce((select jsonb_agg(to_jsonb(p) order by p.name,p.id) from prod p),'[]'::jsonb),
 'customers',coalesce((select jsonb_agg(to_jsonb(c) order by c.created_at desc,c.id) from (select * from public.ibiza_customers order by created_at desc,id limit 200)c),'[]'::jsonb),
 'moves',coalesce((select jsonb_agg(to_jsonb(m) order by m.created_at desc,m.id) from (select m.id,m.product_id,m.delta,m.reason,m.created_at,p.name from public.ibiza_stock_moves m join public.ibiza_products p on p.id=m.product_id order by m.created_at desc,m.id limit 200)m),'[]'::jsonb),
 'costs',coalesce((select jsonb_agg(to_jsonb(c) order by c.incurred_on desc,c.id) from (select * from public.ibiza_costs where incurred_on between since_date and today order by incurred_on desc,id limit 200)c),'[]'::jsonb),
 'sales',coalesce((select jsonb_agg(to_jsonb(sales)) from sales),'[]'::jsonb),'daily',coalesce((select jsonb_agg(to_jsonb(daily) order by day) from daily),'[]'::jsonb)) into v_result from sums s cross join expenses x;
 return v_result;
end $$;
revoke all on function public.ibiza_db01_snapshot(integer) from public, anon, authenticated;
grant execute on function public.ibiza_db01_snapshot(integer) to authenticated;
commit;
-- Controle (geen klantgegevens of tokens): zes tabellen, RLS true, anon false, authenticated read true.
select c.relname as table_name,c.relrowsecurity as rls_active,has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE') as anon_access,has_table_privilege('authenticated',c.oid,'SELECT') as auth_read,has_table_privilege('authenticated',c.oid,'DELETE') as auth_delete from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relname in ('ibiza_products','ibiza_customers','ibiza_stock_moves','ibiza_orders','ibiza_order_lines','ibiza_costs') order by c.relname;
