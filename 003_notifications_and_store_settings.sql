-- =============================================================================
-- Migration 003: Admin Notifications & Persistent Store Settings
-- =============================================================================
-- Additive and idempotent. Does NOT delete or overwrite existing products,
-- categories, orders, customer accounts, or pricing settings.
-- Run this in Supabase Dashboard -> SQL Editor.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. EXTEND public.store_settings (preserves all existing numeric columns)
-- -----------------------------------------------------------------------------
alter table public.store_settings
  add column if not exists store_name text not null default 'Alder & Moss',
  add column if not exists tagline text not null default 'Small-batch handmade gifts crafted in Vermont',
  add column if not exists logo_url text not null default '',
  add column if not exists logo_storage_path text not null default '',
  add column if not exists announcement_text text not null default 'Complimentary linen gift wrapping on every order · Free standard shipping over PKR 20,000',
  add column if not exists announcement_enabled boolean not null default true,
  add column if not exists support_email text not null default 'hello@alderandmoss.studio',
  add column if not exists support_phone text not null default '+1 (802) 555-0148',
  add column if not exists whatsapp_number text not null default '',
  add column if not exists studio_address text not null default '114 River Mill Lane, Brattleboro, VT 05301',
  add column if not exists studio_hours text not null default 'Tuesday – Saturday, 9:00 AM – 5:30 PM EST',
  add column if not exists store_description text not null default '',
  add column if not exists about_store text not null default '',
  add column if not exists business_info text not null default '',
  add column if not exists support_info text not null default '',
  add column if not exists currency text not null default 'PKR',
  add column if not exists enabled_payment_methods jsonb not null default '["COD","Bank Transfer","Card"]'::jsonb,
  add column if not exists bank_transfer_details text not null default '';

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'store_settings_currency_check'
      and conrelid = 'public.store_settings'::regclass
  ) then
    alter table public.store_settings
      add constraint store_settings_currency_check
      check (currency ~ '^[A-Z]{3}$');
  end if;

  if not exists (
    select 1 from pg_constraint
    where conname = 'store_settings_payment_methods_check'
      and conrelid = 'public.store_settings'::regclass
  ) then
    alter table public.store_settings
      add constraint store_settings_payment_methods_check
      check (
        jsonb_typeof(enabled_payment_methods) = 'array'
        and jsonb_array_length(enabled_payment_methods) >= 1
      );
  end if;
end $$;

-- Ensure single config row exists without modifying existing values
insert into public.store_settings (id)
values (1)
on conflict (id) do nothing;

-- Reinforce RLS: public read, admin-only write
alter table public.store_settings enable row level security;

drop policy if exists store_settings_public_read on public.store_settings;
create policy store_settings_public_read
  on public.store_settings
  for select
  using (true);

drop policy if exists store_settings_admin_write on public.store_settings;
create policy store_settings_admin_write
  on public.store_settings
  for all
  using (public.is_admin())
  with check (public.is_admin());

grant select on public.store_settings to anon, authenticated;
grant insert, update on public.store_settings to authenticated;

-- -----------------------------------------------------------------------------
-- 2. SUPPORT 'Bank Transfer' PAYMENT METHOD ON ORDERS & place_order RPC
-- -----------------------------------------------------------------------------
alter table public.orders
  drop constraint if exists orders_payment_method_check;

alter table public.orders
  add constraint orders_payment_method_check
  check (payment_method in ('Card', 'COD', 'Bank Transfer'));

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
  -- Input validation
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

  if p_payment_method not in ('Card', 'COD', 'Bank Transfer') then
    raise exception 'Invalid payment method.';
  end if;
  v_payment_method := p_payment_method;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Order must contain at least one item.';
  end if;

  if jsonb_array_length(p_items) > 50 then
    raise exception 'An order cannot exceed 50 line items.';
  end if;

  -- Load authoritative pricing & payment settings
  select * into v_settings
  from public.store_settings
  where id = 1;

  if not found then
    raise exception 'Store pricing settings are not configured.';
  end if;

  -- Enforce enabled payment methods configured by the admin
  if not (coalesce(v_settings.enabled_payment_methods, '["COD","Bank Transfer","Card"]'::jsonb) ? v_payment_method) then
    raise exception '% is currently disabled for checkout.', v_payment_method;
  end if;

  -- Pass 1: Lock products, validate variants & cumulative stock, compute authoritative subtotal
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

  -- Server-side coupon validation & discount calculation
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

  -- Server-side shipping calculation
  if v_shipping_method = 'express' then
    v_shipping := v_settings.express_shipping_rate;
  elsif v_subtotal >= v_settings.free_shipping_threshold or v_free_ship_by_coupon then
    v_shipping := 0;
  else
    v_shipping := v_settings.standard_shipping_rate;
  end if;

  -- Server-side gift wrapping calculation
  if v_wrapping_option = 'keepsake_box' then
    v_wrapping := v_settings.keepsake_box_price;
  else
    v_wrapping := 0;
  end if;

  -- Server-side tax calculation (taxable amount = subtotal after discount)
  v_tax := round(greatest(0, v_subtotal - v_discount) * (v_settings.tax_rate_percent / 100.0))::integer;
  v_total := greatest(0, v_subtotal - v_discount + v_shipping + v_wrapping + v_tax);

  -- Never mark Card or Bank Transfer orders Paid here; payment must be confirmed separately
  if v_payment_method in ('Card', 'Bank Transfer') then
    v_payment_status := 'Pending Payment';
  else
    v_payment_status := 'Pending on Delivery';
  end if;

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
    null,
    nullif(trim(coalesce(p_order_gift_message, '')), ''),
    'Pending'
  )
  returning id into v_order_id;

  -- Pass 2: Insert authoritative line items & decrement product stock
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

-- -----------------------------------------------------------------------------
-- 3. ADMIN NOTIFICATIONS TABLE (STRICT ADMIN-ONLY RLS)
-- -----------------------------------------------------------------------------
create table if not exists public.admin_notifications (
  id uuid primary key default gen_random_uuid(),
  type text not null default 'order' check (type in ('order', 'inquiry', 'stock', 'system')),
  title text not null,
  message text not null default '',
  related_order_id uuid references public.orders (id) on delete set null,
  is_read boolean not null default false,
  read_at timestamptz,
  created_at timestamptz not null default now()
);

create index if not exists idx_admin_notifications_created_at
  on public.admin_notifications (created_at desc);

create index if not exists idx_admin_notifications_is_read
  on public.admin_notifications (is_read, created_at desc);

alter table public.admin_notifications enable row level security;

drop policy if exists admin_notifications_admin_only on public.admin_notifications;
create policy admin_notifications_admin_only
  on public.admin_notifications
  for all
  using (public.is_admin())
  with check (public.is_admin());

revoke all on public.admin_notifications from public, anon;
grant select, insert, update, delete on public.admin_notifications to authenticated;

-- Automatically record an admin notification whenever a new real order is placed.
-- Runs as definer so customer/guest checkouts can trigger the record without reading the table.
create or replace function public.notify_admin_new_order()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.admin_notifications (
    type,
    title,
    message,
    related_order_id,
    is_read
  )
  values (
    'order',
    format('New order %s', new.order_number),
    format(
      '%s placed an order for PKR %s via %s (%s).',
      coalesce(nullif(trim(new.customer_name), ''), 'Customer'),
      to_char(coalesce(new.total, 0), 'FM999,999,999'),
      new.payment_method,
      new.payment_status
    ),
    new.id,
    false
  );
  return new;
end;
$$;

drop trigger if exists trg_notify_admin_new_order on public.orders;
create trigger trg_notify_admin_new_order
  after insert on public.orders
  for each row execute function public.notify_admin_new_order();

-- Enable Supabase Realtime safely for admin_notifications and store_settings
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'admin_notifications'
    ) then
      alter publication supabase_realtime add table public.admin_notifications;
    end if;

    if not exists (
      select 1 from pg_publication_tables
      where pubname = 'supabase_realtime'
        and schemaname = 'public'
        and tablename = 'store_settings'
    ) then
      alter publication supabase_realtime add table public.store_settings;
    end if;
  end if;
end $$;
