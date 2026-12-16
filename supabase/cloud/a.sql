begin isolation level read committed;
\ir identity.sql
do $$
begin
  if not mixart_private.reserve_refund('10000000-0000-4000-8000-000000000001',3,
      '20000000-0000-4000-8000-000000000001',300,'cash','fixture_a') then
    raise exception 'not a fresh reservation'; end if;
end $$;
\echo 'A holds the row. Start B now.'
do $$
declare deadline timestamptz:=clock_timestamp()+interval '30 seconds';
begin
  loop
    perform pg_stat_clear_snapshot();
    exit when exists(select from pg_stat_activity
      where usename=session_user and pid<>pg_backend_pid() and pg_backend_pid()=any(pg_blocking_pids(pid)));
    if clock_timestamp()>=deadline then raise exception 'no blocked peer observed'; end if;
    perform pg_sleep(0.2);
  end loop;
end $$;
commit;
