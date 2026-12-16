-- Run only for the temporary login created by probe-login.sql in this run.
\ir target.sql
begin;
do $check$
begin
  if not exists(select from pg_roles where rolname='mixart_probe' and not rolinherit
      and not rolsuper and not rolcreatedb and not rolcreaterole and not rolbypassrls
      and rolconnlimit=4 and rolvaliduntil is not null)
     or not pg_has_role('mixart_probe','mixart_backend','MEMBER') then
    raise exception 'unexpected role, inspect manually'; end if;
end $check$;
alter role mixart_probe nologin;
revoke mixart_backend from mixart_probe;
commit;
-- Stop here if pooled sessions remain. Close them before dropping this one role.
do $check$
begin
  if exists(select from pg_stat_activity where usename='mixart_probe') then
    raise exception 'login disabled, wait for pool to drain'; end if;
end $check$;
drop role mixart_probe;
