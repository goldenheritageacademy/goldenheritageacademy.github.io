-- Split numbered voucher payments across cash, bank, and PhonePe.
-- Additive migration: legacy amount/payment_mode fields are retained and
-- existing rows are backfilled so reports continue to work during rollout.
-- Requires the existing voucher, user, role, and page-permission tables.
-- If this migration has already been applied, run
-- voucher_payment_split_function_fix.sql instead of rerunning this backfill.

BEGIN;

ALTER TABLE public.cash_vouchers
  ADD COLUMN IF NOT EXISTS amount_cash numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_bank numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_phonepe numeric NOT NULL DEFAULT 0;

ALTER TABLE public.creditor_payments
  ADD COLUMN IF NOT EXISTS amount_cash numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_bank numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_phonepe numeric NOT NULL DEFAULT 0;

ALTER TABLE public.salary_payments
  ADD COLUMN IF NOT EXISTS amount_cash numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_bank numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_phonepe numeric NOT NULL DEFAULT 0;

ALTER TABLE public.general_vouchers
  ADD COLUMN IF NOT EXISTS amount_cash numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_bank numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS amount_phonepe numeric NOT NULL DEFAULT 0;

UPDATE public.cash_vouchers
SET amount_cash = CASE WHEN payment_mode = 'cash' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_bank = CASE WHEN payment_mode = 'bank' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_phonepe = CASE WHEN payment_mode = 'phonepe' THEN COALESCE(amount, 0) ELSE 0 END
WHERE COALESCE(amount, 0) > 0
  AND COALESCE(amount_cash, 0) = 0 AND COALESCE(amount_bank, 0) = 0
  AND COALESCE(amount_phonepe, 0) = 0;

UPDATE public.creditor_payments
SET amount_cash = CASE WHEN payment_mode = 'cash' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_bank = CASE WHEN payment_mode = 'bank' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_phonepe = CASE WHEN payment_mode = 'phonepe' THEN COALESCE(amount, 0) ELSE 0 END
WHERE COALESCE(amount, 0) > 0
  AND COALESCE(amount_cash, 0) = 0 AND COALESCE(amount_bank, 0) = 0
  AND COALESCE(amount_phonepe, 0) = 0;

UPDATE public.salary_payments
SET amount_cash = CASE WHEN mode = 'cash' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_bank = CASE WHEN mode = 'bank' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_phonepe = CASE WHEN mode = 'phonepe' THEN COALESCE(amount, 0) ELSE 0 END
WHERE COALESCE(amount, 0) > 0
  AND COALESCE(amount_cash, 0) = 0 AND COALESCE(amount_bank, 0) = 0
  AND COALESCE(amount_phonepe, 0) = 0;

UPDATE public.general_vouchers
SET amount_cash = CASE WHEN payment_mode = 'cash' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_bank = CASE WHEN payment_mode = 'bank' THEN COALESCE(amount, 0) ELSE 0 END,
    amount_phonepe = CASE WHEN payment_mode = 'phonepe' THEN COALESCE(amount, 0) ELSE 0 END
WHERE status = 'used' AND COALESCE(amount, 0) > 0
  AND COALESCE(amount_cash, 0) = 0 AND COALESCE(amount_bank, 0) = 0
  AND COALESCE(amount_phonepe, 0) = 0;

CREATE OR REPLACE FUNCTION public.set_voucher_payment_split(
  p_voucher_no text,
  p_amount_cash numeric,
  p_amount_bank numeric,
  p_amount_phonepe numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  voucher_row public.general_vouchers%ROWTYPE;
  updated_row public.general_vouchers%ROWTYPE;
  total_amount numeric;
  legacy_mode text;
  affected_rows integer;
  current_name text;
  user_can_edit boolean;
  operation_step text := 'validate inputs';
  error_context text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_amount_cash IS NULL OR p_amount_bank IS NULL OR p_amount_phonepe IS NULL
     OR p_amount_cash < 0 OR p_amount_bank < 0 OR p_amount_phonepe < 0 THEN
    RAISE EXCEPTION 'Payment split amounts must be zero or greater';
  END IF;

  total_amount := p_amount_cash + p_amount_bank + p_amount_phonepe;
  IF total_amount <= 0 THEN
    RAISE EXCEPTION 'At least one payment mode amount is required';
  END IF;

  operation_step := 'find voucher';
  SELECT * INTO voucher_row
  FROM public.general_vouchers
  WHERE voucher_no::text = p_voucher_no
  FOR UPDATE;

  IF NOT FOUND OR voucher_row.status <> 'used' THEN
    RAISE EXCEPTION 'Voucher is not available for payment split';
  END IF;

  IF total_amount <> COALESCE(voucher_row.amount, 0) THEN
    RAISE EXCEPTION 'Payment split must equal the voucher amount';
  END IF;

  operation_step := 'check user permissions';
  SELECT u.username,
         COALESCE(r.role_name = 'admin', false) OR EXISTS (
           SELECT 1
           FROM public.user_page_permissions AS permission
           JOIN public.app_pages AS page
             ON page.page_id::text = permission.page_id::text
           WHERE permission.user_id::text = u.user_id::text
             AND lower(page.page_key) = 'payment'
             AND page.is_active
             AND permission.can_view
             AND permission.can_edit
         )
  INTO current_name, user_can_edit
  FROM public.users AS u
  LEFT JOIN public.roles AS r
    ON r.role_id::text = u.role_id::text
  WHERE u.user_id::text = auth.uid()::text
    AND u.status = 'active'
  LIMIT 1;

  IF NOT COALESCE(user_can_edit, false)
     AND NOT (
       current_name IS NOT NULL
       AND (
         voucher_row.entered_by::text = current_name::text
         OR voucher_row.entered_by::text = auth.uid()::text
       )
       AND COALESCE(voucher_row.amount_cash, 0) = 0
       AND COALESCE(voucher_row.amount_bank, 0) = 0
       AND COALESCE(voucher_row.amount_phonepe, 0) = 0
     ) THEN
    RAISE EXCEPTION 'You do not have permission to change this voucher split';
  END IF;

  legacy_mode := CASE
    WHEN p_amount_cash > 0 THEN 'cash'
    WHEN p_amount_bank > 0 THEN 'bank'
    ELSE 'phonepe'
  END;

  IF voucher_row.voucher_type = 'cash' THEN
    operation_step := 'update cash voucher source';
    UPDATE public.cash_vouchers AS source_row
    SET amount = total_amount,
        payment_mode = legacy_mode,
        amount_cash = p_amount_cash,
        amount_bank = p_amount_bank,
        amount_phonepe = p_amount_phonepe
    WHERE source_row.voucher_no::text = p_voucher_no;
  ELSIF voucher_row.voucher_type = 'creditor' THEN
    operation_step := 'update creditor payment source';
    UPDATE public.creditor_payments AS source_row
    SET amount = total_amount,
        payment_mode = legacy_mode,
        amount_cash = p_amount_cash,
        amount_bank = p_amount_bank,
        amount_phonepe = p_amount_phonepe
    WHERE source_row.voucher_no::text = p_voucher_no;
  ELSIF voucher_row.voucher_type = 'salary' THEN
    operation_step := 'update salary payment source';
    UPDATE public.salary_payments AS source_row
    SET amount = total_amount,
        mode = legacy_mode,
        amount_cash = p_amount_cash,
        amount_bank = p_amount_bank,
        amount_phonepe = p_amount_phonepe
    WHERE source_row.voucher_no::text = p_voucher_no;
  ELSE
    RAISE EXCEPTION 'Unsupported voucher type: %', voucher_row.voucher_type;
  END IF;

  GET DIAGNOSTICS affected_rows = ROW_COUNT;
  IF affected_rows <> 1 THEN
    RAISE EXCEPTION 'Could not synchronize voucher payment split with its source row';
  END IF;

  operation_step := 'update voucher register';
  UPDATE public.general_vouchers AS voucher
  SET amount = total_amount,
      payment_mode = legacy_mode,
      amount_cash = p_amount_cash,
      amount_bank = p_amount_bank,
      amount_phonepe = p_amount_phonepe
  WHERE voucher.voucher_no::text = p_voucher_no
  RETURNING voucher.* INTO updated_row;

  RETURN to_jsonb(updated_row);
EXCEPTION
  WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS error_context = PG_EXCEPTION_CONTEXT;
    RAISE EXCEPTION 'Payment split failed during %: % (SQL context: %)',
      operation_step, SQLERRM, error_context;
END;
$function$;

REVOKE ALL ON FUNCTION public.set_voucher_payment_split(text, numeric, numeric, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.set_voucher_payment_split(text, numeric, numeric, numeric) TO authenticated;

COMMIT;
