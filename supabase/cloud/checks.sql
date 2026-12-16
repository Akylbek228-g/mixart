-- Run in the same transaction as the candidate or after installation.
do $check$
declare r text; f record; t regclass;
begin
  if (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
      and relkind='r' and relrowsecurity and relforcerowsecurity)<>17 then
    raise exception 'expected 17 RLS tables';
  end if;
  if (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace)<>26
     or (select count(*) from pg_type where typnamespace='mixart_private'::regnamespace and typtype='d')<>4
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='p')<>17
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='f')<>44
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='c')<>88
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='u')<>22
     or exists(select from pg_constraint where connamespace='mixart_private'::regnamespace and not convalidated)
     or not exists(select from pg_constraint where conrelid='mixart_private.staff'::regclass
        and contype='f' and confrelid='auth.users'::regclass)
     or (select count(*) from pg_trigger g join pg_class c on g.tgrelid=c.oid
         where c.relnamespace='mixart_private'::regnamespace and not g.tgisinternal and g.tgenabled='O')<>21 then
    raise exception 'unexpected functions, domains, constraints or triggers';
  end if;
  if (select count(*) from pg_index i join pg_class c on c.oid=i.indexrelid
      where c.relnamespace='mixart_private'::regnamespace and i.indisvalid and i.indisunique
      and c.relname in ('active_pickup','one_access','one_accepted','one_proposed',
                        'open_invoice','payment_reference'))<>6 then
    raise exception 'missing unique indexes';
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
    if f.prosecdef and (pg_get_userbyid(f.proowner) <>
        case when f.proname in ('validate_manifest','validate_order') then 'mixart_validator' else 'mixart_executor' end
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
  if (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace and prosecdef)<>16 then
    raise exception 'unexpected number of restricted functions';
  end if;
  if (select count(*) from pg_policies where schemaname='mixart_private' and tablename='staff'
      and policyname in ('own_staff','lock_staff') and roles=array['mixart_executor']::name[]
      and qual like '%request.jwt.claim.sub%' and qual like '%request.jwt.claims%')<>2 then
    raise exception 'expected both restricted staff policies';
  end if;
end $check$;
