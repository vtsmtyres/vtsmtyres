-- VTSM Tyres: install or replace record_sale.
-- Run this file as a separate query in Supabase SQL Editor.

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
REVOKE ALL ON FUNCTION public.record_sale(text,text,text,jsonb,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_sale(text,text,text,jsonb,jsonb) TO authenticated;
