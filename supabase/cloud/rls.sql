-- After scratch.sql only. A temporary non-API role tests RLS independently of missing grants.
\ir target.sql
select :'dev_ref' ~ '^[a-z0-9]{20}$' and :'ref'<>:'dev_ref'
   and :'scratch_ref'=:'ref' as isolated \gset
\if :isolated
\else
  select 1/0;
\endif
begin;
do $$
begin
  if not exists(select from mixart_private.orders where id='10000000-0000-4000-8000-000000000001')
    then raise exception 'missing positive control'; end if;
end $$;
create role mixart_aclcheck nologin noinherit nobypassrls;
grant mixart_aclcheck to current_user;
grant usage on schema mixart_private to mixart_aclcheck;
grant select on mixart_private.orders,mixart_private.order_contacts to mixart_aclcheck;
set local role mixart_aclcheck;
do $$
begin
  if not row_security_active('mixart_private.orders'::regclass)
     or not row_security_active('mixart_private.order_contacts'::regclass)
     or exists(select from mixart_private.orders) or exists(select from mixart_private.order_contacts)
    then raise exception 'expected RLS denial'; end if;
end $$;
rollback;
