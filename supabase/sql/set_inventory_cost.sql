-- VTSM Tyres: install or replace set_inventory_cost.
-- Run this file as a separate query in Supabase SQL Editor.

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
REVOKE ALL ON FUNCTION public.set_inventory_cost(uuid,text,numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_inventory_cost(uuid,text,numeric) TO authenticated;
