-- Run uitsluitend in ibizaliegtniet NA DB01.sql. Rollback: geen permanente testrecords.
begin;
-- Simuleer de claims in de SQL-editor, test rechten op DB-niveau. Geen JWT/tokens uitgegeven.
select set_config('request.jwt.claims', jsonb_build_object('sub',(select id from auth.users where lower(email)='randy@mijnbestemd.nl' limit 1),'email','randy@mijnbestemd.nl','role','authenticated','aal','aal1','is_anonymous',false)::text,true) is not null as claims_setup;
set local role authenticated;
do $$ begin
 if auth.uid() is null then raise exception 'Randy account ontbreekt'; end if;
 if exists(select 1 from public.ibiza_products) then raise exception 'AAL1 mag geen producten lezen'; end if;
 begin perform public.ibiza_db01_snapshot(30); raise exception 'AAL1 RPC toegestaan'; exception when insufficient_privilege then null; end;
 begin insert into public.ibiza_products(sku,name,kind,price_cents,vat_bps) values('AAL1-TEST','Verboden','physical',100,900); raise exception 'AAL1 insert toegestaan'; exception when insufficient_privilege then null; end;
end $$;
select set_config('request.jwt.claims', (auth.jwt()||'{"aal":"aal2"}'::jsonb)::text,true) is not null as aal2_setup;
do $$ declare pid uuid; cid uuid; oid uuid; base jsonb; after_data jsonb; q bigint;
begin
 base:=public.ibiza_db01_snapshot(30);
 insert into public.ibiza_products(sku,name,kind,price_cents,cost_cents,vat_bps) values('TEST-'||upper(substr(gen_random_uuid()::text,1,8)),'DB01 testboek','physical',2495,700,900) returning id into pid;
 insert into public.ibiza_customers(name,email) values('DB01 testklant','db01-'||gen_random_uuid()::text||'@example.invalid') returning id into cid;
 insert into public.ibiza_stock_moves(product_id,delta,reason) values(pid,5,'Rollback test');
 insert into public.ibiza_stock_moves(product_id,delta,reason) values(pid,-2,'Rollback test');
 begin insert into public.ibiza_stock_moves(product_id,delta,reason) values(pid,-4,'Moet falen'); raise exception 'Negatieve voorraad toegestaan'; exception when raise_exception then if sqlerrm<>'stock_negative' then raise; end if; end;
 select sum(delta) into q from public.ibiza_stock_moves where product_id=pid;
 if q<>3 then raise exception 'Voorraad onjuist'; end if;
 oid:=public.ibiza_db01_create_draft(cid,pid,2);
 if not exists(select 1 from public.ibiza_orders where id=oid and status='draft') then raise exception 'Concept ontbreekt'; end if;
 if not exists(select 1 from public.ibiza_order_lines where order_id=oid and gross_cents=4990 and net_cents=4578) then raise exception 'Orderberekening onjuist'; end if;
 after_data:=public.ibiza_db01_snapshot(30);
 if base->'summary'->'net_cents' is distinct from after_data->'summary'->'net_cents' then raise exception 'Concept telt als omzet'; end if;
 if base->'summary'->'order_count' is null or (after_data->'summary'->>'order_count')::bigint<>(base->'summary'->>'order_count')::bigint+1 then raise exception 'Concept ontbreekt in aantal'; end if;
 begin update public.ibiza_orders set status='paid',paid_at=now() where id=oid; raise exception 'Directe betaling toegestaan'; exception when insufficient_privilege then null; end;
end $$;
select 'GROEN: AAL1 geweigerd, AAL2 toegestaan, voorraad en concept getest; rollback volgt' as db01_check;
reset role;
rollback;
