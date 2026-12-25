-- Where each Home tyre is kept, with moves between places. Applied to the live database.
alter table public.home_rack add column if not exists place text not null default 'table' check (place in ('table','behind','garage','front','unplaced'));
alter table public.home_rack add column if not exists trimmed_to integer;
update public.home_rack set trimmed_to=quantity where listed_quantity is distinct from quantity;

-- Tyres outside the table: rim 13 and 14 behind the house, the rest in the garage.
insert into public.home_rack(rack_row,rim_group,position,size,quantity,place)
select 0,'',0,r.size,r.q-coalesce(t.q,0),case when r.size ~ '(/|/R/)1[34][^0-9]*$' then 'behind' else 'garage' end
from (select replace(z.size,' ','') size, sum(i.quantity)::int q from public.inventory i join public.tyre_sizes z on z.id=i.tyre_size_id where i.location_code='home' group by 1) r
left join (select size, sum(quantity)::int q from public.home_rack group by 1) t on t.size=r.size
where r.q-coalesce(t.q,0)>0 and not exists (select 1 from public.home_rack where place<>'table');

create table public.home_moves (
  id bigint generated always as identity primary key,
  moved_at timestamptz not null default now(), moved_by uuid not null,
  size text not null, quantity integer not null check (quantity>0),
  from_place text not null, to_place text not null
);
alter table public.home_moves enable row level security;
revoke all on public.home_moves from anon, authenticated;
grant select on public.home_moves to authenticated;
create policy home_moves_read on public.home_moves for select to authenticated using ((select private.current_role()) is not null);

create or replace function private.place_label(r public.home_rack) returns text language sql immutable set search_path='' as $$
  select case r.place when 'table' then 'Table row '||r.rack_row||', '||r.rim_group when 'behind' then 'Behind the house'
    when 'garage' then 'Garage' when 'front' then 'Front' else 'Not yet placed' end $$;

create or replace function private.add_to_place(p_place text,p_row int,p_group text,p_size text,p_qty int)
returns public.home_rack language plpgsql security definer set search_path='' as $$
declare d public.home_rack;
begin
  select * into d from public.home_rack where place=p_place and size=p_size and rack_row=p_row and rim_group=p_group order by position limit 1 for update;
  if found then update public.home_rack set quantity=coalesce(quantity,0)+p_qty where id=d.id returning * into d;
  else insert into public.home_rack(rack_row,rim_group,position,size,quantity,place)
    values(p_row,p_group,coalesce((select max(position)+1 from public.home_rack where rack_row=p_row and rim_group=p_group),1),p_size,p_qty,p_place) returning * into d;
  end if;
  return d;
end $$;

-- Keeps the places adding up to the Home stock, whatever changes it.
create or replace function private.sync_home_places() returns trigger language plpgsql security definer set search_path='' as $$
declare v_size text; v_delta int; v_left int; v_take int; v_pick bigint; r public.home_rack;
begin
  if new.location_code<>'home' then return new; end if;
  v_delta := new.quantity - case when tg_op='UPDATE' then old.quantity else 0 end;
  if v_delta=0 then return new; end if;
  select replace(size,' ','') into v_size from public.tyre_sizes where id=new.tyre_size_id;
  if v_delta>0 then perform private.add_to_place('unplaced',0,'',v_size,v_delta); return new; end if;
  v_left := -v_delta;
  v_pick := nullif(current_setting('app.home_place',true),'')::bigint;
  if v_pick is not null and not exists (select 1 from public.home_rack where id=v_pick and size=v_size and quantity>=v_left) then
    raise exception 'There are not that many of this size in the place you chose. Nothing was saved.';
  end if;
  for r in select * from public.home_rack where size=v_size and quantity>0
    order by (id=v_pick) desc nulls last, array_position(array['unplaced','garage','behind','front','table'],place), rack_row desc, position desc for update loop
    exit when v_left=0;
    v_take := least(r.quantity,v_left);
    update public.home_rack set quantity=quantity-v_take where id=r.id;
    v_left := v_left-v_take;
  end loop;
  return new;
end $$;
revoke all on function private.place_label(public.home_rack), private.add_to_place(text,int,text,text,int), private.sync_home_places() from public, anon, authenticated;
create trigger inventory_home_places after insert or update of quantity on public.inventory for each row execute function private.sync_home_places();

create or replace function public.move_home_tyres(p_from_id bigint,p_quantity int,p_place text,p_row int,p_group text)
returns void language plpgsql security definer set search_path='' as $$
declare v_user uuid:=auth.uid(); s public.home_rack; d public.home_rack;
begin
  if v_user is null or not exists (select 1 from public.profiles where id=v_user and is_active and role='owner') then raise exception 'Owner permission is required.'; end if;
  if p_place not in ('table','behind','garage','front') then raise exception 'Choose where to move the tyres.'; end if;
  if p_place='table' and (p_row not between 1 and 8 or p_group not in ('RIMS 13-15','RIMS 17.5 to 20','RIM 17')) then raise exception 'Choose a table row and column.'; end if;
  if p_place<>'table' then p_row:=0; p_group:=''; end if;
  select * into s from public.home_rack where id=p_from_id for update;
  if not found or p_quantity is null or p_quantity<=0 or coalesce(s.quantity,0)<p_quantity then raise exception 'There are not that many tyres in that place.'; end if;
  if s.place=p_place and s.rack_row=p_row and s.rim_group=p_group then raise exception 'The tyres are already there.'; end if;
  update public.home_rack set quantity=quantity-p_quantity where id=s.id;
  d := private.add_to_place(p_place,p_row,p_group,s.size,p_quantity);
  insert into public.home_moves(moved_by,size,quantity,from_place,to_place) values(v_user,s.size,p_quantity,private.place_label(s),private.place_label(d));
end $$;

create or replace function public.record_sale_from_place(p_place_id bigint,p_customer_name text,p_customer_phone text,p_notes text,p_items jsonb,p_payments jsonb)
returns uuid language plpgsql security invoker set search_path='' as $$
declare v uuid;
begin
  perform set_config('app.home_place',p_place_id::text,true);
  v := public.record_sale(p_customer_name,p_customer_phone,p_notes,p_items,p_payments);
  perform set_config('app.home_place','',true);
  return v;
end $$;
create or replace function public.transfer_from_place(p_place_id bigint,p_tyre_size_id uuid,p_quantity int,p_notes text)
returns void language plpgsql security invoker set search_path='' as $$
begin
  perform set_config('app.home_place',p_place_id::text,true);
  perform public.transfer_stock(p_tyre_size_id,p_quantity,'home','shop',p_notes);
  perform set_config('app.home_place','',true);
end $$;
revoke all on function public.move_home_tyres(bigint,int,text,int,text), public.record_sale_from_place(bigint,text,text,text,jsonb,jsonb), public.transfer_from_place(bigint,uuid,int,text) from public, anon;
grant execute on function public.move_home_tyres(bigint,int,text,int,text), public.record_sale_from_place(bigint,text,text,text,jsonb,jsonb), public.transfer_from_place(bigint,uuid,int,text) to authenticated;

-- Table rows 1 to 10 (rows 9 and 10 sat inside the row 8 cell of the source document); the garage is shown as Cage.
-- private.place_label and the move_home_tyres row limit were updated in the live database.
