-- Session B. In READ COMMITTED this must wait for session A, then reject version 3.
begin isolation level read committed;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000002';
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  begin
    perform mixart_private.record_money(k,3,gen_random_uuid(),'refund',300,'cash',
                                        clock_timestamp(),true,'fixture_b');
    raise exception 'concurrent refund accepted';
  exception when serialization_failure then null; end;
  begin
    perform mixart_private.record_money(k,4,gen_random_uuid(),'refund',300,'cash',
                                        clock_timestamp(),true,'fixture_b');
    raise exception 'excess refund accepted on retry';
  exception when check_violation then null; end;
end $$;
reset role;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  if mixart_private.net_paid(k)<>200 or
    (select count(*) from mixart_private.payments where order_id=k and event='refund')<>1
    or (select version from mixart_private.orders where id=k)<>4 then
    raise exception 'incorrect final state';
  end if;
end $$;
rollback;
