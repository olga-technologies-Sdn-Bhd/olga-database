-- OLGA SCI v3.0: permanent one-step administrative approval alignment.
-- Rerunnable in development and production after the v3.0 schema is installed.

BEGIN;

DO $sci_one_step_precheck$
BEGIN
    IF to_regclass('ops.sci_change_approval') IS NULL THEN
        RAISE EXCEPTION 'ops.sci_change_approval is missing; install OLGA SCI v3.0 first';
    END IF;
END;
$sci_one_step_precheck$;

ALTER TABLE ops.sci_change_approval
    DROP CONSTRAINT IF EXISTS ck_sci_change_approval_separation;

ALTER TABLE ops.sci_change_approval
    ADD CONSTRAINT ck_sci_change_approval_separation CHECK (
        (first_approved_by IS NULL) = (first_approved_at IS NULL)
        AND (second_approved_by IS NULL) = (second_approved_at IS NULL)
        AND (status <> 'APPLIED' OR applied_at IS NOT NULL)
    );

DO $sci_one_step_verify$
DECLARE
    constraint_definition text;
BEGIN
    SELECT pg_get_constraintdef(c.oid)
      INTO constraint_definition
      FROM pg_constraint c
     WHERE c.conrelid = 'ops.sci_change_approval'::regclass
       AND c.conname = 'ck_sci_change_approval_separation';

    IF constraint_definition IS NULL
       OR constraint_definition LIKE '%first_approved_by <> requested_by%'
       OR constraint_definition LIKE '%OPERATIONAL_SETTING%'
    THEN
        RAISE EXCEPTION 'SCI one-step approval constraint verification failed';
    END IF;
END;
$sci_one_step_verify$;

COMMIT;
