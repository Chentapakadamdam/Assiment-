-- =============================================================================
-- Alder & Moss — Supabase Database & Storage Migration (001)
-- Run this once in the Supabase Dashboard -> SQL Editor.
-- Contains NO API keys and NO passwords.
--
-- Security guarantees enforced at the database layer:
--   * Card payments are created as 'Pending Payment' and are NEVER marked
--     'Paid' until confirmed by a trusted backend/webhook using service_role.
--   * Cash on Delivery (COD) orders are created as 'Pending on Delivery'.
--   * Discounts, shipping costs, wrapping costs, taxes, and order totals are
--     calculated strictly on the server from authoritative tables.
--   * Row Level Security (RLS) restricts private data and admin operations.
-- =============================================================================

create extension if not exists pgcrypto;

-- -----------------------------------------------------------------------------
-- 1. TABLES
-- -----------------------------------------------------------------------------

-- Customer & Owner Profiles (linked 1:1 to auth.users; NEVER stores passwords)
create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  name text not null default '',
  email text not null unique,
  phone text default '',
  address text default '',
  city text default '',
  state text default '',
  postal_code text default '',
  country text default 'Pakistan',
  role text not null default 'customer' check (role in ('customer', 'admin')),
  newsletter_opt_in boolean not null default true,
  notes text default '',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Categories (text primary key preserves existing IDs like 'cat-ceramics')
create table if not exists public.categories (
  id text primary key,
  name text not null,
  slug text not null unique,
  description text not null default '',
  image text not null default '',
  accent_note text not null default '',
  subcategories jsonb not null default '[]'::jsonb,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Products (text primary key preserves existing IDs like 'prod-1')
create table if not exists public.products (
  id text primary key,
  sku text not null unique,
  name text not null,
  slug text not null unique,
  category_id text references public.categories (id) on delete set null,
  subcategory_id text default '',
  price integer not null check (price >= 0),
  compare_at_price integer check (compare_at_price is null or compare_at_price >= 0),
  stock integer not null default 0 check (stock >= 0),
  status text not null default 'Active' check (status in ('Active', 'Draft', 'Archived')),
  short_description text not null default '',
  description text not null default '',
  materials jsonb not null default '[]'::jsonb,
  dimensions text not null default '',
  care_instructions text not null default '',
  origin_note text not null default '',
  occasions jsonb not null default '[]'::jsonb,
  variants jsonb not null default '[]'::jsonb,
  personalizable boolean not null default false,
  personalization_label text,
  featured boolean not null default false,
  bestseller boolean not null default false,
  kicker text,
  rating numeric(3, 2) not null default 5.0,
  review_count integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- Product Images (stores Supabase Storage bucket paths and resolved URLs)
create table if not exists public.product_images (
  id uuid primary key default gen_random_uuid(),
  product_id text not null references public.products (id) on delete cascade,
  storage_path text not null,
  url text not null,
  alt_text text not null default '',
  is_primary boolean not null default false,
  sort_order integer not null default 0,
  created_at timestamptz not null default now()
);

create index if not exists idx_product_images_product_id on public.product_images (product_id);

-- Authoritative Store Pricing Settings (single-row config used by server RPCs)
create table if not exists public.store_settings (
  id integer primary key default 1 check (id = 1),
  free_shipping_threshold integer not null default 20000 check (free_shipping_threshold >= 0),
  standard_shipping_rate integer not null default 450 check (standard_shipping_rate >= 0),
  express_shipping_rate integer not null default 950 check (express_shipping_rate >= 0),
  keepsake_box_price integer not null default 1200 check (keepsake_box_price >= 0),
  tax_rate_percent numeric(5, 2) not null default 6.00 check (tax_rate_percent >= 0 and tax_rate_percent <= 100),
  updated_at timestamptz not null default now()
);

insert into public.store_settings (
  id,
  free_shipping_threshold,
  standard_shipping_rate,
  express_shipping_rate,
  keepsake_box_price,
  tax_rate_percent
)
values (1, 20000, 450, 950, 1200, 6.00)
on conflict (id) do nothing;

-- Authoritative Coupons (validated server-side; not publicly listable)
create table if not exists public.coupons (
  id text primary key,
  code text not null unique check (code = upper(trim(code)) and length(code) > 0),
  description text not null default '',
  discount_type text not null check (discount_type in ('percent', 'fixed', 'free_shipping')),
  value numeric(12, 2) not null default 0 check (value >= 0),
  min_order integer not null default 0 check (min_order >= 0),
  max_discount integer check (max_discount is null or max_discount >= 0),
  max_uses integer check (max_uses is null or max_uses > 0),
  expires_at timestamptz,
  active boolean not null default true,
  usage_count integer not null default 0 check (usage_count >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint coupons_percent_max_100 check (discount_type <> 'percent' or value <= 100)
);

insert into public.coupons (
  id,
  code,
  description,
  discount_type,
  value,
  min_order,
  max_discount,
  max_uses,
  expires_at,
  active,
  usage_count
)
values
  ('cpn-1', 'WELCOME10', '10% off your first studio order', 'percent', 10, 10000, null, null, '2027-06-30T23:59:59Z'::timestamptz, true, 0),
  ('cpn-2', 'GIFT15', '15% off curated gift orders over PKR 28,000', 'percent', 15, 28000, null, null, '2027-03-31T23:59:59Z'::timestamptz, true, 0),
  ('cpn-3', 'FREESHIP', 'Complimentary standard shipping on any order', 'free_shipping', 0, 0, null, null, '2027-04-15T23:59:59Z'::timestamptz, true, 0)
on conflict (id) do nothing;

-- Orders (never stores raw card numbers or CVCs; payment status tracks verified confirmation)
create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  order_number text not null unique,
  user_id uuid references auth.users (id) on delete set null,
  customer_name text not null,
  customer_email text not null,
  customer_phone text not null default '',
  shipping_address jsonb not null default '{}'::jsonb,
  subtotal integer not null default 0 check (subtotal >= 0),
  discount integer not null default 0 check (discount >= 0),
  coupon_code text,
  shipping_cost integer not null default 0 check (shipping_cost >= 0),
  shipping_method text not null default 'standard' check (shipping_method in ('standard', 'express')),
  wrapping_option text not null default 'standard_linen' check (wrapping_option in ('standard_linen', 'keepsake_box')),
  wrapping_cost integer not null default 0 check (wrapping_cost >= 0),
  tax integer not null default 0 check (tax >= 0),
  total integer not null default 0 check (total >= 0),
  payment_method text not null default 'COD' check (payment_method in ('Card', 'COD')),
  payment_status text not null default 'Pending on Delivery' check (
    payment_status in ('Pending Payment', 'Pending on Delivery', 'Paid', 'Failed', 'Refunded', 'Cancelled')
  ),
  payment_provider text,
  payment_reference text,
  payment_confirmed_at timestamptz,
  order_gift_message text,
  status text not null default 'Pending' check (status in ('Pending', 'Processing', 'Packed', 'Shipped', 'Delivered', 'Cancelled')),
  tracking_number text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists idx_orders_user_id on public.orders (user_id);
create index if not exists idx_orders_created_at on public.orders (created_at desc);
create index if not exists idx_orders_payment_status on public.orders (payment_status);

-- Order Items
create table if not exists public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete cascade,
  product_id text references public.products (id) on delete set null,
  sku text not null default '',
  name text not null,
  slug text not null default '',
  image text not null default '',
  variant_label text,
  quantity integer not null check (quantity > 0),
  unit_price integer not null check (unit_price >= 0),
  personalization_text text,
  gift_note text,
  created_at timestamptz not null default now()
);

create index if not exists idx_order_items_order_id on public.order_items (order_id);

-- Cart Items (persisted per authenticated customer; unit_price is display cache only)
create table if not exists public.cart_items (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  item_key text not null,
  product_id text not null references public.products (id) on delete cascade,
  variant_id text,
  variant_label text,
  quantity integer not null default 1 check (quantity > 0),
  unit_price integer not null check (unit_price >= 0),
  personalization_text text,
  gift_note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (user_id, item_key)
);

create index if not exists idx_cart_items_user_id on public.cart_items (user_id);

-- Wishlist (persisted per authenticated customer)
create table if not exists public.wishlist (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  product_id text not null references public.products (id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (user_id, product_id)
);

create index if not exists idx_wishlist_user_id on public.wishlist (user_id);

-- -----------------------------------------------------------------------------
-- 2. HELPER FUNCTIONS & TRIGGERS
-- -----------------------------------------------------------------------------

-- Checks whether the currently authenticated user is the store owner (admin).
-- Runs with definer privileges to avoid RLS recursion on public.profiles.
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.profiles
    where id = auth.uid()
      and role = 'admin'
  );
$$;

revoke all on function public.is_admin() from public;
grant execute on function public.is_admin() to anon, authenticated;

-- Reads the caller's role without triggering RLS recursion on public.profiles
create or replace function public.current_user_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select role from public.profiles where id = auth.uid();
$$;

revoke all on function public.current_user_role() from public;
grant execute on function public.current_user_role() to authenticated;

-- Automatically update updated_at timestamp
create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists trg_profiles_updated_at on public.profiles;
create trigger trg_profiles_updated_at
  before update on public.profiles
  for each row execute function public.set_updated_at();

drop trigger if exists trg_categories_updated_at on public.categories;
create trigger trg_categories_updated_at
  before update on public.categories
  for each row execute function public.set_updated_at();

drop trigger if exists trg_products_updated_at on public.products;
create trigger trg_products_updated_at
  before update on public.products
  for each row execute function public.set_updated_at();

drop trigger if exists trg_store_settings_updated_at on public.store_settings;
create trigger trg_store_settings_updated_at
  before update on public.store_settings
  for each row execute function public.set_updated_at();

drop trigger if exists trg_coupons_updated_at on public.coupons;
create trigger trg_coupons_updated_at
  before update on public.coupons
  for each row execute function public.set_updated_at();

drop trigger if exists trg_orders_updated_at on public.orders;
create trigger trg_orders_updated_at
  before update on public.orders
  for each row execute function public.set_updated_at();

drop trigger if exists trg_cart_items_updated_at on public.cart_items;
create trigger trg_cart_items_updated_at
  before update on public.cart_items
  for each row execute function public.set_updated_at();

-- Automatically create a customer profile on every new auth.users signup.
-- Always hardcodes role = 'customer' so clients can NEVER self-assign admin.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (
    id,
    name,
    email,
    phone,
    address,
    role
  )
  values (
    new.id,
    coalesce(nullif(trim(new.raw_user_meta_data ->> 'name'), ''), split_part(new.email, '@', 1)),
    lower(new.email),
    coalesce(trim(new.raw_user_meta_data ->> 'phone'), ''),
    coalesce(trim(new.raw_user_meta_data ->> 'address'), ''),
    'customer'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Defense-in-depth: block non-admin sessions from changing profiles.role
create or replace function public.prevent_role_escalation()
returns trigger
language plpgsql
as $$
begin
  if new.role is distinct from old.role then
    -- Allow changes only from SQL Editor/service_role (auth.uid() is null) or an existing admin
    if auth.uid() is not null and not public.is_admin() then
      raise exception 'Only the store owner can change account roles.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_prevent_role_escalation on public.profiles;
create trigger trg_prevent_role_escalation
  before update on public.profiles
  for each row execute function public.prevent_role_escalation();

-- Defense-in-depth: ensure non-admin/non-service-role sessions can never spoof Paid status
create or replace function public.protect_order_payment_integrity()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null and not public.is_admin() then
      if new.payment_status = 'Paid' or new.payment_confirmed_at is not null then
        raise exception 'Payments can only be marked Paid after server-side confirmation.';
      end if;
    end if;
  elsif tg_op = 'UPDATE' then
    if current_setting('app.allow_order_payment_update', true) is distinct from 'on'
       and auth.uid() is not null
       and not public.is_admin() then
      if new.payment_status is distinct from old.payment_status
         or new.payment_confirmed_at is distinct from old.payment_confirmed_at
         or new.payment_reference is distinct from old.payment_reference then
        raise exception 'Only the server or store owner may modify payment confirmation fields.';
      end if;
    end if;
  end if;

  if new.payment_status = 'Paid' and new.payment_confirmed_at is null then
    new.payment_confirmed_at = now();
  end if;

  return new;
end;
$$;

drop trigger if exists trg_protect_order_payment_integrity on public.orders;
create trigger trg_protect_order_payment_integrity
  before insert or update on public.orders
  for each row execute function public.protect_order_payment_integrity();

-- Public-safe single-code coupon validation (prevents scraping the coupons table)
create or replace function public.validate_coupon(
  p_code text,
  p_subtotal integer
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_code text := upper(trim(coalesce(p_code, '')));
  v_subtotal integer := greatest(0, coalesce(p_subtotal, 0));
  v_coupon public.coupons%rowtype;
  v_discount integer := 0;
begin
  if v_code = '' then
    return jsonb_build_object('valid', false, 'message', 'Please enter a promo code.');
  end if;

  select * into v_coupon
  from public.coupons
  where code = v_code;

  if not found or not v_coupon.active then
    return jsonb_build_object('valid', false, 'message', 'Promo code not found or no longer active.');
  end if;

  if v_coupon.expires_at is not null and v_coupon.expires_at <= now() then
    return jsonb_build_object('valid', false, 'message', 'This promo code has expired.');
  end if;

  if v_coupon.max_uses is not null and v_coupon.usage_count >= v_coupon.max_uses then
    return jsonb_build_object('valid', false, 'message', 'This promo code has reached its usage limit.');
  end if;

  if v_subtotal < v_coupon.min_order then
    return jsonb_build_object(
      'valid', false,
      'message', format('Add PKR %s more to use %s.', v_coupon.min_order - v_subtotal, v_coupon.code)
    );
  end if;

  if v_coupon.discount_type = 'percent' then
    v_discount := round((v_subtotal * v_coupon.value) / 100.0)::integer;
    if v_coupon.max_discount is not null then
      v_discount := least(v_discount, v_coupon.max_discount);
    end if;
    v_discount := least(v_discount, v_subtotal);
  elsif v_coupon.discount_type = 'fixed' then
    v_discount := least(v_subtotal, round(v_coupon.value)::integer);
  else
    v_discount := 0;
  end if;

  return jsonb_build_object(
    'valid', true,
    'code', v_coupon.code,
    'description', v_coupon.description,
    'discount_type', v_coupon.discount_type,
    'value', v_coupon.value,
    'min_order', v_coupon.min_order,
    'discount', v_discount,
    'free_shipping', (v_coupon.discount_type = 'free_shipping')
  );
end;
$$;

revoke all on function public.validate_coupon(text, integer) from public;
grant execute on function public.validate_coupon(text, integer) to anon, authenticated;

-- Remove any legacy overload that accepted client-supplied monetary totals
drop function if exists public.place_order(
  text, text, text, jsonb, text, text, text, text, text, integer, integer, integer, integer, jsonb
);

-- Atomic order placement RPC (works for signed-in customers and optional guest orders).
-- Zero monetary parameters are accepted from the client:
--   * Product & variant prices come from public.products.
--   * Coupon validity & discount amount come from public.coupons.
--   * Shipping rate, free-shipping threshold, wrapping price, and tax rate come from public.store_settings.
--   * Card orders start as payment_status = 'Pending Payment' (NEVER 'Paid' without gateway confirmation).
--   * COD orders start as payment_status = 'Pending on Delivery'.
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

  if p_payment_method not in ('Card', 'COD') then
    raise exception 'Invalid payment method.';
  end if;
  v_payment_method := p_payment_method;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Order must contain at least one item.';
  end if;

  if jsonb_array_length(p_items) > 50 then
    raise exception 'An order cannot exceed 50 line items.';
  end if;

  -- Load authoritative pricing settings
  select * into v_settings
  from public.store_settings
  where id = 1;

  if not found then
    raise exception 'Store pricing settings are not configured.';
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

  -- Never mark Card orders Paid here; payment must be confirmed separately by the payment backend
  if v_payment_method = 'Card' then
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

-- Server-only payment confirmation RPC (service_role / verified payment webhook ONLY).
-- Marks a Card order as Paid after the payment gateway confirms the charge.
create or replace function public.confirm_order_payment(
  p_order_id uuid,
  p_payment_provider text,
  p_payment_reference text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
begin
  if nullif(trim(coalesce(p_payment_provider, '')), '') is null
     or nullif(trim(coalesce(p_payment_reference, '')), '') is null then
    raise exception 'Payment provider and verified reference are required.';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found.';
  end if;

  -- Idempotent return if the same reference already confirmed this order
  if v_order.payment_status = 'Paid' and v_order.payment_reference = trim(p_payment_reference) then
    return jsonb_build_object(
      'id', v_order.id,
      'order_number', v_order.order_number,
      'payment_status', v_order.payment_status,
      'status', v_order.status,
      'already_confirmed', true
    );
  end if;

  if v_order.status = 'Cancelled' then
    raise exception 'Cannot confirm payment for a cancelled order.';
  end if;

  perform set_config('app.allow_order_payment_update', 'on', true);

  update public.orders
  set
    payment_status = 'Paid',
    payment_provider = trim(p_payment_provider),
    payment_reference = trim(p_payment_reference),
    payment_confirmed_at = now(),
    status = case when status = 'Pending' then 'Processing' else status end,
    updated_at = now()
  where id = p_order_id
  returning * into v_order;

  perform set_config('app.allow_order_payment_update', 'off', true);

  return jsonb_build_object(
    'id', v_order.id,
    'order_number', v_order.order_number,
    'payment_status', v_order.payment_status,
    'status', v_order.status,
    'payment_confirmed_at', v_order.payment_confirmed_at
  );
end;
$$;

revoke all on function public.confirm_order_payment(uuid, text, text) from public, anon, authenticated;
grant execute on function public.confirm_order_payment(uuid, text, text) to service_role;

-- Safe customer order cancellation (owner-only, Pending/Processing only; restores stock)
create or replace function public.cancel_own_order(p_order_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_order public.orders%rowtype;
  v_item record;
begin
  if auth.uid() is null then
    raise exception 'Authentication required.';
  end if;

  select * into v_order
  from public.orders
  where id = p_order_id
    and user_id = auth.uid()
    and status in ('Pending', 'Processing')
  for update;

  if not found then
    return false;
  end if;

  perform set_config('app.allow_order_payment_update', 'on', true);

  update public.orders
  set
    status = 'Cancelled',
    payment_status = case
      when payment_status = 'Paid' then 'Refunded'
      else 'Cancelled'
    end,
    updated_at = now()
  where id = p_order_id;

  perform set_config('app.allow_order_payment_update', 'off', true);

  -- Restore reserved product stock
  for v_item in
    select product_id, quantity
    from public.order_items
    where order_id = p_order_id
      and product_id is not null
  loop
    update public.products
    set stock = stock + v_item.quantity
    where id = v_item.product_id;
  end loop;

  return true;
end;
$$;

revoke all on function public.cancel_own_order(uuid) from public;
grant execute on function public.cancel_own_order(uuid) to authenticated;

-- -----------------------------------------------------------------------------
-- 3. ROW LEVEL SECURITY (RLS) POLICIES
-- -----------------------------------------------------------------------------

alter table public.profiles enable row level security;
alter table public.categories enable row level security;
alter table public.products enable row level security;
alter table public.product_images enable row level security;
alter table public.store_settings enable row level security;
alter table public.coupons enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.cart_items enable row level security;
alter table public.wishlist enable row level security;

-- profiles
drop policy if exists "profiles_select_own_or_admin" on public.profiles;
create policy "profiles_select_own_or_admin"
  on public.profiles for select
  using (auth.uid() = id or public.is_admin());

drop policy if exists "profiles_insert_own_customer" on public.profiles;
create policy "profiles_insert_own_customer"
  on public.profiles for insert
  with check (auth.uid() = id and role = 'customer');

drop policy if exists "profiles_update_own_non_role" on public.profiles;
create policy "profiles_update_own_non_role"
  on public.profiles for update
  using (auth.uid() = id)
  with check (auth.uid() = id and role = public.current_user_role());

drop policy if exists "profiles_admin_all" on public.profiles;
create policy "profiles_admin_all"
  on public.profiles for all
  using (public.is_admin())
  with check (public.is_admin());

-- categories (public read, admin write)
drop policy if exists "categories_public_read" on public.categories;
create policy "categories_public_read"
  on public.categories for select
  using (true);

drop policy if exists "categories_admin_write" on public.categories;
create policy "categories_admin_write"
  on public.categories for all
  using (public.is_admin())
  with check (public.is_admin());

-- products (public read active, admin full access)
drop policy if exists "products_public_read_active" on public.products;
create policy "products_public_read_active"
  on public.products for select
  using (status = 'Active' or public.is_admin());

drop policy if exists "products_admin_write" on public.products;
create policy "products_admin_write"
  on public.products for all
  using (public.is_admin())
  with check (public.is_admin());

-- product_images (public read, admin write)
drop policy if exists "product_images_public_read" on public.product_images;
create policy "product_images_public_read"
  on public.product_images for select
  using (true);

drop policy if exists "product_images_admin_write" on public.product_images;
create policy "product_images_admin_write"
  on public.product_images for all
  using (public.is_admin())
  with check (public.is_admin());

-- store_settings (public read for display, admin write)
drop policy if exists "store_settings_public_read" on public.store_settings;
create policy "store_settings_public_read"
  on public.store_settings for select
  using (true);

drop policy if exists "store_settings_admin_write" on public.store_settings;
create policy "store_settings_admin_write"
  on public.store_settings for all
  using (public.is_admin())
  with check (public.is_admin());

-- coupons (admin-only direct table access; customers validate a single code via validate_coupon RPC)
drop policy if exists "coupons_admin_all" on public.coupons;
create policy "coupons_admin_all"
  on public.coupons for all
  using (public.is_admin())
  with check (public.is_admin());

-- orders (customers read only their own; creation happens via place_order RPC; admin manages all)
drop policy if exists "orders_select_own_or_admin" on public.orders;
create policy "orders_select_own_or_admin"
  on public.orders for select
  using (auth.uid() = user_id or public.is_admin());

drop policy if exists "orders_insert_own" on public.orders;
drop policy if exists "orders_cancel_own" on public.orders;

drop policy if exists "orders_admin_all" on public.orders;
create policy "orders_admin_all"
  on public.orders for all
  using (public.is_admin())
  with check (public.is_admin());

-- order_items (customers read items for their own orders; admin manages all)
drop policy if exists "order_items_select_own_or_admin" on public.order_items;
create policy "order_items_select_own_or_admin"
  on public.order_items for select
  using (
    public.is_admin()
    or exists (
      select 1 from public.orders o
      where o.id = order_items.order_id
        and o.user_id = auth.uid()
    )
  );

drop policy if exists "order_items_admin_all" on public.order_items;
create policy "order_items_admin_all"
  on public.order_items for all
  using (public.is_admin())
  with check (public.is_admin());

-- cart_items (strictly owner-only)
drop policy if exists "cart_items_own_all" on public.cart_items;
create policy "cart_items_own_all"
  on public.cart_items for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- wishlist (strictly owner-only)
drop policy if exists "wishlist_own_all" on public.wishlist;
create policy "wishlist_own_all"
  on public.wishlist for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

-- -----------------------------------------------------------------------------
-- 4. STORAGE BUCKET & POLICIES ("product-images")
-- -----------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'product-images',
  'product-images',
  true,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp', 'image/gif']
)
on conflict (id) do update
set
  public = excluded.public,
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "product_images_storage_public_read" on storage.objects;
create policy "product_images_storage_public_read"
  on storage.objects for select
  using (bucket_id = 'product-images');

drop policy if exists "product_images_storage_admin_insert" on storage.objects;
create policy "product_images_storage_admin_insert"
  on storage.objects for insert
  with check (bucket_id = 'product-images' and public.is_admin());

drop policy if exists "product_images_storage_admin_update" on storage.objects;
create policy "product_images_storage_admin_update"
  on storage.objects for update
  using (bucket_id = 'product-images' and public.is_admin())
  with check (bucket_id = 'product-images' and public.is_admin());

drop policy if exists "product_images_storage_admin_delete" on storage.objects;
create policy "product_images_storage_admin_delete"
  on storage.objects for delete
  using (bucket_id = 'product-images' and public.is_admin());
