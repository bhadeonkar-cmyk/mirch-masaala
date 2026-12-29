-- Public order board: token numbers + status only (no names, prices, items). Used by tv.html and the app.
-- orders.daily_token is assigned per day (Asia/Kolkata) by trigger mm_assign_daily_token_trigger.
create or replace function public.mm_public_order_board()
returns table(ticket text, table_number text, status text, created_at timestamptz, token integer)
language sql stable security definer set search_path to 'pg_catalog, public, pg_temp' as $$
  select coalesce(o.daily_token::text, '') , lpad(t.table_number::text,2,'0'), upper(o.status)::text, o.created_at, o.daily_token
  from public.orders o join public.restaurant_tables t on t.id=o.table_id
  where o.restaurant_id='a3702d10-6673-4c06-9783-1d61c945ecd5'::uuid
    and upper(o.status) in ('NEW','PREPARING','READY')
    and coalesce(o.is_test_order,false)=false and o.archived_at is null
    and o.created_at >= now() - interval '6 hours'
  order by o.created_at asc limit 80
$$;
revoke all on function public.mm_public_order_board() from public;
grant execute on function public.mm_public_order_board() to anon, authenticated;

-- Daily token (starts at 1 every day, Asia/Kolkata). Already live; kept here for new setups.
alter table public.orders add column if not exists daily_token integer;
create or replace function public.mm_assign_daily_token()
returns trigger language plpgsql set search_path to 'pg_catalog, public, pg_temp' as $f$
declare v_day date; v_next integer;
begin
  v_day := (coalesce(new.created_at, now()) at time zone 'Asia/Kolkata')::date;
  perform pg_advisory_xact_lock(hashtext('mm_daily_token_' || v_day::text));
  select coalesce(max(o.daily_token), 0) + 1 into v_next from public.orders o
  where o.restaurant_id = new.restaurant_id and (o.created_at at time zone 'Asia/Kolkata')::date = v_day;
  new.daily_token := v_next;
  return new;
end $f$;
drop trigger if exists mm_assign_daily_token_trigger on public.orders;
create trigger mm_assign_daily_token_trigger before insert on public.orders for each row execute function public.mm_assign_daily_token();
-- (mm_place_order and mm_get_public_order also return 'token', v_order.daily_token.)
