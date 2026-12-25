-- VTSM Tyres: install or replace transfer_stock.
-- Run this file as a separate query in Supabase SQL Editor.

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
REVOKE ALL ON FUNCTION public.transfer_stock(uuid,integer,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.transfer_stock(uuid,integer,text,text,text) TO authenticated;
