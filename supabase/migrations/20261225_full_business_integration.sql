-- VTSM Tyres: full database integration and historical import support
-- Run once in Supabase SQL Editor after the original schema.sql.

-- Historical import source fields and explicit unknowns.
alter table public.sales
  add column if not exists payment_status_known boolean not null default true;

alter table public.sale_item_costs
  alter column unit_cost drop not null,
  alter column unit_cost drop default,
  add column if not exists total_cost numeric(12,2);

alter table public.sale_items alter column location_code drop not null;

alter table public.expenses
  alter column expense_date drop not null,
  add column if not exists source_row text,
  add column if not exists original_date text,
  add column if not exists date_treatment text;

alter table public.purchases
  add column if not exists source_row text,
  add column if not exists date_note text;

create table if not exists public.import_batches (
  batch_key text primary key,
  imported_by uuid not null references public.profiles(id),
  summary jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);
alter table public.import_batches enable row level security;
revoke all on public.import_batches from anon, authenticated;
grant select on public.import_batches to authenticated;
drop policy if exists import_batches_owner_read on public.import_batches;
create policy import_batches_owner_read on public.import_batches
for select to authenticated using ((select private.is_owner()));

-- Historical import is one atomic transaction. Repeating the same key never duplicates data.
create or replace function public.import_vtsm_historical_bundle(
  p_batch_key text,
  p_tyre_sizes jsonb,
  p_inventory jsonb,
  p_sales jsonb,
  p_purchases jsonb,
  p_expenses jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_row jsonb;
  v_size_id uuid;
  v_inventory_id uuid;
  v_sale_id uuid;
  v_sale_item_id uuid;
  v_summary jsonb;
  v_sale_date date;
  v_expense_date date;
  v_amount numeric(12,2);
  v_qty integer;
  v_cogs numeric(12,2);
  v_revenue numeric(12,2);
  v_role text;
begin
  if v_user is null then raise exception 'Sign-in is required.'; end if;
  select p.role into v_role from public.profiles p where p.id=v_user and p.is_active=true;
  if coalesce(v_role,'') <> 'owner' then raise exception 'Owner permission is required for historical imports.'; end if;
  if coalesce(trim(p_batch_key),'') = '' then raise exception 'Import batch key is required.'; end if;
  if jsonb_typeof(p_tyre_sizes) <> 'array' or jsonb_typeof(p_inventory) <> 'array'
     or jsonb_typeof(p_sales) <> 'array' or jsonb_typeof(p_purchases) <> 'array'
     or jsonb_typeof(p_expenses) <> 'array' then
    raise exception 'One or more import files are missing or invalid.';
  end if;

  perform pg_advisory_xact_lock(hashtext(p_batch_key));\n  select summary into v_summary from public.import_batches where batch_key=p_batch_key;
  if found then return jsonb_build_object('already_imported',true,'summary',v_summary); end if;

  insert into public.tyre_sizes(size)
  select distinct trim(value->>'size')
  from jsonb_array_elements(p_tyre_sizes)
  where coalesce(trim(value->>'size'),'') <> ''
  on conflict (size) do nothing;

  for v_row in select value from jsonb_array_elements(p_inventory)
  loop
    select id into v_size_id from public.tyre_sizes where size=trim(v_row->>'tyre_size');
    if v_size_id is null then raise exception 'Tyre size missing for inventory row: %', v_row->>'tyre_size'; end if;
    v_qty := (v_row->>'quantity')::integer;
    if v_qty < 0 then raise exception 'Opening stock cannot be negative.'; end if;
    insert into public.inventory(tyre_size_id,location_code,quantity)
    values (v_size_id,v_row->>'location_code',v_qty)
    on conflict (tyre_size_id,location_code) do update
      set quantity=excluded.quantity, updated_at=now()
    returning id into v_inventory_id;
    if coalesce((v_row->>'unit_cost_known')::boolean,false) and nullif(v_row->>'unit_cost_GHS','') is not null then
      insert into public.inventory_costs(inventory_id,unit_cost)
      values (v_inventory_id,(v_row->>'unit_cost_GHS')::numeric(12,2))
      on conflict (inventory_id) do update set unit_cost=excluded.unit_cost,updated_at=now();
    end if;
    if v_qty > 0 then
      insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,note,created_by)
      values (v_size_id,v_row->>'location_code',v_qty,'opening_balance','Imported December opening stock snapshot',v_user);
    end if;
  end loop;

  for v_row in select value from jsonb_array_elements(p_sales)
  loop
    v_size_id := null;
    select id into v_size_id from public.tyre_sizes where size=trim(v_row->>'tyre_size');
    if v_size_id is null then raise exception 'Tyre size missing for sales row %: %',v_row->>'source_row',v_row->>'tyre_size'; end if;
    v_qty := (v_row->>'quantity')::integer;
    v_revenue := (v_row->>'sales_amount_GHS')::numeric(12,2);
    v_cogs := nullif(v_row->>'cost_of_goods_sold_GHS','')::numeric(12,2);
    v_sale_date := (v_row->>'sale_date')::date;
    insert into public.sales(sale_date,customer_name,notes,total_amount,status,created_by,payment_status_known)
    values (v_sale_date::timestamp at time zone 'Africa/Accra',null,
      concat('Historical import; source row ',coalesce(v_row->>'source_row','?'),'; date note: ',coalesce(v_row->>'date_treatment','not supplied'),'; payment status was not in source workbook.'),
      v_revenue,'completed',v_user,false)
    returning id into v_sale_id;
    insert into public.sale_items(sale_id,tyre_size_id,location_code,quantity,unit_selling_price)
    values (v_sale_id,v_size_id,null,v_qty,round(v_revenue/v_qty,2))
    returning id into v_sale_item_id;
    insert into public.sale_item_costs(sale_item_id,unit_cost,total_cost)
    values (v_sale_item_id,case when v_cogs is null then null else round(v_cogs/v_qty,2) end,v_cogs);
  end loop;

  for v_row in select value from jsonb_array_elements(p_purchases)
  loop
    v_amount := (v_row->>'amount_GHS')::numeric(12,2);
    insert into public.purchases(purchase_date,supplier_name,reference,notes,total_cost,created_by,source_row,date_note)
    values ((v_row->>'purchase_date')::date::timestamp at time zone 'Africa/Accra',
      nullif(v_row->>'supplier',''),null,
      concat('Historical amount-only purchase; item quantities were not supplied. ',coalesce(v_row->>'description','')),
      v_amount,v_user,v_row->>'source_row',v_row->>'date_note');
  end loop;

  for v_row in select value from jsonb_array_elements(p_expenses)
  loop
    v_expense_date := nullif(v_row->>'expense_date','')::date;
    v_amount := (v_row->>'amount_GHS')::numeric(12,2);
    insert into public.expenses(expense_date,description,category,amount,created_by,source_row,original_date,date_treatment)
    values (case when v_expense_date is null then null else v_expense_date::timestamp at time zone 'Africa/Accra' end,
      coalesce(nullif(v_row->>'description',''),'Historical expense'),null,v_amount,v_user,
      v_row->>'source_row',nullif(v_row->>'original_date',''),v_row->>'date_treatment');
  end loop;

  v_summary := jsonb_build_object(
    'tyre_sizes',jsonb_array_length(p_tyre_sizes),
    'inventory_rows',jsonb_array_length(p_inventory),
    'opening_stock_units',(select coalesce(sum((value->>'quantity')::integer),0) from jsonb_array_elements(p_inventory)),
    'historical_sales',jsonb_array_length(p_sales),
    'historical_purchase_records',jsonb_array_length(p_purchases),
    'historical_expenses',jsonb_array_length(p_expenses),
    'sales_revenue', (select coalesce(sum((value->>'sales_amount_GHS')::numeric),0) from jsonb_array_elements(p_sales)),
    'known_cost_of_sales', (select coalesce(sum(nullif(value->>'cost_of_goods_sold_GHS','')::numeric),0) from jsonb_array_elements(p_sales)),
    'sales_with_missing_cost', (select count(*) from jsonb_array_elements(p_sales) where nullif(value->>'cost_of_goods_sold_GHS','') is null),
    'purchases_total', (select coalesce(sum((value->>'amount_GHS')::numeric),0) from jsonb_array_elements(p_purchases)),
    'expenses_total', (select coalesce(sum((value->>'amount_GHS')::numeric),0) from jsonb_array_elements(p_expenses)),
    'expenses_without_date', (select count(*) from jsonb_array_elements(p_expenses) where nullif(value->>'expense_date','') is null)
  );
  insert into public.import_batches(batch_key,imported_by,summary) values (p_batch_key,v_user,v_summary);
  insert into public.activity_log(actor_id,action,details)
  values(v_user,'historical_data_imported',jsonb_build_object('batch_key',p_batch_key,'summary',v_summary));
  return jsonb_build_object('already_imported',false,'summary',v_summary);
end;
$$;
revoke all on function public.import_vtsm_historical_bundle(text,jsonb,jsonb,jsonb,jsonb,jsonb) from public;
grant execute on function public.import_vtsm_historical_bundle(text,jsonb,jsonb,jsonb,jsonb,jsonb) to authenticated;

-- Replace sale RPC so a sale can still be recorded when its stock cost is not yet known.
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
  v_user uuid := auth.uid(); v_role text; v_sale_id uuid;
  v_item jsonb; v_payment jsonb; v_size_id uuid; v_location text;
  v_qty integer; v_price numeric(12,2); v_available integer;
  v_inventory_id uuid; v_unit_cost numeric(12,2); v_item_id uuid;
  v_total numeric(12,2):=0; v_paid numeric(12,2):=0; v_amount numeric(12,2); v_method text;
begin
  if v_user is null then raise exception 'Sign-in is required.'; end if;
  select p.role into v_role from public.profiles p where p.id=v_user and p.is_active=true;
  if coalesce(v_role,'') not in ('owner','staff') then raise exception 'Your account is inactive or not authorized.'; end if;
  if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one tyre item.'; end if;
  if p_payments is null then p_payments:='[]'::jsonb; end if;
  if jsonb_typeof(p_payments)<>'array' then raise exception 'Payment details are invalid.'; end if;
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_size_id:=(v_item->>'tyre_size_id')::uuid; v_location:=v_item->>'location_code';
    v_qty:=(v_item->>'quantity')::integer; v_price:=(v_item->>'unit_selling_price')::numeric(12,2);
    if v_location not in ('shop','home') or v_qty is null or v_qty<=0 or v_price is null or v_price<0 then raise exception 'Invalid sale item.'; end if;
    select i.id,i.quantity into v_inventory_id,v_available from public.inventory i
      where i.tyre_size_id=v_size_id and i.location_code=v_location for update;
    if not found or v_available<v_qty then raise exception 'Insufficient stock for one of the selected tyre sizes.'; end if;
    v_total:=v_total+(v_qty*v_price);
  end loop;
  for v_payment in select value from jsonb_array_elements(p_payments) loop
    v_amount:=(v_payment->>'amount')::numeric(12,2); v_method:=v_payment->>'method';
    if v_amount is null or v_amount<=0 or v_method not in ('cash','mtn_momo','telecel_cash','at_money') then raise exception 'Invalid payment amount or method.'; end if;
    v_paid:=v_paid+v_amount;
  end loop;
  if v_paid>v_total then raise exception 'The amount paid cannot exceed the sale total.'; end if;
  if v_paid<v_total and coalesce(trim(p_customer_name),'')='' then raise exception 'Enter customer name when a balance remains.'; end if;
  insert into public.sales(customer_name,customer_phone,notes,total_amount,created_by)
  values(nullif(trim(p_customer_name),''),nullif(trim(p_customer_phone),''),p_notes,v_total,v_user)
  returning id into v_sale_id;
  for v_item in select value from jsonb_array_elements(p_items) loop
    v_size_id:=(v_item->>'tyre_size_id')::uuid; v_location:=v_item->>'location_code';
    v_qty:=(v_item->>'quantity')::integer; v_price:=(v_item->>'unit_selling_price')::numeric(12,2);
    select i.id,c.unit_cost into v_inventory_id,v_unit_cost from public.inventory i
      left join public.inventory_costs c on c.inventory_id=i.id
      where i.tyre_size_id=v_size_id and i.location_code=v_location;
    insert into public.sale_items(sale_id,tyre_size_id,location_code,quantity,unit_selling_price)
    values(v_sale_id,v_size_id,v_location,v_qty,v_price) returning id into v_item_id;
    insert into public.sale_item_costs(sale_item_id,unit_cost,total_cost) values(v_item_id,v_unit_cost,case when v_unit_cost is null then null else v_unit_cost*v_qty end);
    update public.inventory set quantity=quantity-v_qty,updated_at=now() where id=v_inventory_id;
    insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
    values(v_size_id,v_location,-v_qty,'sale',v_sale_id,'Sale stock deduction',v_user);
  end loop;
  for v_payment in select value from jsonb_array_elements(p_payments) loop
    insert into public.sale_payments(sale_id,amount,method,provider_reference,received_by,notes)
    values(v_sale_id,(v_payment->>'amount')::numeric(12,2),v_payment->>'method',nullif(v_payment->>'provider_reference',''),v_user,nullif(v_payment->>'notes',''));
  end loop;
  insert into public.activity_log(actor_id,action,details) values(v_user,'sale_recorded',jsonb_build_object('sale_id',v_sale_id,'total',v_total,'paid',v_paid));
  return v_sale_id;
end;
$$;
revoke all on function public.record_sale(text,text,text,jsonb,jsonb) from public;
grant execute on function public.record_sale(text,text,text,jsonb,jsonb) to authenticated;


-- Record later payments against an outstanding sale balance.
create or replace function public.record_customer_payment(
  p_sale_id uuid,
  p_amount numeric,
  p_method text,
  p_reference text,
  p_notes text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_role text;
  v_created_by uuid;
  v_total numeric(12,2);
  v_paid numeric(12,2);
  v_known boolean;
begin
  if v_user is null then raise exception 'Sign-in is required.'; end if;
  select role into v_role from public.profiles where id=v_user and is_active=true;
  if coalesce(v_role,'') not in ('owner','staff') then raise exception 'Your account is inactive or not authorized.'; end if;
  select total_amount,created_by,payment_status_known
    into v_total,v_created_by,v_known
    from public.sales where id=p_sale_id and status='completed' for update;
  if not found then raise exception 'Sale not found.'; end if;
  if v_role='staff' and v_created_by<>v_user then raise exception 'You can only record payments for sales you entered.'; end if;
  if not v_known then raise exception 'Payment history was not included in this historical import. Verify the original record before entering a collection.'; end if;
  if p_amount is null or p_amount<=0 then raise exception 'Enter a payment amount greater than zero.'; end if;
  if p_method not in ('cash','mtn_momo','telecel_cash','at_money') then raise exception 'Select a valid payment method.'; end if;
  select coalesce(sum(amount),0) into v_paid from public.sale_payments where sale_id=p_sale_id;
  if p_amount > v_total-v_paid then raise exception 'Payment is greater than the outstanding balance.'; end if;
  insert into public.sale_payments(sale_id,amount,method,provider_reference,received_by,notes)
    values(p_sale_id,p_amount,p_method,nullif(trim(p_reference),''),v_user,nullif(trim(p_notes),''));
  insert into public.activity_log(actor_id,action,details)
    values(v_user,'customer_payment_recorded',jsonb_build_object('sale_id',p_sale_id,'amount',p_amount,'method',p_method));
end;
$$;
revoke all on function public.record_customer_payment(uuid,numeric,text,text,text) from public;
grant execute on function public.record_customer_payment(uuid,numeric,text,text,text) to authenticated;

-- Owner purchase entry: records purchase detail and adds purchased units to stock.
create or replace function public.record_purchase(p_supplier text,p_reference text,p_notes text,p_items jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
 v_user uuid:=auth.uid(); v_role text; v_purchase_id uuid; v_item jsonb; v_size text; v_size_id uuid;
 v_loc text; v_qty integer; v_cost numeric(12,2); v_inv uuid; v_old_qty integer; v_old_cost numeric(12,2); v_total numeric(12,2):=0;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 select role into v_role from public.profiles where id=v_user and is_active=true;
 if coalesce(v_role,'')<>'owner' then raise exception 'Owner permission is required.'; end if;
 if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one purchase item.'; end if;
 insert into public.purchases(supplier_name,reference,notes,total_cost,created_by)
 values(nullif(trim(p_supplier),''),nullif(trim(p_reference),''),p_notes,0,v_user) returning id into v_purchase_id;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_size:=trim(v_item->>'tyre_size'); v_loc:=v_item->>'location_code'; v_qty:=(v_item->>'quantity')::integer; v_cost:=(v_item->>'unit_cost')::numeric(12,2);
  if v_size='' or v_loc not in ('shop','home') or v_qty<=0 or v_cost<0 then raise exception 'Invalid purchase item.'; end if;
  insert into public.tyre_sizes(size) values(v_size) on conflict(size) do nothing;
  select id into v_size_id from public.tyre_sizes where size=v_size;
  insert into public.inventory(tyre_size_id,location_code,quantity) values(v_size_id,v_loc,0)
   on conflict(tyre_size_id,location_code) do nothing;
  select id,quantity into v_inv,v_old_qty from public.inventory where tyre_size_id=v_size_id and location_code=v_loc for update;
  select unit_cost into v_old_cost from public.inventory_costs where inventory_id=v_inv;
  update public.inventory set quantity=quantity+v_qty,updated_at=now() where id=v_inv;
  if v_old_qty=0 then
   insert into public.inventory_costs(inventory_id,unit_cost) values(v_inv,v_cost)
    on conflict(inventory_id) do update set unit_cost=excluded.unit_cost,updated_at=now();
  elsif v_old_cost is not null then
   update public.inventory_costs set unit_cost=((v_old_qty*v_old_cost)+(v_qty*v_cost))/(v_old_qty+v_qty),updated_at=now() where inventory_id=v_inv;
  end if;
  insert into public.purchase_items(purchase_id,tyre_size_id,location_code,quantity,unit_cost) values(v_purchase_id,v_size_id,v_loc,v_qty,v_cost);
  insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
   values(v_size_id,v_loc,v_qty,'purchase',v_purchase_id,'Purchase stock received',v_user);
  v_total:=v_total+(v_qty*v_cost);
 end loop;
 update public.purchases set total_cost=v_total where id=v_purchase_id;
 insert into public.activity_log(actor_id,action,details) values(v_user,'purchase_recorded',jsonb_build_object('purchase_id',v_purchase_id,'total',v_total));
 return v_purchase_id;
end; $$;
revoke all on function public.record_purchase(text,text,text,jsonb) from public;
grant execute on function public.record_purchase(text,text,text,jsonb) to authenticated;

-- Owner-only inventory cost maintenance. Quantities are not altered by this function.
create or replace function public.set_inventory_cost(p_tyre_size_id uuid,p_location_code text,p_unit_cost numeric)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid:=auth.uid(); v_role text; v_inv uuid;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 select role into v_role from public.profiles where id=v_user and is_active=true;
 if coalesce(v_role,'')<>'owner' then raise exception 'Owner permission is required.'; end if;
 if p_unit_cost is null or p_unit_cost<0 then raise exception 'Enter a valid unit cost.'; end if;
 select id into v_inv from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_location_code;
 if v_inv is null then raise exception 'Inventory row not found.'; end if;
 insert into public.inventory_costs(inventory_id,unit_cost) values(v_inv,p_unit_cost)
 on conflict(inventory_id) do update set unit_cost=excluded.unit_cost,updated_at=now();
 insert into public.activity_log(actor_id,action,details) values(v_user,'inventory_cost_updated',jsonb_build_object('inventory_id',v_inv,'unit_cost',p_unit_cost));
end; $$;
revoke all on function public.set_inventory_cost(uuid,text,numeric) from public;
grant execute on function public.set_inventory_cost(uuid,text,numeric) to authenticated;

-- Owner-only transfer between shop and home; cost values are carried where known.
create or replace function public.transfer_stock(p_tyre_size_id uuid,p_quantity integer,p_from text,p_to text,p_notes text)
returns void language plpgsql security definer set search_path = '' as $$
declare
 v_user uuid:=auth.uid(); v_role text; v_from_id uuid; v_to_id uuid; v_from_qty integer; v_to_qty integer;
 v_from_cost numeric(12,2); v_to_cost numeric(12,2);
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 select role into v_role from public.profiles where id=v_user and is_active=true;
 if coalesce(v_role,'')<>'owner' then raise exception 'Owner permission is required.'; end if;
 if p_quantity is null or p_quantity<=0 or p_from=p_to or p_from not in('shop','home') or p_to not in('shop','home') then raise exception 'Invalid transfer.'; end if;
 select id,quantity into v_from_id,v_from_qty from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_from for update;
 if v_from_id is null or v_from_qty<p_quantity then raise exception 'Not enough stock at the source location.'; end if;
 select id,quantity into v_to_id,v_to_qty from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_to for update;
 select unit_cost into v_from_cost from public.inventory_costs where inventory_id=v_from_id;
 if v_to_id is null then
  insert into public.inventory(tyre_size_id,location_code,quantity) values(p_tyre_size_id,p_to,0) returning id into v_to_id; v_to_qty:=0;
 end if;
 select unit_cost into v_to_cost from public.inventory_costs where inventory_id=v_to_id;
 update public.inventory set quantity=quantity-p_quantity,updated_at=now() where id=v_from_id;
 update public.inventory set quantity=quantity+p_quantity,updated_at=now() where id=v_to_id;
 if v_from_cost is not null and (v_to_qty=0 or v_to_cost is not null) then
  insert into public.inventory_costs(inventory_id,unit_cost)
  values(v_to_id,case when v_to_qty=0 then v_from_cost else ((v_to_qty*v_to_cost)+(p_quantity*v_from_cost))/(v_to_qty+p_quantity) end)
  on conflict(inventory_id) do update set unit_cost=excluded.unit_cost,updated_at=now();
 elsif v_from_cost is null then
  delete from public.inventory_costs where inventory_id=v_to_id;
 end if;
 insert into public.stock_transfers(from_location,to_location,notes,created_by) values(p_from,p_to,p_notes,v_user) returning id into v_from_id;
 insert into public.stock_transfer_items(transfer_id,tyre_size_id,quantity) values(v_from_id,p_tyre_size_id,p_quantity);
 insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
 values(p_tyre_size_id,p_from,-p_quantity,'transfer_out',v_from_id,p_notes,v_user),
       (p_tyre_size_id,p_to,p_quantity,'transfer_in',v_from_id,p_notes,v_user);
 insert into public.activity_log(actor_id,action,details) values(v_user,'stock_transferred',jsonb_build_object('size_id',p_tyre_size_id,'quantity',p_quantity,'from',p_from,'to',p_to));
end; $$;
revoke all on function public.transfer_stock(uuid,integer,text,text,text) from public;
grant execute on function public.transfer_stock(uuid,integer,text,text,text) to authenticated;

-- Ensure authenticated users can read their own payment totals; writes go through record_sale.
-- Existing RLS policies continue to enforce owner/staff separation.
