-- Tables are always open: a scan or a staff order opens the table by itself,
-- and a table nobody orders at is released after 5 minutes.
BEGIN;

CREATE OR REPLACE FUNCTION public.mm_public_table_visit_status(p_table_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  v_table_id uuid;
  v_visit record;
BEGIN
  SELECT t.id INTO v_table_id FROM public.restaurant_tables t
  WHERE lpad(t.table_number::text, 2, '0') = lpad(trim(coalesce(p_table_number, '')), 2, '0')
    AND t.is_active = true LIMIT 1;
  IF v_table_id IS NULL THEN
    RETURN jsonb_build_object('status', 'UNKNOWN', 'can_order', false,
      'message', 'This table was not found. Please ask the staff for help.');
  END IF;
  SELECT v.id, v.started_at INTO v_visit FROM public.restaurant_table_visits v
  WHERE v.table_id = v_table_id AND v.status = 'OPEN' ORDER BY v.started_at DESC LIMIT 1;
  IF v_visit.id IS NULL THEN
    RETURN public.mm_public_activate_table_visit(p_table_number);
  END IF;
  RETURN jsonb_build_object('status', 'OPEN', 'can_order', true, 'visit_id', v_visit.id,
    'started_at', v_visit.started_at, 'message', 'You are ready to order.');
END
$$;
REVOKE ALL ON FUNCTION public.mm_public_table_visit_status(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mm_public_table_visit_status(text) TO anon, authenticated;

-- Release tables where a guest scanned but nothing was ordered for 5 minutes.
CREATE OR REPLACE FUNCTION public.mm_release_idle_empty_visits()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE n integer;
BEGIN
  UPDATE public.restaurant_table_visits v
  SET status = 'CLOSED', finished_at = now(), last_activity_at = now()
  WHERE v.status = 'OPEN'
    AND v.last_activity_at < now() - interval '5 minutes'
    AND NOT EXISTS (SELECT 1 FROM public.orders o WHERE o.table_visit_id = v.id);
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END
$$;
REVOKE ALL ON FUNCTION public.mm_release_idle_empty_visits() FROM PUBLIC, anon, authenticated;

CREATE EXTENSION IF NOT EXISTS pg_cron;
SELECT cron.unschedule('mm-release-idle-empty-visits')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'mm-release-idle-empty-visits');
SELECT cron.schedule('mm-release-idle-empty-visits', '* * * * *', 'SELECT public.mm_release_idle_empty_visits()');
COMMIT;
