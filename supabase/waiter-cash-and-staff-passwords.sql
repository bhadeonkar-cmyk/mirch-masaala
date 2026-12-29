-- Owner can reset staff passwords (owner only). Applied live as migration waiter_cash_and_staff_passwords.
-- NOTE: the same migration also added, right after the v_method check in
-- mm_staff_record_visit_payment_core and mm_staff_record_table_payment_core:
--   IF public.get_my_staff_role() = 'waiter' AND v_method <> 'cash' THEN
--     RAISE EXCEPTION 'Waiters can record cash only. UPI is confirmed by the owner.'; END IF;
-- and widened their role check to ('admin','waiter').
CREATE OR REPLACE FUNCTION public.mm_admin_set_staff_password(p_role text, p_new_password text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'pg_catalog, public, extensions, pg_temp' AS $function$
DECLARE v_uid uuid;
BEGIN
  IF public.get_my_staff_role() IS DISTINCT FROM 'admin' THEN RAISE EXCEPTION 'Owner sign-in required'; END IF;
  IF p_role IS NULL OR p_role NOT IN ('admin','waiter','kitchen') THEN RAISE EXCEPTION 'Choose owner, waiter or kitchen'; END IF;
  IF p_new_password IS NULL OR length(p_new_password) < 8 OR length(p_new_password) > 72 THEN
    RAISE EXCEPTION 'Password must be 8 to 72 characters';
  END IF;
  SELECT s.user_id INTO v_uid FROM public.staff_profiles s WHERE s.role = p_role LIMIT 1;
  IF v_uid IS NULL THEN RAISE EXCEPTION 'No % account found', p_role; END IF;
  UPDATE auth.users SET encrypted_password = extensions.crypt(p_new_password, extensions.gen_salt('bf')), updated_at = now() WHERE id = v_uid;
  INSERT INTO public.order_management_audit (restaurant_id, action, reason, actor_user_id, created_at)
  VALUES ('a3702d10-6673-4c06-9783-1d61c945ecd5', 'STAFF_PASSWORD_CHANGED', p_role, auth.uid(), now());
  RETURN jsonb_build_object('ok', true, 'role', p_role);
END $function$;
REVOKE ALL ON FUNCTION public.mm_admin_set_staff_password(text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mm_admin_set_staff_password(text,text) TO authenticated;

-- Payment log with who recorded each entry (owner only).
create or replace function public.mm_admin_payment_log()
returns table(id uuid, ticket_id text, table_number text, amount numeric, method text, note text, created_at timestamptz, recorded_by text)
language plpgsql security definer set search_path to 'pg_catalog, public, pg_temp' as $f$
begin
  if public.get_my_staff_role() is distinct from 'admin' then raise exception 'Owner sign-in required'; end if;
  return query
  select p.id, p.ticket_id::text, p.table_number::text, p.amount, p.method::text, p.note, p.created_at,
         coalesce(s.role, 'unknown')::text
  from public.order_payments p
  left join public.staff_profiles s on s.user_id = p.received_by
  where p.restaurant_id = 'a3702d10-6673-4c06-9783-1d61c945ecd5'
  order by p.created_at desc limit 100;
end $f$;
revoke all on function public.mm_admin_payment_log() from public, anon;
grant execute on function public.mm_admin_payment_log() to authenticated;
