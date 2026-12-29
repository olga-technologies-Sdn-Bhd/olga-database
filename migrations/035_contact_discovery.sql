-- Preserve every saved preference, including explicit opt-outs.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL ROLE olga_ddl_admin;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
-- BEGIN FULL SETUP BODY
ALTER TABLE core.member_discovery_preference
    ALTER COLUMN find_by_phone SET DEFAULT true,
    ALTER COLUMN find_by_email SET DEFAULT true;

-- A verified provider email is a contact lookup key, never a sign-in credential.
ALTER TABLE iam.member_identity ADD COLUMN IF NOT EXISTS provider_email_hash character(64);
CREATE INDEX IF NOT EXISTS ix_member_identity_provider_email_hash
    ON iam.member_identity (provider_email_hash) WHERE provider_email_hash IS NOT NULL;
-- END FULL SETUP BODY
COMMIT;
