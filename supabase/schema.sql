-- Shāhöud öğlu production schema
-- Run once in Supabase SQL Editor. Create the first Auth user, then add its UUID
-- to public.app_admins as described in README.md.
create extension if not exists pgcrypto;

create table if not exists public.app_admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now()
);

create or replace function public.is_app_admin()
returns boolean language sql stable security definer
set search_path = public, auth
as $$
  select exists(select 1 from public.app_admins where user_id = auth.uid());
$$;

create table if not exists public.categories (
 id uuid primary key default gen_random_uuid(),
 name_ar text not null, name_en text not null default '',
 sort_order integer not null default 0, active boolean not null default true,
 created_at timestamptz not null default now()
);
create table if not exists public.products (
 id uuid primary key default gen_random_uuid(),
 category_id uuid references public.categories(id) on delete set null,
 name_ar text not null, name_en text not null default '',
 description_ar text not null default '', description_en text not null default '',
 price bigint not null default 0 check(price>=0), image_url text not null default '',
 available boolean not null default true, featured boolean not null default false,
 created_at timestamptz not null default now()
);
create table if not exists public.restaurant_tables (
 id uuid primary key default gen_random_uuid(), name text not null,
 token text unique not null default encode(gen_random_bytes(18),'hex'),
 active boolean not null default true, created_at timestamptz not null default now()
);
create table if not exists public.orders (
 id uuid primary key default gen_random_uuid(),
 customer_name text not null default '', customer_phone text not null default '',
 notes text not null default '', order_type text not null check(order_type in ('table','takeaway')),
 table_token text, items jsonb not null default '[]'::jsonb,
 total bigint not null default 0 check(total>=0),
 status text not null default 'new' check(status in ('new','preparing','ready','completed','cancelled')),
 created_at timestamptz not null default now()
);
create table if not exists public.site_settings (
 id integer primary key default 1 check(id=1),
 restaurant_name text not null default 'Shāhöud öğlu',
 tagline_ar text not null default '', tagline_en text not null default '',
 whatsapp text not null default '', instagram text not null default '',
 facebook text not null default '', maps_url text not null default '',
 address_ar text not null default '', address_en text not null default '',
 hours_ar text not null default '', hours_en text not null default '',
 hero_image text not null default '', accepting_orders boolean not null default true
);
insert into public.site_settings(id) values(1) on conflict(id) do nothing;

alter table public.app_admins enable row level security;
alter table public.categories enable row level security;
alter table public.products enable row level security;
alter table public.restaurant_tables enable row level security;
alter table public.orders enable row level security;
alter table public.site_settings enable row level security;

drop policy if exists "public read categories" on public.categories;
drop policy if exists "public read products" on public.products;
drop policy if exists "public read active tables" on public.restaurant_tables;
drop policy if exists "public read settings" on public.site_settings;
drop policy if exists "public create orders" on public.orders;
drop policy if exists "admin read orders" on public.orders;
drop policy if exists "admin update orders" on public.orders;
drop policy if exists "admin delete orders" on public.orders;
drop policy if exists "admin manage categories" on public.categories;
drop policy if exists "admin manage products" on public.products;
drop policy if exists "admin manage tables" on public.restaurant_tables;
drop policy if exists "admin manage settings" on public.site_settings;

create policy "public read active categories" on public.categories for select using(active=true or public.is_app_admin());
create policy "public read available products" on public.products for select using(available=true or public.is_app_admin());
-- QR token is a public table identifier; only active tables are exposed.
create policy "public read active tables" on public.restaurant_tables for select using(active=true or public.is_app_admin());
create policy "public read settings" on public.site_settings for select using(true);
create policy "admin read allowlist" on public.app_admins for select to authenticated using(user_id=auth.uid());
create policy "admin manage categories" on public.categories for all to authenticated using(public.is_app_admin()) with check(public.is_app_admin());
create policy "admin manage products" on public.products for all to authenticated using(public.is_app_admin()) with check(public.is_app_admin());
create policy "admin manage tables" on public.restaurant_tables for all to authenticated using(public.is_app_admin()) with check(public.is_app_admin());
create policy "admin manage settings" on public.site_settings for all to authenticated using(public.is_app_admin()) with check(public.is_app_admin());
create policy "admin read orders" on public.orders for select to authenticated using(public.is_app_admin());
create policy "admin update orders" on public.orders for update to authenticated using(public.is_app_admin()) with check(public.is_app_admin());
create policy "admin delete orders" on public.orders for delete to authenticated using(public.is_app_admin());

-- Customers cannot choose prices or totals. The database rebuilds the order from
-- current product prices and rejects unavailable products / invalid table tokens.
create or replace function public.submit_order(
  p_customer_name text,
  p_customer_phone text,
  p_notes text,
  p_order_type text,
  p_table_token text,
  p_items jsonb
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := gen_random_uuid();
  v_total bigint := 0;
  v_items jsonb := '[]'::jsonb;
  v_line jsonb;
  v_product public.products%rowtype;
  v_qty integer;
  v_count integer := 0;
  v_settings public.site_settings%rowtype;
begin
  select * into v_settings from public.site_settings where id=1;
  if not found or not v_settings.accepting_orders then
    raise exception 'Orders are currently paused';
  end if;
  if p_order_type not in ('table','takeaway') then raise exception 'Invalid order type'; end if;
  if p_order_type='table' and not exists(
    select 1 from public.restaurant_tables where token=p_table_token and active=true
  ) then raise exception 'Invalid or inactive table QR'; end if;
  if p_order_type='takeaway' then p_table_token := null; end if;
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then
    raise exception 'Cart is empty';
  end if;
  for v_line in select value from jsonb_array_elements(p_items)
  loop
    v_count := v_count + 1;
    if v_count > 40 then raise exception 'Too many items'; end if;
    v_qty := (v_line->>'qty')::integer;
    if v_qty < 1 or v_qty > 50 then raise exception 'Invalid quantity'; end if;
    select * into v_product from public.products
      where id=(v_line->>'product_id')::uuid and available=true;
    if not found then raise exception 'A product is unavailable'; end if;
    v_total := v_total + v_product.price * v_qty;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'product_id',v_product.id,'name_ar',v_product.name_ar,
      'name_en',v_product.name_en,'qty',v_qty,'unit_price',v_product.price
    ));
  end loop;
  if v_total > 100000000000 then raise exception 'Order total is too high'; end if;
  insert into public.orders(id,customer_name,customer_phone,notes,order_type,table_token,items,total)
  values(v_id,left(coalesce(p_customer_name,''),120),left(coalesce(p_customer_phone,''),40),
    left(coalesce(p_notes,''),1000),p_order_type,p_table_token,v_items,v_total);
  return v_id;
end;
$$;
revoke all on function public.submit_order(text,text,text,text,text,jsonb) from public, anon, authenticated;
grant execute on function public.submit_order(text,text,text,text,text,jsonb) to anon, authenticated;

-- Public can only invoke submit_order; direct inserts are intentionally not allowed.
grant select on public.categories, public.products, public.restaurant_tables, public.site_settings to anon, authenticated;
grant select, update, delete on public.orders to authenticated;
grant insert, update, delete on public.categories, public.products, public.restaurant_tables, public.site_settings to authenticated;
grant select on public.app_admins to authenticated;

-- Public image bucket. Admin write access is additionally checked through is_app_admin().
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
values('menu-images','menu-images',true,5242880,array['image/jpeg','image/png','image/webp'])
on conflict(id) do update set public=true,file_size_limit=5242880,
  allowed_mime_types=array['image/jpeg','image/png','image/webp'];
drop policy if exists "Public can view menu images" on storage.objects;
drop policy if exists "Only app admin uploads menu images" on storage.objects;
drop policy if exists "Only app admin updates menu images" on storage.objects;
drop policy if exists "Only app admin deletes menu images" on storage.objects;
create policy "Public can view menu images" on storage.objects for select using(bucket_id='menu-images');
create policy "Only app admin uploads menu images" on storage.objects for insert to authenticated with check(bucket_id='menu-images' and public.is_app_admin());
create policy "Only app admin updates menu images" on storage.objects for update to authenticated using(bucket_id='menu-images' and public.is_app_admin()) with check(bucket_id='menu-images' and public.is_app_admin());
create policy "Only app admin deletes menu images" on storage.objects for delete to authenticated using(bucket_id='menu-images' and public.is_app_admin());

-- No sample categories, products, tables, or orders are inserted.

-- ============================================================
-- OPEN TABLE ACCOUNTS (TABLE TABS) + PAYMENT CLOSURE
-- Safe to run on an existing installation. Existing orders remain
-- unchanged; only new table orders are attached to an open session.
-- ============================================================

create table if not exists public.table_sessions (
  id uuid primary key default gen_random_uuid(),
  table_id uuid not null references public.restaurant_tables(id) on delete restrict,
  opened_at timestamptz not null default now(),
  closed_at timestamptz,
  total bigint not null default 0 check (total >= 0),
  paid_total bigint,
  paid_at timestamptz,
  constraint table_sessions_close_consistency check (
    (closed_at is null and paid_at is null and paid_total is null)
    or (closed_at is not null and paid_at is not null and paid_total is not null)
  )
);
create unique index if not exists one_open_session_per_table
  on public.table_sessions(table_id) where closed_at is null;
create index if not exists table_sessions_opened_at_idx
  on public.table_sessions(opened_at desc);

alter table public.orders add column if not exists session_id uuid
  references public.table_sessions(id) on delete set null;
create index if not exists orders_session_id_idx on public.orders(session_id);

alter table public.table_sessions enable row level security;
drop policy if exists "admin read table sessions" on public.table_sessions;
create policy "admin read table sessions" on public.table_sessions
  for select to authenticated using (public.is_app_admin());
grant select on public.table_sessions to authenticated;

-- Every table order joins its current open account. Locking the table row
-- serializes simultaneous orders and payment closure for the same table.
create or replace function public.submit_order(
  p_customer_name text,
  p_customer_phone text,
  p_notes text,
  p_order_type text,
  p_table_token text,
  p_items jsonb
) returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id uuid := gen_random_uuid();
  v_total bigint := 0;
  v_items jsonb := '[]'::jsonb;
  v_line jsonb;
  v_product public.products%rowtype;
  v_qty integer;
  v_count integer := 0;
  v_settings public.site_settings%rowtype;
  v_table_id uuid;
  v_session_id uuid;
begin
  select * into v_settings from public.site_settings where id=1;
  if not found or not v_settings.accepting_orders then
    raise exception 'Orders are currently paused';
  end if;
  if p_order_type not in ('table','takeaway') then
    raise exception 'Invalid order type';
  end if;

  if p_order_type='table' then
    select id into v_table_id
      from public.restaurant_tables
      where token=p_table_token and active=true
      for update;
    if not found then
      raise exception 'Invalid or inactive table QR';
    end if;

    select id into v_session_id
      from public.table_sessions
      where table_id=v_table_id and closed_at is null
      for update;
    if not found then
      insert into public.table_sessions(table_id)
      values(v_table_id)
      returning id into v_session_id;
    end if;
  else
    p_table_token := null;
  end if;

  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items)=0 then
    raise exception 'Cart is empty';
  end if;

  for v_line in select value from jsonb_array_elements(p_items)
  loop
    v_count := v_count + 1;
    if v_count > 40 then raise exception 'Too many items'; end if;
    v_qty := (v_line->>'qty')::integer;
    if v_qty < 1 or v_qty > 50 then raise exception 'Invalid quantity'; end if;

    select * into v_product
      from public.products
      where id=(v_line->>'product_id')::uuid and available=true;
    if not found then raise exception 'A product is unavailable'; end if;

    v_total := v_total + v_product.price * v_qty;
    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'product_id',v_product.id,
      'name_ar',v_product.name_ar,
      'name_en',v_product.name_en,
      'qty',v_qty,
      'unit_price',v_product.price
    ));
  end loop;

  if v_total > 100000000000 then
    raise exception 'Order total is too high';
  end if;

  insert into public.orders(
    id,customer_name,customer_phone,notes,order_type,table_token,session_id,items,total
  )
  values(
    v_id,
    left(coalesce(p_customer_name,''),120),
    left(coalesce(p_customer_phone,''),40),
    left(coalesce(p_notes,''),1000),
    p_order_type,p_table_token,v_session_id,v_items,v_total
  );

  if v_session_id is not null then
    update public.table_sessions
      set total=total+v_total
      where id=v_session_id;
  end if;

  return v_id;
end;
$$;
revoke all on function public.submit_order(text,text,text,text,text,jsonb)
  from public, anon, authenticated;
grant execute on function public.submit_order(text,text,text,text,text,jsonb)
  to anon, authenticated;

-- Close the open bill and snapshot the amount received.
-- The next QR order for this table will create a fresh session.
create or replace function public.close_table_session(p_session_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_table_id uuid;
  v_total bigint;
begin
  if not public.is_app_admin() then
    raise exception 'Not authorized';
  end if;

  select table_id into v_table_id
    from public.table_sessions
    where id=p_session_id;
  if not found then
    raise exception 'Table account not found';
  end if;

  perform 1
    from public.restaurant_tables
    where id=v_table_id
    for update;

  select total into v_total
    from public.table_sessions
    where id=p_session_id and closed_at is null
    for update;
  if not found then
    raise exception 'This table account is already closed';
  end if;

  update public.table_sessions
    set closed_at=now(),
        paid_at=now(),
        paid_total=v_total
    where id=p_session_id and closed_at is null;
end;
$$;
revoke all on function public.close_table_session(uuid)
  from public, anon, authenticated;
grant execute on function public.close_table_session(uuid) to authenticated;

-- ============================================================
-- REALTIME ADMIN INBOX
-- Enable push events so the admin dashboard receives new orders,
-- order status changes, and open-account updates without page reload.
-- Safe to run repeatedly in Supabase SQL Editor.
-- ============================================================
alter table public.orders replica identity full;
alter table public.table_sessions replica identity full;
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'orders'
  ) then
    alter publication supabase_realtime add table public.orders;
  end if;
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'table_sessions'
  ) then
    alter publication supabase_realtime add table public.table_sessions;
  end if;
end $$;

-- ============================================================
-- SINGLE OPEN ORDER PER TABLE SESSION
-- New QR submissions append quantities to the existing order row.
-- ============================================================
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
revoke all on function public.submit_order(text,text,text,text,text,jsonb) from public,anon,authenticated;
grant execute on function public.submit_order(text,text,text,text,text,jsonb) to anon,authenticated;

create or replace function public.remove_table_order_item(p_session_id uuid,p_product_id uuid)
returns void language plpgsql security definer set search_path=public as $$
declare v_order public.orders%rowtype; v_new_items jsonb; v_new_total bigint;
begin
 if not public.is_app_admin() then raise exception 'Not authorized'; end if;
 select * into v_order from public.orders where session_id=p_session_id order by created_at limit 1 for update;
 if not found then raise exception 'لا يوجد طلب لهذه الطاولة'; end if;
 select coalesce(jsonb_agg(x),'[]'::jsonb) into v_new_items from jsonb_array_elements(v_order.items) x where x->>'product_id'<>p_product_id::text;
 select coalesce(sum((x->>'qty')::bigint*(x->>'unit_price')::bigint),0) into v_new_total from jsonb_array_elements(v_new_items) x;
 update public.orders set items=v_new_items,total=v_new_total where id=v_order.id;
 update public.table_sessions set total=v_new_total where id=p_session_id;
end; $$;
revoke all on function public.remove_table_order_item(uuid,uuid) from public,anon,authenticated;
grant execute on function public.remove_table_order_item(uuid,uuid) to authenticated;

create or replace function public.clear_table_order(p_session_id uuid)
returns void language plpgsql security definer set search_path=public as $$
begin
 if not public.is_app_admin() then raise exception 'Not authorized'; end if;
 delete from public.orders where session_id=p_session_id;
 update public.table_sessions set total=0 where id=p_session_id and closed_at is null;
end; $$;
revoke all on function public.clear_table_order(uuid) from public,anon,authenticated;
grant execute on function public.clear_table_order(uuid) to authenticated;

create or replace function public.edit_table_order_item(p_session_id uuid,p_product_id uuid,p_delta integer)
returns void language plpgsql security definer set search_path=public as $$
declare v_order public.orders%rowtype; v_new_items jsonb; v_new_total bigint;
begin
 if not public.is_app_admin() then raise exception 'Not authorized'; end if;
 if p_delta not in (-1,0,1) then raise exception 'Invalid quantity change'; end if;
 select * into v_order from public.orders where session_id=p_session_id order by created_at limit 1 for update;
 if not found then raise exception 'لا يوجد طلب لهذه الطاولة'; end if;
 select coalesce(jsonb_agg(case when x->>'product_id'=p_product_id::text and p_delta<>0 then jsonb_set(x,'{qty}',to_jsonb((x->>'qty')::int+p_delta)) else x end),'[]'::jsonb)
 into v_new_items from jsonb_array_elements(v_order.items) x
 where not (x->>'product_id'=p_product_id::text and (p_delta=0 or (x->>'qty')::int+p_delta<=0));
 select coalesce(sum((x->>'qty')::bigint*(x->>'unit_price')::bigint),0) into v_new_total from jsonb_array_elements(v_new_items) x;
 update public.orders set items=v_new_items,total=v_new_total where id=v_order.id;
 update public.table_sessions set total=v_new_total where id=p_session_id and closed_at is null;
end; $$;
revoke all on function public.edit_table_order_item(uuid,uuid,integer) from public,anon,authenticated;
grant execute on function public.edit_table_order_item(uuid,uuid,integer) to authenticated;


-- ============================================================
-- ACCOUNT AUDIT HISTORY: retain paid and deleted table accounts
-- Run this migration on an existing installation.
-- ============================================================
alter table public.table_sessions
  add column if not exists status text not null default 'open',
  add column if not exists deleted_at timestamptz;

-- Backfill existing rows before enforcing the lifecycle constraint.
update public.table_sessions
set status = case
  when deleted_at is not null then 'deleted'
  when closed_at is not null then 'paid'
  else 'open'
end;

-- Normalize older closed rows so the audit constraint accepts legacy data.
update public.table_sessions
set paid_at = coalesce(paid_at, closed_at),
    paid_total = coalesce(paid_total, total, 0)
where closed_at is not null and deleted_at is null;

alter table public.table_sessions
  drop constraint if exists table_sessions_close_consistency;
alter table public.table_sessions
  drop constraint if exists table_sessions_status_check;
alter table public.table_sessions
  add constraint table_sessions_status_check check (
    (status = 'open' and closed_at is null and deleted_at is null)
    or (status = 'paid' and closed_at is not null and paid_at is not null and paid_total is not null and deleted_at is null)
    or (status = 'deleted' and closed_at is not null and deleted_at is not null)
  );

create index if not exists table_sessions_history_idx
  on public.table_sessions(status, opened_at desc);

create or replace function public.close_table_session(p_session_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare v_table_id uuid; v_total bigint;
begin
  if not public.is_app_admin() then raise exception 'Not authorized'; end if;
  select table_id into v_table_id from public.table_sessions
    where id=p_session_id and status='open' for update;
  if not found then raise exception 'Open table account not found'; end if;
  perform 1 from public.restaurant_tables where id=v_table_id for update;
  select coalesce(sum(total),0) into v_total from public.orders where session_id=p_session_id;
  update public.table_sessions
    set status='paid', closed_at=now(), paid_at=now(), paid_total=v_total, total=v_total
    where id=p_session_id and status='open';
end;
$$;

-- A deleted account is archived, not physically deleted. Its order lines
-- remain available in history for later review.
create or replace function public.clear_table_order(p_session_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_app_admin() then raise exception 'Not authorized'; end if;
  update public.table_sessions
    set status='deleted', closed_at=now(), deleted_at=now(), paid_at=null, paid_total=null
    where id=p_session_id and status='open';
  if not found then raise exception 'Open table account not found'; end if;
end;
$$;

revoke all on function public.close_table_session(uuid) from public, anon, authenticated;
grant execute on function public.close_table_session(uuid) to authenticated;
revoke all on function public.clear_table_order(uuid) from public, anon, authenticated;
grant execute on function public.clear_table_order(uuid) to authenticated;

notify pgrst, 'reload schema';
