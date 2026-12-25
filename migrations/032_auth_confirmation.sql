-- Additive. Apply before enabling the new mobile authentication flow.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;
-- BEGIN FULL SETUP BODY
CREATE TABLE IF NOT EXISTS iam.auth_confirmation (
    auth_confirmation_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    member_id varchar(64) NOT NULL,
    ticket_hash char(64) NOT NULL UNIQUE,
    proof_hash char(64) NOT NULL UNIQUE,
    identity_ciphertext bytea NOT NULL,
    expires_at timestamptz NOT NULL,
    completion_hash char(64),
    row_version bigint NOT NULL DEFAULT 1
);
CREATE INDEX IF NOT EXISTS ix_auth_confirmation_member ON iam.auth_confirmation (member_id);
CREATE INDEX IF NOT EXISTS ix_auth_confirmation_expiry ON iam.auth_confirmation (expires_at);
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON iam.auth_confirmation
    FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
GRANT SELECT, INSERT, UPDATE, DELETE ON iam.auth_confirmation TO olga_dml_writer;
GRANT USAGE, SELECT ON SEQUENCE iam.auth_confirmation_auth_confirmation_id_seq TO olga_dml_writer;
-- END FULL SETUP BODY
COMMIT;
