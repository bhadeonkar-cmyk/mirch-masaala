-- Guests seat themselves by scanning, paid tables free themselves, and the Owner
-- can give a free treat. Run after fix-orders-payments-alerts.sql. Safe to re-run.
BEGIN;

-- 1. A QR scan opens the table (or joins the visit already open there).
CREATE OR REPLACE FUNCTION public.mm_public_activate_table_visit(p_table_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_rid uuid := 'a3702d10-6673-4c06-9783-1d61c945ecd5';
  v_table text;
  v_table_id uuid;
  v_visit public.restaurant_table_visits%ROWTYPE;
BEGIN
  IF p_table_number IS NULL OR trim(p_table_number) !~ '^[0-9]{1,2}$' THEN
    RAISE EXCEPTION 'Choose a valid table number';
  END IF;
  v_table := lpad(trim(p_table_number), 2, '0');
  SELECT t.id INTO v_table_id FROM public.restaurant_tables t
  WHERE t.restaurant_id = v_rid AND lpad(t.table_number::text, 2, '0') = v_table
    AND t.is_active = true LIMIT 1;
  IF v_table_id IS NULL THEN RAISE EXCEPTION 'This table is not active'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext(v_table_id::text));
  SELECT v.* INTO v_visit FROM public.restaurant_table_visits v
  WHERE v.restaurant_id = v_rid AND v.table_id = v_table_id AND v.status = 'OPEN';
  IF v_visit.id IS NULL THEN
    INSERT INTO public.restaurant_table_visits (restaurant_id, table_id, table_number, status)
    VALUES (v_rid, v_table_id, v_table, 'OPEN') RETURNING * INTO v_visit;
  END IF;
  RETURN jsonb_build_object('status', 'OPEN', 'can_order', true, 'visit_id', v_visit.id,
    'started_at', v_visit.started_at, 'message', 'You are ready to order.');
END
$$;
REVOKE ALL ON FUNCTION public.mm_public_activate_table_visit(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mm_public_activate_table_visit(text) TO anon, authenticated;

-- 2. When the last unpaid order of a visit is paid, free the table.
CREATE OR REPLACE FUNCTION public.mm_free_paid_table()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.orders o
    WHERE o.table_visit_id = NEW.table_visit_id
      AND upper(o.status) NOT IN ('PAID', 'CANCELLED')
      AND NOT coalesce(o.is_complimentary, false)
      AND NOT coalesce(o.is_test_order, false)
      AND o.archived_at IS NULL
  ) THEN
    UPDATE public.restaurant_table_visits
    SET status = 'CLOSED', finished_at = now(), finished_by = auth.uid(), last_activity_at = now()
    WHERE id = NEW.table_visit_id AND status = 'OPEN';
  END IF;
  RETURN NULL;
END
$$;
DROP TRIGGER IF EXISTS mm_free_paid_table_trigger ON public.orders;
CREATE TRIGGER mm_free_paid_table_trigger
AFTER UPDATE OF status ON public.orders
FOR EACH ROW WHEN (NEW.status = 'PAID' AND NEW.table_visit_id IS NOT NULL)
EXECUTE FUNCTION public.mm_free_paid_table();

-- 3. Owner only: make the unpaid food complimentary and free the table.
CREATE OR REPLACE FUNCTION public.mm_admin_free_treat(p_table_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_visit public.restaurant_table_visits%ROWTYPE;
  v_order record;
  v_count integer := 0;
BEGIN
  IF public.get_my_staff_role() IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION 'Owner/Admin access required';
  END IF;
  SELECT v.* INTO v_visit FROM public.restaurant_table_visits v
  WHERE v.restaurant_id = 'a3702d10-6673-4c06-9783-1d61c945ecd5'::uuid
    AND lpad(v.table_number, 2, '0') = lpad(trim(p_table_number), 2, '0')
    AND v.status = 'OPEN' FOR UPDATE;
  IF v_visit.id IS NULL THEN RAISE EXCEPTION 'This table is already free'; END IF;

  -- Orders with money already received are refused by the existing function.
  FOR v_order IN
    SELECT o.ticket_id FROM public.orders o
    WHERE o.table_visit_id = v_visit.id AND upper(o.status) NOT IN ('PAID', 'CANCELLED')
      AND NOT o.is_complimentary AND NOT o.is_test_order AND o.archived_at IS NULL
      -- Orders that already have money recorded stay as paid sales.
      AND NOT EXISTS (SELECT 1 FROM public.order_payments p WHERE p.order_id = o.id)
  LOOP
    PERFORM public.mm_admin_set_complimentary(v_order.ticket_id, true, 'Free treat by owner');
    v_count := v_count + 1;
  END LOOP;

  UPDATE public.restaurant_table_visits
  SET status = 'CLOSED', finished_at = now(), finished_by = auth.uid(), last_activity_at = now()
  WHERE id = v_visit.id;
  RETURN jsonb_build_object('ok', true, 'free_orders', v_count);
END
$$;
REVOKE ALL ON FUNCTION public.mm_admin_free_treat(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mm_admin_free_treat(text) TO authenticated;

-- 4. The "table not open" reply should ask for a scan, not for a waiter.
CREATE OR REPLACE FUNCTION public.mm_public_table_visit_status(p_table_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_table_id uuid;
  v_visit record;
BEGIN
  SELECT t.id INTO v_table_id FROM public.restaurant_tables t
  WHERE t.table_number::text = trim(coalesce(p_table_number, '')) AND t.is_active = true LIMIT 1;
  IF v_table_id IS NULL THEN
    RETURN jsonb_build_object('status', 'UNKNOWN', 'can_order', false,
      'message', 'Please scan the QR code on your table again.');
  END IF;
  SELECT v.id, v.started_at INTO v_visit FROM public.restaurant_table_visits v
  WHERE v.table_id = v_table_id AND v.status = 'OPEN' ORDER BY v.started_at DESC LIMIT 1;
  IF v_visit.id IS NULL THEN
    RETURN jsonb_build_object('status', 'AVAILABLE', 'can_order', false,
      'message', 'Please scan the QR code on your table again to start ordering.');
  END IF;
  RETURN jsonb_build_object('status', 'OPEN', 'can_order', true, 'visit_id', v_visit.id,
    'started_at', v_visit.started_at, 'message', 'You are ready to order.');
END
$$;

NOTIFY pgrst, 'reload schema';
COMMIT;
