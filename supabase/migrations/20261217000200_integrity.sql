begin;
set local search_path = mixart_private, pg_catalog;

create function immutable_history() returns trigger
language plpgsql set search_path = pg_catalog as $$
begin
  raise exception 'immutable history: %', tg_table_name using errcode='23514';
end $$;

do $$
declare t text;
begin
  foreach t in array array['payments','order_events','admin_events','settings','command_receipts','quote_items']
  loop
    execute format('create trigger preserve_history before update or delete on %I
      for each row execute function immutable_history()', t);
  end loop;
end $$;

create function quote_guard() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare last_version integer;
begin
  if tg_op='DELETE' then raise exception 'cannot delete quote'; end if;
  perform 1 from orders where id=new.order_id for update;
  if tg_op='INSERT' then
    select coalesce(max(version),0) into last_version from quotes where order_id=new.order_id;
    if new.version<>last_version+1 or new.state<>'proposed' or new.accepted_by is not null then
      raise exception 'invalid quote version or initial state' using errcode='23514';
    end if;
  elsif (to_jsonb(new)-array['state','accepted_at','acceptance_channel','accepted_by'])
     <> (to_jsonb(old)-array['state','accepted_at','acceptance_channel','accepted_by'])
     or not ((old.state='proposed' and new.state='accepted' and new.kind='final')
       or (old.state in ('proposed','accepted') and new.state='superseded'
         and row(new.accepted_at,new.acceptance_channel,new.accepted_by)
           is not distinct from row(old.accepted_at,old.acceptance_channel,old.accepted_by))) then
    raise exception 'immutable quote or invalid transition' using errcode='23514';
  end if;
  return new;
end $$;
create trigger quote_guard before insert or update or delete on quotes
  for each row execute function quote_guard();

create function snapshot_item() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare s services; online_order boolean;
begin
  select channel='online' into strict online_order from orders where id=new.order_id for update;
  perform 1 from quotes where id=new.quote_id and order_id=new.order_id and state='proposed' for update;
  if not found then raise exception 'quote not open' using errcode='23514'; end if;
  select * into strict s from services where id=new.service_id for share;
  if not s.active or (online_order and not s.online) or new.service_version<>s.version then
    raise exception 'service unavailable or stale' using errcode='23514';
  end if;
  new.name_ru:=s.name_ru; new.name_kk:=s.name_kk; new.unit:=s.unit;
  new.stable_code:=s.stable_code; new.pricing_mode:=s.pricing_mode; new.format:=s.format;
  if s.pricing_mode='manual_from' then
    if new.unit_price_kzt<s.price_kzt then raise exception 'below minimum' using errcode='23514'; end if;
    new.options:=new.options || jsonb_build_object('minimum_kzt',s.price_kzt);
  else
    new.unit_price_kzt:=s.price_kzt;
  end if;
  if new.sides=2 and coalesce((s.capabilities->>'duplex')::boolean,false) is false then
    raise exception 'unsupported duplex' using errcode='23514';
  end if;
  if new.page_range is not null and (upper_inf(range_merge(new.page_range)) or
    (select sum(upper(r)::bigint-lower(r)) from unnest(new.page_range) r) is distinct from new.page_count::bigint) then
    raise exception 'invalid page count' using errcode='23514';
  end if;
  if (online_order and s.pricing_mode in ('side','special_sheet','photo_set') and new.file_id is null)
     or (new.file_id is not null and not exists (
       select from order_files f join upload_sessions u on u.id=f.session_id
       where f.id=new.file_id and f.order_id=new.order_id and f.scan_state='clean'
         and f.deletion_state='retained' and u.state='consumed')) then
    raise exception 'document unavailable' using errcode='23514';
  end if;
  return new;
end $$;
create trigger snapshot_item before insert on quote_items for each row execute function snapshot_item();

-- Validate the final aggregate, including circular references, at transaction end.
create function validate_order() returns trigger
language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare k uuid; o orders; c order_contacts;
begin
  if tg_table_name='orders' then k:=new.id;
  elsif tg_op='DELETE' then k:=old.order_id;
  else k:=new.order_id; end if;
  select * into strict o from orders where id=k;
  select * into c from order_contacts where order_id=k;
  if o.anonymized_at is null and (
    (o.channel<>'walk_in' and (c.name is null or c.normalized_phone is null))
    or (o.channel='online' and (c.consent_at is null or btrim(c.consent_version)='' or btrim(c.consent_channel)=''))
    or (c.normalized_phone is null and o.pickup_code not like 'W-%')
    or (c.normalized_phone is not null and left(o.pickup_code,4)<>right(c.normalized_phone,4))) then
    raise exception 'invalid contact or pickup code' using errcode='23514';
  end if;
  if not exists (select from quotes where order_id=k and id=o.current_quote_id and state<>'superseded')
     or o.accepted_quote_id is distinct from (select id from quotes where order_id=k and state='accepted')
     or exists (select from quotes where order_id=k and state='proposed' and id<>o.current_quote_id)
     or (o.status='awaiting_approval' and not exists (select from quotes where id=o.current_quote_id
         and kind='final' and state='proposed'))
     or exists (select from quotes q where q.order_id=k and q.total_kzt is distinct from
         (select sum(i.subtotal_kzt) from quote_items i where i.quote_id=q.id)) then
    raise exception 'inconsistent quote, total or acceptance' using errcode='23514';
  end if;
  return null;
end $$;
do $$
declare t text;
begin
  foreach t in array array['orders','quotes','quote_items','order_contacts']
  loop
    execute format('create constraint trigger validate_order after insert or update or delete on %I
      deferrable initially deferred for each row execute function validate_order()',t);
  end loop;
end $$;

create function staff_actor(admin_only boolean default false) returns uuid
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare actor uuid;
begin
  select id into actor from staff where user_id=auth.uid() and active
    and (not admin_only or role='business_admin') for share;
  if actor is null then raise exception 'active staff required' using errcode='42501'; end if;
  return actor;
end $$;

create function net_paid(k uuid) returns numeric
language sql stable set search_path = pg_catalog, mixart_private, pg_temp as $$
  select coalesce(sum(case event when 'payment' then amount_kzt else -amount_kzt end),0)
  from payments where order_id=k
$$;

create function check_payment() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare o orders; balance numeric; total bigint;
begin
  if new.recorded_by is distinct from staff_actor() then
    raise exception 'invalid staff attribution' using errcode='42501';
  end if;
  select * into strict o from orders where id=new.order_id for update;
  balance:=net_paid(o.id);
  select total_kzt into total from quotes where id=o.accepted_quote_id and state='accepted';
  new.recorded_at:=clock_timestamp();
  new.late:=(o.status='cancelled');
  if new.quote_id is distinct from o.accepted_quote_id or new.occurred_at<o.created_at then
    raise exception 'invalid operation context' using errcode='23514';
  end if;
  if new.event='refund' then
    if o.refund_reservation_id is distinct from new.idempotency_key or not exists (
      select from order_events e where e.order_id=o.id and e.id=o.refund_reservation_id
      and e.event_type='refund_reserved' and e.reason_code=new.reason_code
      and (e.detail->>'amount')::bigint=new.amount_kzt and e.detail->>'method'=new.method
      and new.occurred_at>=e.created_at) then
      raise exception 'matching payout reservation required' using errcode='23514';
    end if;
    if new.amount_kzt>balance or new.invoice_id is not null then
      raise exception 'refund exceeds balance or refers to invoice' using errcode='23514';
    end if;
  elsif not new.late and ((o.status<>'accepted' and not
        (o.status in ('in_progress','ready') and o.refund_hold))
      or o.review_required or o.refund_reservation_id is not null or total is null
      or new.amount_kzt+balance>total) then
    raise exception 'payment not permitted' using errcode='23514';
  end if;
  if new.invoice_id is not null and not exists
    (select from invoices where id=new.invoice_id and voided_at is null) then
    raise exception 'invalid invoice' using errcode='23514';
  end if;
  return new;
end $$;
create trigger check_payment before insert on payments for each row execute function check_payment();

create function invoice_guard() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare o orders;
begin
  if tg_op='DELETE' then raise exception 'invoice history protected'; end if;
  if tg_op='UPDATE' then
    if old.voided_at is not null or new.voided_at is null or nullif(btrim(new.void_reason),'') is null or
       (to_jsonb(old)-array['voided_at','voided_by','void_reason'])<>
       (to_jsonb(new)-array['voided_at','voided_by','void_reason']) then
      raise exception 'invoice immutable' using errcode='23514';
    end if;
  else
    select * into strict o from orders where id=new.order_id for update;
    if o.refund_reservation_id is not null or new.issued_by<>staff_actor() or o.status<>'accepted' or o.review_required
       or new.quote_id<>o.current_quote_id or new.voided_at is not null
       or new.amount_kzt is distinct from
         (select total_kzt-net_paid(o.id) from quotes where id=o.current_quote_id and state='accepted') then
      raise exception 'invalid invoice' using errcode='23514';
    end if;
  end if;
  return new;
end $$;
create trigger invoice_guard before insert or update or delete on invoices for each row execute function invoice_guard();

create function order_guard() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
begin
  if tg_op='INSERT' then
    if new.status<>'new' or new.version<>1 then raise exception 'invalid initial state' using errcode='23514'; end if;
    if new.pickup_code is null and new.channel='walk_in' then
      new.pickup_code:='W-'||upper(left(replace(gen_random_uuid()::text,'-',''),10));
    end if;
    return new;
  end if;
  if new.version<>old.version+1 or row(new.id,new.channel,new.created_at,new.board_code)
     is distinct from row(old.id,old.channel,old.created_at,old.board_code) then
    raise exception 'invalid order version or identity' using errcode='23514';
  end if;
  if (old.current_quote_id,old.accepted_quote_id) is distinct from
     (new.current_quote_id,new.accepted_quote_id) then
    if old.refund_reservation_id is not null or exists (
      select from invoices where order_id=new.id and voided_at is null) then
      raise exception 'resolve payout and close prior invoice first' using errcode='23514';
    end if;
    if old.refund_hold and new.accepted_quote_id is distinct from old.accepted_quote_id
       and exists(select from quotes where id=new.accepted_quote_id and order_id=new.id
                  and state='accepted' and total_kzt=net_paid(new.id)) then
      new.refund_hold:=false;
    end if;
  end if;
  if old.status=new.status then return new; end if;
  if old.refund_reservation_id is not null or new.refund_reservation_id is not null then
    raise exception 'refund unresolved' using errcode='23514';
  end if;
  if new.status='in_progress' and
     (coalesce(new.scheduled_print_at,new.confirmed_pickup_at,new.requested_pickup_at)
       at time zone 'Asia/Almaty')::date > (clock_timestamp() at time zone 'Asia/Almaty')::date then
    raise exception 'before scheduled print day' using errcode='23514';
  end if;
  if not (case old.status
    when 'new' then new.status in ('needs_clarification','awaiting_approval','accepted','cancelled')
    when 'needs_clarification' then new.status in ('awaiting_approval','cancelled')
    when 'awaiting_approval' then new.status in ('needs_clarification','accepted','cancelled')
    when 'accepted' then new.status in ('needs_clarification','awaiting_approval','in_progress','cancelled')
    when 'in_progress' then new.status in ('ready','cancelled')
    when 'ready' then new.status in ('issued','cancelled')
    else false end) then
    raise exception 'invalid status transition' using errcode='23514';
  end if;
  if new.status in ('in_progress','ready','issued') and (new.review_required or new.refund_hold or new.late_pending or not exists
    (select from quotes where id=new.current_quote_id and order_id=new.id and state='accepted'
      and kind='final' and total_kzt=net_paid(new.id))) then
    raise exception 'current approved quote and full payment required' using errcode='23514';
  end if;
  if new.status='in_progress' and exists
    (select from quote_items i join order_files f on f.id=i.file_id where i.quote_id=new.current_quote_id
      and (f.scan_state<>'clean' or f.deletion_state<>'retained')) then
    raise exception 'file unavailable' using errcode='23514';
  end if;
  if new.status='ready' then
    new.ready_at:=clock_timestamp(); new.review_at:=new.ready_at+interval '168 hours';
  elsif new.status='issued' then
    new.issued_at:=clock_timestamp(); new.review_at:=null;
  elsif new.status='cancelled' then
    new.cancelled_at:=clock_timestamp();
    new.refund_hold:=false;
    if old.review_reason='on_site_review' and not exists(select from payments where order_id=new.id) then
      new.review_required:=false; new.review_reason:=null; new.review_at:=null;
    end if;
    if (not new.review_required or new.review_reason in ('uncollected','on_site_review'))
       and exists(select from payments where order_id=new.id) then
      new.review_required:=true; new.review_reason:='cancelled_with_money'; new.review_at:=new.cancelled_at;
    end if;
  end if;
  return new;
end $$;
create trigger order_guard before insert or update on orders for each row execute function order_guard();

-- Check the complete manifest after a session and its files have been bound.
-- Check the complete manifest after a session and its files have been bound.
create function validate_manifest() returns trigger
language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare u upload_sessions; k uuid;
begin
  if tg_table_name='upload_sessions' then k:=new.id;
  elsif tg_op='DELETE' then k:=old.session_id;
  else k:=new.session_id; end if;
  select * into strict u from upload_sessions where id=k;
  if u.state='consumed' and not (
    select count(*)=u.expected_count and max(slot)=u.expected_count
      and sum(declared_bytes)=u.expected_bytes
      and bool_and(order_id is not distinct from u.order_id and
        (scan_state='clean' or deletion_state='deleted'))
    from order_files where session_id=k
  ) then raise exception 'invalid consumed manifest' using errcode='23514'; end if;
  return null;
end $$;
create constraint trigger session_manifest after insert or update on upload_sessions
  deferrable initially deferred for each row execute function validate_manifest();
create constraint trigger file_manifest after insert or update or delete on order_files
  deferrable initially deferred for each row execute function validate_manifest();

create function protect_binding() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
begin
  if tg_table_name='order_files' then
    if row(new.session_id,new.object_key,new.slot) is distinct from row(old.session_id,old.object_key,old.slot)
       or (old.order_id is not null and new.order_id is distinct from old.order_id)
       or (old.deleted_at is not null and new.deleted_at is distinct from old.deleted_at) then
      raise exception 'immutable file binding' using errcode='23514';
    end if;
  elsif tg_table_name='order_contacts' then
    if new.order_id<>old.order_id or new.normalized_phone is distinct from old.normalized_phone then
      raise exception 'immutable original contact' using errcode='23514';
    end if;
  elsif old.state='consumed' then
    raise exception 'session already consumed' using errcode='23514';
  end if;
  return new;
end $$;
create trigger keep_file before update on order_files for each row execute function protect_binding();
create trigger keep_contact before update on order_contacts for each row execute function protect_binding();
create trigger keep_session before update on upload_sessions for each row execute function protect_binding();

-- Enqueue only. The future Storage worker must lock and recheck the order before deletion.
create function plan_cleanup() returns trigger
language plpgsql set search_path = pg_catalog, mixart_private, pg_temp as $$
declare stamp timestamp; due timestamptz;
begin
  if new.status not in ('issued','cancelled') then return new; end if;
  if new.review_required or new.cleanup_hold_until is not null or new.late_pending
     or new.refund_reservation_id is not null or new.refund_hold
     or (new.status='cancelled' and net_paid(new.id)<>0) then
    update cleanup_jobs j set state='blocked'
      from order_files f where f.id=j.file_id and f.order_id=new.id
      and j.state in ('pending','retry');
  elsif old.status<>new.status or old.review_required or old.refund_reservation_id is not null
        or old.cleanup_hold_until is not null then
    stamp:=clock_timestamp() at time zone 'Asia/Almaty';
    due:=(stamp::date + time '18:30' + case when stamp::time>time '18:30'
             then interval '1 day' else interval '0' end) at time zone 'Asia/Almaty';
    insert into cleanup_jobs(file_id,due_at)
      select id,due from order_files where order_id=new.id and deletion_state in ('retained','queued','failed')
      on conflict(file_id) do update set state='pending',due_at=excluded.due_at
        where cleanup_jobs.state='blocked';
  end if;
  return new;
end $$;
create trigger plan_cleanup after update on orders for each row execute function plan_cleanup();

revoke execute on all functions in schema mixart_private from public,anon,authenticated,service_role;
commit;
