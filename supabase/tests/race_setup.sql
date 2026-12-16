-- Disposable database only. Run once, after invariants.sql has rolled back.
begin;
\ir fixtures.sql
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
select mixart_private.record_money('10000000-0000-4000-8000-000000000001',2,
  gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
commit;
