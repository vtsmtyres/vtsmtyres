-- VTSM Tyres: install or replace record_purchase.
-- Run this file as a separate query in Supabase SQL Editor.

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
REVOKE ALL ON FUNCTION public.record_purchase(text,text,text,jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_purchase(text,text,text,jsonb) TO authenticated;
