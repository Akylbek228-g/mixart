-- Precondition for the reviewed empty Mixart namespace only.
set local lock_timeout='4s';
set local statement_timeout='30s';
do $pre$
begin
  if not pg_try_advisory_xact_lock(122,20261217) then raise exception 'another run'; end if;
  if current_setting('server_version_num')::int < 140000
     or to_regnamespace('mixart_private') is not null
     or exists(select from pg_roles where starts_with(rolname,'mixart_'))
     or exists(select from storage.buckets where id='mixart-documents' or name='mixart-documents')
     or exists(select from pg_policies where schemaname='storage' and tablename='objects'
               and policyname='mixart_no_browser_objects')
     or not exists(select from pg_class where oid='storage.objects'::regclass and relrowsecurity) then
    raise exception 'unexpected baseline, stop';
  end if;
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    if exists(select from supabase_migrations.schema_migrations where version in
       ('20261217000100','20261217000200','20261217000300')) then
      raise exception 'CLI history collision'; end if;
  end if;
end $pre$;
