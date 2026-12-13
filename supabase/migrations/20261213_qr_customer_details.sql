-- Keep QR submissions on the same open table order and persist the latest
-- non-empty customer name/phone plus append each submitted note.
-- Existing order items, totals, and table-session behavior are preserved.

create or replace function public.submit_order(
  p_customer_name text,
  p_customer_phone text,
  p_notes text,
  p_order_type text,
  p_table_token text,
  p_items jsonb
) returns uuid
language plpgsql security definer set search_path=public
as $$
declare
  v_id uuid; v_total bigint:=0; v_items jsonb:='[]'::jsonb;
  v_line jsonb; v_product public.products%rowtype; v_qty integer;
  v_count integer:=0; v_settings public.site_settings%rowtype;
  v_table_id uuid; v_session_id uuid; v_existing jsonb; v_existing_total bigint;
  v_merged jsonb; v_item jsonb; v_found boolean;
begin
  select * into v_settings from public.site_settings where id=1;
  if not found or not v_settings.accepting_orders then raise exception 'Orders are currently paused'; end if;
  if p_order_type not in ('table','takeaway') then raise exception 'Invalid order type'; end if;
  if p_order_type='table' then
    select id into v_table_id from public.restaurant_tables where token=p_table_token and active=true for update;
    if not found then raise exception 'Invalid or inactive table QR'; end if;
    select id into v_session_id from public.table_sessions where table_id=v_table_id and closed_at is null for update;
    if not found then insert into public.table_sessions(table_id) values(v_table_id) returning id into v_session_id; end if;
  else p_table_token:=null; end if;
  if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'Cart is empty'; end if;
  for v_line in select value from jsonb_array_elements(p_items) loop
    v_count:=v_count+1; if v_count>40 then raise exception 'Too many items'; end if;
    v_qty:=(v_line->>'qty')::integer; if v_qty<1 or v_qty>50 then raise exception 'Invalid quantity'; end if;
    select * into v_product from public.products where id=(v_line->>'product_id')::uuid and available=true;
    if not found then raise exception 'A product is unavailable'; end if;
    v_total:=v_total+v_product.price*v_qty;
    v_items:=v_items||jsonb_build_array(jsonb_build_object('product_id',v_product.id,'name_ar',v_product.name_ar,'name_en',v_product.name_en,'qty',v_qty,'unit_price',v_product.price));
  end loop;
  if v_total>100000000000 then raise exception 'Order total is too high'; end if;
  if v_session_id is not null then
    select id,items,total into v_id,v_existing,v_existing_total from public.orders where session_id=v_session_id order by created_at limit 1 for update;
    if found then
      v_merged:=coalesce(v_existing,'[]'::jsonb);
      for v_item in select value from jsonb_array_elements(v_items) loop
        v_found:=false;
        select exists(select 1 from jsonb_array_elements(v_merged) z where z->>'product_id'=v_item->>'product_id') into v_found;
        if v_found then
          select jsonb_agg(case when z->>'product_id'=v_item->>'product_id' then jsonb_set(z,'{qty}',to_jsonb((z->>'qty')::int+(v_item->>'qty')::int)) else z end) into v_merged from jsonb_array_elements(v_merged) z;
        else v_merged:=v_merged||jsonb_build_array(v_item); end if;
      end loop;
      update public.orders set items=v_merged,total=v_existing_total+v_total,customer_name=coalesce(nullif(left(trim(coalesce(p_customer_name,'')),120),''),customer_name),customer_phone=coalesce(nullif(left(trim(coalesce(p_customer_phone,'')),40),''),customer_phone),notes=concat_ws(E'\n',nullif(notes,''),nullif(left(trim(coalesce(p_notes,'')),1000),'')) where id=v_id;
    else
      v_id:=gen_random_uuid();
      insert into public.orders(id,customer_name,customer_phone,notes,order_type,table_token,session_id,items,total)
      values(v_id,left(coalesce(p_customer_name,''),120),left(coalesce(p_customer_phone,''),40),left(coalesce(p_notes,''),1000),'table',p_table_token,v_session_id,v_items,v_total);
    end if;
    update public.table_sessions set total=total+v_total where id=v_session_id;
  else
    v_id:=gen_random_uuid();
    insert into public.orders(id,customer_name,customer_phone,notes,order_type,table_token,items,total)
    values(v_id,left(coalesce(p_customer_name,''),120),left(coalesce(p_customer_phone,''),40),left(coalesce(p_notes,''),1000),p_order_type,null,v_items,v_total);
  end if;
  return v_id;
end; $$;

revoke all on function public.submit_order(text,text,text,text,text,jsonb) from public, anon, authenticated;
grant execute on function public.submit_order(text,text,text,text,text,jsonb) to anon, authenticated;
notify pgrst, 'reload schema';
