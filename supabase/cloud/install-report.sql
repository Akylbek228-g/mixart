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
