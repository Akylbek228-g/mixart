-- Owner only. Temporary login, no administrative rights. psql prompts privately.
\ir target.sql
begin;
create role mixart_probe nologin noinherit nosuperuser nocreatedb nocreaterole noreplication nobypassrls
  connection limit 4;
grant mixart_backend to mixart_probe;
do $check$
begin
  if pg_has_role('mixart_probe','mixart_backend','USAGE') or
     pg_has_role('mixart_probe','mixart_scheduler','MEMBER') or
     pg_has_role('mixart_probe','mixart_executor','MEMBER') or
     pg_has_role('mixart_probe','mixart_validator','MEMBER') or
     has_schema_privilege('mixart_probe','mixart_private','USAGE') then
    raise exception 'unexpected inheritance'; end if;
  execute format('alter role mixart_probe valid until %L',clock_timestamp()+interval '4 hours');
end $check$;
set local password_encryption='scram-sha-256';
\password mixart_probe
alter role mixart_probe login;
commit;
