-- Run with psql -X -v ON_ERROR_STOP=1. No extension required.
begin;
\ir fixtures.sql
set local search_path = mixart_private, pg_catalog;

-- Assertions use explicit exceptions, even when plpgsql.check_asserts is disabled.
do $$
declare r text; t regclass; f regprocedure;
begin
  foreach r in array array['anon','authenticated','service_role'] loop
    if has_schema_privilege(r,'mixart_private','usage') then raise exception 'schema exposed %',r; end if;
    for t in select oid from pg_class where relnamespace='mixart_private'::regnamespace and relkind='r' loop
      if has_table_privilege(r,t,'select,insert,update,delete') then raise exception 'table exposed %',t; end if;
    end loop;
    for f in select oid from pg_proc where pronamespace='mixart_private'::regnamespace loop
      if has_function_privilege(r,f,'execute') then raise exception 'RPC exposed %',f; end if;
    end loop;
  end loop;
  if (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
      and relkind='r' and relrowsecurity and relforcerowsecurity)<>17 then raise exception 'RLS'; end if;
  if not exists(select from storage.buckets where id='mixart-documents' and not public)
     or not exists(select from pg_policies where schemaname='storage' and tablename='objects'
       and policyname='mixart_no_browser_objects' and permissive='RESTRICTIVE') then
    raise exception 'storage privileges'; end if;
  if exists(select from orders where channel='walk_in' and pickup_code not like 'W-%') then
    raise exception 'anonymous pickup'; end if;
  begin
    delete from order_contacts;
    raise exception 'online contact deleted';
  exception when check_violation then null; end;
  begin
    update orders set version=version+1,pickup_code=(select pickup_code from orders where id::text like '%1')
      where id::text like '%2';
    raise exception 'duplicate pickup';
  exception when unique_violation then null; end;
  begin
    update orders set version=version+1,current_quote_id=(select current_quote_id from orders where id::text like '%1')
      where id::text like '%6';
    raise exception 'foreign quote';
  exception when foreign_key_violation or check_violation then null; end;
  begin
    update quotes set total_kzt=1;
    raise exception 'mutable quote';
  exception when check_violation then null; end;
  begin
    update quote_items set qty=2;
    raise exception 'mutable items';
  exception when check_violation then null; end;
  update services set price_kzt=999,version=2;
  if exists(select from quote_items where unit_price_kzt<>500 or subtotal_kzt<>500) then
    raise exception 'historical price changed'; end if;
end $$;

set local role anon;
do $$begin
  begin perform 1 from mixart_private.orders; raise exception 'guest read';
  exception when insufficient_privilege then null; end;
end $$;
reset role;
set local role authenticated;
do $$begin
  begin perform 1 from mixart_private.order_contacts; raise exception 'auth read';
  exception when insufficient_privilege then null; end;
  begin perform mixart_private.check_admin(); raise exception 'auth RPC';
  exception when insufficient_privilege then null; end;
end $$;
reset role;

set local role mixart_backend;
do $$
declare
  k uuid:='10000000-0000-4000-8000-000000000001';
  b uuid:='10000000-0000-4000-8000-000000000002';
  c uuid:='10000000-0000-4000-8000-000000000003';
  d uuid:='10000000-0000-4000-8000-000000000004';
  e uuid:='10000000-0000-4000-8000-000000000005';
  g uuid:='10000000-0000-4000-8000-000000000007';
  cmd uuid:=gen_random_uuid(); x uuid; ts timestamptz:=clock_timestamp();
begin
  for n in 3..4 loop
    perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-00000000000'||n,true);
    begin
      perform record_money(k,2,cmd,'payment',300,'cash',ts,true);
      raise exception 'inactive or nonstaff access';
    exception when insufficient_privilege then null; end;
  end loop;
  perform set_config('request.jwt.claim.sub','00000000-0000-4000-8000-000000000001',true);
  begin perform check_admin(); raise exception 'operator is admin';
  exception when insufficient_privilege then null; end;
  begin perform 1 from orders; raise exception 'backend direct read';
  exception when insufficient_privilege then null; end;
  begin perform process_deadline(k); raise exception 'scheduler impersonation';
  exception when insufficient_privilege then null; end;
  if document_key(g,g) is null or document_key(k,g) is not null then raise exception 'file binding'; end if;
  begin perform replace_access(g,g,sha256(uuid_send(gen_random_uuid())),now()+interval '2 hours',false);
    raise exception 'unverified rotation';
  exception when insufficient_privilege then null; end;
  perform replace_access(g,g,sha256(uuid_send(gen_random_uuid())),now()+interval '2 hours',true);
  begin perform replace_access(g,g,sha256(uuid_send(gen_random_uuid())),now()+interval '2 hours',true);
    raise exception 'stale rotation';
  exception when serialization_failure then null; end;

  x:=record_money(k,2,cmd,'payment',300,'cash',ts,true);
  if x<>record_money(k,2,cmd,'payment',300,'cash',ts,true) then raise exception 'replay'; end if;
  begin perform record_money(k,2,cmd,'payment',301,'cash',ts,true); raise exception 'changed replay';
  exception when unique_violation then null; end;
  begin perform move_order(k,3,'in_progress'); raise exception 'partial payment';
  exception when check_violation then null; end;
  begin perform record_money(k,3,gen_random_uuid(),'payment',201,'cash',ts,true); raise exception 'overpayment';
  exception when check_violation then null; end;
  begin perform record_money(k,2,gen_random_uuid(),'payment',200,'cash',ts,true); raise exception 'stale version';
  exception when serialization_failure then null; end;
  perform record_money(k,3,gen_random_uuid(),'payment',200,'cash',ts,true);
  begin perform move_order(k,4,'issued','confirmed'); raise exception 'skip production';
  exception when check_violation then null; end;
  perform move_order(k,4,'in_progress');
  perform move_order(k,5,'ready');
  perform move_order(k,6,'issued','confirmed');

  perform record_money(b,2,gen_random_uuid(),'payment',500,'cash',ts,true);
  perform move_order(b,3,'cancelled','customer_request',b);
  if move_order(b,3,'cancelled','customer_request',b)<>4 then raise exception 'status replay'; end if;
  begin perform record_money(b,4,gen_random_uuid(),'refund',100,'cash',ts,false,'return');
    raise exception 'unconfirmed refund';
  exception when check_violation then null; end;
  begin perform record_money(b,4,gen_random_uuid(),'refund',100,'cash',ts,true,' ');
    raise exception 'missing reason';
  exception when check_violation then null; end;
  cmd:=gen_random_uuid();
  perform reserve_refund(b,4,cmd,100,'cash','return');
  ts:=clock_timestamp();
  x:=record_money(b,5,cmd,'refund',100,'cash',ts,true,'return','test-ref');
  if x<>record_money(b,5,cmd,'refund',100,'cash',ts,true,'return','test-ref') then
    raise exception 'refund replay'; end if;
  begin
    cmd:=gen_random_uuid();
    perform reserve_refund(b,6,cmd,100,'cash','return');
    perform record_money(b,7,cmd,'refund',100,'cash',clock_timestamp(),true,'return','test-ref');
    raise exception 'duplicate external reference';
  exception when unique_violation then null; end;
  begin perform reserve_refund(b,6,gen_random_uuid(),401,'cash','return');
    raise exception 'excess refund';
  exception when check_violation then null; end;
  cmd:=gen_random_uuid();
  perform reserve_refund(b,6,cmd,400,'cash','return');
  perform record_money(b,7,cmd,'refund',400,'cash',clock_timestamp(),true,'return');
  perform issue_invoice(c,2,now()-interval '2 days');
  perform issue_invoice(d,2,now()-interval '2 days');
  perform issue_invoice(e,2,now()-interval '2 days');
  perform record_money(e,3,gen_random_uuid(),'payment',1,'cash',ts,true);
end $$;
reset role;
set local role mixart_scheduler;
do $$begin
  if not mixart_private.process_deadline('10000000-0000-4000-8000-000000000003') then raise exception 'expiry'; end if;
  if mixart_private.process_deadline('10000000-0000-4000-8000-000000000003') then raise exception 'repeated expiry'; end if;
  if not mixart_private.process_deadline('10000000-0000-4000-8000-000000000004') then raise exception 'manual review'; end if;
  if mixart_private.process_deadline('10000000-0000-4000-8000-000000000005')
    or mixart_private.process_deadline('10000000-0000-4000-8000-000000000006') then raise exception 'unsafe expiry'; end if;
end $$;
reset role;
set local role mixart_backend;
select record_money('10000000-0000-4000-8000-000000000003',4,gen_random_uuid(),'payment',500,'kaspi',now(),true);
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000002';
select check_admin();
reset role;
do $$begin
  if not exists(select from orders where id::text like '%3' and status='cancelled'
     and review_required and review_reason='late_payment') then raise exception 'late receipt'; end if;
  if not exists(select from orders where id::text like '%4' and status='accepted'
     and review_required) then raise exception 'on-site cancellation'; end if;
  if (select count(*) from payments where event='refund')<>2 or
     net_paid('10000000-0000-4000-8000-000000000002')<>0 then raise exception 'refund total'; end if;
  if (select count(*) from order_access where revoked_at is null)<>1 or
     exists(select from order_access where id=order_id and revoked_at is null) then raise exception 'rotation'; end if;
  begin delete from payments; raise exception 'deleted payments';
  exception when check_violation then null; end;
  begin update payments set amount_kzt=42; raise exception 'edited payments';
  exception when check_violation then null; end;
  begin delete from order_events; raise exception 'deleted events';
  exception when check_violation then null; end;
end $$;
set local role mixart_backend;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
do $$begin
  begin perform reconcile_late('10000000-0000-4000-8000-000000000003',5,'checked');
    raise exception 'operator reconciled late payment';
  exception when insufficient_privilege then null; end;
end $$;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000002';
select reconcile_late('10000000-0000-4000-8000-000000000003',5,'checked');
reset role;
do $$begin
  if not exists(select from orders where id::text like '%3' and status='cancelled'
      and review_reason='retention_review') then raise exception 'order reopened'; end if;
  begin update order_files set scan_state='failed'; raise exception 'bad manifest';
  exception when check_violation then null; end;
  begin update order_files set order_id=null; raise exception 'file detached';
  exception when check_violation then null; end;
  begin update order_contacts set normalized_phone='+70000000001'; raise exception 'changed recovery phone';
  exception when check_violation then null; end;
  begin update orders set version=version+1,status='accepted',cancelled_at=null where id::text like '%3';
    raise exception 'cancelled order reopened';
  exception when check_violation then null; end;
end $$;
-- A missing original contact cannot be replaced by an assertion from staff.
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000005';
begin
  begin perform replace_access(k,k,sha256(uuid_send(gen_random_uuid())),now()+interval '1 hour',true);
    raise exception 'anonymous recovery';
  exception when insufficient_privilege then null; end;
  perform reserve_refund(k,4,k,1,'cash','full');
  perform record_money(k,5,k,'refund',1,'cash',clock_timestamp(),true,'full');
end $$;
reset role;
set local role mixart_scheduler;
do $$begin
  if mixart_private.process_deadline('10000000-0000-4000-8000-000000000005') then
    raise exception 'refunded order auto-cancelled'; end if;
end $$;
reset role;
set local role mixart_backend;
select move_order('10000000-0000-4000-8000-000000000007',3,'cancelled','fixture');
reset role;
do $$begin
  if not exists(select from cleanup_jobs where state='pending'
     and (due_at at time zone 'Asia/Almaty')::time='18:30') then raise exception 'missing cleanup'; end if;
end $$;
set local role mixart_backend;
select record_money('10000000-0000-4000-8000-000000000007',4,gen_random_uuid(),
  'payment',500,'cash',clock_timestamp(),true);
reset role;
do $$begin
  if not exists(select from cleanup_jobs where state='blocked') then raise exception 'cleanup not blocked'; end if;
end $$;
update order_files set deletion_state='queued';
set local role mixart_backend;
do $$begin
  if document_key('10000000-0000-4000-8000-000000000007','10000000-0000-4000-8000-000000000007')
    is not null then raise exception 'quarantine bypass'; end if;
end $$;
reset role;
rollback;
