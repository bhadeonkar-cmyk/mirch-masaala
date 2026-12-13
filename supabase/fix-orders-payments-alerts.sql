-- Fixes: order submission, per-dish spice/notes, kitchen push, safe payment retries.
-- Run after all other migrations. Safe to re-run; run it again if you re-run an
-- older file that recreates mm_place_order or a payment function.
BEGIN;

-- 1. One order function that accepts what the app sends and saves dish options.
DROP FUNCTION IF EXISTS public.mm_place_order(uuid, text, text, text, jsonb, uuid, uuid, text);
CREATE OR REPLACE FUNCTION public.mm_place_order(
  p_restaurant_id uuid,
  p_table_number text,
  p_ticket_id text,
  p_notes text,
  p_items jsonb,
  p_table_visit_id uuid DEFAULT NULL,
  p_customer_session_id uuid DEFAULT NULL,
  p_guest_order_code text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp'
AS $$
DECLARE
  v_table_id uuid;
  v_table_number text;
  v_visit_id uuid;
  v_line jsonb;
  v_menu_id uuid;
  v_item_name text;
  v_price numeric;
  v_qty integer;
  v_spice text;
  v_item_notes text;
  v_total numeric := 0;
  v_order public.orders%ROWTYPE;
  v_items jsonb;
BEGIN
  -- p_guest_order_code is kept only for client signature compatibility. The
  -- product flow is QR scan -> waiter seating -> order; the manual six-digit
  -- code is retired. Security still requires an active table, the current
  -- waiter-opened OPEN visit, and a customer session for anonymous callers.
  IF p_restaurant_id IS DISTINCT FROM 'a3702d10-6673-4c06-9783-1d61c945ecd5'::uuid THEN
    RAISE EXCEPTION 'Unknown restaurant';
  END IF;
  IF p_ticket_id IS NULL OR p_ticket_id !~ '^[A-Z0-9-]{8,64}$' THEN
    RAISE EXCEPTION 'Invalid ticket ID';
  END IF;
  IF p_table_number IS NULL OR p_table_number !~ '^[0-9]{1,2}$' THEN
    RAISE EXCEPTION 'Invalid table number';
  END IF;
  v_table_number := lpad(trim(p_table_number), 2, '0');

  SELECT t.id INTO v_table_id
  FROM public.restaurant_tables AS t
  WHERE t.restaurant_id = p_restaurant_id
    AND lpad(t.table_number::text, 2, '0') = v_table_number
    AND t.is_active = true
  LIMIT 1;
  IF v_table_id IS NULL THEN RAISE EXCEPTION 'This table is not active'; END IF;

  -- Serialise visit selection per table so concurrent scans/orders cannot split one visit.
  PERFORM pg_advisory_xact_lock(hashtext(v_table_id::text));

  SELECT v.id INTO v_visit_id
  FROM public.restaurant_table_visits v
  WHERE v.restaurant_id = p_restaurant_id
    AND v.table_id = v_table_id
    AND v.status = 'OPEN'
  ORDER BY v.started_at DESC
  LIMIT 1
  FOR UPDATE;

  IF v_visit_id IS NULL THEN
    RAISE EXCEPTION 'This table is not open for online orders yet. Please ask your waiter to start the visit.';
  END IF;
  IF p_table_visit_id IS NULL OR p_table_visit_id IS DISTINCT FROM v_visit_id THEN
    RAISE EXCEPTION 'The table visit has changed. Refresh and ask your waiter to check the table.';
  END IF;

  IF coalesce(public.get_my_staff_role(), '') = '' AND p_customer_session_id IS NULL THEN
    RAISE EXCEPTION 'Customer session is missing. Refresh this page and try again.';
  END IF;

  -- A retry of an order that was already saved returns that ticket instead of
  -- failing on the unique ticket ID. The table lock above serialises retries.
  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.ticket_id = p_ticket_id
    AND o.restaurant_id = p_restaurant_id
    AND o.table_id = v_table_id
    AND o.table_visit_id = v_visit_id
    AND o.customer_session_id IS NOT DISTINCT FROM p_customer_session_id;

  IF v_order.id IS NULL THEN

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array'
     OR jsonb_array_length(p_items) < 1 OR jsonb_array_length(p_items) > 100 THEN
    RAISE EXCEPTION 'Add between 1 and 100 order lines';
  END IF;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_items) AS x(value)
  LOOP
    v_menu_id := NULLIF(v_line->>'menu_item_id', '')::uuid;
    v_qty := NULLIF(v_line->>'quantity', '')::integer;
    v_spice := lower(coalesce(nullif(trim(v_line->>'spice_level'), ''), 'normal'));
    v_item_notes := left(trim(coalesce(v_line->>'notes', '')), 300);
    IF v_menu_id IS NULL OR v_qty IS NULL OR v_qty < 1 OR v_qty > 99 THEN
      RAISE EXCEPTION 'Invalid menu item or quantity';
    END IF;
    IF v_spice NOT IN ('normal', 'mild', 'medium', 'hot') THEN
      RAISE EXCEPTION 'Choose a valid spice level for each dish';
    END IF;
    IF length(coalesce(v_line->>'notes', '')) > 300 THEN
      RAISE EXCEPTION 'Per-dish notes must be 300 characters or fewer';
    END IF;

    -- Prices always come from the database, never from the browser payload.
    SELECT mi.name, mi.price
      INTO v_item_name, v_price
    FROM public.menu_items AS mi
    WHERE mi.id = v_menu_id
      AND mi.restaurant_id = p_restaurant_id
      AND mi.is_available = true
    FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'A selected dish is unavailable. Refresh the menu and try again.';
    END IF;
    v_total := v_total + (v_price * v_qty);
  END LOOP;

  INSERT INTO public.orders
    (restaurant_id, table_id, table_visit_id, customer_session_id,
     status, approval_status, notes, total, ticket_id)
  VALUES
    (p_restaurant_id, v_table_id, v_visit_id, p_customer_session_id,
     'NEW',
     'APPROVED',
     left(trim(coalesce(p_notes, '')), 1000), v_total, p_ticket_id)
  RETURNING * INTO v_order;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_items) AS x(value)
  LOOP
    v_menu_id := NULLIF(v_line->>'menu_item_id', '')::uuid;
    v_qty := NULLIF(v_line->>'quantity', '')::integer;
    v_spice := lower(coalesce(nullif(trim(v_line->>'spice_level'), ''), 'normal'));
    v_item_notes := left(trim(coalesce(v_line->>'notes', '')), 300);

    SELECT mi.name, mi.price
      INTO v_item_name, v_price
    FROM public.menu_items AS mi
    WHERE mi.id = v_menu_id
      AND mi.restaurant_id = p_restaurant_id
      AND mi.is_available = true
    FOR SHARE;

    INSERT INTO public.order_items
      (order_id, menu_item_id, item_name, quantity, price, notes, spice_level)
    VALUES
      (v_order.id, v_menu_id, v_item_name, v_qty, v_price, nullif(v_item_notes, ''), v_spice);
  END LOOP;

  END IF; -- new order

  SELECT coalesce(
    jsonb_agg(jsonb_build_object(
                'name', oi.item_name, 'price', oi.price, 'qty', oi.quantity,
                'spiceLevel', coalesce(oi.spice_level, 'normal'),
                'notes', coalesce(oi.notes, '')
              ) ORDER BY oi.created_at, oi.item_name),
    '[]'::jsonb
  )
  INTO v_items
  FROM public.order_items AS oi
  WHERE oi.order_id = v_order.id;

  RETURN jsonb_build_object(
    'id', v_order.ticket_id,
    'dbId', v_order.id,
    'publicToken', v_order.public_token,
    'table', v_table_number,
    'visitId', v_visit_id,
    'customerSessionId', p_customer_session_id,
    'total', v_order.total,
    'status', v_order.status,
    'approvalStatus', v_order.approval_status,
    'notes', v_order.notes,
    'createdAt', v_order.created_at,
    'orderNumber', v_order.order_number,
    'items', v_items,
    'notification_ids', coalesce((
      SELECT jsonb_agg(n.id ORDER BY n.id)
      FROM public.mm_restaurant_notifications n
      WHERE n.restaurant_id = v_order.restaurant_id
        AND n.target_role = 'kitchen'
        AND n.notification_type = 'NEW_ORDER'
        AND n.ticket_id = v_order.ticket_id
        AND n.resolved_at IS NULL
        AND n.push_sent_at IS NULL
    ), '[]'::jsonb),
    'dispatch_tokens', coalesce((
      SELECT jsonb_agg(jsonb_build_object('id', n.id, 'token', n.push_dispatch_token) ORDER BY n.id)
      FROM public.mm_restaurant_notifications n
      WHERE n.restaurant_id = v_order.restaurant_id
        AND n.target_role = 'kitchen'
        AND n.notification_type = 'NEW_ORDER'
        AND n.ticket_id = v_order.ticket_id
        AND n.resolved_at IS NULL
        AND n.push_dispatch_token IS NOT NULL
    ), '[]'::jsonb)
  );
END
$$;
REVOKE ALL ON FUNCTION public.mm_place_order(uuid, text, text, text, jsonb, uuid, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mm_place_order(uuid, text, text, text, jsonb, uuid, uuid, text, text) TO anon, authenticated;

-- 2. Customers see their saved spice level and notes.
CREATE OR REPLACE FUNCTION public.mm_get_public_order(
  p_ticket_id text,
  p_public_token uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp'
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_table_number text;
  v_items jsonb;
BEGIN
  IF p_ticket_id IS NULL OR p_public_token IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders AS o
  WHERE o.ticket_id = p_ticket_id
    AND o.public_token = p_public_token
    AND o.restaurant_id = 'a3702d10-6673-4c06-9783-1d61c945ecd5'::uuid
  LIMIT 1;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT t.table_number INTO v_table_number
  FROM public.restaurant_tables AS t
  WHERE t.id = v_order.table_id;

  SELECT coalesce(
    jsonb_agg(jsonb_build_object(
                'name', oi.item_name, 'price', oi.price, 'qty', oi.quantity,
                'spiceLevel', coalesce(oi.spice_level, 'normal'),
                'notes', coalesce(oi.notes, '')
              ) ORDER BY oi.created_at, oi.item_name),
    '[]'::jsonb
  )
  INTO v_items
  FROM public.order_items AS oi
  WHERE oi.order_id = v_order.id;

  RETURN jsonb_build_object(
    'id', v_order.ticket_id,
    'table', v_table_number,
    'total', v_order.total,
    'status', v_order.status,
    'approvalStatus', v_order.approval_status,
    'notes', v_order.notes,
    'createdAt', v_order.created_at,
    'items', v_items
  );
END
$$;
REVOKE ALL ON FUNCTION public.mm_get_public_order(text, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mm_get_public_order(text, uuid) TO anon, authenticated;

-- 3. Give each new kitchen alert a one-time push token.
CREATE OR REPLACE FUNCTION public.mm_set_kitchen_push_token()
RETURNS trigger LANGUAGE plpgsql SET search_path = 'pg_catalog, public, pg_temp' AS $$
BEGIN
  IF NEW.notification_type = 'NEW_ORDER' AND NEW.push_dispatch_token IS NULL THEN
    NEW.push_dispatch_token := gen_random_uuid()::text;
  END IF;
  RETURN NEW;
END
$$;
DROP TRIGGER IF EXISTS mm_set_kitchen_push_token_trigger ON public.mm_restaurant_notifications;
CREATE TRIGGER mm_set_kitchen_push_token_trigger
BEFORE INSERT ON public.mm_restaurant_notifications
FOR EACH ROW EXECUTE FUNCTION public.mm_set_kitchen_push_token();

-- 4. Payment recording: accept the retry key and never record the same request twice.
CREATE TABLE IF NOT EXISTS public.mm_payment_requests (
  user_id uuid NOT NULL,
  request_key text NOT NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, request_key)
);
ALTER TABLE public.mm_payment_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.mm_payment_requests FROM PUBLIC, anon, authenticated;

DO $do$
BEGIN
  IF to_regprocedure('public.mm_staff_record_visit_payment(uuid, numeric, text, text)') IS NOT NULL THEN
    DROP FUNCTION IF EXISTS public.mm_staff_record_visit_payment_core(uuid, numeric, text, text);
    ALTER FUNCTION public.mm_staff_record_visit_payment(uuid, numeric, text, text) RENAME TO mm_staff_record_visit_payment_core;
  END IF;
END
$do$;
REVOKE ALL ON FUNCTION public.mm_staff_record_visit_payment_core(uuid, numeric, text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mm_staff_record_visit_payment(
  p_visit_id uuid, p_amount numeric, p_method text,
  p_note text DEFAULT NULL, p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF p_idempotency_key IS NOT NULL AND auth.uid() IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext(auth.uid()::text || p_idempotency_key));
    SELECT r.result INTO v_result FROM public.mm_payment_requests r
    WHERE r.user_id = auth.uid() AND r.request_key = p_idempotency_key;
    IF FOUND THEN RETURN v_result; END IF;
  END IF;
  -- The original function still checks the staff role and the amount.
  v_result := public.mm_staff_record_visit_payment_core(p_visit_id, p_amount, p_method, p_note);
  IF p_idempotency_key IS NOT NULL AND auth.uid() IS NOT NULL THEN
    INSERT INTO public.mm_payment_requests (user_id, request_key, result)
    VALUES (auth.uid(), p_idempotency_key, v_result);
  END IF;
  RETURN v_result;
END
$$;
REVOKE ALL ON FUNCTION public.mm_staff_record_visit_payment(uuid, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mm_staff_record_visit_payment(uuid, numeric, text, text, text) TO authenticated;

DO $do$
BEGIN
  IF to_regprocedure('public.mm_staff_record_table_payment(text, numeric, text, text)') IS NOT NULL THEN
    DROP FUNCTION IF EXISTS public.mm_staff_record_table_payment_core(text, numeric, text, text);
    ALTER FUNCTION public.mm_staff_record_table_payment(text, numeric, text, text) RENAME TO mm_staff_record_table_payment_core;
  END IF;
END
$do$;
REVOKE ALL ON FUNCTION public.mm_staff_record_table_payment_core(text, numeric, text, text) FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.mm_staff_record_table_payment(
  p_table_number text, p_amount numeric, p_method text,
  p_note text DEFAULT NULL, p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_result jsonb;
BEGIN
  IF p_idempotency_key IS NOT NULL AND auth.uid() IS NOT NULL THEN
    PERFORM pg_advisory_xact_lock(hashtext(auth.uid()::text || p_idempotency_key));
    SELECT r.result INTO v_result FROM public.mm_payment_requests r
    WHERE r.user_id = auth.uid() AND r.request_key = p_idempotency_key;
    IF FOUND THEN RETURN v_result; END IF;
  END IF;
  -- The original function still checks the staff role and the amount.
  v_result := public.mm_staff_record_table_payment_core(p_table_number, p_amount, p_method, p_note);
  IF p_idempotency_key IS NOT NULL AND auth.uid() IS NOT NULL THEN
    INSERT INTO public.mm_payment_requests (user_id, request_key, result)
    VALUES (auth.uid(), p_idempotency_key, v_result);
  END IF;
  RETURN v_result;
END
$$;
REVOKE ALL ON FUNCTION public.mm_staff_record_table_payment(text, numeric, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.mm_staff_record_table_payment(text, numeric, text, text, text) TO authenticated;

-- 5. The table-wide unpaid total is not used by the app; stop exposing it publicly.
REVOKE ALL ON FUNCTION public.mm_get_public_table_bill(text) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
