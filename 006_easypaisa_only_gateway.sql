-- =============================================================================
-- Migration 006: EasyPaisa-Only Online Payment Gateway Support
-- =============================================================================
-- Additive and idempotent. Preserves ALL existing orders, historical transaction
-- records (including legacy 'Card' rows), products, settings, and RLS policies.
-- Does NOT store any EasyPaisa Store ID, Hash Key, or secret credentials in
-- ordinary database tables — secrets live exclusively in Supabase Edge Function Secrets.
-- Run this once in Supabase Dashboard -> SQL Editor AFTER migrations 001–005.
-- =============================================================================

-- 1. Allow 'EasyPaisa' alongside existing methods (keeping 'Card' for historical rows)
alter table public.orders
  drop constraint if exists orders_payment_method_check;

alter table public.orders
  add constraint orders_payment_method_check
  check (payment_method in ('EasyPaisa', 'Bank Transfer', 'COD', 'Card'));

alter table public.transactions
  drop constraint if exists transactions_payment_method_check;

alter table public.transactions
  add constraint transactions_payment_method_check
  check (payment_method in ('EasyPaisa', 'Bank Transfer', 'COD', 'Card'));

-- 2. Update default enabled payment methods for future installs (preserves existing row 1)
alter table public.store_settings
  alter column enabled_payment_methods set default '["EasyPaisa","Bank Transfer","COD"]'::jsonb;

-- 3. Update transaction sync trigger so new EasyPaisa orders map to 'EasyPaisa' gateway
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
      when new.payment_method = 'EasyPaisa' then 'EasyPaisa'
      else 'Legacy Card Order'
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

-- 4. Update public.place_order to accept EasyPaisa Online Payment alongside Bank Transfer & COD
create or replace function public.place_order(
  p_customer_name text,
  p_customer_email text,
  p_customer_phone text,
  p_shipping_address jsonb,
  p_shipping_method text,
  p_wrapping_option text,
  p_payment_method text,
  p_order_gift_message text,
  p_coupon_code text,
  p_items jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user_id uuid := auth.uid();
  v_settings public.store_settings%rowtype;
  v_coupon public.coupons%rowtype;
  v_coupon_code text := nullif(upper(trim(coalesce(p_coupon_code, ''))), '');
  v_free_ship_by_coupon boolean := false;
  v_shipping_method text;
  v_wrapping_option text;
  v_payment_method text;
  v_payment_status text;
  v_payment_provider text;
  v_order_id uuid;
  v_order_number text;
  v_subtotal integer := 0;
  v_discount integer := 0;
  v_shipping integer := 0;
  v_wrapping integer := 0;
  v_tax integer := 0;
  v_total integer := 0;
  v_qty_by_product jsonb := '{}'::jsonb;
  v_item jsonb;
  v_prod public.products%rowtype;
  v_prod_id text;
  v_raw_qty text;
  v_qty integer;
  v_cum_qty integer;
  v_variant_id text;
  v_variant_matched boolean;
  v_variant_label text;
  v_variant_delta integer;
  v_variant jsonb;
  v_unit_price integer;
  v_img text;
begin
  if nullif(trim(coalesce(p_customer_name, '')), '') is null then
    raise exception 'Customer name is required.';
  end if;

  if coalesce(trim(p_customer_email), '') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception 'A valid email address is required.';
  end if;

  if p_shipping_method not in ('standard', 'express') then
    raise exception 'Invalid shipping method.';
  end if;
  v_shipping_method := p_shipping_method;

  if p_wrapping_option not in ('standard_linen', 'keepsake_box') then
    raise exception 'Invalid gift wrapping option.';
  end if;
  v_wrapping_option := p_wrapping_option;

  if p_payment_method not in ('EasyPaisa', 'Bank Transfer', 'COD', 'Card') then
    raise exception 'Invalid payment method.';
  end if;
  v_payment_method := p_payment_method;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Order must contain at least one item.';
  end if;

  if jsonb_array_length(p_items) > 50 then
    raise exception 'An order cannot exceed 50 line items.';
  end if;

  select * into v_settings
  from public.store_settings
  where id = 1;

  if not found then
    raise exception 'Store pricing settings are not configured.';
  end if;

  if not (coalesce(v_settings.enabled_payment_methods, '["EasyPaisa","Bank Transfer","COD"]'::jsonb) ? v_payment_method) then
    raise exception '% is currently disabled for checkout.', v_payment_method;
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_prod_id := nullif(trim(coalesce(v_item ->> 'product_id', '')), '');
    if v_prod_id is null then
      raise exception 'Each order item must specify a product.';
    end if;

    v_raw_qty := trim(coalesce(v_item ->> 'quantity', ''));
    if v_raw_qty !~ '^[0-9]+$' then
      raise exception 'Item quantity must be a positive whole number.';
    end if;

    v_qty := v_raw_qty::integer;
    if v_qty < 1 or v_qty > 99 then
      raise exception 'Item quantity must be between 1 and 99.';
    end if;

    select * into v_prod
    from public.products
    where id = v_prod_id
      and status = 'Active'
    for update;

    if not found then
      raise exception 'One of the requested products is no longer available.';
    end if;

    v_cum_qty := coalesce((v_qty_by_product ->> v_prod_id)::integer, 0) + v_qty;
    if v_prod.stock < v_cum_qty then
      raise exception 'Insufficient stock for % (% left).', v_prod.name, v_prod.stock;
    end if;
    v_qty_by_product := jsonb_set(v_qty_by_product, array[v_prod_id], to_jsonb(v_cum_qty));

    v_variant_id := nullif(trim(coalesce(v_item ->> 'variant_id', '')), '');
    v_variant_delta := 0;
    if v_variant_id is not null then
      v_variant_matched := false;
      for v_variant in select * from jsonb_array_elements(v_prod.variants)
      loop
        if (v_variant ->> 'id') = v_variant_id then
          v_variant_matched := true;
          v_variant_delta := coalesce((v_variant ->> 'priceDelta')::integer, 0);
          exit;
        end if;
      end loop;

      if not v_variant_matched then
        raise exception 'Selected option is no longer valid for %.', v_prod.name;
      end if;
    end if;

    v_unit_price := greatest(0, v_prod.price + v_variant_delta);
    v_subtotal := v_subtotal + (v_unit_price * v_qty);
  end loop;

  if v_coupon_code is not null then
    select * into v_coupon
    from public.coupons
    where code = v_coupon_code
    for update;

    if not found or not v_coupon.active then
      raise exception 'Promo code % is invalid or no longer active.', v_coupon_code;
    end if;

    if v_coupon.expires_at is not null and v_coupon.expires_at <= now() then
      raise exception 'Promo code % has expired.', v_coupon_code;
    end if;

    if v_coupon.max_uses is not null and v_coupon.usage_count >= v_coupon.max_uses then
      raise exception 'Promo code % has reached its usage limit.', v_coupon_code;
    end if;

    if v_subtotal < v_coupon.min_order then
      raise exception 'Promo code % requires a minimum subtotal of PKR %.', v_coupon_code, v_coupon.min_order;
    end if;

    if v_coupon.discount_type = 'percent' then
      v_discount := round((v_subtotal * v_coupon.value) / 100.0)::integer;
      if v_coupon.max_discount is not null then
        v_discount := least(v_discount, v_coupon.max_discount);
      end if;
      v_discount := least(v_discount, v_subtotal);
    elsif v_coupon.discount_type = 'fixed' then
      v_discount := least(v_subtotal, round(v_coupon.value)::integer);
    elsif v_coupon.discount_type = 'free_shipping' then
      v_free_ship_by_coupon := true;
      v_discount := 0;
    end if;

    update public.coupons
    set usage_count = usage_count + 1
    where id = v_coupon.id;
  end if;

  if v_shipping_method = 'express' then
    v_shipping := v_settings.express_shipping_rate;
  elsif v_subtotal >= v_settings.free_shipping_threshold or v_free_ship_by_coupon then
    v_shipping := 0;
  else
    v_shipping := v_settings.standard_shipping_rate;
  end if;

  if v_wrapping_option = 'keepsake_box' then
    v_wrapping := v_settings.keepsake_box_price;
  else
    v_wrapping := 0;
  end if;

  v_tax := round(greatest(0, v_subtotal - v_discount) * (v_settings.tax_rate_percent / 100.0))::integer;
  v_total := greatest(0, v_subtotal - v_discount + v_shipping + v_wrapping + v_tax);

  if v_payment_method in ('EasyPaisa', 'Bank Transfer', 'Card') then
    v_payment_status := 'Pending Payment';
  else
    v_payment_status := 'Pending on Delivery';
  end if;

  v_payment_provider := case
    when v_payment_method = 'EasyPaisa' then 'EasyPaisa'
    when v_payment_method = 'Bank Transfer' then 'Manual Bank Transfer'
    when v_payment_method = 'COD' then 'Cash on Delivery'
    else 'Legacy Card Order'
  end;

  v_order_number := 'AM-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 6));

  insert into public.orders (
    order_number,
    user_id,
    customer_name,
    customer_email,
    customer_phone,
    shipping_address,
    subtotal,
    discount,
    coupon_code,
    shipping_cost,
    shipping_method,
    wrapping_option,
    wrapping_cost,
    tax,
    total,
    payment_method,
    payment_status,
    payment_provider,
    payment_confirmed_at,
    order_gift_message,
    status
  )
  values (
    v_order_number,
    v_user_id,
    trim(p_customer_name),
    lower(trim(p_customer_email)),
    coalesce(trim(p_customer_phone), ''),
    coalesce(p_shipping_address, '{}'::jsonb),
    v_subtotal,
    v_discount,
    v_coupon_code,
    v_shipping,
    v_shipping_method,
    v_wrapping_option,
    v_wrapping,
    v_tax,
    v_total,
    v_payment_method,
    v_payment_status,
    v_payment_provider,
    null,
    nullif(trim(coalesce(p_order_gift_message, '')), ''),
    'Pending'
  )
  returning id into v_order_id;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_prod_id := trim(v_item ->> 'product_id');
    v_qty := (trim(v_item ->> 'quantity'))::integer;

    select * into v_prod from public.products where id = v_prod_id;

    v_variant_id := nullif(trim(coalesce(v_item ->> 'variant_id', '')), '');
    v_variant_delta := 0;
    v_variant_label := nullif(trim(coalesce(v_item ->> 'variant_label', '')), '');
    if v_variant_id is not null then
      for v_variant in select * from jsonb_array_elements(v_prod.variants)
      loop
        if (v_variant ->> 'id') = v_variant_id then
          v_variant_delta := coalesce((v_variant ->> 'priceDelta')::integer, 0);
          v_variant_label := coalesce(nullif(trim(v_variant ->> 'label'), ''), v_variant_label);
          exit;
        end if;
      end loop;
    end if;

    v_unit_price := greatest(0, v_prod.price + v_variant_delta);

    select url into v_img
    from public.product_images
    where product_id = v_prod.id
    order by is_primary desc, sort_order asc
    limit 1;

    insert into public.order_items (
      order_id,
      product_id,
      sku,
      name,
      slug,
      image,
      variant_label,
      quantity,
      unit_price,
      personalization_text,
      gift_note
    )
    values (
      v_order_id,
      v_prod.id,
      v_prod.sku,
      v_prod.name,
      v_prod.slug,
      coalesce(v_img, ''),
      v_variant_label,
      v_qty,
      v_unit_price,
      nullif(trim(coalesce(v_item ->> 'personalization_text', '')), ''),
      nullif(trim(coalesce(v_item ->> 'gift_note', '')), '')
    );

    update public.products
    set stock = greatest(0, stock - v_qty)
    where id = v_prod.id;
  end loop;

  if v_user_id is not null then
    delete from public.cart_items where user_id = v_user_id;
  end if;

  return jsonb_build_object(
    'id', v_order_id,
    'order_number', v_order_number,
    'subtotal', v_subtotal,
    'discount', v_discount,
    'coupon_code', v_coupon_code,
    'shipping_cost', v_shipping,
    'wrapping_cost', v_wrapping,
    'tax', v_tax,
    'total', v_total,
    'payment_method', v_payment_method,
    'payment_status', v_payment_status,
    'status', 'Pending'
  );
end;
$$;

revoke all on function public.place_order(
  text, text, text, jsonb, text, text, text, text, text, jsonb
) from public;
grant execute on function public.place_order(
  text, text, text, jsonb, text, text, text, text, text, jsonb
) to anon, authenticated;

-- 5. Require verified reference for EasyPaisa and Bank Transfer in admin RPC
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

  if p_new_status = 'Successful' and v_tx.payment_method in ('EasyPaisa', 'Card') and v_ref is null and v_tx.gateway_reference is null then
    raise exception 'Please enter the verified EasyPaisa transaction reference before confirming payment.';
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
