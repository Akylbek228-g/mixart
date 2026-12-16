-- MIXART 1.2.6 / PERMANENT / mixart-dev only. Verify project ref before running once.
-- Run the ENTIRE file. On error or lost response stop and check state separately.
begin;
set local search_path = pg_catalog;
-- Precondition for the reviewed empty Mixart namespace only.
set local lock_timeout='4s';
set local statement_timeout='30s';
do $pre$
begin
  if not pg_try_advisory_xact_lock(122,20261217) then raise exception 'another run'; end if;
  if current_setting('server_version_num')::int < 140000
     or to_regnamespace('mixart_private') is not null
     or exists(select from pg_roles where starts_with(rolname,'mixart_'))
     or exists(select from storage.buckets where id='mixart-documents' or name='mixart-documents')
     or exists(select from pg_policies where schemaname='storage' and tablename='objects'
               and policyname='mixart_no_browser_objects')
     or not exists(select from pg_class where oid='storage.objects'::regclass and relrowsecurity) then
    raise exception 'unexpected baseline, stop';
  end if;
  if to_regclass('supabase_migrations.schema_migrations') is not null then
    if exists(select from supabase_migrations.schema_migrations where version in
       ('20261217000100','20261217000200','20261217000300')) then
      raise exception 'CLI history collision'; end if;
  end if;
end $pre$;

-- Additional guard for the specific mixart-dev baseline supplied by its owner.
do $baseline$
begin
  if current_user <> 'postgres' or current_database() <> 'postgres'
     or current_setting('server_version_num')::int / 10000 <> 17
     or not exists(select from pg_roles where rolname=current_user and rolcreaterole and rolbypassrls)
     or not has_database_privilege(current_database(),'CREATE')
     or not has_schema_privilege('auth','USAGE')
     or not has_table_privilege('auth.users','REFERENCES')
     or to_regprocedure('auth.uid()') is null
     or not has_schema_privilege('storage','USAGE') then
    raise exception 'STOP: unexpected database, version, owner or prerequisite permissions';
  end if;
  if to_regclass('supabase_migrations.schema_migrations') is not null
     or (select count(*) from auth.users)<>1
     or exists(select from storage.buckets) or exists(select from storage.objects)
     or exists(select from pg_policies where schemaname='storage' and tablename='objects')
     or exists(select from pg_trigger where tgrelid='auth.users'::regclass and not tgisinternal)
     or exists(select from pg_class where relnamespace='public'::regnamespace and relkind in ('r','v','m','p','f'))
     or (select count(*) from pg_roles where rolname in ('anon','authenticated','authenticator','service_role')
       and not rolsuper and not rolcreaterole and rolcanlogin=(rolname='authenticator')
       and rolbypassrls=(rolname='service_role'))<>4 then
    raise exception 'STOP: mixart-dev baseline changed, repeat preflight';
  end if;
end $baseline$;

-- 20261217000100_schema.sql

-- Dedicated schema: never add it to exposed Data API schemas.
create schema mixart_private;
revoke all on schema mixart_private from public, anon, authenticated, service_role;
set local search_path = mixart_private, pg_catalog;

create domain hash32 as bytea check (octet_length(value) = 32);
create domain money_kzt as bigint check (value > 0);
create domain method as text check (value in ('kaspi','cash','card'));
create domain order_status as text check (value in
  ('new','needs_clarification','awaiting_approval','accepted','in_progress','ready','issued','cancelled'));

create table staff (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  user_id uuid not null unique references auth.users(id),
  role text not null check (role in ('operator','business_admin')),
  active boolean not null default false,
  display_name text not null check (length(trim(display_name)) between 1 and 120),
  version bigint not null default 1 check (version > 0)
);

create table services (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  version bigint not null default 1 check (version > 0),
  stable_code text not null unique check (stable_code ~ '^[A-Z][A-Z0-9_]{0,63}$'),
  category text not null, name_ru text not null, name_kk text not null,
  format text, unit text not null,
  pricing_mode text not null check (pricing_mode in
    ('side','special_sheet','unit','photo_set','photo_extra','manual_from')),
  price_kzt money_kzt not null,
  active boolean not null default false, online boolean not null default false,
  sort_order integer not null default 0,
  capabilities jsonb not null default '{}' check (jsonb_typeof(capabilities)='object'),
  check (not online or stable_code not in ('SCAN','PHOTO_10_15','PHOTO_13_18'))
);
create index services_catalog on services(active,online,category,sort_order);

create table settings (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  version bigint not null unique check (version > 0),
  effective_at timestamptz not null unique,
  timezone text not null default 'Asia/Almaty' check (timezone='Asia/Almaty'),
  weekly_hours jsonb not null check (jsonb_typeof(weekly_hours)='object'),
  exceptions jsonb not null default '{}' check (jsonb_typeof(exceptions)='object'),
  limits jsonb not null check (jsonb_typeof(limits)='object'),
  public_contacts jsonb not null default '{}' check (jsonb_typeof(public_contacts)='object'),
  intake_paused boolean not null default true,
  cleanup_time time not null default '18:30',
  changed_by uuid references staff,
  check (version=1 or changed_by is not null)
);

create table admin_events (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  actor_id uuid references staff, action text not null,
  staff_id uuid references staff, service_id uuid references services, settings_id uuid references settings,
  before_data jsonb not null default '{}', after_data jsonb not null default '{}',
  reason_code text not null check (btrim(reason_code)<>''),
  check (num_nonnulls(staff_id,service_id,settings_id)=1),
  check (actor_id is not null or action='bootstrap')
);
create index admin_history on admin_events(created_at,id);

create table orders (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  channel text not null check (channel in ('online','walk_in','whatsapp','telegram')),
  locale text not null check (locale in ('ru','kk')),
  status order_status not null default 'new',
  version bigint not null default 1 check (version > 0),
  settings_id uuid not null references settings,
  assigned_staff_id uuid references staff,
  pickup_code text check (pickup_code ~ '^([0-9]{4}( [(]([2-9]|[1-9][0-9]+)[)])?|W-[A-F0-9]{10})$'),
  board_code text not null unique default upper(left(replace(gen_random_uuid()::text,'-',''),10))
    check (board_code ~ '^[A-F0-9]{10}$'),
  current_quote_id uuid not null, accepted_quote_id uuid,
  preferred_method method,
  requested_pickup_at timestamptz, confirmed_pickup_at timestamptz, scheduled_print_at timestamptz,
  payment_due_at timestamptz, approval_due_at timestamptz,
  ready_at timestamptz, issued_at timestamptz, cancelled_at timestamptz,
  cleanup_hold_until timestamptz, cleanup_hold_reason text,
  review_required boolean not null default false, review_reason text, review_at timestamptz,
  -- One exclusive payout permission per order. The event is not a cash movement.
  refund_reservation_id uuid,
  refund_hold boolean not null default false,
  late_pending boolean not null default false,
  anonymized_at timestamptz,
  check (channel<>'online' or preferred_method is not null),
  check ((status='issued')=(issued_at is not null)),
  check ((status='cancelled')=(cancelled_at is not null)),
  check (status not in ('ready','issued') or ready_at is not null),
  check (status<>'ready' or review_at is not null),
  check (status in ('issued','cancelled') or (pickup_code is not null and anonymized_at is null)),
  check ((cleanup_hold_until is null)=(cleanup_hold_reason is null)),
  check (review_required=(review_reason is not null)),
  check (status not in ('accepted','in_progress','ready','issued')
         or accepted_quote_id is not distinct from current_quote_id)
);
create unique index active_pickup on orders(pickup_code) where status not in ('issued','cancelled');
create index orders_queue on orders(status,confirmed_pickup_at,created_at,id);
create index orders_wanted on orders(status,requested_pickup_at,created_at,id);
create index orders_print on orders(scheduled_print_at,id);
create index orders_created on orders(created_at,id);
create index orders_deadline on orders(payment_due_at) where status='accepted';
create index orders_approval on orders(approval_due_at) where approval_due_at is not null;
create index orders_review on orders(review_at) where review_at is not null;
create index orders_issued on orders(issued_at,id);

create table order_contacts (
  order_id uuid primary key references orders,
  created_at timestamptz not null default now(),
  name text check (length(trim(name)) between 1 and 120),
  normalized_phone text check (normalized_phone ~ '^[+]7[0-9]{10}$'),
  client_question text, public_reply text,
  consent_version text, consent_at timestamptz, consent_channel text,
  check (num_nonnulls(consent_version,consent_at,consent_channel) in (0,3))
);
create index contacts_phone on order_contacts(normalized_phone,order_id);
create index contacts_name on order_contacts(lower(name) text_pattern_ops);

create table order_access (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders,
  token_hash hash32 not null unique,
  expires_at timestamptz not null, revoked_at timestamptz,
  issued_by uuid references staff, verification_channel text,
  check (expires_at>created_at and revoked_at>=created_at),
  check ((issued_by is null)=(verification_channel is null))
);
create unique index one_access on order_access(order_id) where revoked_at is null;
create index access_expiry on order_access(expires_at);

create table upload_sessions (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  binding_hash hash32 not null unique,
  settings_id uuid not null references settings, order_id uuid references orders, staff_id uuid references staff,
  state text not null default 'reserved' check (state in
    ('reserved','uploading','verified','consumed','expired','rejected')),
  expires_at timestamptz not null default now()+interval '2 hours',
  max_bytes bigint not null check (max_bytes>0),
  expected_count integer not null check (expected_count between 1 and 10),
  expected_bytes bigint not null check (expected_bytes between 1 and max_bytes),
  consumed_at timestamptz,
  unique (id,order_id),
  check (expires_at>created_at and expires_at<=created_at+interval '2 hours'),
  check ((state='consumed')=(consumed_at is not null)),
  check (state<>'consumed' or (order_id is not null and consumed_at<expires_at))
);
create index upload_expiry on upload_sessions(state,expires_at);

create table order_files (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  session_id uuid not null references upload_sessions,
  slot integer not null check (slot between 1 and 10),
  order_id uuid references orders,
  object_key uuid not null unique default gen_random_uuid(),
  original_name text, kind text not null check (kind in ('original','edited')),
  declared_bytes bigint not null check (declared_bytes between 1 and 50000000),
  actual_bytes bigint check (actual_bytes between 1 and 50000000),
  mime text, digest hash32,
  scan_state text not null default 'reserved' check (scan_state in
    ('reserved','uploaded','checking','clean','rejected','failed')),
  deletion_state text not null default 'retained' check (deletion_state in
    ('retained','queued','deleting','deleted','failed')),
  delete_after timestamptz, deleted_at timestamptz,
  unique(session_id,slot), unique(order_id,id),
  foreign key(session_id,order_id) references upload_sessions(id,order_id) deferrable initially deferred,
  check ((deletion_state='deleted')=(deleted_at is not null)),
  check (scan_state<>'clean' or deleted_at is not null or
    (actual_bytes is not null and actual_bytes=declared_bytes and mime is not null and digest is not null))
);
create index files_order on order_files(order_id,kind);
create index files_deletion on order_files(deletion_state,delete_after);

create table cleanup_jobs (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  file_id uuid not null unique references order_files, due_at timestamptz not null,
  state text not null default 'pending' check (state in ('pending','running','retry','done','blocked')),
  attempts integer not null default 0 check (attempts>=0),
  lease_until timestamptz, lease_id uuid, error_code text, completed_at timestamptz,
  check ((state='done')=(completed_at is not null)),
  check ((state='running')=(lease_id is not null) and (lease_id is null)=(lease_until is null))
);
create index jobs_due on cleanup_jobs(state,due_at);
create index jobs_lease on cleanup_jobs(lease_until) where state='running';

create table quotes (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders, version integer not null check (version>0),
  kind text not null check (kind in ('preliminary','final')),
  state text not null default 'proposed' check (state in ('proposed','accepted','superseded')),
  total_kzt money_kzt not null, pickup_at timestamptz,
  created_by uuid references staff, reason_code text, submitted_at timestamptz,
  accepted_at timestamptz, acceptance_channel text check (acceptance_channel in
    ('initial_match','private_link','in_person','whatsapp','telegram')),
  accepted_by uuid references staff,
  unique(order_id,version), unique(order_id,id),
  check (kind<>'final' or created_by is not null),
  check ((accepted_at is null)=(acceptance_channel is null)),
  check (accepted_at is null or (kind='final' and (acceptance_channel='private_link' or accepted_by is not null))),
  check (state='superseded' or (state='accepted')=(accepted_at is not null))
);
create unique index one_accepted on quotes(order_id) where state='accepted';
create unique index one_proposed on quotes(order_id) where state='proposed';
alter table orders
  add foreign key(id,current_quote_id) references quotes(order_id,id) deferrable initially deferred,
  add foreign key(id,accepted_quote_id) references quotes(order_id,id) deferrable initially deferred;

create table quote_items (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders,
  quote_id uuid not null, line_no integer not null check (line_no>0),
  file_id uuid, service_id uuid not null references services, service_version bigint not null,
  stable_code text not null, name_ru text not null, name_kk text not null,
  unit text not null, pricing_mode text not null, format text, options jsonb not null default '{}',
  unit_price_kzt money_kzt not null, qty integer not null check (qty>0),
  page_range int4multirange, page_count integer, copies integer, sides integer,
  subtotal_kzt bigint generated always as (unit_price_kzt * qty) stored, comment text,
  unique(quote_id,line_no),
  foreign key(order_id,quote_id) references quotes(order_id,id),
  foreign key(order_id,file_id) references order_files(order_id,id),
  check (jsonb_typeof(options)='object'),
  check (page_range is null or (not isempty(page_range) and page_range <@ int4multirange(int4range(1,null)))),
  check (case when pricing_mode in ('side','special_sheet') then
    num_nonnulls(page_count,copies,sides)=3 and page_count>0 and copies>0
    and sides in (1,2) and qty=page_count::bigint*copies
    else num_nonnulls(page_count,copies,sides,page_range)=0 end),
  check (pricing_mode<>'special_sheet' or (sides=1 and not (options ? 'color')))
);
create index items_files on quote_items(file_id,quote_id);
create index items_order on quote_items(order_id,quote_id);

create table invoices (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders, quote_id uuid not null,
  amount_kzt money_kzt not null, issued_by uuid not null references staff,
  issued_at timestamptz not null default now(), due_at timestamptz not null,
  voided_at timestamptz, voided_by uuid references staff, void_reason text,
  foreign key(order_id,quote_id) references quotes(order_id,id),
  unique(order_id,quote_id,id),
  check (voided_at>=issued_at and (voided_at is null)=(void_reason is null))
);
create unique index open_invoice on invoices(order_id) where voided_at is null;
create index invoice_deadline on invoices(due_at);

create table payments (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders, quote_id uuid, invoice_id uuid,
  event text not null check (event in ('payment','refund')),
  amount_kzt money_kzt not null, method method not null,
  recorded_by uuid not null references staff, recorded_at timestamptz not null default clock_timestamp(),
  occurred_at timestamptz not null, external_ref text check (btrim(external_ref)<>''),
  reason_code text, idempotency_key uuid not null unique,
  late boolean not null default false,
  unique(order_id,id),
  foreign key(order_id,quote_id) references quotes(order_id,id),
  foreign key(order_id,quote_id,invoice_id) references invoices(order_id,quote_id,id),
  check (quote_id is not null or (late and invoice_id is null)),
  check (occurred_at<=recorded_at and isfinite(occurred_at)),
  check (event<>'refund' or (reason_code is not null and length(btrim(reason_code)) between 1 and 500))
);
create unique index payment_reference on payments(method,event,external_ref) where external_ref is not null;
create index payment_history on payments(order_id,recorded_at,id);
create index payment_reporting on payments(occurred_at,event);

create table order_events (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders, order_version bigint not null check (order_version>0),
  sequence integer not null default 1 check (sequence>0),
  actor_type text not null check (actor_type in ('staff','client','system')),
  staff_id uuid references staff, event_type text not null,
  from_status order_status, to_status order_status, quote_id uuid, payment_id uuid,
  reason_code text, detail jsonb not null default '{}' check (jsonb_typeof(detail)='object'),
  unique(order_id,order_version,sequence), unique(order_id,id),
  foreign key(order_id,quote_id) references quotes(order_id,id),
  foreign key(order_id,payment_id) references payments(order_id,id),
  check ((actor_type='staff')=(staff_id is not null))
);
alter table orders add foreign key(id,refund_reservation_id)
  references order_events(order_id,id);
create index open_refunds on orders(refund_reservation_id) where refund_reservation_id is not null;
create index event_history on order_events(event_type,created_at);

create table notification_tasks (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  order_id uuid not null references orders, event_id uuid not null, type text not null,
  locale text not null check (locale in ('ru','kk')), due_at timestamptz not null,
  state text not null default 'pending' check (state in ('pending','sent','obsolete')),
  sent_at timestamptz, sent_by uuid references staff,
  foreign key(order_id,event_id) references order_events(order_id,id),
  unique(event_id,type),
  check ((state='sent')=(sent_at is not null) and (sent_at is null)=(sent_by is null))
);
create index notification_queue on notification_tasks(state,due_at,id);

create table command_receipts (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  scope_hash hash32 not null, operation text not null, idempotency_key uuid not null,
  request_hash hash32 not null, order_id uuid references orders, result_id uuid,
  result_version bigint, expires_at timestamptz,
  unique(scope_hash,operation,idempotency_key)
);
create index receipt_expiry on command_receipts(expires_at) where expires_at is not null;

do $$
declare rel regclass;
begin
  for rel in select oid::regclass from pg_class where relnamespace='mixart_private'::regnamespace and relkind='r'
  loop
    execute format('alter table %s enable row level security',rel);
    execute format('alter table %s force row level security',rel);
  end loop;
end $$;
revoke all on all tables in schema mixart_private from public, anon, authenticated, service_role;
alter default privileges in schema mixart_private revoke execute on functions from public;
-- 20261217000200_integrity.sql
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
  select id into actor from staff where (user_id=nullif(pg_catalog.current_setting('request.jwt.claim.sub',true),'')::uuid
    and user_id=(nullif(pg_catalog.current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid) and active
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
-- 20261217000300_access.sql
set local search_path = mixart_private, pg_catalog;

-- No member by default except the migration owner. Never grant these roles to API users.
create role mixart_backend nologin noinherit nobypassrls;
create role mixart_scheduler nologin noinherit nobypassrls;
create role mixart_executor nologin noinherit nobypassrls;
create role mixart_validator nologin noinherit nobypassrls;
grant mixart_executor, mixart_validator to current_user;
grant usage on schema mixart_private to mixart_backend,mixart_scheduler,mixart_executor,mixart_validator;
-- The executor needs no privileges on Auth.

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

grant select on order_events,command_receipts,staff,orders,quotes,quote_items,payments,invoices,order_files,order_access to mixart_executor;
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
grant update(refund_reservation_id,refund_hold,late_pending,cleanup_hold_until,cleanup_hold_reason,
  status,version,ready_at,issued_at,cancelled_at,review_at,review_required,review_reason,
  payment_due_at) on orders to mixart_executor;
grant update(voided_at,voided_by,void_reason) on invoices to mixart_executor;
grant update(revoked_at) on order_access to mixart_executor;
grant insert on command_receipts,payments,invoices,order_events,order_access to mixart_executor;
grant execute on function staff_actor(boolean),net_paid(uuid) to mixart_executor;
create policy own_staff on staff for select to mixart_executor using ((user_id=nullif(pg_catalog.current_setting('request.jwt.claim.sub',true),'')::uuid
    and user_id=(nullif(pg_catalog.current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid));
create policy lock_staff on staff for update to mixart_executor using ((user_id=nullif(pg_catalog.current_setting('request.jwt.claim.sub',true),'')::uuid
    and user_id=(nullif(pg_catalog.current_setting('request.jwt.claims',true),'')::jsonb->>'sub')::uuid)) with check (false);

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
-- Only a fresh TRUE result followed by a successful transaction permits one payout.
-- A lost answer, retry or abandoned reservation requires cash reconciliation.
create function reserve_refund(k uuid, expected bigint, ticket uuid, amount bigint, via text, reason text)
returns boolean language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders; prev order_events; payload jsonb;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  payload:=jsonb_build_object('amount',amount,'method',via);
  select * into prev from order_events where order_id=k and id=ticket;
  if found then
    if prev.event_type<>'refund_reserved' or prev.staff_id is distinct from a
       or prev.detail<>payload or prev.reason_code is distinct from reason then
      raise exception 'reservation conflict' using errcode='23505';
    end if;
    return false;
  end if;
  if expected is distinct from o.version then raise exception 'stale order' using errcode='40001'; end if;
  if ticket is null or amount is null or amount<=0 or amount>net_paid(k)
     or via is null or via not in ('cash','card','kaspi')
     or reason is null or length(btrim(reason)) not between 1 and 500
     or o.refund_reservation_id is not null
     or exists(select from payments where idempotency_key=ticket)
     or exists(select from cleanup_jobs j join order_files f on f.id=j.file_id
               where f.order_id=k and j.state='running') then
    raise exception 'invalid or unavailable refund' using errcode='23514';
  end if;
  insert into order_events(id,order_id,order_version,actor_type,staff_id,event_type,reason_code,detail,created_at)
    values(ticket,k,expected+1,'staff',a,'refund_reserved',reason,payload,clock_timestamp());
  update orders set version=version+1,refund_reservation_id=ticket where id=k;
  return true;
end $$;

-- Recovery after a lost response. Reading this state never authorizes a payout.
create function pending_refund(k uuid)
returns table(ticket uuid, requested_by uuid, reserved_at timestamptz,
              amount bigint, via text, reason text, order_version bigint)
language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
begin
  perform staff_actor();
  perform set_config('mixart.target',k::text,true);
  return query select e.id,e.staff_id,e.created_at,(e.detail->>'amount')::bigint,
    e.detail->>'method',e.reason_code,o.version
    from orders o join order_events e on e.id=o.refund_reservation_id and e.order_id=o.id
    where o.id=k and e.event_type='refund_reserved';
end $$;

create function release_refund(k uuid, expected bigint, ticket uuid, verified_unpaid boolean, reason text)
returns boolean language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders; owner_id uuid;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if verified_unpaid is not true or nullif(btrim(reason),'') is null or ticket is null then
    raise exception 'verify that no money was paid' using errcode='23514';
  end if;
  select staff_id into strict owner_id from order_events
    where id=ticket and order_id=k and event_type='refund_reserved';
  if a<>owner_id then perform staff_actor(true); end if;
  if exists(select from order_events where order_id=k and event_type='refund_released'
      and detail->>'ticket'=ticket::text and reason_code=reason and staff_id=a) then return false; end if;
  if o.version is distinct from expected or ticket is distinct from o.refund_reservation_id then
    raise exception 'stale reservation' using errcode='40001';
  end if;
  update orders set version=version+1,refund_reservation_id=null where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,reason_code,detail)
    values(k,expected+1,'staff',a,'refund_released',reason,jsonb_build_object('ticket',ticket));
  return true;
end $$;

-- Close before changing the quote pointers. Issue the replacement on the new balance.
create function close_invoice(k uuid, expected bigint, bill uuid, reason text)
returns bigint language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if o.version is distinct from expected or o.refund_reservation_id is not null
     or nullif(btrim(reason),'') is null then
    raise exception 'invalid closure' using errcode='23514';
  end if;
  update invoices set voided_at=clock_timestamp(),voided_by=a,void_reason=reason
    where id=bill and order_id=k and voided_at is null;
  if not found then raise exception 'invoice not open' using errcode='23514'; end if;
  update orders set version=version+1,payment_due_at=null where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,reason_code,detail)
    values(k,expected+1,'staff',a,'invoice_closed',reason,jsonb_build_object('invoice',bill));
  return expected+1;
end $$;

create function resolve_on_site(k uuid, expected bigint, reason text)
returns bigint language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders;
begin
  a:=staff_actor();
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if expected is distinct from o.version or o.status<>'accepted'
     or o.review_reason is distinct from 'on_site_review'
     or o.preferred_method is null or o.preferred_method not in ('cash','card')
     or o.refund_reservation_id is not null or o.cleanup_hold_until is not null or o.late_pending
     or nullif(btrim(reason),'') is null then
    raise exception 'not an on-site review' using errcode='23514';
  end if;
  update orders set version=version+1,review_required=false,review_reason=null,
    review_at=null,payment_due_at=null where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,reason_code,detail)
    values(k,expected+1,'staff',a,'on_site_resolved',reason,jsonb_build_object('old_due',o.payment_due_at));
  return expected+1;
end $$;

-- Explicit retention decision, not a refund approval. Time alone never clears a dispute.
create function finish_retention(k uuid, expected bigint, resolved boolean, reason text)
returns bigint language plpgsql security definer set search_path = pg_catalog, mixart_private, pg_temp as $$
declare a uuid; o orders;
begin
  a:=staff_actor(true);
  perform set_config('mixart.target',k::text,true);
  select * into strict o from orders where id=k for update;
  if expected is distinct from o.version or o.status<>'cancelled' or resolved is not true
     or nullif(btrim(reason),'') is null or o.late_pending or o.refund_reservation_id is not null
     or net_paid(k)<>0 or o.refund_hold or not o.review_required
     or o.review_reason not in ('cancelled_with_money','retention_review','dispute')
     or o.cleanup_hold_until>clock_timestamp() then
    raise exception 'retention review not complete' using errcode='23514';
  end if;
  update orders set version=version+1,review_required=false,review_reason=null,review_at=null,
    cleanup_hold_until=null,cleanup_hold_reason=null where id=k;
  insert into order_events(order_id,order_version,actor_type,staff_id,event_type,reason_code,detail)
    values(k,expected+1,'staff',a,'retention_resolved',reason,
      jsonb_build_object('previous',o.review_reason,'hold',o.cleanup_hold_reason));
  return expected+1;
end $$;

create function record_money(
  k uuid, expected bigint, command_id uuid, operation text, amount bigint,
  via text, happened timestamptz, confirmed boolean, reason text default null,
  reference text default null, bill uuid default null, reconciled boolean default false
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
  if operation='refund' then
    if command_id is null or o.refund_reservation_id is distinct from command_id then
      raise exception 'reserve refund before payout' using errcode='23514';
    end if;
    if not exists(select from order_events where id=command_id and order_id=k and staff_id=a) then
      if reconciled is not true then raise exception 'manual reconciliation required' using errcode='42501'; end if;
      perform staff_actor(true);
    end if;
  end if;
  insert into payments(order_id,quote_id,invoice_id,event,amount_kzt,method,recorded_by,
                       occurred_at,reason_code,external_ref,idempotency_key)
  values(k,o.accepted_quote_id,bill,operation,amount,via,a,happened,reason,reference,command_id)
  returning id into result;
  if o.status='cancelled' and operation='payment' then
    update orders set version=version+1,late_pending=true,review_required=true,
      review_reason=case when review_reason='dispute' then review_reason else 'late_payment' end,
      review_at=clock_timestamp() where id=k;
  else
    update orders set version=version+1,
      refund_reservation_id=case when operation='refund' then null else refund_reservation_id end,
      refund_hold=(status in ('accepted','in_progress','ready') and (operation='refund' or refund_hold)
        and exists(select from quotes where id=o.accepted_quote_id and total_kzt>net_paid(k)))
      where id=k;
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
  if o.refund_reservation_id is not null or o.refund_hold or o.review_required or o.cleanup_hold_until is not null then return false; end if;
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
          and exists (select from orders where id=k and not refund_hold and refund_reservation_id is null)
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
    or not o.late_pending or o.refund_reservation_id is not null or nullif(btrim(resolution),'') is null then
    raise exception 'invalid reconciliation' using errcode='23514';
  end if;
  -- Keep document retention on hold even after the financial review.
  update orders set version=version+1,late_pending=false,
    review_reason=case when review_reason='dispute' then review_reason else 'retention_review' end,
    review_at=clock_timestamp() where id=k;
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
      and proname in ('record_money','reserve_refund','pending_refund','release_refund','resolve_on_site','finish_retention',
                      'close_invoice','issue_invoice','move_order','process_deadline',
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
-- Create the private bucket separately through Storage after approval.
create policy mixart_no_browser_objects on storage.objects as restrictive
  for all to anon,authenticated using (bucket_id<>'mixart-documents')
  with check (bucket_id<>'mixart-documents');
-- Run in the same transaction as the candidate or after installation.
do $check$
declare r text; f record; t regclass;
begin
  if (select count(*) from pg_class where relnamespace='mixart_private'::regnamespace
      and relkind='r' and relrowsecurity and relforcerowsecurity)<>17 then
    raise exception 'expected 17 RLS tables';
  end if;
  if (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace)<>26
     or (select count(*) from pg_type where typnamespace='mixart_private'::regnamespace and typtype='d')<>4
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='p')<>17
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='f')<>44
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='c')<>88
     or (select count(*) from pg_constraint where connamespace='mixart_private'::regnamespace and contype='u')<>22
     or exists(select from pg_constraint where connamespace='mixart_private'::regnamespace and not convalidated)
     or not exists(select from pg_constraint where conrelid='mixart_private.staff'::regclass
        and contype='f' and confrelid='auth.users'::regclass)
     or (select count(*) from pg_trigger g join pg_class c on g.tgrelid=c.oid
         where c.relnamespace='mixart_private'::regnamespace and not g.tgisinternal and g.tgenabled='O')<>21 then
    raise exception 'unexpected functions, domains, constraints or triggers';
  end if;
  if (select count(*) from pg_index i join pg_class c on c.oid=i.indexrelid
      where c.relnamespace='mixart_private'::regnamespace and i.indisvalid and i.indisunique
      and c.relname in ('active_pickup','one_access','one_accepted','one_proposed',
                        'open_invoice','payment_reference'))<>6 then
    raise exception 'missing unique indexes';
  end if;
  foreach r in array array['anon','authenticated','authenticator','service_role'] loop
    if has_schema_privilege(r,'mixart_private','USAGE') or exists(
      select from pg_roles where rolname in ('mixart_backend','mixart_executor','mixart_validator','mixart_scheduler')
      and pg_has_role(r,oid,'MEMBER')) then raise exception 'API role has private access: %',r; end if;
    if exists(select from pg_proc where pronamespace='mixart_private'::regnamespace
       and has_function_privilege(r,oid,'EXECUTE')) then raise exception 'unexpected EXECUTE: %',r; end if;
  end loop;
  foreach r in array array['mixart_backend','mixart_scheduler','mixart_validator','mixart_executor'] loop
    if not exists(select from pg_roles where rolname=r and not (rolcanlogin or rolbypassrls
       or rolsuper or rolcreaterole or rolcreatedb or rolreplication or rolinherit))
       or has_schema_privilege(r,'mixart_private','CREATE') then raise exception 'unsafe role: %',r; end if;
  end loop;
  foreach r in array array['anon','authenticated','service_role','authenticator','mixart_backend','mixart_scheduler'] loop
    for t in select oid from pg_class where relnamespace='mixart_private'::regnamespace and relkind='r' loop
      if has_any_column_privilege(r,t,'SELECT,INSERT,UPDATE,REFERENCES')
         or has_table_privilege(r,t,'DELETE,TRUNCATE,TRIGGER') then
        raise exception 'unexpected table rights: % %',r,t;
      end if;
    end loop;
  end loop;
  for f in select oid,proname,proowner,prosecdef,proconfig from pg_proc
           where pronamespace='mixart_private'::regnamespace loop
    if f.prosecdef and (pg_get_userbyid(f.proowner) <>
        case when f.proname in ('validate_manifest','validate_order') then 'mixart_validator' else 'mixart_executor' end
        or not coalesce(f.proconfig @> array['search_path=pg_catalog, mixart_private, pg_temp'],false)) then
      raise exception 'definer owner or search_path: %',f.proname; end if;
    if has_function_privilege('mixart_scheduler',f.oid,'EXECUTE')<>(f.proname='process_deadline')
       or has_function_privilege('mixart_backend',f.oid,'EXECUTE')<>(f.proname in
          ('record_money','reserve_refund','pending_refund','release_refund','resolve_on_site',
           'finish_retention','close_invoice','issue_invoice','move_order','replace_access',
           'document_key','reconcile_late','check_admin')) then
      raise exception 'wrong function grant: %',f.proname;
    end if;
  end loop;
  if (select count(*) from pg_proc where pronamespace='mixart_private'::regnamespace and prosecdef)<>16 then
    raise exception 'unexpected number of restricted functions';
  end if;
  if (select count(*) from pg_policies where schemaname='mixart_private' and tablename='staff'
      and policyname in ('own_staff','lock_staff') and roles=array['mixart_executor']::name[]
      and qual like '%request.jwt.claim.sub%' and qual like '%request.jwt.claims%')<>2 then
    raise exception 'expected both restricted staff policies';
  end if;
end $check$;
-- Mandatory for the deployment candidate. No fallback to a permissive policy.
do $storage_check$
begin
  if not exists(select from pg_policies where schemaname='storage' and tablename='objects'
     and policyname='mixart_no_browser_objects' and permissive='RESTRICTIVE'
     and roles @> array['anon','authenticated']::name[] and cmd='ALL'
     and qual like '%mixart-documents%' and with_check like '%mixart-documents%') then
    raise exception 'Storage policy missing';
  end if;
end $storage_check$;

-- Exercise the definer on an empty staff table. No Auth user is created or reused.
do $deny$
begin
  perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
  perform set_config('request.jwt.claims',json_build_object('sub',current_setting('request.jwt.claim.sub'))::text,true);
  begin
    perform mixart_private.check_admin();
    raise exception 'unexpected admin access';
  exception when insufficient_privilege then
    if sqlerrm <> 'active staff required' then raise; end if;
  end;
end $deny$;
set constraints all immediate;
comment on schema mixart_private is '{"variant":"mixart-cloud-1.2.4","sources":{"20261217000100_schema.sql":"75b2caf7422c084496936af38380e9981a10cd7f550c4951a5b4288bb6c10103","20261217000200_integrity.sql":"0e3f581485e81176b3465d0e9e681b0dc767d76324e65995c0e85353de1bbe2d","20261217000300_access.sql":"38b94de0c0b5da4abf80b36d674884e2715bf5bb6524aa07a525a49e69c743fc"},"effective":["148349e53d2cbde95b16b5868b66393ab89d34ee68bbea6d3fa1c4b411e1c412","5c2523f5edd6b28fc2b8dc6a202e55722bdf17792a7aefd894f9953a210ed2ef","8f0e34be0d4308b2106144e6d11e81c6f63a41710805a4a641f2cf4a8b3a0e47"]}';
do $ledger$
begin
  if obj_description('mixart_private'::regnamespace,'pg_namespace') is distinct from '{"variant":"mixart-cloud-1.2.4","sources":{"20261217000100_schema.sql":"75b2caf7422c084496936af38380e9981a10cd7f550c4951a5b4288bb6c10103","20261217000200_integrity.sql":"0e3f581485e81176b3465d0e9e681b0dc767d76324e65995c0e85353de1bbe2d","20261217000300_access.sql":"38b94de0c0b5da4abf80b36d674884e2715bf5bb6524aa07a525a49e69c743fc"},"effective":["148349e53d2cbde95b16b5868b66393ab89d34ee68bbea6d3fa1c4b411e1c412","5c2523f5edd6b28fc2b8dc6a202e55722bdf17792a7aefd894f9953a210ed2ef","8f0e34be0d4308b2106144e6d11e81c6f63a41710805a4a641f2cf4a8b3a0e47"]}' then
    raise exception 'missing or different migration manifest';
  end if;
  if not exists(select from pg_class where oid='storage.objects'::regclass and relrowsecurity)
     or (select count(*) from pg_policies where schemaname='storage' and tablename='objects')<>1 then
    raise exception 'unexpected Storage RLS or policy count';
  end if;
end $ledger$;
commit;
