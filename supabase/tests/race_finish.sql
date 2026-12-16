-- Only after B completes. Simulate confirmation by A, then check the remaining balance.
begin;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
        t uuid:='20000000-0000-4000-8000-000000000001';
begin
  if mixart_private.reserve_refund(k,3,t,300,'cash','fixture_a') then
    raise exception 'repeated permission after commit';
  end if;
  perform mixart_private.record_money(k,4,t,'refund',300,'cash',clock_timestamp(),true,'fixture_a');
  begin
    perform mixart_private.reserve_refund(k,5,gen_random_uuid(),300,'cash','fixture_b');
    raise exception 'insufficient funds not detected';
  exception when check_violation then null; end;
end $$;
reset role;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  if mixart_private.net_paid(k)<>200 or
     (select count(*) from mixart_private.payments where order_id=k and event='refund')<>1 then
    raise exception 'invalid final balance';
  end if;
end $$;
commit;
