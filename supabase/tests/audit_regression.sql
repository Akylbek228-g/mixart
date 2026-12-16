-- Run only on the disposable instance. No cash or external services.
begin;
\ir fixtures.sql
set local search_path = mixart_private, pg_catalog;
set local timezone = 'Pacific/Honolulu';
update orders set scheduled_print_at=
  (((clock_timestamp() at time zone 'Asia/Almaty')::date+1)::timestamp at time zone 'Asia/Almaty'),
  version=version+1 where id::text like '%1';
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000001';
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000001';
begin
  perform record_money(k,3,gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
  begin perform move_order(k,4,'in_progress'); raise exception 'early print';
  exception when check_violation then null; end;
end $$;
reset role;
-- Fixture clock boundary only. No application grant to advance the schedule.
update orders set scheduled_print_at=
  (((clock_timestamp() at time zone 'Asia/Almaty')::date+time '23:59') at time zone 'Asia/Almaty'),
  version=version+1 where id::text like '%1';
set local role mixart_backend;
select move_order('10000000-0000-4000-8000-000000000001',5,'in_progress');
reset role;

-- Test accepted, in_progress and ready with the same refund and partial top-up.
do $$
declare k uuid; v bigint; ticket uuid; n int; target text;
begin
  for n in 1..3 loop
    k:=('10000000-0000-4000-8000-00000000000'||n)::uuid;
    if n<>1 then
      perform record_money(k,2,gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
    end if;
    if n=3 then perform move_order(k,3,'in_progress'); perform move_order(k,4,'ready'); end if;
    select version into v from orders where id=k;
    target:=case n when 1 then 'ready' when 2 then 'in_progress' else 'issued' end;
    ticket:=gen_random_uuid();
    if not reserve_refund(k,v,ticket,100,'cash','partial') then raise exception 'missing permit'; end if;
    if reserve_refund(k,v,ticket,100,'cash','partial') then raise exception 'duplicate permit'; end if;
    begin perform reserve_refund(k,v,ticket,90,'cash','partial'); raise exception 'changed replay';
    exception when unique_violation then null; end;
    begin perform reserve_refund(k,v+1,gen_random_uuid(),1,'cash','other'); raise exception 'overlap';
    exception when check_violation then null; end;
    begin perform move_order(k,v+1,target,'verified'); raise exception 'unfinished payout';
    exception when check_violation then null; end;
    begin perform record_money(k,v+1,ticket,'refund',100,'cash',clock_timestamp(),false,'partial');
      raise exception 'assumed payout';
    exception when check_violation then null; end;
    begin perform record_money(k,v+1,ticket,'refund',101,'cash',clock_timestamp(),true,'partial');
      raise exception 'changed payout';
    exception when check_violation then null; end;
    if net_paid(k)<>500 then raise exception 'reservation counted as money'; end if;
    perform record_money(k,v+1,ticket,'refund',100,'cash',clock_timestamp(),true,'partial');
    if reserve_refund(k,v,ticket,100,'cash','partial') then raise exception 'spent ticket'; end if;
    if net_paid(k)<>400 or not (select refund_hold from orders where id=k) then raise exception 'missing hold'; end if;
    perform record_money(k,v+2,gen_random_uuid(),'payment',40,'cash',clock_timestamp(),true);
    begin perform move_order(k,v+3,target,'verified'); raise exception 'continued underpaid order';
    exception when check_violation then null; end;
    perform record_money(k,v+3,gen_random_uuid(),'payment',60,'cash',clock_timestamp(),true);
    perform move_order(k,v+4,target,'verified');
  end loop;
end $$;
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000003'; ticket uuid:=gen_random_uuid();
begin
  -- issued remains issued even after a full quality refund
  perform reserve_refund(k,10,ticket,500,'cash','quality');
  perform record_money(k,11,ticket,'refund',500,'cash',clock_timestamp(),true,'quality');
end $$;
reset role;
do $$begin
  if not exists(select from orders where id::text like '%3' and status='issued'
    and not refund_hold and net_paid(id)=0) then raise exception 'issued refund'; end if;
end $$;

-- On-site no-show: only the exact reason may be cleared, no automatic charge.
set local role mixart_backend;
select issue_invoice('10000000-0000-4000-8000-000000000004',2,now()-interval '1 day');
reset role;
set local role mixart_scheduler;
select mixart_private.process_deadline('10000000-0000-4000-8000-000000000004');
reset role;
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000004';
begin
  begin perform record_money(k,4,gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
    raise exception 'unresolved review';
  exception when check_violation then null; end;
  perform resolve_on_site(k,4,'returned');
  perform record_money(k,5,gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
  perform move_order(k,6,'in_progress');
end $$;
reset role;

-- A dispute survives attempted on-site resolution.
update orders set version=version+1,review_required=true,review_reason='dispute'
  where id::text like '%6';
do $$begin
  begin perform resolve_on_site('10000000-0000-4000-8000-000000000006',2,'returned');
    raise exception 'dispute bypass';
  exception when check_violation then null; end;
end $$;

-- Invoice replacement. Synthetic quote publishing is done as fixture owner only.
set constraints all deferred;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000005'; old_bill uuid; next_bill uuid;
  new_q uuid:=gen_random_uuid(); a uuid:='00000000-0000-4000-8000-000000000001';
begin
  old_bill:=issue_invoice(k,2,clock_timestamp()+interval '1 day');
  perform record_money(k,3,gen_random_uuid(),'payment',200,'cash',clock_timestamp(),true,null,null,old_bill);
  begin perform issue_invoice(k,4,now()+interval '1 day'); raise exception 'two open invoices';
  exception when unique_violation then null; end;
  begin perform close_invoice(k,4,old_bill,' '); raise exception 'blank replacement reason';
  exception when check_violation then null; end;
  begin update orders set current_quote_id=new_q,accepted_quote_id=new_q,version=5 where id=k;
    raise exception 'stale open invoice';
  exception when check_violation then null; end;
  perform close_invoice(k,4,old_bill,'reprice');
  update quotes set state='superseded' where order_id=k;
  insert into quotes(id,order_id,version,kind,total_kzt,created_by) values(new_q,k,2,'final',1000,a);
  insert into quote_items(order_id,quote_id,line_no,service_id,service_version,qty)
    select k,new_q,1,id,version,2 from services where stable_code='TEST_ONLY';
  update quotes set state='accepted',accepted_at=now(),acceptance_channel='in_person',accepted_by=a where id=new_q;
  update orders set version=6,current_quote_id=new_q,accepted_quote_id=new_q where id=k;
  next_bill:=issue_invoice(k,6,now()+interval '1 day');
  if net_paid(k)<>200 or not exists(select from invoices where id=next_bill and amount_kzt=800)
    or not exists(select from invoices where id=old_bill and voided_by=a and void_reason='reprice') then
    raise exception 'invoice history or balance'; end if;
end $$;
set constraints all immediate;

-- Paid cancellation: no automatic release on timeout or uncertain payout.
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000007'; ticket uuid:=gen_random_uuid();
begin
  perform record_money(k,2,gen_random_uuid(),'payment',500,'cash',clock_timestamp(),true);
  perform move_order(k,3,'cancelled','cancel');
  perform reserve_refund(k,4,ticket,200,'cash','return');
  if not exists(select from pending_refund(k) p where p.amount=200 and p.order_version=5) then
    raise exception 'missing reservation for reconciliation'; end if;
  begin perform release_refund(k,5,ticket,false,'uncertain'); raise exception 'lost payout';
  exception when check_violation then null; end;
  if not release_refund(k,5,ticket,true,'not_paid') then raise exception 'release failed'; end if;
  if release_refund(k,5,ticket,true,'not_paid') then raise exception 'release replay'; end if;
  begin perform record_money(k,6,ticket,'refund',200,'cash',clock_timestamp(),true,'return');
    raise exception 'released ticket';
  exception when check_violation then null; end;
  perform reserve_refund(k,6,k,500,'cash','return');
  begin perform finish_retention(k,7,true,'done'); raise exception 'operator released retention';
  exception when insufficient_privilege then null; end;
end $$;
set local request.jwt.claim.sub='00000000-0000-4000-8000-000000000002';
do $$
declare k uuid:='10000000-0000-4000-8000-000000000007';
begin
  begin perform finish_retention(k,7,true,'done'); raise exception 'pending payout cleaned';
  exception when check_violation then null; end;
  begin perform record_money(k,7,k,'refund',500,'cash',clock_timestamp(),true,'return');
    raise exception 'other actor';
  exception when insufficient_privilege then null; end;
  perform record_money(k,7,k,'refund',500,'cash',clock_timestamp(),true,'return',null,null,true);
  if exists(select from pending_refund(k)) then raise exception 'ticket still pending'; end if;
  begin perform finish_retention(k,8,false,'unresolved'); raise exception 'automatic release';
  exception when check_violation then null; end;
end $$;
reset role;
do $$begin
  if exists(select from cleanup_jobs) then raise exception 'cleanup before decision'; end if;
end $$;
set local role mixart_backend;
select finish_retention('10000000-0000-4000-8000-000000000007',8,true,'cleared');
reset role;
do $$begin
  if not exists(select from cleanup_jobs where state='pending'
    and (due_at at time zone 'Asia/Almaty')::time='18:30') then raise exception 'missing cleanup'; end if;
end $$;
-- A subsequent late receipt re-blocks the job. On-site resolution must not clear it.
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000007';
begin
  perform record_money(k,9,gen_random_uuid(),'payment',100,'cash',clock_timestamp(),true);
  begin perform resolve_on_site(k,10,'returned'); raise exception 'late bypass';
  exception when check_violation then null; end;
  begin perform finish_retention(k,10,true,'checked'); raise exception 'unreconciled payment';
  exception when check_violation then null; end;
  perform reconcile_late(k,10,'confirmed');
  begin perform finish_retention(k,11,true,'checked'); raise exception 'nonzero net';
  exception when check_violation then null; end;
end $$;
reset role;
do $$begin
  if not exists(select from cleanup_jobs where state='blocked') then raise exception 'late cleanup not blocked'; end if;
end $$;
-- Existing blocked job: an unresolved dispute and its retention timer take precedence.
set local role mixart_backend;
do $$
declare k uuid:='10000000-0000-4000-8000-000000000007'; t uuid:=gen_random_uuid();
begin
  perform reserve_refund(k,11,t,100,'cash','late_return');
  perform record_money(k,12,t,'refund',100,'cash',clock_timestamp(),true,'late_return');
end $$;
reset role;
update orders set version=14,review_reason='dispute',cleanup_hold_reason='claim',
  cleanup_hold_until=now()+interval '1 day' where id::text like '%7';
do $$begin
  begin perform finish_retention('10000000-0000-4000-8000-000000000007',14,true,'premature');
    raise exception 'active hold ignored';
  exception when check_violation then null; end;
end $$;
update orders set version=15,cleanup_hold_until=now()-interval '1 day' where id::text like '%7';
do $$begin
  if not exists(select from cleanup_jobs where state='blocked') then raise exception 'expiry bypass'; end if;
  perform finish_retention('10000000-0000-4000-8000-000000000007',15,true,'claim_settled');
  if (select count(*) from cleanup_jobs where state='pending')<>1 then raise exception 'job not resumed'; end if;
end $$;
rollback;
