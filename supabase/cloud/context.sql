-- One psql frontend through Supavisor. Separate transactions can reuse different backends.
\set ON_ERROR_STOP on
\set VERBOSITY terse
begin;
select pg_backend_pid() as first_pid \gset
do $$
begin
  if current_user<>'mixart_probe' or pg_has_role(current_user,'mixart_executor','MEMBER')
    or pg_has_role(current_user,'mixart_validator','MEMBER') or pg_has_role(current_user,'mixart_scheduler','MEMBER')
    or has_schema_privilege(current_user,'mixart_private','USAGE') then raise exception 'wrong login'; end if;
end $$;
\ir identity.sql
select set_config('mixart.expected', :'expect',true) is not null as bound \gset
do $$
declare allowed boolean:=true; is_admin boolean:=true;
begin
  begin perform 1 from mixart_private.orders; raise exception 'table readable';
  exception when insufficient_privilege then null; end;
  begin perform * from mixart_private.pending_refund('10000000-0000-4000-8000-000000000001');
  exception when insufficient_privilege then
    if sqlerrm<>'active staff required' then raise; end if;
    allowed:=false;
  end;
  begin perform mixart_private.check_admin();
  exception when insufficient_privilege then
    if sqlerrm<>'active staff required' then raise; end if;
    is_admin:=false;
  end;
  if allowed<>(current_setting('mixart.expected')<>'none')
     or is_admin<>(current_setting('mixart.expected')='admin') then raise exception 'wrong staff permissions'; end if;
end $$;
commit;

begin;
select pg_backend_pid() as second_pid \gset
select :second_pid=:first_pid as same_pid_after_commit;
\ir clean-context.sql
\ir identity.sql
rollback;

begin;
select pg_backend_pid()=:second_pid as same_pid_after_rollback;
\ir clean-context.sql
set local role mixart_backend;
do $$
begin
  begin perform * from mixart_private.pending_refund('10000000-0000-4000-8000-000000000001');
    raise exception 'prior identity survived';
  exception when insufficient_privilege then
    if sqlerrm<>'active staff required' then raise; end if;
  end;
end $$;
rollback;
