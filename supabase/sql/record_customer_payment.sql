-- VTSM Tyres: install or replace record_customer_payment.
-- Run this file as a separate query in Supabase SQL Editor.

create or replace function public.record_customer_payment(
  p_sale_id uuid,
  p_amount numeric,
  p_method text,
  p_reference text,
  p_notes text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_role text;
  v_created_by uuid;
  v_total numeric(12,2);
  v_paid numeric(12,2);
  v_known boolean;
begin
  if v_user is null then raise exception 'Sign-in is required.'; end if;
  select role into v_role from public.profiles where id=v_user and is_active=true;
  if coalesce(v_role,'') not in ('owner','staff') then raise exception 'Your account is inactive or not authorized.'; end if;
  select total_amount,created_by,payment_status_known
    into v_total,v_created_by,v_known
    from public.sales where id=p_sale_id and status='completed' for update;
  if not found then raise exception 'Sale not found.'; end if;
  if v_role='staff' and v_created_by<>v_user then raise exception 'You can only record payments for sales you entered.'; end if;
  if not v_known then raise exception 'Payment history was not included in this historical import. Verify the original record before entering a collection.'; end if;
  if p_amount is null or p_amount<=0 then raise exception 'Enter a payment amount greater than zero.'; end if;
  if p_method not in ('cash','mtn_momo','telecel_cash','at_money') then raise exception 'Select a valid payment method.'; end if;
  select coalesce(sum(amount),0) into v_paid from public.sale_payments where sale_id=p_sale_id;
  if p_amount > v_total-v_paid then raise exception 'Payment is greater than the outstanding balance.'; end if;
  insert into public.sale_payments(sale_id,amount,method,provider_reference,received_by,notes)
    values(p_sale_id,p_amount,p_method,nullif(trim(p_reference),''),v_user,nullif(trim(p_notes),''));
  insert into public.activity_log(actor_id,action,details)
    values(v_user,'customer_payment_recorded',jsonb_build_object('sale_id',p_sale_id,'amount',p_amount,'method',p_method));
end;
$$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) TO authenticated;
