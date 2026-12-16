-- MIXART 1.2.6 / mixart-dev / run separately before and after creating the bucket.
begin isolation level repeatable read read only;
set local search_path = pg_catalog;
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
-- Mandatory for the deployment candidate. No fallback to a permissive policy.
do $storage_check$
begin
  if not exists(select from pg_policies where schemaname='storage' and tablename='objects'
     and policyname='mixart_no_browser_objects' and permissive='RESTRICTIVE'
     and roles @> array['anon','authenticated']::name[] and cmd='ALL'
     and qual like '%mixart-documents%' and with_check like '%mixart-documents%') then
    raise exception 'Storage policy missing';
  end if;
end $storage_check$;

do $ledger$
begin
  if obj_description('mixart_private'::regnamespace,'pg_namespace') is distinct from '{"variant":"mixart-cloud-1.2.4","sources":{"20261217000100_schema.sql":"75b2caf7422c084496936af38380e9981a10cd7f550c4951a5b4288bb6c10103","20261217000200_integrity.sql":"0e3f581485e81176b3465d0e9e681b0dc767d76324e65995c0e85353de1bbe2d","20261217000300_access.sql":"38b94de0c0b5da4abf80b36d674884e2715bf5bb6524aa07a525a49e69c743fc"},"effective":["148349e53d2cbde95b16b5868b66393ab89d34ee68bbea6d3fa1c4b411e1c412","5c2523f5edd6b28fc2b8dc6a202e55722bdf17792a7aefd894f9953a210ed2ef","8f0e34be0d4308b2106144e6d11e81c6f63a41710805a4a641f2cf4a8b3a0e47"]}' then
    raise exception 'missing or different migration manifest';
  end if;
  if not exists(select from pg_class where oid='storage.objects'::regclass and relrowsecurity)
     or (select count(*) from pg_policies where schemaname='storage' and tablename='objects')<>1 then
    raise exception 'unexpected Storage RLS or policy count';
  end if;
end $ledger$;
-- Fail closed on a changed predicate, even if it still names the same bucket.
-- Compare the PostgreSQL 17 representation on this project (bucket_id is text).
do $policy$
begin
  if not exists(select from pg_policies where schemaname='storage' and tablename='objects'
     and policyname='mixart_no_browser_objects' and cardinality(roles)=2
     and qual=with_check and btrim(qual,'() ')='bucket_id <> ''mixart-documents''::text') then
    raise exception 'review Storage policy expressions and roles';
  end if;
end $policy$;

-- Only reached after the mandatory checks in after_install.sql. No customer data.
with bucket as (
  select id, name, public, file_size_limit, allowed_mime_types
  from storage.buckets where id='mixart-documents' or name='mixart-documents'
), ledger as (
  select obj_description('mixart_private'::regnamespace,'pg_namespace')::jsonb as entry
)
select 'DB_OK' as database_status,
       entry->>'variant' as variant, entry->'sources' as sources_sha256,
       entry->'effective' as effective_sha256,
       (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
          and relkind='r' and relrowsecurity and relforcerowsecurity) as rls_tables,
       (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace) as functions,
       (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace
          and contype='f') as foreign_keys,
       (select count(*) from pg_roles where starts_with(rolname,'mixart_')) as mixart_roles,
       (select relrowsecurity from pg_class where oid='storage.objects'::regclass) as storage_rls,
       p.policyname as storage_policy, p.qual as policy_using, p.with_check as policy_check,
       case when b.id is null then 'MISSING'
            when b.id='mixart-documents' and b.name=b.id and b.public is false
              and b.file_size_limit=50000000 and coalesce(cardinality(b.allowed_mime_types),0)=0
              and (select count(*) from bucket)=1 then 'PRIVATE_OK'
            else 'MISMATCH' end as bucket_status,
       b.public as bucket_public, b.file_size_limit as limit_bytes, b.allowed_mime_types
from ledger
cross join pg_policies p
left join bucket b on true
where p.schemaname='storage' and p.tablename='objects' and p.policyname='mixart_no_browser_objects';

commit;
