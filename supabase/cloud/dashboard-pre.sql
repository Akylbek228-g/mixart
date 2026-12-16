-- Additional guard for the specific mixart-dev baseline supplied by its owner.
do $baseline$
begin
  if current_user <> 'postgres' or current_database() <> 'postgres'
     or current_setting('server_version_num')::int / 10000 <> 17
     or not exists(select from pg_roles where rolname=current_user and rolcreaterole and rolbypassrls)
     or not has_database_privilege(current_database(),'CREATE')
     or not has_schema_privilege('auth','USAGE')
     or not has_table_privilege('auth.users','REFERENCES')
     or to_regprocedure('auth.uid()') is null
     or not has_schema_privilege('storage','USAGE') then
    raise exception 'STOP: unexpected database, version, owner or prerequisite permissions';
  end if;
  if to_regclass('supabase_migrations.schema_migrations') is not null
     or (select count(*) from auth.users)<>1
     or exists(select from storage.buckets) or exists(select from storage.objects)
     or exists(select from pg_policies where schemaname='storage' and tablename='objects')
     or exists(select from pg_trigger where tgrelid='auth.users'::regclass and not tgisinternal)
     or exists(select from pg_class where relnamespace='public'::regnamespace and relkind in ('r','v','m','p','f'))
     or (select count(*) from pg_roles where rolname in ('anon','authenticated','authenticator','service_role')
       and not rolsuper and not rolcreaterole and rolcanlogin=(rolname='authenticator')
       and rolbypassrls=(rolname='service_role'))<>4 then
    raise exception 'STOP: mixart-dev baseline changed, repeat preflight';
  end if;
end $baseline$;
