-- VTSM Tyres Business Management System
-- Supabase / PostgreSQL foundation
-- Run this whole file in Supabase SQL Editor on a new project.
-- No business data is inserted by this script.

create extension if not exists pgcrypto;

create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  role text not null default 'staff' check (role in ('owner','staff')),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.tyre_sizes (
  id uuid primary key default gen_random_uuid(),
  size text not null unique,
  notes text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.stock_locations (
  code text primary key check (code in ('shop','home')),
  name text not null unique
);

insert into public.stock_locations(code,name)
values ('shop','Shop'), ('home','Home')
on conflict (code) do nothing;

create table if not exists public.inventory (
  id uuid primary key default gen_random_uuid(),
  tyre_size_id uuid not null references public.tyre_sizes(id),
  location_code text not null references public.stock_locations(code),
  quantity integer not null default 0 check (quantity >= 0),
  updated_at timestamptz not null default now(),
  unique (tyre_size_id, location_code)
);

-- Kept separate so staff cannot read cost prices through the normal inventory API.
create table if not exists public.inventory_costs (
  inventory_id uuid primary key references public.inventory(id) on delete cascade,
  unit_cost numeric(12,2) not null default 0 check (unit_cost >= 0),
  updated_at timestamptz not null default now()
);

create table if not exists public.sales (
  id uuid primary key default gen_random_uuid(),
  sale_date timestamptz not null default now(),
  customer_name text,
  customer_phone text,
  notes text,
  total_amount numeric(12,2) not null default 0 check (total_amount >= 0),
  status text not null default 'completed' check (status in ('completed','reversed')),
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table if not exists public.sale_items (
  id uuid primary key default gen_random_uuid(),
  sale_id uuid not null references public.sales(id) on delete restrict,
  tyre_size_id uuid not null references public.tyre_sizes(id),
  location_code text not null references public.stock_locations(code),
  quantity integer not null check (quantity > 0),
  unit_selling_price numeric(12,2) not null check (unit_selling_price >= 0),
  line_total numeric(12,2) generated always as
    (quantity::numeric * unit_selling_price) stored
);

-- Owner-only cost snapshots preserve historical margin calculations.
create table if not exists public.sale_item_costs (
  sale_item_id uuid primary key references public.sale_items(id) on delete cascade,
  unit_cost numeric(12,2) not null default 0 check (unit_cost >= 0)
);

create table if not exists public.sale_payments (
  id uuid primary key default gen_random_uuid(),
  sale_id uuid not null references public.sales(id) on delete restrict,
  amount numeric(12,2) not null check (amount > 0),
  method text not null check (method in ('cash','mtn_momo','telecel_cash','at_money')),
  provider_reference text,
  received_by uuid not null references public.profiles(id),
  received_at timestamptz not null default now(),
  notes text
);

create table if not exists public.purchases (
  id uuid primary key default gen_random_uuid(),
  purchase_date timestamptz not null default now(),
  supplier_name text,
  reference text,
  notes text,
  total_cost numeric(12,2) not null default 0 check (total_cost >= 0),
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table if not exists public.purchase_items (
  id uuid primary key default gen_random_uuid(),
  purchase_id uuid not null references public.purchases(id) on delete restrict,
  tyre_size_id uuid not null references public.tyre_sizes(id),
  location_code text not null references public.stock_locations(code),
  quantity integer not null check (quantity > 0),
  unit_cost numeric(12,2) not null check (unit_cost >= 0),
  line_total numeric(12,2) generated always as
    (quantity::numeric * unit_cost) stored
);

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  expense_date timestamptz not null default now(),
  description text not null,
  category text,
  amount numeric(12,2) not null check (amount > 0),
  payment_method text check (payment_method is null or payment_method in ('cash','mtn_momo','telecel_cash','at_money')),
  reference text,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table if not exists public.stock_transfers (
  id uuid primary key default gen_random_uuid(),
  transfer_date timestamptz not null default now(),
  from_location text not null references public.stock_locations(code),
  to_location text not null references public.stock_locations(code),
  notes text,
  created_by uuid not null references public.profiles(id),
  check (from_location <> to_location)
);

create table if not exists public.stock_transfer_items (
  id uuid primary key default gen_random_uuid(),
  transfer_id uuid not null references public.stock_transfers(id) on delete restrict,
  tyre_size_id uuid not null references public.tyre_sizes(id),
  quantity integer not null check (quantity > 0)
);

create table if not exists public.stock_movements (
  id uuid primary key default gen_random_uuid(),
  tyre_size_id uuid not null references public.tyre_sizes(id),
  location_code text not null references public.stock_locations(code),
  quantity_change integer not null check (quantity_change <> 0),
  movement_type text not null check (movement_type in ('opening_balance','purchase','sale','transfer_in','transfer_out','adjustment','reversal')),
  reference_id uuid,
  note text,
  created_by uuid not null references public.profiles(id),
  created_at timestamptz not null default now()
);

create table if not exists public.activity_log (
  id bigint generated always as identity primary key,
  actor_id uuid references public.profiles(id),
  action text not null,
  details jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index if not exists sales_date_idx on public.sales(sale_date);
create index if not exists sales_created_by_idx on public.sales(created_by);
create index if not exists sale_items_sale_id_idx on public.sale_items(sale_id);
create index if not exists sale_payments_sale_id_idx on public.sale_payments(sale_id);
create index if not exists expenses_date_idx on public.expenses(expense_date);
create index if not exists stock_movements_created_at_idx on public.stock_movements(created_at);

create or replace function private.current_role()
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select p.role
  from public.profiles p
  where p.id = (select auth.uid()) and p.is_active = true
$$;

create or replace function private.is_owner()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(private.current_role() = 'owner', false)
$$;

revoke all on function private.current_role() from public;
revoke all on function private.is_owner() from public;
grant execute on function private.current_role() to authenticated;
grant execute on function private.is_owner() to authenticated;

-- A new Auth user receives a staff profile. The owner can promote approved users.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.profiles(id, full_name, role)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'full_name',''), 'staff')
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created_vtsm on auth.users;
create trigger on_auth_user_created_vtsm
after insert on auth.users
for each row execute procedure public.handle_new_user();

-- Protect every business table with Row Level Security.
alter table public.profiles enable row level security;
alter table public.tyre_sizes enable row level security;
alter table public.stock_locations enable row level security;
alter table public.inventory enable row level security;
alter table public.inventory_costs enable row level security;
alter table public.sales enable row level security;
alter table public.sale_items enable row level security;
alter table public.sale_item_costs enable row level security;
alter table public.sale_payments enable row level security;
alter table public.purchases enable row level security;
alter table public.purchase_items enable row level security;
alter table public.expenses enable row level security;
alter table public.stock_transfers enable row level security;
alter table public.stock_transfer_items enable row level security;
alter table public.stock_movements enable row level security;
alter table public.activity_log enable row level security;

-- Start with no anonymous access and explicitly grant only required table operations.
revoke all on all tables in schema public from anon, authenticated;
grant select, update on public.profiles to authenticated;
grant select on public.tyre_sizes, public.stock_locations, public.inventory to authenticated;
grant select on public.inventory_costs to authenticated;
grant select, insert on public.sales to authenticated;
grant select, insert on public.sale_items to authenticated;
grant select on public.sale_item_costs to authenticated;
grant select on public.sale_payments to authenticated;
grant select, insert, update on public.purchases to authenticated;
grant select, insert on public.purchase_items to authenticated;
grant select, insert, update on public.expenses to authenticated;
grant select, insert on public.stock_transfers to authenticated;
grant select, insert on public.stock_transfer_items to authenticated;
grant select, insert on public.stock_movements to authenticated;
grant select, insert on public.activity_log to authenticated;

-- Profiles: users can see their own profile; owners can manage all staff profiles.
drop policy if exists profiles_read_self_or_owner on public.profiles;
create policy profiles_read_self_or_owner on public.profiles
for select to authenticated
using (id = (select auth.uid()) or (select private.is_owner()));

drop policy if exists profiles_owner_update on public.profiles;
create policy profiles_owner_update on public.profiles
for update to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));

-- Shared reference and stock availability.
create policy tyre_sizes_read on public.tyre_sizes
for select to authenticated using (true);
create policy locations_read on public.stock_locations
for select to authenticated using (true);
create policy inventory_read on public.inventory
for select to authenticated using (true);

-- Sensitive costs are owner-only.
create policy inventory_costs_owner_read on public.inventory_costs
for select to authenticated using ((select private.is_owner()));

-- Sales staff can read sales they entered; owners can read all.
create policy sales_read_owner_or_creator on public.sales
for select to authenticated
using ((select private.is_owner()) or created_by = (select auth.uid()));

create policy sales_insert_self on public.sales
for insert to authenticated
with check (created_by = (select auth.uid()));

create policy sale_items_read_owner_or_creator on public.sale_items
for select to authenticated
using (exists (
  select 1 from public.sales s
  where s.id = sale_id
    and (s.created_by = (select auth.uid()) or (select private.is_owner()))
));

create policy sale_payments_read_owner_or_creator on public.sale_payments
for select to authenticated
using (
  received_by = (select auth.uid())
  or (select private.is_owner())
  or exists (
    select 1 from public.sales s
    where s.id = sale_id and s.created_by = (select auth.uid())
  )
);

create policy sale_item_costs_owner_read on public.sale_item_costs
for select to authenticated
using ((select private.is_owner()));

-- Purchase, expenses and movement records are restricted to owners.
create policy purchases_owner_all on public.purchases
for all to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));
create policy purchase_items_owner_all on public.purchase_items
for all to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));
create policy expenses_owner_all on public.expenses
for all to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));
create policy transfers_owner_all on public.stock_transfers
for all to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));
create policy transfer_items_owner_all on public.stock_transfer_items
for all to authenticated
using ((select private.is_owner()))
with check ((select private.is_owner()));
create policy movements_owner_read on public.stock_movements
for select to authenticated
using ((select private.is_owner()));
create policy movements_owner_insert on public.stock_movements
for insert to authenticated
with check ((select private.is_owner()));
create policy activity_read_owner_or_self on public.activity_log
for select to authenticated
using (actor_id = (select auth.uid()) or (select private.is_owner()));
create policy activity_insert_self on public.activity_log
for insert to authenticated
with check (actor_id = (select auth.uid()));

-- Atomic sale entry: validates stock and payments, deducts inventory, and writes audit data.
create or replace function public.record_sale(
  p_customer_name text,
  p_customer_phone text,
  p_notes text,
  p_items jsonb,
  p_payments jsonb
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_role text;
  v_sale_id uuid;
  v_item jsonb;
  v_size_id uuid;
  v_location text;
  v_qty integer;
  v_price numeric(12,2);
  v_available integer;
  v_inventory_id uuid;
  v_unit_cost numeric(12,2);
  v_item_id uuid;
  v_total numeric(12,2) := 0;
  v_paid numeric(12,2) := 0;
  v_payment jsonb;
  v_amount numeric(12,2);
  v_method text;
begin
  if v_user is null then
    raise exception 'Sign-in is required.';
  end if;

  select p.role into v_role
  from public.profiles p
  where p.id = v_user and p.is_active = true;

  if v_role is null or v_role not in ('owner','staff') then
    raise exception 'Your account is inactive or not authorized.';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one tyre item.';
  end if;

  if exists (
    select 1
    from (
      select (value ->> 'tyre_size_id')::uuid as size_id,
             value ->> 'location_code' as location_code
      from jsonb_array_elements(p_items)
    ) requested
    group by size_id, location_code
    having count(*) > 1
  ) then
    raise exception 'Combine repeated tyre-size and location entries into one line.';
  end if;

  if p_payments is null then p_payments := '[]'::jsonb; end if;
  if jsonb_typeof(p_payments) <> 'array' then
    raise exception 'Payment details are invalid.';
  end if;

  -- Validate and lock each requested stock row before writing anything.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_size_id := (v_item ->> 'tyre_size_id')::uuid;
    v_location := v_item ->> 'location_code';
    v_qty := (v_item ->> 'quantity')::integer;
    v_price := (v_item ->> 'unit_selling_price')::numeric(12,2);

    if v_location not in ('shop','home') or v_qty is null or v_qty <= 0 or v_price is null or v_price < 0 then
      raise exception 'A sale item contains invalid quantity, location or price.';
    end if;

    select i.id, i.quantity into v_inventory_id, v_available
    from public.inventory i
    where i.tyre_size_id = v_size_id and i.location_code = v_location
    for update;

    if not found or v_available < v_qty then
      raise exception 'Insufficient stock for one of the selected tyre sizes.';
    end if;

    v_total := v_total + (v_qty * v_price);
  end loop;

  for v_payment in select value from jsonb_array_elements(p_payments)
  loop
    v_amount := (v_payment ->> 'amount')::numeric(12,2);
    v_method := v_payment ->> 'method';
    if v_amount is null or v_amount <= 0 or v_method not in ('cash','mtn_momo','telecel_cash','at_money') then
      raise exception 'A payment entry contains an invalid amount or method.';
    end if;
    v_paid := v_paid + v_amount;
  end loop;

  if v_paid > v_total then
    raise exception 'The amount paid cannot exceed the sale total.';
  end if;
  if v_paid < v_total and coalesce(trim(p_customer_name),'') = '' then
    raise exception 'Enter the customer name when a balance remains.';
  end if;

  insert into public.sales(customer_name, customer_phone, notes, total_amount, created_by)
  values (nullif(trim(p_customer_name),''), nullif(trim(p_customer_phone),''), p_notes, v_total, v_user)
  returning id into v_sale_id;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_size_id := (v_item ->> 'tyre_size_id')::uuid;
    v_location := v_item ->> 'location_code';
    v_qty := (v_item ->> 'quantity')::integer;
    v_price := (v_item ->> 'unit_selling_price')::numeric(12,2);

    select i.id, coalesce(c.unit_cost,0) into v_inventory_id, v_unit_cost
    from public.inventory i
    left join public.inventory_costs c on c.inventory_id = i.id
    where i.tyre_size_id = v_size_id and i.location_code = v_location;

    insert into public.sale_items(sale_id, tyre_size_id, location_code, quantity, unit_selling_price)
    values (v_sale_id, v_size_id, v_location, v_qty, v_price)
    returning id into v_item_id;

    insert into public.sale_item_costs(sale_item_id, unit_cost)
    values (v_item_id, v_unit_cost);

    update public.inventory
    set quantity = quantity - v_qty, updated_at = now()
    where id = v_inventory_id;

    insert into public.stock_movements(tyre_size_id, location_code, quantity_change, movement_type, reference_id, note, created_by)
    values (v_size_id, v_location, -v_qty, 'sale', v_sale_id, 'Sale stock deduction', v_user);
  end loop;

  for v_payment in select value from jsonb_array_elements(p_payments)
  loop
    insert into public.sale_payments(sale_id, amount, method, provider_reference, received_by, notes)
    values (
      v_sale_id,
      (v_payment ->> 'amount')::numeric(12,2),
      v_payment ->> 'method',
      nullif(v_payment ->> 'provider_reference',''),
      v_user,
      nullif(v_payment ->> 'notes','')
    );
  end loop;

  insert into public.activity_log(actor_id, action, details)
  values (v_user, 'sale_recorded', jsonb_build_object('sale_id',v_sale_id,'total',v_total,'paid',v_paid));

  return v_sale_id;
end;
$$;

revoke all on function public.record_sale(text,text,text,jsonb,jsonb) from public;
grant execute on function public.record_sale(text,text,text,jsonb,jsonb) to authenticated;

-- Deliberately no delete policies for sales, payments or movements.
-- Reversals and later payment collection will be implemented through audited RPC functions.
