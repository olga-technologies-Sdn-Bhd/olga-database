-- Apply after 024, before Core API/worker. No identity is inferred from an email lookup.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;
-- BEGIN FULL SETUP BODY
CREATE TABLE IF NOT EXISTS iam.member_entra_account (
    member_entra_account_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    member_id varchar(64) NOT NULL REFERENCES iam.member (member_id),
    email_hash char(64) NOT NULL,
    tenant_id uuid NOT NULL,
    object_id uuid NOT NULL,
    row_version bigint NOT NULL DEFAULT 1,
    UNIQUE (member_id, email_hash, tenant_id, object_id)
);
CREATE INDEX IF NOT EXISTS ix_member_entra_account_object ON iam.member_entra_account (tenant_id, object_id);
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON iam.member_entra_account
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
GRANT SELECT, INSERT, UPDATE, DELETE ON iam.member_entra_account TO olga_dml_writer;
GRANT SELECT ON iam.member_entra_account TO olga_reader;
GRANT USAGE, SELECT ON SEQUENCE iam.member_entra_account_member_entra_account_id_seq TO olga_dml_writer;
-- END FULL SETUP BODY
COMMIT;
