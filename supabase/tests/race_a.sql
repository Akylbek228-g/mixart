-- Session A. Start B while this transaction is holding the order lock.
begin;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
select mixart_private.record_money('10000000-0000-4000-8000-000000000001',3,
  gen_random_uuid(),'refund',300,'cash',clock_timestamp(),true,'fixture_a');
select pg_sleep(15);
commit;
