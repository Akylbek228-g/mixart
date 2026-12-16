begin;
\ir identity.sql
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
  ticket uuid:='20000000-0000-4000-8000-000000000001'; stamp timestamptz:=clock_timestamp(); entry uuid;
begin
  if mixart_private.reserve_refund(k,3,ticket,300,'cash','fixture_a') then raise exception 'replayed permission'; end if;
  entry:=mixart_private.record_money(k,4,ticket,'refund',300,'cash',stamp,true,'fixture_a');
  if entry is distinct from mixart_private.record_money(k,4,ticket,'refund',300,'cash',stamp,true,'fixture_a')
    then raise exception 'replayed ledger entry'; end if;
end $$;
commit;
