begin;
set local search_path = mixart_private, pg_catalog;

-- No member by default except the migration owner. Never grant these roles to API users.
create role mixart_backend nologin noinherit nobypassrls;
create role mixart_scheduler nologin noinherit nobypassrls;
create role mixart_executor nologin noinherit nobypassrls;
create role mixart_validator nologin noinherit nobypassrls;
grant mixart_executor, mixart_validator to current_user;
grant usage on schema mixart_private to mixart_backend,mixart_scheduler,mixart_executor,mixart_validator;
grant usage on schema auth to mixart_executor;
grant execute on function auth.uid() to mixart_executor;

-- Deferred validation runs after the calling SECURITY DEFINER context has ended.
grant select on orders,order_contacts,quotes,quote_items,upload_sessions,order_files to mixart_validator;
do $$
declare t text;
begin
  foreach t in array array['orders','order_contacts','quotes','quote_items','upload_sessions','order_files']
  loop
    execute format('create policy validate_only on %I for select to mixart_validator
      using (pg_trigger_depth()>0)',t);
  end loop;
end $$;
grant create on schema mixart_private to mixart_validator;
alter function validate_manifest() owner to mixart_validator;
alter function validate_order() owner to mixart_validator;
revoke create on schema mixart_private from mixart_validator;

grant select on command_receipts,staff,orders,quotes,quote_items,payments,invoices,order_files,order_access to mixart_executor;
grant select(id,state) on upload_sessions to mixart_executor;
create policy bound_session on upload_sessions for select to mixart_executor
  using (order_id=nullif(current_setting('mixart.target',true),'')::uuid);
grant select(order_id,normalized_phone) on order_contacts to mixart_executor;
grant select,insert on cleanup_jobs to mixart_executor;
grant update(state,due_at) on cleanup_jobs to mixart_executor;
create policy cleanup_target on cleanup_jobs to mixart_executor
  using (exists (select from order_files f where f.id=file_id))
  with check (exists (select from order_files f where f.id=file_id));
-- SELECT FOR SHARE requires an UPDATE grant. WITH CHECK (false) rejects every change.
grant update(version) on staff to mixart_executor;
grant update(status,version,ready_at,issued_at,cancelled_at,review_at,review_required,review_reason,
  payment_due_at) on orders to mixart_executor;
grant update(voided_at,voided_by,void_reason) on invoices to mixart_executor;
grant update(revoked_at) on order_access to mixart_executor;
grant insert on command_receipts,payments,invoices,order_events,order_access to mixart_executor;
grant execute on function staff_actor(boolean),net_paid(uuid) to mixart_executor;
create policy own_staff on staff for select to mixart_executor using (user_id=auth.uid());
create policy lock_staff on staff for update to mixart_executor using (user_id=auth.uid()) with check (false);

-- Only the private functions below set the target. A caller has no direct table grants.
do $$
declare t text; col text;
begin
  foreach t in array array['orders','quotes','quote_items','payments','invoices','order_files',
                           'order_contacts','order_access','order_events','command_receipts']
  loop
    col:=case when t='orders' then 'id' else 'order_id' end;
    execute format($policy$create policy target_only on %I to mixart_executor
      using (%I=nullif(current_setting('mixart.target',true),'')::uuid)
      with check (%I=nullif(current_setting('mixart.target',true),'')::uuid)$policy$,t,col,col);
  end loop;
end $$;

-- Only server connections that have verified the Auth session may assume mixart_backend.
-- Each invocation binds the order independently, including on pooled connections.
create function record_money(
  k uuid, expected bigint, command_id uuid, operation text, amount bigint,
  via text, happened timestamptz, confirmed boolean, reason text default null,
  reference text default null, bill uuid default null
) returns uuid language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders; p payments; result uuid;
begin
  a:=staff_actor();
  if confirmed is not true or operation is null or operation not in ('payment','refund') then
    raise exception 'confirmed transaction required' using errcode='23514';
  end if;
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  select * into p from payments where order_id=k and idempotency_key=command_id;
  if found then
    if row(p.recorded_by,p.event,p.amount_kzt,p.method,p.occurred_at,p.reason_code,p.external_ref,p.invoice_id)
       is distinct from row(a,operation,amount,via,happened,reason,reference,bill) then
      raise exception 'command conflict' using errcode='23505';
    end if;
    return p.id;
  end if;
  if o.version is distinct from expected then raise exception 'stale order' using errcode='40001'; end if;
  insert into payments(order_id,quote_id,invoice_id,event,amount_kzt,method,recorded_by,
                       occurred_at,reason_code,external_ref,idempotency_key)
  values(k,o.accepted_quote_id,bill,operation,amount,via,a,happened,reason,reference,command_id)
  returning id into result;
  if o.status='cancelled' and operation='payment' then
    update orders set version=version+1,review_required=true,review_reason='late_payment',
      review_at=clock_timestamp() where id=k;
  else
    update orders set version=version+1 where id=k;
  end if;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,payment_id,quote_id)
    values(k,expected+1,'staff',a,operation,result,o.accepted_quote_id);
  return result;
end $$;

create function issue_invoice(k uuid, expected bigint, deadline timestamptz)
returns uuid language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders; result uuid;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if expected is distinct from o.version or deadline is null or not isfinite(deadline) then
    raise exception 'invalid invoice request' using errcode='23514';
  end if;
  insert into invoices(order_id,quote_id,amount_kzt,issued_by,due_at)
    select k,id,total_kzt-net_paid(k),a,deadline from quotes where id=o.current_quote_id
    returning id into strict result;
  update orders set version=version+1,payment_due_at=deadline where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,quote_id)
    values(k,expected+1,'staff',a,'invoice',o.current_quote_id);
  return result;
end $$;

create function move_order(k uuid, expected bigint, destination text, reason text default null,
                           command_id uuid default null)
returns bigint language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders; cached command_receipts; signature bytea;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if command_id is not null then
    signature:=sha256(convert_to(jsonb_build_array(k,expected,destination,reason)::text,'UTF8'));
    select * into cached from command_receipts where order_id=k and operation='move'
        and scope_hash=sha256(uuid_send(a)) and idempotency_key=command_id;
    if found then
      if signature<>cached.request_hash then raise exception 'command conflict' using errcode='23505'; end if;
      return cached.result_version;
    end if;
  end if;
  if o.version is distinct from expected then raise exception 'stale order' using errcode='40001'; end if;
  -- Quote approval must use a dedicated workflow, never an arbitrary PATCH.
  if destination is null or destination not in ('in_progress','ready','issued','cancelled','needs_clarification')
    or destination=o.status or (destination in ('cancelled','needs_clarification','issued')
      and nullif(btrim(reason),'') is null) then
    raise exception 'unsupported transition or missing reason' using errcode='23514';
  end if;
  update orders set status=destination,version=version+1 where id=k;
  if destination='cancelled' then
    update invoices set voided_at=clock_timestamp(),voided_by=a,void_reason='cancelled'
      where order_id=k and voided_at is null;
  end if;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,from_status,to_status,reason_code)
    values(k,expected+1,'staff',a,'transition',o.status,destination,reason);
  if command_id is not null then
    insert into command_receipts(scope_hash,operation,idempotency_key,request_hash,order_id,result_version)
      values(sha256(uuid_send(a)),'move',command_id,signature,k,expected+1);
  end if;
  return expected+1;
end $$;

create function process_deadline(k uuid) returns boolean
language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare o orders; local_time timestamp; action text;
begin
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  local_time:=clock_timestamp() at time zone 'Asia/Almaty';
  if o.review_required or o.cleanup_hold_until is not null then return false; end if;
  if o.status='ready' and o.review_at<=clock_timestamp() then
    action:='uncollected';
  elsif o.status='accepted' and o.payment_due_at is not null and o.payment_due_at<=clock_timestamp()
      and not exists(select from payments where order_id=k) then
    if o.preferred_method is distinct from 'kaspi' then
      action:='on_site_review';
    elsif local_time::date < (o.payment_due_at at time zone 'Asia/Almaty')::date
         or local_time < ((o.payment_due_at at time zone 'Asia/Almaty')::date + time '18:30')
         or not exists (select from invoices where order_id=k and quote_id=o.accepted_quote_id
           and voided_at is null and due_at<=clock_timestamp()) then
      return false;
    else
      action:='expired';
    end if;
  else return false;
  end if;
  if action='expired' then
    update orders set status='cancelled',version=version+1 where id=k;
    -- The cron run itself may be a few seconds past 18:30.
    update cleanup_jobs j set due_at=clock_timestamp() from order_files f
      where j.file_id=f.id and f.order_id=k and j.state='pending';
    update invoices set voided_at=clock_timestamp(),void_reason=action where order_id=k and voided_at is null;
  else
    update orders set review_required=true,review_reason=action,version=version+1 where id=k;
  end if;
  insert into order_events(order_id,order_version,actor_type,event_type,from_status,to_status)
    values(k,o.version+1,'system',action,o.status,case when action='expired' then 'cancelled' else o.status end);
  return true;
end $$;

create function replace_access(k uuid, previous uuid, digest hash32, expiry timestamptz,
                               verified_original_contact boolean)
returns uuid language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; v bigint; result uuid;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select version into strict v from orders where id=k and anonymized_at is null for update;
  if verified_original_contact is not true or expiry<=clock_timestamp() or not isfinite(expiry)
     or not exists(select from order_contacts where order_id=k and normalized_phone is not null) then
    raise exception 'original contact verification required' using errcode='42501';
  end if;
  update order_access set revoked_at=clock_timestamp() where id=previous and order_id=k and revoked_at is null;
  if not found then raise exception 'stale access' using errcode='40001'; end if;
  insert into order_access(order_id,token_hash,expires_at,issued_by,verification_channel)
    values(k,digest,expiry,a,'original_contact') returning id into result;
  update orders set version=v+1 where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type)
    values(k,v+1,'staff',a,'access_replaced');
  return result;
end $$;

create function document_key(k uuid, file uuid) returns uuid
language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
begin
  perform staff_actor();
  perform set_config('mixart.target',k::text,true);
  return (select object_key from order_files where order_id=k and id=file
          and scan_state='clean' and deletion_state='retained'
          and exists (select from upload_sessions u where u.id=session_id and u.state='consumed'));
end $$;

-- Reconciliation acknowledges a late receipt, never reopens a cancelled order.
create function reconcile_late(k uuid, expected bigint, resolution text)
returns bigint language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders;
begin
  a:=staff_actor(true);
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if expected is distinct from o.version or o.status<>'cancelled'
    or o.review_reason is distinct from 'late_payment' or nullif(btrim(resolution),'') is null then
    raise exception 'invalid reconciliation' using errcode='23514';
  end if;
  -- Keep document retention on hold even after the financial review.
  update orders set version=version+1,review_reason='retention_review',review_at=clock_timestamp() where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,reason_code)
    values(k,expected+1,'staff',a,'late_reconciled',resolution);
  return expected+1;
end $$;

create function check_admin() returns uuid
language sql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
  select staff_actor(true)
$$;

-- Assign only the public entry points to the limited definer role.
grant create on schema mixart_private to mixart_executor;
do $$
declare f record;
begin
  for f in select oid::regprocedure as signature,proname from pg_proc
    where pronamespace='mixart_private'::regnamespace
      and proname in ('record_money','issue_invoice','move_order','process_deadline',
                      'replace_access','document_key','reconcile_late','check_admin')
  loop
    execute format('alter function %s owner to mixart_executor', f.signature);
    execute format('revoke all on function %s from public,anon,authenticated,service_role',f.signature);
    execute format('grant execute on function %s to %I',f.signature,
      case when f.proname='process_deadline' then 'mixart_scheduler' else 'mixart_backend' end);
  end loop;
end $$;
revoke create on schema mixart_private from mixart_executor;
revoke execute on all functions in schema mixart_private from public,anon,authenticated,service_role;

-- Restrictive policy blocks broad permissive policies from other buckets.
insert into storage.buckets(id,name,public,file_size_limit)
values ('mixart-documents','mixart-documents',false,50000000);
create policy mixart_no_browser_objects on storage.objects as restrictive
  for all to anon,authenticated using (bucket_id<>'mixart-documents')
  with check (bucket_id<>'mixart-documents');
commit;
