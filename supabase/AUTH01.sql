-- Alleen uitvoeren in het afzonderlijke Ibiza-project, NIET in BESTEMD.
begin;
create table if not exists public.ibiza_dashboard_access (
 email text primary key check (email = lower(email)),
 active boolean not null default true
);
alter table public.ibiza_dashboard_access enable row level security;
revoke all on public.ibiza_dashboard_access from public, anon, authenticated;
grant select on public.ibiza_dashboard_access to authenticated;
drop policy if exists ibiza_read_own_access on public.ibiza_dashboard_access;
create policy ibiza_read_own_access on public.ibiza_dashboard_access for select to authenticated
using (active and email = lower(coalesce((select auth.jwt()->>'email'), '')));
insert into public.ibiza_dashboard_access(email,active) values
 ('randy@mijnbestemd.nl',true),('hello@destination-known.eu',true)
on conflict (email) do nothing;
commit;
-- Controle: twee actieve adressen, RLS true, geen write-rechten voor authenticated.
select email,active from public.ibiza_dashboard_access order by email;
select relrowsecurity as rls_active from pg_class where oid='public.ibiza_dashboard_access'::regclass;
select has_table_privilege('anon','public.ibiza_dashboard_access','SELECT') as anon_select,
 has_table_privilege('authenticated','public.ibiza_dashboard_access','SELECT') as authenticated_select,
 has_table_privilege('authenticated','public.ibiza_dashboard_access','INSERT,UPDATE,DELETE') as authenticated_write;
