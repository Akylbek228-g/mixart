begin isolation level read committed;
\ir identity.sql
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  begin
    perform mixart_private.reserve_refund(k,3,gen_random_uuid(),300,'cash','fixture_b');
    raise exception 'second permission issued';
  exception when serialization_failure then
    if sqlerrm<>'stale order' then raise; end if;
  end;
  begin
    perform mixart_private.reserve_refund(k,4,gen_random_uuid(),300,'cash','fixture_b');
    raise exception 'overlapping reservation';
  exception when check_violation then
    if sqlerrm<>'invalid or unavailable refund' then raise; end if;
  end;
  if not exists(select from mixart_private.pending_refund(k)
       where ticket='20000000-0000-4000-8000-000000000001' and amount=300 and order_version=4) then
    raise exception 'wrong pending reservation'; end if;
end $$;
rollback;
