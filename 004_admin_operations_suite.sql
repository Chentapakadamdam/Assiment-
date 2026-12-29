-- =============================================================================
-- Migration 004: Transactions, Returns & Refunds, Inventory Movements,
--                Cart Analytics, Admin Activity Logs & Product Views
-- =============================================================================
-- Additive and idempotent. Preserves ALL existing tables, rows, auth users,
-- products, categories, orders, settings, and RLS policies.
-- Does NOT fabricate any fake transactions, payments, analytics, or logs.
-- Run this once in Supabase Dashboard -> SQL Editor AFTER migrations 001–003.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. EXTEND EXISTING TABLES (minimal additive columns)
-- -----------------------------------------------------------------------------

-- Configurable low-stock alert threshold on existing store_settings
alter table public.store_settings
  add column if not exists low_stock_threshold integer not null default 10;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'store_settings_low_stock_threshold_check'
      and conrelid = 'public.store_settings'::regclass
  ) then
    alter table public.store_settings
      add constraint store_settings_low_stock_threshold_check
      check (low_stock_threshold >= 0 and low_stock_threshold <= 10000);
  end if;
end $$;

-- Real product view counter on existing products table (starts at 0 — no fake views)
alter table public.products
  add column if not exists view_count integer not null default 0;

-- Safe RPC so storefront visitors can increment view_count without write access to products
create or replace function public.increment_product_view(p_product_id text)
returns void
language sql
security definer
set search_path = public
as $$
  update public.products
  set view_count = coalesce(view_count, 0) + 1
  where id = p_product_id
    and status = 'Active';
$$;

revoke all on function public.increment_product_view(text) from public;
grant execute on function public.increment_product_view(text) to anon, authenticated;

-- Allow 'Partially Refunded' payment_status on existing public.orders
alter table public.orders
  drop constraint if exists orders_payment_status_check;

alter table public.orders
  add constraint orders_payment_status_check
  check (
    payment_status in (
      'Pending Payment',
      'Pending on Delivery',
      'Paid',
      'Failed',
      'Refunded',
      'Partially Refunded',
      'Cancelled'
    )
  );

-- -----------------------------------------------------------------------------
-- 2. PUBLIC.TRANSACTIONS (real payment ledger, zero card numbers/CVV/secrets)
-- -----------------------------------------------------------------------------
create table if not exists public.transactions (
  id uuid primary key default gen_random_uuid(),
  transaction_number text not null unique,
  order_id uuid not null references public.orders (id) on delete cascade,
  order_number text not null,
  user_id uuid references auth.users (id) on delete set null,
  customer_name text not null default '',
  customer_email text not null default '',
  amount integer not null default 0 check (amount >= 0),
  currency text not null default 'PKR' check (currency ~ '^[A-Z]{3}$'),
  payment_method text not null check (payment_method in ('COD', 'Bank Transfer', 'Card')),
  payment_gateway text not null default 'Not Configured',
  payment_status text not null default 'Pending' check (
    payment_status in ('Pending', 'Successful', 'Failed', 'Refunded', 'Partially Refunded')
  ),
  gateway_reference text,
  webhook_event_id text,
  refund_amount integer not null default 0 check (refund_amount >= 0),
  refund_status text not null default 'None' check (
    refund_status in ('None', 'Pending', 'Partially Refunded', 'Refunded', 'Failed')
  ),
  verified_at timestamptz,
  confirmed_by uuid references auth.users (id) on delete set null,
  notes text not null default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_transactions_order_id on public.transactions (order_id);
create index if not exists idx_transactions_status on public.transactions (payment_status);
create index if not exists idx_transactions_method on public.transactions (payment_method);
create index if not exists idx_transactions_created_at on public.transactions (created_at desc);

-- Prevent duplicate gateway transaction references & duplicate webhook events
create unique index if not exists idx_transactions_gateway_ref_unique
  on public.transactions (payment_gateway, gateway_reference)
  where gateway_reference is not null and length(trim(gateway_reference)) > 0;

create unique index if not exists idx_transactions_webhook_event_unique
  on public.transactions (webhook_event_id)
  where webhook_event_id is not null and length(trim(webhook_event_id)) > 0;

drop trigger if exists trg_transactions_updated_at on public.transactions;
create trigger trg_transactions_updated_at
  before update on public.transactions
  for each row execute function public.set_updated_at();

alter table public.transactions enable row level security;

drop policy if exists transactions_admin_all on public.transactions;
create policy transactions_admin_all
  on public.transactions
  for all
  using (public.is_admin())
  with check (public.is_admin());

revoke all on public.transactions from public, anon;
grant select, insert, update, delete on public.transactions to authenticated;

-- Helper: map existing order payment_status -> canonical transaction payment_status
create or replace function public.map_order_payment_status_to_tx(p_status text)
returns text
language sql
immutable
as $$
  select case
    when p_status = 'Paid' then 'Successful'
    when p_status = 'Failed' then 'Failed'
    when p_status = 'Refunded' then 'Refunded'
    when p_status = 'Partially Refunded' then 'Partially Refunded'
    else 'Pending'
  end;
$$;

-- Trigger: automatically create a real transaction record for every new order.
-- Never marks an unpaid order as Successful.
create or replace function public.sync_transaction_on_order_insert()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_gateway text;
  v_tx_status text;
  v_tx_number text;
begin
  v_gateway := coalesce(
    nullif(trim(coalesce(new.payment_provider, '')), ''),
    case
      when new.payment_method = 'COD' then 'Cash on Delivery'
      when new.payment_method = 'Bank Transfer' then 'Manual Bank Transfer'
      else 'Online Gateway (Not Configured)'
    end
  );

  v_tx_status := public.map_order_payment_status_to_tx(new.payment_status);
  v_tx_number := 'TX-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));

  insert into public.transactions (
    transaction_number,
    order_id,
    order_number,
    user_id,
    customer_name,
    customer_email,
    amount,
    currency,
    payment_method,
    payment_gateway,
    payment_status,
    gateway_reference,
    refund_amount,
    refund_status,
    verified_at,
    created_at
  )
  values (
    v_tx_number,
    new.id,
    new.order_number,
    new.user_id,
    coalesce(new.customer_name, ''),
    coalesce(new.customer_email, ''),
    greatest(0, coalesce(new.total, 0)),
    'PKR',
    new.payment_method,
    v_gateway,
    v_tx_status,
    nullif(trim(coalesce(new.payment_reference, '')), ''),
    case when new.payment_status = 'Refunded' then greatest(0, coalesce(new.total, 0)) else 0 end,
    case when new.payment_status = 'Refunded' then 'Refunded' else 'None' end,
    new.payment_confirmed_at,
    coalesce(new.created_at, now())
  )
  on conflict do nothing;

  return new;
end;
$$;

drop trigger if exists trg_sync_transaction_on_order_insert on public.orders;
create trigger trg_sync_transaction_on_order_insert
  after insert on public.orders
  for each row execute function public.sync_transaction_on_order_insert();

-- Idempotent backfill ONLY from real existing orders (zero fabricated rows)
insert into public.transactions (
  transaction_number,
  order_id,
  order_number,
  user_id,
  customer_name,
  customer_email,
  amount,
  currency,
  payment_method,
  payment_gateway,
  payment_status,
  gateway_reference,
  refund_amount,
  refund_status,
  verified_at,
  created_at
)
select
  'TX-' || upper(substr(replace(o.id::text, '-', ''), 1, 8)),
  o.id,
  o.order_number,
  o.user_id,
  coalesce(o.customer_name, ''),
  coalesce(o.customer_email, ''),
  greatest(0, coalesce(o.total, 0)),
  'PKR',
  o.payment_method,
  coalesce(
    nullif(trim(coalesce(o.payment_provider, '')), ''),
    case
      when o.payment_method = 'COD' then 'Cash on Delivery'
      when o.payment_method = 'Bank Transfer' then 'Manual Bank Transfer'
      else 'Online Gateway (Not Configured)'
    end
  ),
  public.map_order_payment_status_to_tx(o.payment_status),
  nullif(trim(coalesce(o.payment_reference, '')), ''),
  case when o.payment_status = 'Refunded' then greatest(0, coalesce(o.total, 0)) else 0 end,
  case when o.payment_status = 'Refunded' then 'Refunded' else 'None' end,
  o.payment_confirmed_at,
  o.created_at
from public.orders o
where not exists (
  select 1 from public.transactions t where t.order_id = o.id
)
on conflict (transaction_number) do nothing;

-- -----------------------------------------------------------------------------
-- 3. PUBLIC.RETURNS_REFUNDS (admin-only workflow with confirmed refund RPC)
-- -----------------------------------------------------------------------------
create table if not exists public.returns_refunds (
  id uuid primary key default gen_random_uuid(),
  return_number text not null unique,
  order_id uuid not null references public.orders (id) on delete cascade,
  order_number text not null,
  transaction_id uuid references public.transactions (id) on delete set null,
  user_id uuid references auth.users (id) on delete set null,
  customer_name text not null default '',
  customer_email text not null default '',
  product_id text references public.products (id) on delete set null,
  product_name text not null default '',
  return_reason text not null default '',
  return_status text not null default 'Requested' check (
    return_status in ('Requested', 'Approved', 'Rejected', 'Processing', 'Refunded', 'Completed')
  ),
  refund_amount integer not null default 0 check (refund_amount >= 0),
  currency text not null default 'PKR' check (currency ~ '^[A-Z]{3}$'),
  refund_method text not null default 'Manual Bank Transfer',
  refund_gateway_reference text,
  refund_confirmed_by uuid references auth.users (id) on delete set null,
  refund_confirmed_at timestamptz,
  restock_product boolean not null default false,
  notes text not null default '',
  requested_at timestamptz not null default now(),
  completed_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_returns_refunds_order_id on public.returns_refunds (order_id);
create index if not exists idx_returns_refunds_status on public.returns_refunds (return_status);
create index if not exists idx_returns_refunds_created_at on public.returns_refunds (created_at desc);

drop trigger if exists trg_returns_refunds_updated_at on public.returns_refunds;
create trigger trg_returns_refunds_updated_at
  before update on public.returns_refunds
  for each row execute function public.set_updated_at();

alter table public.returns_refunds enable row level security;

drop policy if exists returns_refunds_admin_all on public.returns_refunds;
create policy returns_refunds_admin_all
  on public.returns_refunds
  for all
  using (public.is_admin())
  with check (public.is_admin());

revoke all on public.returns_refunds from public, anon;
grant select, insert, update, delete on public.returns_refunds to authenticated;

-- -----------------------------------------------------------------------------
-- 4. PUBLIC.INVENTORY_MOVEMENTS (ledger synced from public.products.stock)
-- -----------------------------------------------------------------------------
create table if not exists public.inventory_movements (
  id uuid primary key default gen_random_uuid(),
  product_id text not null references public.products (id) on delete cascade,
  product_name text not null default '',
  delta integer not null,
  previous_stock integer not null check (previous_stock >= 0),
  new_stock integer not null check (new_stock >= 0),
  reason text not null default 'manual_adjustment' check (
    reason in ('manual_adjustment', 'order_placed', 'order_cancelled', 'return_restock', 'initial_sync')
  ),
  related_order_id uuid references public.orders (id) on delete set null,
  actor_id uuid references auth.users (id) on delete set null,
  notes text not null default '',
  created_at timestamptz not null default now()
);

create index if not exists idx_inventory_movements_product_id on public.inventory_movements (product_id);
create index if not exists idx_inventory_movements_created_at on public.inventory_movements (created_at desc);

alter table public.inventory_movements enable row level security;

drop policy if exists inventory_movements_admin_all on public.inventory_movements;
create policy inventory_movements_admin_all
  on public.inventory_movements
  for all
  using (public.is_admin())
  with check (public.is_admin());

revoke all on public.inventory_movements from public, anon;
grant select, insert on public.inventory_movements to authenticated;

-- Automatic ledger trigger whenever public.products.stock changes (zero duplicate stock records)
create or replace function public.log_product_stock_movement()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_reason text;
begin
  if new.stock is distinct from old.stock then
    v_reason := coalesce(nullif(current_setting('app.stock_change_reason', true), ''), 'manual_adjustment');
    if v_reason not in ('manual_adjustment', 'order_placed', 'order_cancelled', 'return_restock', 'initial_sync') then
      v_reason := 'manual_adjustment';
    end if;

    insert into public.inventory_movements (
      product_id,
      product_name,
      delta,
      previous_stock,
      new_stock,
      reason,
      actor_id
    )
    values (
      new.id,
      new.name,
      new.stock - old.stock,
      old.stock,
      new.stock,
      v_reason,
      auth.uid()
    );
  end if;
  return new;
end;
$$;

drop trigger if exists trg_log_product_stock_movement on public.products;
create trigger trg_log_product_stock_movement
  after update of stock on public.products
  for each row execute function public.log_product_stock_movement();

-- -----------------------------------------------------------------------------
-- 5. PUBLIC.CART_EVENTS (abandoned cart analytics, privacy-safe)
-- -----------------------------------------------------------------------------
create table if not exists public.cart_events (
  id uuid primary key default gen_random_uuid(),
  session_key text not null unique,
  user_id uuid references auth.users (id) on delete set null,
  items jsonb not null default '[]'::jsonb,
  cart_value integer not null default 0 check (cart_value >= 0),
  checkout_started boolean not null default false,
  checkout_started_at timestamptz,
  order_completed boolean not null default false,
  order_id uuid references public.orders (id) on delete set null,
  last_activity_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_cart_events_abandoned
  on public.cart_events (order_completed, last_activity_at desc);
create index if not exists idx_cart_events_user_id
  on public.cart_events (user_id);

drop trigger if exists trg_cart_events_updated_at on public.cart_events;
create trigger trg_cart_events_updated_at
  before update on public.cart_events
  for each row execute function public.set_updated_at();

alter table public.cart_events enable row level security;

drop policy if exists cart_events_admin_read on public.cart_events;
create policy cart_events_admin_read
  on public.cart_events
  for select
  using (public.is_admin());

drop policy if exists cart_events_admin_delete on public.cart_events;
create policy cart_events_admin_delete
  on public.cart_events
  for delete
  using (public.is_admin());

revoke all on public.cart_events from public, anon;
grant select, delete on public.cart_events to authenticated;

-- Privacy-safe RPC to track anonymous or signed-in cart activity (no PII accepted)
create or replace function public.upsert_cart_event(
  p_session_key text,
  p_items jsonb,
  p_cart_value integer,
  p_checkout_started boolean default false
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_key text := trim(coalesce(p_session_key, ''));
begin
  if length(v_key) < 8 or length(v_key) > 120 then
    return;
  end if;

  insert into public.cart_events (
    session_key,
    user_id,
    items,
    cart_value,
    checkout_started,
    checkout_started_at,
    last_activity_at
  )
  values (
    v_key,
    auth.uid(),
    case when jsonb_typeof(coalesce(p_items, '[]'::jsonb)) = 'array' then coalesce(p_items, '[]'::jsonb) else '[]'::jsonb end,
    greatest(0, coalesce(p_cart_value, 0)),
    coalesce(p_checkout_started, false),
    case when coalesce(p_checkout_started, false) then now() else null end,
    now()
  )
  on conflict (session_key) do update set
    user_id = coalesce(excluded.user_id, public.cart_events.user_id),
    items = excluded.items,
    cart_value = excluded.cart_value,
    checkout_started = public.cart_events.checkout_started or excluded.checkout_started,
    checkout_started_at = coalesce(
      public.cart_events.checkout_started_at,
      case when excluded.checkout_started then now() else null end
    ),
    order_completed = case when jsonb_array_length(excluded.items) > 0 and public.cart_events.order_completed then false else public.cart_events.order_completed end,
    last_activity_at = now(),
    updated_at = now();
end;
$$;

revoke all on function public.upsert_cart_event(text, jsonb, integer, boolean) from public;
grant execute on function public.upsert_cart_event(text, jsonb, integer, boolean) to anon, authenticated;

create or replace function public.mark_cart_order_completed(
  p_session_key text,
  p_order_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_key text := trim(coalesce(p_session_key, ''));
begin
  if length(v_key) < 8 or length(v_key) > 120 then
    return;
  end if;

  update public.cart_events
  set
    order_completed = true,
    order_id = p_order_id,
    checkout_started = true,
    checkout_started_at = coalesce(checkout_started_at, now()),
    last_activity_at = now(),
    updated_at = now()
  where session_key = v_key;
end;
$$;

revoke all on function public.mark_cart_order_completed(text, uuid) from public;
grant execute on function public.mark_cart_order_completed(text, uuid) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 6. PUBLIC.ADMIN_ACTIVITY_LOGS (append-only, strict admin-only RLS)
-- -----------------------------------------------------------------------------
create table if not exists public.admin_activity_logs (
  id uuid primary key default gen_random_uuid(),
  admin_id uuid references auth.users (id) on delete set null,
  admin_email text not null default '',
  action text not null,
  category text not null default 'other' check (
    category in ('product', 'order', 'customer', 'coupon', 'refund', 'transaction', 'settings', 'inventory', 'other')
  ),
  related_record_id text not null default '',
  summary text not null default '',
  metadata jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists idx_admin_activity_logs_created_at
  on public.admin_activity_logs (created_at desc);
create index if not exists idx_admin_activity_logs_category
  on public.admin_activity_logs (category, created_at desc);

alter table public.admin_activity_logs enable row level security;

drop policy if exists admin_activity_logs_select on public.admin_activity_logs;
create policy admin_activity_logs_select
  on public.admin_activity_logs
  for select
  using (public.is_admin());

drop policy if exists admin_activity_logs_insert on public.admin_activity_logs;
create policy admin_activity_logs_insert
  on public.admin_activity_logs
  for insert
  with check (public.is_admin() and admin_id = auth.uid());

-- Append-only: no update or delete policies created for anyone via client API
revoke all on public.admin_activity_logs from public, anon;
grant select, insert on public.admin_activity_logs to authenticated;

-- -----------------------------------------------------------------------------
-- 7. PRIVILEGED ADMIN PAYMENT & REFUND RPCs (strict is_admin() + audit log)
-- -----------------------------------------------------------------------------

-- Explicitly confirm or fail a transaction payment WITHOUT altering fulfillment order status.
create or replace function public.admin_update_transaction_payment(
  p_transaction_id uuid,
  p_new_status text,
  p_gateway_reference text default '',
  p_notes text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_tx public.transactions%rowtype;
  v_ref text := nullif(trim(coalesce(p_gateway_reference, '')), '');
  v_order_payment_status text;
  v_admin_email text := '';
begin
  if not public.is_admin() then
    raise exception 'Administrator privileges are required.';
  end if;

  if p_new_status not in ('Successful', 'Failed', 'Pending') then
    raise exception 'Invalid payment status update. Use the Returns & Refunds workflow for refunds.';
  end if;

  select * into v_tx
  from public.transactions
  where id = p_transaction_id
  for update;

  if not found then
    raise exception 'Transaction not found.';
  end if;

  if v_tx.payment_status in ('Refunded', 'Partially Refunded') then
    raise exception 'Refunded transactions cannot be reverted here.';
  end if;

  if p_new_status = 'Successful' and v_tx.payment_method = 'Bank Transfer' and v_ref is null and v_tx.gateway_reference is null then
    raise exception 'Please enter the bank transfer reference number before confirming payment.';
  end if;

  if v_tx.payment_method = 'Card' and p_new_status = 'Successful' and v_ref is null and v_tx.gateway_reference is null then
    raise exception 'No online payment gateway is connected. Enter a verified gateway transaction reference to confirm a card payment.';
  end if;

  v_order_payment_status := case
    when p_new_status = 'Successful' then 'Paid'
    when p_new_status = 'Failed' then 'Failed'
    when v_tx.payment_method = 'COD' then 'Pending on Delivery'
    else 'Pending Payment'
  end;

  update public.transactions
  set
    payment_status = p_new_status,
    gateway_reference = coalesce(v_ref, gateway_reference),
    verified_at = case when p_new_status = 'Successful' then now() else verified_at end,
    confirmed_by = case when p_new_status = 'Successful' then auth.uid() else confirmed_by end,
    notes = case when length(trim(coalesce(p_notes, ''))) > 0 then trim(p_notes) else notes end,
    updated_at = now()
  where id = p_transaction_id
  returning * into v_tx;

  -- Update orders.payment_status ONLY; keep orders.status strictly independent!
  perform set_config('app.allow_order_payment_update', 'on', true);
  update public.orders
  set
    payment_status = v_order_payment_status,
    payment_reference = coalesce(v_ref, payment_reference),
    payment_confirmed_at = case when p_new_status = 'Successful' then now() else payment_confirmed_at end,
    updated_at = now()
  where id = v_tx.order_id;
  perform set_config('app.allow_order_payment_update', 'off', true);

  select email into v_admin_email from public.profiles where id = auth.uid();

  insert into public.admin_activity_logs (
    admin_id, admin_email, action, category, related_record_id, summary
  )
  values (
    auth.uid(),
    coalesce(v_admin_email, ''),
    format('Transaction marked %s', p_new_status),
    'transaction',
    v_tx.transaction_number,
    format('Order %s payment status set to %s%s', v_tx.order_number, p_new_status,
      case when v_ref is not null then format(' (Ref: %s)', v_ref) else '' end)
  );

  return jsonb_build_object(
    'id', v_tx.id,
    'payment_status', v_tx.payment_status,
    'order_payment_status', v_order_payment_status,
    'verified_at', v_tx.verified_at
  );
end;
$$;

revoke all on function public.admin_update_transaction_payment(uuid, text, text, text) from public, anon;
grant execute on function public.admin_update_transaction_payment(uuid, text, text, text) to authenticated;

-- Authorized manual/gateway refund confirmation RPC
create or replace function public.admin_confirm_refund(
  p_return_id uuid,
  p_refund_amount integer,
  p_refund_reference text default '',
  p_restock boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ret public.returns_refunds%rowtype;
  v_tx public.transactions%rowtype;
  v_safe_amount integer := greatest(0, coalesce(p_refund_amount, 0));
  v_total_refunded integer;
  v_next_tx_status text;
  v_next_order_payment_status text;
  v_admin_email text := '';
begin
  if not public.is_admin() then
    raise exception 'Administrator privileges are required.';
  end if;

  select * into v_ret
  from public.returns_refunds
  where id = p_return_id
  for update;

  if not found then
    raise exception 'Return request not found.';
  end if;

  if v_ret.return_status in ('Refunded', 'Completed', 'Rejected') then
    raise exception 'This return request has already been finalized (%).', v_ret.return_status;
  end if;

  if v_safe_amount <= 0 then
    raise exception 'Refund amount must be greater than PKR 0.';
  end if;

  if v_ret.transaction_id is not null then
    select * into v_tx
    from public.transactions
    where id = v_ret.transaction_id
    for update;
  else
    select * into v_tx
    from public.transactions
    where order_id = v_ret.order_id
    order by created_at desc
    limit 1
    for update;
  end if;

  if not found then
    raise exception 'Linked payment transaction not found for this order.';
  end if;

  if v_tx.payment_status not in ('Successful', 'Partially Refunded') then
    raise exception 'Only Successful or Partially Refunded payments can be refunded (current status: %).', v_tx.payment_status;
  end if;

  if v_tx.refund_amount + v_safe_amount > v_tx.amount then
    raise exception 'Refund exceeds remaining paid amount (PKR % remaining).', (v_tx.amount - v_tx.refund_amount);
  end if;

  v_total_refunded := v_tx.refund_amount + v_safe_amount;
  v_next_tx_status := case when v_total_refunded >= v_tx.amount then 'Refunded' else 'Partially Refunded' end;
  v_next_order_payment_status := v_next_tx_status;

  update public.transactions
  set
    refund_amount = v_total_refunded,
    refund_status = v_next_tx_status,
    payment_status = v_next_tx_status,
    updated_at = now()
  where id = v_tx.id;

  perform set_config('app.allow_order_payment_update', 'on', true);
  update public.orders
  set
    payment_status = v_next_order_payment_status,
    updated_at = now()
  where id = v_ret.order_id;
  perform set_config('app.allow_order_payment_update', 'off', true);

  update public.returns_refunds
  set
    transaction_id = v_tx.id,
    refund_amount = v_safe_amount,
    return_status = 'Refunded',
    refund_gateway_reference = nullif(trim(coalesce(p_refund_reference, '')), ''),
    refund_confirmed_by = auth.uid(),
    refund_confirmed_at = now(),
    restock_product = coalesce(p_restock, false),
    completed_at = now(),
    updated_at = now()
  where id = p_return_id
  returning * into v_ret;

  if coalesce(p_restock, false) and v_ret.product_id is not null then
    perform set_config('app.stock_change_reason', 'return_restock', true);
    update public.products
    set stock = stock + 1
    where id = v_ret.product_id;
    perform set_config('app.stock_change_reason', 'manual_adjustment', true);
  end if;

  select email into v_admin_email from public.profiles where id = auth.uid();

  insert into public.admin_activity_logs (
    admin_id, admin_email, action, category, related_record_id, summary
  )
  values (
    auth.uid(),
    coalesce(v_admin_email, ''),
    'Refund confirmed',
    'refund',
    v_ret.return_number,
    format('Confirmed PKR %s refund for order %s (%s)', v_safe_amount, v_ret.order_number, v_next_tx_status)
  );

  return jsonb_build_object(
    'return_id', v_ret.id,
    'return_status', v_ret.return_status,
    'transaction_status', v_next_tx_status,
    'total_refunded', v_total_refunded
  );
end;
$$;

revoke all on function public.admin_confirm_refund(uuid, integer, text, boolean) from public, anon;
grant execute on function public.admin_confirm_refund(uuid, integer, text, boolean) to authenticated;

-- -----------------------------------------------------------------------------
-- 8. REALTIME PUBLICATION (idempotent)
-- -----------------------------------------------------------------------------
do $$
declare
  v_table text;
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    foreach v_table in array array[
      'transactions',
      'returns_refunds',
      'inventory_movements',
      'cart_events',
      'admin_activity_logs'
    ]
    loop
      if not exists (
        select 1 from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = v_table
      ) then
        execute format('alter publication supabase_realtime add table public.%I', v_table);
      end if;
    end loop;
  end if;
end $$;
