-- The website reads visit_id from this reply; older live versions returned a bare uuid.
-- Apply after self-seating-and-table-release.sql.
BEGIN;
DROP FUNCTION IF EXISTS public.mm_ensure_public_table_visit(text);
CREATE FUNCTION public.mm_ensure_public_table_visit(p_table_number text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
DECLARE
  j jsonb;
BEGIN
  j := public.mm_public_table_visit_status(lpad(trim(coalesce(p_table_number, '')), 2, '0'));
  IF j->>'status' IS DISTINCT FROM 'OPEN' THEN
    RAISE EXCEPTION 'This table is not open for online orders yet. Please scan the table QR again.';
  END IF;
  RETURN jsonb_build_object('table_number', lpad(trim(p_table_number), 2, '0'),
    'status', 'OPEN', 'visit_id', j->'visit_id', 'started_at', j->'started_at');
END
$$;
REVOKE ALL ON FUNCTION public.mm_ensure_public_table_visit(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.mm_ensure_public_table_visit(text) TO anon, authenticated;
NOTIFY pgrst, 'reload schema';
COMMIT;
