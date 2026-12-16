-- Exercise the definer on an empty staff table. No Auth user is created or reused.
do $deny$
begin
  perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
  perform set_config('request.jwt.claims',json_build_object('sub',current_setting('request.jwt.claim.sub'))::text,true);
  begin
    perform mixart_private.check_admin();
    raise exception 'unexpected admin access';
  exception when insufficient_privilege then
    if sqlerrm <> 'active staff required' then raise; end if;
  end;
  raise notice 'CORE_OK, storage_policy=%. Rehearsal only. Check the baseline separately.',
    current_setting('mixart.rehearsal_storage');
end $deny$;

set constraints all immediate;
select 'CORE_OK' as core,
       (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
          and relkind='r' and relrowsecurity and relforcerowsecurity) as rls_tables,
       (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace) as functions,
       (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace
          and contype='f') as foreign_keys,
       (select count(*) from pg_roles where starts_with(rolname,'mixart_')) as mixart_roles,
       has_schema_privilege('auth','USAGE WITH GRANT OPTION') as auth_usage_grant,
       has_function_privilege('auth.uid()','EXECUTE WITH GRANT OPTION') as uid_grant,
       (select pg_has_role(relowner,'USAGE') from pg_class where oid='storage.objects'::regclass)
          as storage_owner_rights,
       current_setting('mixart.rehearsal_storage') as storage_policy;
