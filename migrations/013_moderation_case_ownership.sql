BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

ALTER TABLE moderation.moderation_case
    ADD COLUMN IF NOT EXISTS assigned_admin_principal_id varchar(64) REFERENCES iam.admin_principal (admin_principal_id),
    ADD COLUMN IF NOT EXISTS escalated_at timestamptz;

COMMIT;
