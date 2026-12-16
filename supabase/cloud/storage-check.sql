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
