-- Corrects one recorded sale: date, customer, tyre, location, quantity, price, amount received and method.
-- Stock moves only when the tyre, location or quantity changes. Sales imported from the old records have no
-- location, so they never touch stock; their cost price is typed in instead of coming from the stock batches.
create or replace function public.correct_sale(p_sale_id uuid,p_old_size uuid,p_old_quantity integer,p_old_total numeric,p_old_paid numeric,
 p_date date,p_customer text,p_tyre_size_id uuid,p_location text,p_place_id bigint,p_quantity integer,p_price numeric,p_paid numeric,p_method text,p_cost numeric)
returns void language plpgsql security definer set search_path='' as $$
declare v_user uuid:=auth.uid(); s public.sales; i public.sale_items; c public.sale_item_costs; t record; r record;
 v_customer text:=nullif(trim(p_customer),''); v_price numeric(12,2):=round(p_price,2); v_paid numeric(12,2):=round(p_paid,2);
 v_unit numeric(12,2):=round(p_cost,2); v_cost numeric(12,2); v_total numeric(12,2); v_had numeric(12,2); v_diff numeric(12,2);
 v_old_inv uuid; v_new_inv uuid; v_have integer; v_when timestamptz; v_payments integer; v_method text; v_unknown boolean:=false; v_before jsonb; v_after jsonb;
begin
 if v_user is null then raise exception 'Sign-in is required.'; end if;
 if not exists(select 1 from public.profiles where id=v_user and is_active and role='owner') then raise exception 'Owner permission is required.'; end if;
 select * into s from public.sales where id=p_sale_id and status='completed' for update;
 if not found then raise exception 'This sale was already deleted. Refresh the page.'; end if;
 if (select count(*) from public.sale_items where sale_id=s.id)<>1 then raise exception 'This sale has more than one tyre size. Delete it and record it again.'; end if;
 select * into i from public.sale_items where sale_id=s.id for update;
 select * into c from public.sale_item_costs where sale_item_id=i.id;
 select count(*),coalesce(sum(amount),0)+s.paid_before_app,min(method) into v_payments,v_had,v_method from public.sale_payments where sale_id=s.id;
 if i.tyre_size_id is distinct from p_old_size or i.quantity is distinct from p_old_quantity or s.total_amount is distinct from p_old_total or v_had is distinct from p_old_paid then
  raise exception 'This sale has changed since you opened the page. Refresh and try again.'; end if;

 if p_date is null or p_date<'2020-01-01' or p_date>current_date then raise exception 'Enter a valid sale date, not later than today.'; end if;
 if p_quantity is null or p_quantity not between 1 and 10000 then raise exception 'Enter a valid number of tyres.'; end if;
 if v_price is null or v_price<0 or v_price>=100000 then raise exception 'Enter a valid selling price.'; end if;
 if not exists(select 1 from public.tyre_sizes where id=p_tyre_size_id) then raise exception 'Choose a tyre size.'; end if;
 if (i.location_code is null)<>(p_location is null) or p_location not in ('shop','home') then raise exception 'Choose the Shop or Home.'; end if;
 v_total:=case when p_quantity=i.quantity and v_price=i.unit_selling_price then s.total_amount else p_quantity*v_price end;
 if s.payment_status_known then
  if v_paid is null or v_paid<0 then raise exception 'Enter the amount received.'; end if;
  if v_paid>v_total then raise exception 'The amount received cannot be more than the sale total.'; end if;
  if v_paid<v_total and v_customer is null then raise exception 'Enter customer name when a balance remains.'; end if;
  if p_method not in ('cash','mtn_momo','telecel_cash','at_money') then raise exception 'Select a valid payment method.'; end if;
 end if;
 v_when:=case when p_date=s.sale_date::date then s.sale_date else p_date+interval '12 hours' end;
 v_before:=jsonb_build_object('date',s.sale_date::date,'customer',s.customer_name,'size',(select size from public.tyre_sizes where id=i.tyre_size_id),'location',i.location_code,
  'quantity',i.quantity,'price',i.unit_selling_price,'paid',case when s.payment_status_known then v_had end,'method',case when v_payments=1 then v_method end,'cost',c.unit_cost);

 if i.location_code is null then
  if v_unit<=0 or v_unit>=100000 or (v_unit is null and c.unit_cost is not null) then raise exception 'Enter a valid cost price.'; end if;
  v_cost:=case when v_unit=c.unit_cost and p_quantity=i.quantity then c.total_cost else v_unit*p_quantity end;
  insert into public.sale_item_costs(sale_item_id,unit_cost,total_cost) values(i.id,v_unit,v_cost)
   on conflict(sale_item_id) do update set unit_cost=excluded.unit_cost,total_cost=excluded.total_cost;
 elsif p_tyre_size_id<>i.tyre_size_id or p_location<>i.location_code or p_quantity<>i.quantity then
  -- Put the old tyres back where they came from, then take the right ones, oldest stock first.
  perform 1 from public.inventory where tyre_size_id in (i.tyre_size_id,p_tyre_size_id) order by id for update;
  select id into v_old_inv from public.inventory where tyre_size_id=i.tyre_size_id and location_code=i.location_code;
  select id,quantity into v_new_inv,v_have from public.inventory where tyre_size_id=p_tyre_size_id and location_code=p_location;
  if v_new_inv=v_old_inv then v_have:=v_have+i.quantity; end if;
  if v_new_inv is null or v_have<p_quantity then raise exception 'There is not enough stock of this size at the selected location. Nothing was saved.'; end if;
  update public.stock_batches b set quantity=b.quantity+x.quantity from public.sale_item_batches x where x.sale_item_id=i.id and b.id=x.batch_id;
  delete from public.sale_item_batches where sale_item_id=i.id;
  v_cost:=0;
  for t in select * from private.take_batches(v_new_inv,p_quantity) loop
   insert into public.sale_item_batches(sale_item_id,batch_id,quantity) values(i.id,t.batch_id,t.qty);
   if t.cost is null then v_unknown:=true; else v_cost:=v_cost+t.cost*t.qty; end if;
  end loop;
  v_unit:=case when v_unknown then null else round(v_cost/p_quantity,2) end;
  update public.sale_item_costs set unit_cost=v_unit,total_cost=case when v_unknown then null else v_cost end where sale_item_id=i.id;
  -- One change per stock row, so Home places move only by the difference.
  for r in select x.inv,x.size_id,x.loc,sum(x.n)::int n from (values (v_old_inv,i.tyre_size_id,i.location_code,i.quantity),(v_new_inv,p_tyre_size_id,p_location,-p_quantity)) x(inv,size_id,loc,n)
    group by 1,2,3 having sum(x.n)<>0 loop
   perform set_config('app.home_place',case when r.n<0 and r.loc='home' then coalesce(p_place_id::text,'') else '' end,true);
   update public.inventory set quantity=quantity+r.n,updated_at=now() where id=r.inv;
   insert into public.stock_movements(tyre_size_id,location_code,quantity_change,movement_type,reference_id,note,created_by)
    values(r.size_id,r.loc,r.n,'adjustment',s.id,'Sale corrected',v_user);
  end loop;
  perform set_config('app.home_place','',true);
 else v_unit:=c.unit_cost;
 end if;

 update public.sales set sale_date=v_when,customer_name=v_customer,total_amount=v_total where id=s.id;
 update public.sale_items set tyre_size_id=p_tyre_size_id,location_code=p_location,quantity=p_quantity,unit_selling_price=v_price where id=i.id;

 if s.payment_status_known then
  -- Money received on the day of the sale moves with its date.
  if v_when<>s.sale_date then update public.sale_payments set received_at=v_when where sale_id=s.id and received_at::date=s.sale_date::date; end if;
  if v_payments=1 and p_method is not null then update public.sale_payments set method=p_method where sale_id=s.id; end if;
  v_diff:=v_paid-v_had;
  if v_diff>0 then
   if v_payments>0 then update public.sale_payments set amount=amount+v_diff where id=(select id from public.sale_payments where sale_id=s.id order by received_at desc,id limit 1);
   elsif s.paid_before_app>0 then update public.sales set paid_before_app=paid_before_app+v_diff where id=s.id;
   else insert into public.sale_payments(sale_id,amount,method,received_by,received_at) values(s.id,v_diff,coalesce(p_method,'cash'),v_user,v_when);
   end if;
  elsif v_diff<0 then
   v_diff:=-v_diff;
   for r in select id,amount from public.sale_payments where sale_id=s.id order by received_at desc,id loop
    exit when v_diff=0;
    if r.amount<=v_diff then delete from public.sale_payments where id=r.id; else update public.sale_payments set amount=amount-v_diff where id=r.id; end if;
    v_diff:=v_diff-least(r.amount,v_diff);
   end loop;
   update public.sales set paid_before_app=paid_before_app-v_diff where id=s.id and v_diff>0;
  end if;
 end if;

 v_after:=jsonb_build_object('date',p_date,'customer',v_customer,'size',(select size from public.tyre_sizes where id=p_tyre_size_id),'location',p_location,'quantity',p_quantity,'price',v_price,
  'paid',case when s.payment_status_known then v_paid end,'method',(select min(method) from public.sale_payments where sale_id=s.id having count(*)=1),'cost',v_unit);
 if v_after<>v_before then
  insert into public.activity_log(actor_id,action,details) values(v_user,'sale_corrected',jsonb_build_object('sale_id',s.id,'old',v_before,'new',v_after));
 end if;
end; $$;
revoke all on function public.correct_sale(uuid,uuid,integer,numeric,numeric,date,text,uuid,text,bigint,integer,numeric,numeric,text,numeric) from public, anon;
grant execute on function public.correct_sale(uuid,uuid,integer,numeric,numeric,date,text,uuid,text,bigint,integer,numeric,numeric,text,numeric) to authenticated;
