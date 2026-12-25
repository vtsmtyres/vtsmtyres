-- VTSM Tyres: required columns and import tracking table.
-- Safe to run more than once; does not delete business records.
ALTER TABLE public.sales ADD COLUMN IF NOT EXISTS payment_status_known boolean NOT NULL DEFAULT true;
ALTER TABLE public.sale_item_costs ALTER COLUMN unit_cost DROP NOT NULL;
ALTER TABLE public.sale_item_costs ALTER COLUMN unit_cost DROP DEFAULT;
ALTER TABLE public.sale_item_costs ADD COLUMN IF NOT EXISTS total_cost numeric(12,2);
ALTER TABLE public.sale_items ALTER COLUMN location_code DROP NOT NULL;
ALTER TABLE public.expenses ALTER COLUMN expense_date DROP NOT NULL;
ALTER TABLE public.expenses ADD COLUMN IF NOT EXISTS source_row text, ADD COLUMN IF NOT EXISTS original_date text, ADD COLUMN IF NOT EXISTS date_treatment text;
ALTER TABLE public.purchases ADD COLUMN IF NOT EXISTS source_row text, ADD COLUMN IF NOT EXISTS date_note text;
CREATE TABLE IF NOT EXISTS public.import_batches (batch_key text PRIMARY KEY, imported_by uuid NOT NULL REFERENCES public.profiles(id), summary jsonb NOT NULL DEFAULT '{}'::jsonb, created_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.import_batches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.import_batches FROM anon, authenticated;
GRANT SELECT ON public.import_batches TO authenticated;
DROP POLICY IF EXISTS import_batches_owner_read ON public.import_batches;
CREATE POLICY import_batches_owner_read ON public.import_batches FOR SELECT TO authenticated USING ((SELECT private.is_owner()));
