-- =============================================================================
-- Migration 005: Service-Role Gateway Verification RPCs (EasyPaisa)
-- =============================================================================
-- Additive and idempotent. Does NOT create duplicate tables or modify existing
-- records. Reuses public.orders, public.transactions, and public.admin_activity_logs
-- created in migrations 001–004.
-- Run this once in Supabase Dashboard -> SQL Editor AFTER migration 004.
-- =============================================================================

-- Safely updates public.orders.payment_status ONLY (never touches fulfillment status)
-- Restricted strictly to service_role (invoked only from verify-payment Edge Function).
create or replace function public.gateway_sync_order_payment_status(
  p_order_id uuid,
  p_payment_status text,
  p_payment_provider text default null,
  p_payment_reference text default null,
  p_verified boolean default false
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_payment_status not in (
    'Pending Payment',
    'Pending on Delivery',
    'Paid',
    'Failed',
    'Refunded',
    'Partially Refunded',
    'Cancelled'
  ) then
    raise exception 'Invalid order payment status: %', p_payment_status;
  end if;

  perform set_config('app.allow_order_payment_update', 'on', true);
  update public.orders
  set
    payment_status = p_payment_status,
    payment_provider = coalesce(nullif(trim(coalesce(p_payment_provider, '')), ''), payment_provider),
    payment_reference = coalesce(nullif(trim(coalesce(p_payment_reference, '')), ''), payment_reference),
    payment_confirmed_at = case when coalesce(p_verified, false) then now() else payment_confirmed_at end,
    updated_at = now()
  where id = p_order_id;
  perform set_config('app.allow_order_payment_update', 'off', true);
end;
$$;

revoke all on function public.gateway_sync_order_payment_status(uuid, text, text, text, boolean)
  from public, anon, authenticated;
grant execute on function public.gateway_sync_order_payment_status(uuid, text, text, text, boolean)
  to service_role;

-- Idempotent signed webhook payment verification RPC for EasyPaisa.
-- Verifies exact authoritative PKR amount, prevents duplicate webhook replay,
-- updates public.transactions AND public.orders.payment_status ONLY (keeping
-- fulfillment orders.status strictly independent), and appends an audit log entry.
create or replace function public.gateway_record_payment_verification(
  p_order_number text,
  p_payment_gateway text,
  p_gateway_reference text,
  p_webhook_event_id text,
  p_new_status text,
  p_amount_pkr integer,
  p_notes text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_tx public.transactions%rowtype;
  v_ref text := nullif(trim(coalesce(p_gateway_reference, '')), '');
  v_event_id text := nullif(trim(coalesce(p_webhook_event_id, '')), '');
  v_order_payment_status text;
begin
  if p_new_status not in ('Successful', 'Failed') then
    raise exception 'Invalid gateway verification status: %', p_new_status;
  end if;
  if v_ref is null or v_event_id is null then
    raise exception 'Gateway reference and webhook event ID are required.';
  end if;

  -- Idempotency check: return cleanly if this exact webhook event was already processed
  select * into v_tx
  from public.transactions
  where webhook_event_id = v_event_id
  limit 1;

  if found then
    return jsonb_build_object(
      'already_processed', true,
      'transaction_id', v_tx.id,
      'transaction_number', v_tx.transaction_number,
      'payment_status', v_tx.payment_status
    );
  end if;

  select * into v_order
  from public.orders
  where order_number = trim(coalesce(p_order_number, ''))
  for update;

  if not found then
    raise exception 'Order % not found.', p_order_number;
  end if;

  if v_order.payment_method = 'COD' then
    raise exception 'COD orders cannot be settled through an online gateway webhook.';
  end if;

  -- Verify authoritative PKR amount when confirming Successful payment
  if p_new_status = 'Successful' and coalesce(p_amount_pkr, 0) <> v_order.total then
    raise exception 'Payment amount mismatch: expected PKR %, received PKR %.', v_order.total, coalesce(p_amount_pkr, 0);
  end if;

  select * into v_tx
  from public.transactions
  where order_id = v_order.id
  order by created_at desc
  limit 1
  for update;

  if not found then
    raise exception 'Linked transaction record not found for order %.', v_order.order_number;
  end if;

  if v_tx.payment_status in ('Refunded', 'Partially Refunded') then
    raise exception 'Cannot overwrite a refunded transaction.';
  end if;

  v_order_payment_status := case
    when p_new_status = 'Successful' then 'Paid'
    else 'Failed'
  end;

  update public.transactions
  set
    payment_gateway = trim(p_payment_gateway),
    payment_status = p_new_status,
    gateway_reference = v_ref,
    webhook_event_id = v_event_id,
    verified_at = case when p_new_status = 'Successful' then now() else verified_at end,
    notes = case when length(trim(coalesce(p_notes, ''))) > 0 then trim(p_notes) else notes end,
    updated_at = now()
  where id = v_tx.id
  returning * into v_tx;

  perform set_config('app.allow_order_payment_update', 'on', true);
  update public.orders
  set
    payment_status = v_order_payment_status,
    payment_provider = trim(p_payment_gateway),
    payment_reference = v_ref,
    payment_confirmed_at = case when p_new_status = 'Successful' then now() else payment_confirmed_at end,
    updated_at = now()
  where id = v_order.id;
  perform set_config('app.allow_order_payment_update', 'off', true);

  insert into public.admin_activity_logs (
    admin_id, admin_email, action, category, related_record_id, summary
  )
  values (
    null,
    'payment-webhook',
    format('%s webhook: %s', trim(p_payment_gateway), p_new_status),
    'transaction',
    v_tx.transaction_number,
    format('Verified %s callback for order %s (Ref: %s, PKR %s)', trim(p_payment_gateway), v_order.order_number, v_ref, v_order.total)
  );

  return jsonb_build_object(
    'already_processed', false,
    'transaction_id', v_tx.id,
    'transaction_number', v_tx.transaction_number,
    'order_number', v_order.order_number,
    'payment_status', v_tx.payment_status,
    'order_payment_status', v_order_payment_status
  );
end;
$$;

revoke all on function public.gateway_record_payment_verification(text, text, text, text, text, integer, text)
  from public, anon, authenticated;
grant execute on function public.gateway_record_payment_verification(text, text, text, text, text, integer, text)
  to service_role;
