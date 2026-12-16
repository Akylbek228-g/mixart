-- Run in the same transaction as the candidate or after installation.
do $check$
declare r text; f record; t regclass;
begin
  if (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
      and relkind='r' and relrowsecurity and relforcerowsecurity)<>17 then
    raise exception 'expected 17 RLS tables';
  end if;
  if not exists(select from pg_policies where schemaname='storage' and tablename='objects'
     and policyname='mixart_no_browser_objects' and permissive='RESTRICTIVE'
     and roles @> array['anon','authenticated']::name[] and cmd='ALL') then
    raise exception 'Storage policy missing';
  end if;
  foreach r in array array['anon','authenticated','authenticator','service_role'] loop
    if has_schema_privilege(r,'mixart_private','USAGE') or exists(
      select from pg_roles where rolname in ('mixart_backend','mixart_executor','mixart_validator','mixart_scheduler')
      and pg_has_role(r,oid,'MEMBER')) then raise exception 'API role has private access: %',r; end if;
    if exists(select from pg_proc where pronamespace='mixart_private'::regnamespace
       and has_function_privilege(r,oid,'EXECUTE')) then raise exception 'unexpected EXECUTE: %',r; end if;
  end loop;
  foreach r in array array['mixart_backend','mixart_scheduler','mixart_validator','mixart_executor'] loop
    if not exists(select from pg_roles where rolname=r and not (rolcanlogin or rolbypassrls
       or rolsuper or rolcreaterole or rolcreatedb or rolreplication or rolinherit))
       or has_schema_privilege(r,'mixart_private','CREATE') then raise exception 'unsafe role: %',r; end if;
  end loop;
  foreach r in array array['anon','authenticated','service_role','authenticator','mixart_backend','mixart_scheduler'] loop
    for t in select oid from pg_class where relnamespace='mixart_private'::regnamespace and relkind='r' loop
      if has_any_column_privilege(r,t,'SELECT,INSERT,UPDATE,REFERENCES')
         or has_table_privilege(r,t,'DELETE,TRUNCATE,TRIGGER') then
        raise exception 'unexpected table rights: % %',r,t;
      end if;
    end loop;
  end loop;
  for f in select oid,proname,proowner,prosecdef,proconfig from pg_proc
           where pronamespace='mixart_private'::regnamespace loop
    if f.prosecdef and (pg_get_userbyid(f.proowner) not in ('mixart_executor','mixart_validator')
        or not coalesce(f.proconfig @> array['search_path=pg_catalog, mixart_private, pg_temp'],false)) then
      raise exception 'definer owner or search_path: %',f.proname; end if;
    if has_function_privilege('mixart_scheduler',f.oid,'EXECUTE')<>(f.proname='process_deadline')
       or has_function_privilege('mixart_backend',f.oid,'EXECUTE')<>(f.proname in
          ('record_money','reserve_refund','pending_refund','release_refund','resolve_on_site',
           'finish_retention','close_invoice','issue_invoice','move_order','replace_access',
           'document_key','reconcile_late','check_admin')) then
      raise exception 'wrong function grant: %',f.proname;
    end if;
  end loop;
  if not has_schema_privilege('mixart_executor','auth','USAGE')
     or not has_function_privilege('mixart_executor','auth.uid()','EXECUTE') then
    raise exception 'executor cannot resolve Auth subject'; end if;
end $check$;
