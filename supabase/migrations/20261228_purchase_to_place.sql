-- Records a purchase and, for Home stock, puts it straight into the chosen place (one transaction).
create or replace function public.record_purchase_to_place(p_supplier text,p_reference text,p_notes text,p_items jsonb,p_place text,p_row int,p_group text)
returns uuid language plpgsql security invoker set search_path='' as $$
declare v uuid; i jsonb; v_from bigint;
begin
  v := public.record_purchase(p_supplier,p_reference,p_notes,p_items);
  for i in select value from jsonb_array_elements(p_items) loop
    if i->>'location_code'='home' then
      select id into v_from from public.home_rack where place='unplaced' and rack_row=0 and rim_group=''
        and size=replace(trim(i->>'tyre_size'),' ','') order by position limit 1;
      if v_from is null then raise exception 'Could not find the new tyres to place. Nothing was saved.'; end if;
      perform public.move_home_tyres(v_from,(i->>'quantity')::int,p_place,p_row,p_group);
    end if;
  end loop;
  return v;
end $$;
revoke all on function public.record_purchase_to_place(text,text,text,jsonb,text,int,text) from public, anon;
grant execute on function public.record_purchase_to_place(text,text,text,jsonb,text,int,text) to authenticated;
