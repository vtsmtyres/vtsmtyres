-- Supplier name on every stock batch, and one place to correct a batch's cost price and supplier.
alter table public.stock_batches add column if not exists supplier_name text;

-- Same as before, but the batch also keeps the supplier.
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
  insert into public.stock_batches(inventory_id,quantity,unit_cost,purchase_id,supplier_name) values(v_inv,v_qty,v_cost,v_purchase_id,nullif(trim(p_supplier),''));
  insert into public.purchase_items(purchase_id,tyre_size_id,location_code,quantity,unit_cost) values(v_purchase_id,v_size_id,v_loc,v_qty,v_cost);
  insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
   values(v_size_id,v_loc,v_qty,'purchase',v_purchase_id,'Purchase stock received',v_user);
  v_total:=v_total+(v_qty*v_cost);
 end loop;
 update public.purchases set total_cost=v_total where id=v_purchase_id;
 insert into public.activity_log(actor_id,action,details) values(v_user,'purchase_recorded',jsonb_build_object('purchase_id',v_purchase_id,'total',v_total));
 return v_purchase_id;
end; $$;

-- Same as before, but the supplier moves with the tyres.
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
  insert into public.stock_batches(inventory_id,quantity,unit_cost,received_at,purchase_id,supplier_name)
   select v_to_id,t.qty,t.cost,t.received,t.purchase,b.supplier_name from public.stock_batches b where b.id=t.batch_id;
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

-- Changes all in-stock tyres of a size that share this cost price and supplier, at Shop and Home together.
-- The new cost may stay empty only where there was none. Past sales that already have a cost keep it.
-- A sale with an unknown cost gets one once every tyre in it has a price.
create or replace function public.adjust_stock_line(p_tyre_size_id uuid,p_old_cost numeric,p_old_supplier text,p_new_cost numeric,p_new_supplier text)
returns integer language plpgsql security definer set search_path='' as $$
declare v_user uuid:=auth.uid(); v_ids uuid[]; v_qty integer; v_cost numeric(12,2); v_supplier text:=nullif(trim(p_new_supplier),'');
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 if not exists(select 1 from public.profiles where id=v_user and is_active and role='owner') then raise exception 'Owner permission is required.'; end if;
 if p_new_cost<=0 or p_new_cost>=100000 or (p_new_cost is null and p_old_cost is not null) then raise exception 'Enter a valid cost price.'; end if;
 if length(v_supplier)>80 then raise exception 'The supplier name is too long.'; end if;
 v_cost:=round(p_new_cost,2);
 with changed as (
  update public.stock_batches b set unit_cost=v_cost,supplier_name=v_supplier from public.inventory i
   where i.id=b.inventory_id and i.tyre_size_id=p_tyre_size_id and b.quantity>0
    and b.unit_cost is not distinct from p_old_cost and b.supplier_name is not distinct from p_old_supplier
   returning b.id,b.quantity)
 select array_agg(id),sum(quantity)::int into v_ids,v_qty from changed;
 if v_ids is null then raise exception 'These tyres have changed since you opened the page. Refresh and try again.'; end if;
 if v_cost is distinct from p_old_cost then
  update public.sale_item_costs c set total_cost=t.total,unit_cost=round(t.total/t.qty,2)
   from (select s.sale_item_id,sum(s.quantity*b.unit_cost) total,sum(s.quantity) qty
         from public.sale_item_batches s join public.stock_batches b on b.id=s.batch_id
         where s.sale_item_id in (select x.sale_item_id from public.sale_item_batches x where x.batch_id=any(v_ids))
         group by s.sale_item_id having bool_and(b.unit_cost is not null)) t
   where c.sale_item_id=t.sale_item_id and c.total_cost is null and c.unit_cost is null;
 end if;
 insert into public.activity_log(actor_id,action,details) values(v_user,'stock_line_adjusted',
  jsonb_build_object('size_id',p_tyre_size_id,'quantity',v_qty,'old_cost',p_old_cost,'new_cost',v_cost,
   'old_supplier',p_old_supplier,'new_supplier',v_supplier,'batch_ids',to_jsonb(v_ids)));
 return v_qty;
end; $$;
revoke all on function public.adjust_stock_line(uuid,numeric,text,numeric,text) from public, anon;
grant execute on function public.adjust_stock_line(uuid,numeric,text,numeric,text) to authenticated;
