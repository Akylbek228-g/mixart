begin;
\ir identity.sql
select mixart_private.record_money('10000000-0000-4000-8000-000000000001',2,
  '30000000-0000-4000-8000-000000000001','payment',500,'cash',clock_timestamp(),true) is not null as funded;
commit;
