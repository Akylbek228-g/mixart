-- Session B. In READ COMMITTED this must wait for session A, then reject version 3.
begin isolation level read committed;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000002';
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  begin
    perform mixart_private.reserve_refund(k,3,gen_random_uuid(),300,'cash','fixture_b');
    raise exception 'concurrent refund accepted';
  exception when serialization_failure then null; end;
  begin
    perform mixart_private.reserve_refund(k,4,gen_random_uuid(),300,'cash','fixture_b');
    raise exception 'second payout permission granted';
  exception when check_violation then null; end;
end $$;
reset role;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  if mixart_private.net_paid(k)<>500 or
    (select count(*) from mixart_private.payments where order_id=k and event='refund')<>0
    or (select count(*) from mixart_private.order_events where order_id=k and event_type='refund_reserved')<>1
    or (select version from mixart_private.orders where id=k)<>4 then
    raise exception 'incorrect final state';
  end if;
end $$;
rollback;
