-- Dashboard or psql. Metadata only. Check the project ref in the Dashboard first.
begin read only;
set local statement_timeout = '10s';
select current_database() as db, current_user as migration_owner,
       current_setting('server_version_num')::int as version_num,
       current_setting('transaction_read_only') as read_only,
       r.rolcreaterole, r.rolbypassrls,
       has_database_privilege(current_database(),'CREATE') as schema_create,
       to_regclass('auth.users') is not null as auth_present,
       to_regprocedure('auth.uid()') is not null as uid_present,
       to_regclass('storage.objects') is not null as storage_present,
       to_regnamespace('mixart_private') is not null as mixart_exists,
       to_regclass('supabase_migrations.schema_migrations') is not null as cli_history_exists
from pg_roles r where rolname=current_user;

select has_table_privilege('auth.users','REFERENCES') as auth_fk,
       has_schema_privilege('auth','USAGE WITH GRANT OPTION') as auth_usage_grant,
       has_function_privilege('auth.uid()','EXECUTE WITH GRANT OPTION') as uid_grant,
       has_schema_privilege('storage','USAGE') as storage_usage,
       c.relrowsecurity as storage_rls,
       pg_has_role(c.relowner,'USAGE') as storage_owner_rights,
       exists(select from storage.buckets where id='mixart-documents' or name='mixart-documents') as bucket_collision,
       (select count(*) from pg_policies where schemaname='storage' and tablename='objects') as object_policies,
       exists(select from pg_policies where schemaname='storage' and tablename='objects'
              and policyname='mixart_no_browser_objects') as policy_collision,
       (select count(*) from pg_trigger where tgrelid='auth.users'::regclass and not tgisinternal) as auth_triggers,
       (select count(*) from pg_class where relnamespace='public'::regnamespace
          and relkind in ('r','v','m','p','f')) as public_relations
from pg_class c where c.oid='storage.objects'::regclass;

select rolname,rolcanlogin,rolsuper,rolcreaterole,rolbypassrls from pg_roles
where rolname in ('anon','authenticated','authenticator','service_role') or starts_with(rolname,'mixart_')
order by rolname;
-- Only the presence of browser-facing names, never definitions or client rows.
select count(*) as public_name_collisions from pg_class
where relnamespace='public'::regnamespace and relname in ('orders','order_contacts','payments','staff','order_files');
-- Report only counts, without reading any user or object payloads.
select (select count(*) from auth.users) as auth_count,
       (select count(*) from storage.buckets) as bucket_count,
       (select count(*) from storage.objects) as object_count;
rollback;
