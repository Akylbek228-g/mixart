-- Run separately in a fresh SQL Editor query in mixart-dev. Read-only.
with snapshot as (
  select to_regnamespace('mixart_private') is null as schema_absent,
         not exists(select from pg_roles where starts_with(rolname,'mixart_')) as roles_absent,
         to_regclass('supabase_migrations.schema_migrations') is null as cli_history_absent,
         (select relrowsecurity from pg_class where oid='storage.objects'::regclass) as storage_rls,
         (select count(*) from pg_policies where schemaname='storage' and tablename='objects') as object_policies,
         (select count(*) from auth.users) as auth_count,
         (select count(*) from storage.buckets) as bucket_count,
         (select count(*) from storage.objects) as object_count,
         (select count(*) from pg_trigger where tgrelid='auth.users'::regclass and not tgisinternal) as auth_triggers,
         (select count(*) from pg_class where relnamespace='public'::regnamespace
            and relkind in ('r','v','m','p','f')) as public_relations
)
select schema_absent and roles_absent and cli_history_absent and storage_rls and object_policies=0
       and auth_count=1 and bucket_count=0 and object_count=0 and auth_triggers=0
       and public_relations=0 as baseline_ok, snapshot.*
from snapshot;
