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

insert into public.categories(name_ar,name_en,sort_order)
select v.name_ar,v.name_en,v.sort_order
from (values
 ('المقبلات','Appetizers',1),('المشاوي','Grills',2),('الأطباق الرئيسية','Main Courses',3),
 ('السلطات','Salads',4),('الحلويات','Desserts',5),('المشروبات','Drinks',6)
) as v(name_ar,name_en,sort_order)
where not exists(select 1 from public.categories c where c.name_ar=v.name_ar);
