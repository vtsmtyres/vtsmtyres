-- VTSM Tyres: install or replace import_vtsm_historical_bundle.
-- Run this file as a separate query in Supabase SQL Editor.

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

  perform pg_advisory_xact_lock(hashtext(p_batch_key));
  select summary into v_summary from public.import_batches where batch_key=p_batch_key;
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
REVOKE ALL ON FUNCTION public.import_vtsm_historical_bundle(text,jsonb,jsonb,jsonb,jsonb,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.import_vtsm_historical_bundle(text,jsonb,jsonb,jsonb,jsonb,jsonb) TO authenticated;
