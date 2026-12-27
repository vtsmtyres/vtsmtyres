-- Deleting a wrong purchase: tyres leave the Home place they were put in, a mistyped new size
-- goes away with it, and the activity log says what was deleted. The record itself is kept as 'reversed'.
create or replace function public.reverse_entry(p_kind text,p_id uuid)
returns void language plpgsql security definer set search_path='' as $$
declare v_user uuid:=auth.uid(); v_item record; v_inv uuid; v_left integer; v_made timestamptz; v_place bigint;
 v_details jsonb:=jsonb_build_object('id',p_id);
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
  update public.purchases set status='reversed' where id=p_id and status='completed' returning created_at into v_made;
  if not found then raise exception 'This purchase was already deleted. Refresh the page.'; end if;
  select v_details||jsonb_build_object('total',p.total_cost,'items',coalesce((select jsonb_agg(jsonb_build_object('size',z.size,'quantity',i.quantity))
    from public.purchase_items i join public.tyre_sizes z on z.id=i.tyre_size_id where i.purchase_id=p_id),'[]'::jsonb))
   into v_details from public.purchases p where p.id=p_id;
  for v_item in select i.tyre_size_id,i.location_code,z.size,sum(i.quantity)::int quantity from public.purchase_items i
    join public.tyre_sizes z on z.id=i.tyre_size_id where i.purchase_id=p_id group by 1,2,3 loop
   select id into v_inv from public.inventory where tyre_size_id=v_item.tyre_size_id and location_code=v_item.location_code for update;
   select coalesce(sum(quantity),0) into v_left from public.stock_batches where purchase_id=p_id and inventory_id=v_inv;
   if v_left < v_item.quantity then raise exception 'Some of these tyres have already been sold, moved between Shop and Home, or taken off on the Inventory page. Undo that first, then delete the purchase.'; end if;
   update public.stock_batches set quantity=0 where purchase_id=p_id and inventory_id=v_inv;
   v_place:=null;
   if v_item.location_code='home' then
    -- A purchase and its first Home placement are saved together, so they carry the same time.
    select r.id into v_place from public.home_moves m join public.home_rack r on r.size=m.size and private.place_label(r)=m.to_place
     where m.moved_at=v_made and m.size=replace(v_item.size,' ','') and r.quantity>=v_item.quantity limit 1;
   end if;
   perform set_config('app.home_place',coalesce(v_place::text,''),true);
   update public.inventory set quantity=quantity-v_item.quantity, updated_at=now() where id=v_inv;
   perform set_config('app.home_place','',true);
   insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
    values(v_item.tyre_size_id,v_item.location_code,-v_item.quantity,'reversal',p_id,'Deleted purchase',v_user);
   -- The size was first typed in this purchase and nothing else uses it: hide it from the size lists.
   update public.tyre_sizes z set is_active=false where z.id=v_item.tyre_size_id and z.created_at=v_made
    and not exists (select 1 from public.inventory i where i.tyre_size_id=z.id and i.quantity>0)
    and not exists (select 1 from public.sale_items s where s.tyre_size_id=z.id)
    and not exists (select 1 from public.purchase_items i join public.purchases p on p.id=i.purchase_id where i.tyre_size_id=z.id and p.status='completed');
  end loop;
 elsif p_kind='expense' then
  update public.expenses set status='reversed' where id=p_id and status='completed';
  if not found then raise exception 'Expense not found or already reversed.'; end if;
 else raise exception 'Unknown entry type.';
 end if;
 insert into public.activity_log(actor_id,action,details) values(v_user,p_kind||'_reversed',v_details);
end; $$;

-- Same as before, but buying a hidden size brings it back to the size lists.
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
  insert into public.tyre_sizes(size) values(v_size) on conflict(size) do update set is_active=true;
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

-- Corrects one Inventory line (same size, cost price and supplier): its count at Shop and Home, its price and supplier.
-- Counts of 0 remove the line. Extra tyres go in as their own batch, so a recorded purchase keeps its own tyres.
create or replace function public.correct_stock_line(p_tyre_size_id uuid,p_old_cost numeric,p_old_supplier text,p_old_shop integer,p_old_home integer,
 p_new_cost numeric,p_new_supplier text,p_new_shop integer,p_new_home integer)
returns void language plpgsql security definer set search_path='' as $$
declare v_user uuid:=auth.uid(); l record; b record; v_inv uuid; v_have integer; v_left integer; v_take integer; v_first timestamptz;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 if not exists(select 1 from public.profiles where id=v_user and is_active and role='owner') then raise exception 'Owner permission is required.'; end if;
 if p_new_shop is null or p_new_home is null or p_new_shop not between 0 and 10000 or p_new_home not between 0 and 10000 then raise exception 'Enter a valid number of tyres.'; end if;
 perform 1 from public.inventory where tyre_size_id=p_tyre_size_id order by id for update;
 select min(s.received_at) into v_first from public.stock_batches s join public.inventory i on i.id=s.inventory_id
  where i.tyre_size_id=p_tyre_size_id and s.quantity>0 and s.unit_cost is not distinct from p_old_cost and s.supplier_name is not distinct from p_old_supplier;
 if v_first is null then raise exception 'These tyres have changed since you opened the page. Refresh and try again.'; end if;
 for l in select * from (values ('shop',p_old_shop,p_new_shop),('home',p_old_home,p_new_home)) v(code,was,want) loop
  select id into v_inv from public.inventory where tyre_size_id=p_tyre_size_id and location_code=l.code;
  select coalesce(sum(quantity),0)::int into v_have from public.stock_batches
   where inventory_id=v_inv and unit_cost is not distinct from p_old_cost and supplier_name is not distinct from p_old_supplier;
  if v_have is distinct from l.was then raise exception 'These tyres have changed since you opened the page. Refresh and try again.'; end if;
  if l.want=v_have then continue; end if;
  if l.want<v_have then
   v_left:=v_have-l.want;
   for b in select id,quantity from public.stock_batches where inventory_id=v_inv and quantity>0
     and unit_cost is not distinct from p_old_cost and supplier_name is not distinct from p_old_supplier order by received_at desc,seq desc for update loop
    exit when v_left=0;
    v_take:=least(b.quantity,v_left); v_left:=v_left-v_take;
    update public.stock_batches set quantity=quantity-v_take where id=b.id;
   end loop;
  else
   if v_inv is null then insert into public.inventory(tyre_size_id,location_code,quantity) values(p_tyre_size_id,l.code,0) returning id into v_inv; end if;
   insert into public.stock_batches(inventory_id,quantity,unit_cost,received_at,supplier_name) values(v_inv,l.want-v_have,p_old_cost,v_first,p_old_supplier);
  end if;
  update public.inventory set quantity=quantity+l.want-v_have,updated_at=now() where id=v_inv;
  insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,note,created_by)
   values(p_tyre_size_id,l.code,l.want-v_have,'adjustment','Stock count corrected',v_user);
 end loop;
 if p_new_shop<>p_old_shop or p_new_home<>p_old_home then
  insert into public.activity_log(actor_id,action,details) values(v_user,'stock_count_corrected',jsonb_build_object('size',(select size from public.tyre_sizes where id=p_tyre_size_id),
   'old_shop',p_old_shop,'old_home',p_old_home,'new_shop',p_new_shop,'new_home',p_new_home,'cost',p_old_cost,'supplier',p_old_supplier));
 end if;
 if p_new_shop+p_new_home>0 and (p_new_cost is distinct from p_old_cost or nullif(trim(p_new_supplier),'') is distinct from p_old_supplier) then
  perform public.adjust_stock_line(p_tyre_size_id,p_old_cost,p_old_supplier,p_new_cost,p_new_supplier);
 end if;
end; $$;
revoke all on function public.correct_stock_line(uuid,numeric,text,integer,integer,numeric,text,integer,integer) from public, anon;
grant execute on function public.correct_stock_line(uuid,numeric,text,integer,integer,numeric,text,integer,integer) to authenticated;
