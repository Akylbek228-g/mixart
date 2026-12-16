-- Session A. Start B while this transaction is holding the order lock.
begin;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
select mixart_private.reserve_refund('10000000-0000-4000-8000-000000000001',3,
  '20000000-0000-4000-8000-000000000001',300,'cash','fixture_a');
select pg_sleep(15);
commit;
