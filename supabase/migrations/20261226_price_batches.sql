-- Price batches (oldest sold first), home arrangement table, and undo of wrong entries.
-- Already applied to the live database. Opening stock and arrangement data are not kept in this repository.
alter table public.purchases add column if not exists status text not null default 'completed' check (status in ('completed','reversed'));
alter table public.expenses add column if not exists status text not null default 'completed' check (status in ('completed','reversed'));
create table public.stock_batches (
  id uuid primary key default gen_random_uuid(),
  seq bigint generated always as identity,
  inventory_id uuid not null references public.inventory(id) on delete cascade,
  quantity integer not null check (quantity >= 0),
  unit_cost numeric(12,2) check (unit_cost >= 0),
  received_at timestamptz not null default now(),
  purchase_id uuid references public.purchases(id)
);
create table public.sale_item_batches (
  sale_item_id uuid not null references public.sale_items(id) on delete cascade,
  batch_id uuid not null references public.stock_batches(id),
  quantity integer not null check (quantity > 0),
  primary key (sale_item_id, batch_id)
);
create table public.home_rack (
  id bigint generated always as identity primary key,
  rack_row integer not null, rim_group text not null, position integer not null,
  size text not null, quantity integer check (quantity >= 0)
);
alter table public.stock_batches enable row level security;
alter table public.sale_item_batches enable row level security;
alter table public.home_rack enable row level security;
revoke all on public.stock_batches, public.sale_item_batches, public.home_rack from anon, authenticated;
grant select on public.stock_batches, public.sale_item_batches, public.home_rack to authenticated;
create policy stock_batches_owner_read on public.stock_batches for select to authenticated using ((select private.is_owner()));
create policy sale_item_batches_owner_read on public.sale_item_batches for select to authenticated using ((select private.is_owner()));
create policy home_rack_read on public.home_rack for select to authenticated using ((select private.current_role()) is not null);

create or replace function private.take_batches(p_inventory uuid, p_qty integer)
returns table(batch_id uuid, qty integer, cost numeric, received timestamptz, purchase uuid)
language plpgsql security definer set search_path = '' as $$
declare b public.stock_batches; v_left integer := p_qty;
begin
  for b in select * from public.stock_batches s where s.inventory_id=p_inventory and s.quantity>0 order by s.received_at, s.seq for update loop
    exit when v_left=0;
    batch_id:=b.id; qty:=least(b.quantity,v_left); cost:=b.unit_cost; received:=b.received_at; purchase:=b.purchase_id;
    update public.stock_batches s set quantity=s.quantity-take_batches.qty where s.id=b.id;
    v_left:=v_left-qty; return next;
  end loop;
  if v_left>0 then raise exception 'Stock batches do not cover this quantity. Nothing was saved.'; end if;
end; $$;
revoke all on function private.take_batches(uuid,integer) from public, anon, authenticated;

create or replace function public.record_sale(p_customer_name text,p_customer_phone text,p_notes text,p_items jsonb,p_payments jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid(); v_role text; v_sale_id uuid;
  v_item jsonb; v_payment jsonb; v_size_id uuid; v_location text; t record;
  v_qty integer; v_price numeric(12,2); v_available integer;
  v_inventory_id uuid; v_item_id uuid; v_cost numeric(12,2); v_unknown boolean;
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
    select i.id into v_inventory_id from public.inventory i where i.tyre_size_id=v_size_id and i.location_code=v_location;
    insert into public.sale_items(sale_id,tyre_size_id,location_code,quantity,unit_selling_price)
    values(v_sale_id,v_size_id,v_location,v_qty,v_price) returning id into v_item_id;
    v_cost:=0; v_unknown:=false;
    for t in select * from private.take_batches(v_inventory_id,v_qty) loop
      insert into public.sale_item_batches(sale_item_id,batch_id,quantity) values(v_item_id,t.batch_id,t.qty);
      if t.cost is null then v_unknown:=true; else v_cost:=v_cost+t.cost*t.qty; end if;
    end loop;
    insert into public.sale_item_costs(sale_item_id,unit_cost,total_cost)
      values(v_item_id,case when v_unknown then null else round(v_cost/v_qty,2) end,case when v_unknown then null else v_cost end);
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
end; $$;

create or replace function public.record_purchase(p_supplier text,p_reference text,p_notes text,p_items jsonb)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
 v_user uuid:=auth.uid(); v_role text; v_purchase_id uuid; v_item jsonb; v_size text; v_size_id uuid;
 v_loc text; v_qty integer; v_cost numeric(12,2); v_inv uuid; v_total numeric(12,2):=0;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 select role into v_role from public.profiles where id=v_user and is_active=true;
 if coalesce(v_role,'')<>'owner' then raise exception 'Owner permission is required.'; end if;
 if p_items is null or jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Add at least one purchase item.'; end if;
 insert into public.purchases(supplier_name,reference,notes,total_cost,created_by)
 values(nullif(trim(p_supplier),''),nullif(trim(p_reference),''),p_notes,0,v_user) returning id into v_purchase_id;
 for v_item in select value from jsonb_array_elements(p_items) loop
  v_size:=trim(v_item->>'tyre_size'); v_loc:=v_item->>'location_code'; v_qty:=(v_item->>'quantity')::integer; v_cost:=(v_item->>'unit_cost')::numeric(12,2);
  if v_size='' or v_loc not in ('shop','home') or v_qty is null or v_qty<=0 or v_cost is null or v_cost<0 then raise exception 'Invalid purchase item.'; end if;
  insert into public.tyre_sizes(size) values(v_size) on conflict(size) do nothing;
  select id into v_size_id from public.tyre_sizes where size=v_size;
  insert into public.inventory(tyre_size_id,location_code,quantity) values(v_size_id,v_loc,0)
   on conflict(tyre_size_id,location_code) do nothing;
  select id into v_inv from public.inventory where tyre_size_id=v_size_id and location_code=v_loc for update;
  update public.inventory set quantity=quantity+v_qty,updated_at=now() where id=v_inv;
  insert into public.stock_batches(inventory_id,quantity,unit_cost,purchase_id) values(v_inv,v_qty,v_cost,v_purchase_id);
  insert into public.purchase_items(purchase_id,tyre_size_id,location_code,quantity,unit_cost) values(v_purchase_id,v_size_id,v_loc,v_qty,v_cost);
  insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
   values(v_size_id,v_loc,v_qty,'purchase',v_purchase_id,'Purchase stock received',v_user);
  v_total:=v_total+(v_qty*v_cost);
 end loop;
 update public.purchases set total_cost=v_total where id=v_purchase_id;
 insert into public.activity_log(actor_id,action,details) values(v_user,'purchase_recorded',jsonb_build_object('purchase_id',v_purchase_id,'total',v_total));
 return v_purchase_id;
end; $$;

create or replace function public.transfer_stock(p_tyre_size_id uuid,p_quantity integer,p_from text,p_to text,p_notes text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid:=auth.uid(); v_role text; v_from_id uuid; v_to_id uuid; v_from_qty integer; v_transfer uuid; t record;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 select role into v_role from public.profiles where id=v_user and is_active=true;
 if coalesce(v_role,'')<>'owner' then raise exception 'Owner permission is required.'; end if;
 if p_quantity is null or p_quantity<=0 or p_from=p_to or p_from not in('shop','home') or p_to not in('shop','home') then raise exception 'Invalid transfer.'; end if;
 select id,quantity into v_from_id,v_from_qty from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_from for update;
 if v_from_id is null or v_from_qty<p_quantity then raise exception 'Not enough stock at the source location.'; end if;
 insert into public.inventory(tyre_size_id,location_code,quantity) values(p_tyre_size_id,p_to,0) on conflict(tyre_size_id,location_code) do nothing;
 select id into v_to_id from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_to for update;
 for t in select * from private.take_batches(v_from_id,p_quantity) loop
  insert into public.stock_batches(inventory_id,quantity,unit_cost,received_at,purchase_id) values(v_to_id,t.qty,t.cost,t.received,t.purchase);
 end loop;
 update public.inventory set quantity=quantity-p_quantity,updated_at=now() where id=v_from_id;
 update public.inventory set quantity=quantity+p_quantity,updated_at=now() where id=v_to_id;
 insert into public.stock_transfers(from_location,to_location,notes,created_by) values(p_from,p_to,p_notes,v_user) returning id into v_transfer;
 insert into public.stock_transfer_items(transfer_id,tyre_size_id,quantity) values(v_transfer,p_tyre_size_id,p_quantity);
 insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
 values(p_tyre_size_id,p_from,-p_quantity,'transfer_out',v_transfer,p_notes,v_user),
       (p_tyre_size_id,p_to,p_quantity,'transfer_in',v_transfer,p_notes,v_user);
 insert into public.activity_log(actor_id,action,details) values(v_user,'stock_transferred',jsonb_build_object('size_id',p_tyre_size_id,'quantity',p_quantity,'from',p_from,'to',p_to));
end; $$;

create or replace function public.set_inventory_cost(p_tyre_size_id uuid,p_location_code text,p_unit_cost numeric)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid:=auth.uid(); v_inv uuid;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 if not exists(select 1 from public.profiles where id=v_user and is_active and role='owner') then raise exception 'Owner permission is required.'; end if;
 if p_unit_cost is null or p_unit_cost<0 then raise exception 'Enter a valid unit cost.'; end if;
 select id into v_inv from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_location_code;
 if v_inv is null then raise exception 'Inventory row not found.'; end if;
 update public.stock_batches set unit_cost=p_unit_cost where inventory_id=v_inv and quantity>0 and unit_cost is null;
 if not found then raise exception 'Every tyre here already has a cost price.'; end if;
 insert into public.activity_log(actor_id,action,details) values(v_user,'inventory_cost_updated',jsonb_build_object('inventory_id',v_inv,'unit_cost',p_unit_cost));
end; $$;

create or replace function public.reverse_entry(p_kind text, p_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid:=auth.uid(); v_item record; v_inv uuid; v_left integer;
begin
  if v_user is null then raise exception 'Sign-in is required.'; end if;
  if not exists (select 1 from public.profiles where id=v_user and is_active and role='owner') then
    raise exception 'Owner permission is required.'; end if;
  if p_kind='sale' then
    update public.sales set status='reversed' where id=p_id and status='completed';
    if not found then raise exception 'Sale not found or already reversed.'; end if;
    for v_item in select id,tyre_size_id,location_code,quantity from public.sale_items where sale_id=p_id and location_code is not null loop
      update public.stock_batches b set quantity=b.quantity+s.quantity from public.sale_item_batches s where s.sale_item_id=v_item.id and b.id=s.batch_id;
      update public.inventory set quantity=quantity+v_item.quantity, updated_at=now()
        where tyre_size_id=v_item.tyre_size_id and location_code=v_item.location_code;
      insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
        values(v_item.tyre_size_id,v_item.location_code,v_item.quantity,'reversal',p_id,'Reversed sale',v_user);
    end loop;
  elsif p_kind='purchase' then
    update public.purchases set status='reversed' where id=p_id and status='completed';
    if not found then raise exception 'Purchase not found or already reversed.'; end if;
    for v_item in select tyre_size_id,location_code,sum(quantity)::int quantity from public.purchase_items where purchase_id=p_id group by 1,2 loop
      select id into v_inv from public.inventory where tyre_size_id=v_item.tyre_size_id and location_code=v_item.location_code for update;
      select coalesce(sum(quantity),0) into v_left from public.stock_batches where purchase_id=p_id and inventory_id=v_inv;
      if v_left < v_item.quantity then raise exception 'Some of these tyres have already been sold or moved, so this purchase cannot be reversed.'; end if;
      update public.stock_batches set quantity=0 where purchase_id=p_id and inventory_id=v_inv;
      update public.inventory set quantity=quantity-v_item.quantity, updated_at=now() where id=v_inv;
      insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
        values(v_item.tyre_size_id,v_item.location_code,-v_item.quantity,'reversal',p_id,'Reversed purchase',v_user);
    end loop;
  elsif p_kind='expense' then
    update public.expenses set status='reversed' where id=p_id and status='completed';
    if not found then raise exception 'Expense not found or already reversed.'; end if;
  else raise exception 'Unknown entry type.';
  end if;
  insert into public.activity_log(actor_id,action,details) values(v_user,p_kind||'_reversed',jsonb_build_object('id',p_id));
end; $$;

revoke all on function public.reverse_entry(text,uuid) from public, anon;
grant execute on function public.reverse_entry(text,uuid) to authenticated;

-- Amount already received on older sales, before payments were recorded in the app.
alter table public.sales add column if not exists paid_before_app numeric(12,2) not null default 0 check (paid_before_app >= 0);
-- record_customer_payment adds paid_before_app to the amount already paid (applied to the live database).

-- Count as first written in the arrangement table, before trimming to the Home record.
alter table public.home_rack add column if not exists listed_quantity integer;
