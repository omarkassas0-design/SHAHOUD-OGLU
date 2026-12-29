-- Preserve paid and deleted table accounts in an auditable history.
-- Run this migration once in Supabase SQL Editor.

alter table public.table_sessions
  add column if not exists status text not null default 'open',
  add column if not exists deleted_at timestamptz;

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
  select coalesce(sum(total),0) into v_total
    from public.orders where session_id=p_session_id;
  update public.table_sessions
    set status='paid', closed_at=now(), paid_at=now(), paid_total=v_total, total=v_total
    where id=p_session_id and status='open';
end;
$$;

-- Soft-delete: keep the account and its order lines for later review.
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
