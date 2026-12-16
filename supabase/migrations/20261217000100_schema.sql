begin;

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
commit;
