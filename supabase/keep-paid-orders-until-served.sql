-- A paid order stays in the kitchen/serving list until it is marked SERVED.
-- Run after self-seating-and-table-release.sql. Safe to re-run.
BEGIN;

CREATE OR REPLACE FUNCTION public.mm_hold_paid_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = 'pg_catalog, public, pg_temp' AS $$
BEGIN
  IF NEW.status = 'PAID' AND upper(OLD.status) IN ('NEW', 'PREPARING', 'READY') THEN
    NEW.status := OLD.status;          -- payment is saved; food is still on its way
  ELSIF NEW.status = 'SERVED' AND NEW.total > 0 AND
        (SELECT coalesce(sum(p.amount), 0) FROM public.order_payments p
         WHERE p.order_id = NEW.id) >= NEW.total - 0.01 THEN
    NEW.status := 'PAID';              -- already paid: close it when served
  END IF;
  RETURN NEW;
END
$$;
REVOKE ALL ON FUNCTION public.mm_hold_paid_order() FROM PUBLIC, anon, authenticated;
-- "zz" makes this run after the existing order permission guard.
DROP TRIGGER IF EXISTS zz_mm_hold_paid_order_trigger ON public.orders;
CREATE TRIGGER zz_mm_hold_paid_order_trigger
BEFORE UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.mm_hold_paid_order();

COMMIT;
