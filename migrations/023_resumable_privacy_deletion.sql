-- Apply through CI as the OLGA migration identity before deploying the API/worker.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;
-- BEGIN FULL SETUP BODY

ALTER TABLE consent.privacy_request
    ADD COLUMN IF NOT EXISTS deletion_prepared_at timestamptz,
    ADD COLUMN IF NOT EXISTS attention_required_at timestamptz;
ALTER TABLE consent.privacy_request_task ADD COLUMN IF NOT EXISTS next_attempt_at timestamptz;

-- These bounded identifier manifests survive deletion of the source rows between domain commits.
CREATE TABLE IF NOT EXISTS consent.privacy_deletion_resource (
    privacy_deletion_resource_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    privacy_request_id varchar(64) NOT NULL REFERENCES consent.privacy_request (privacy_request_id),
    resource_id varchar(64) NOT NULL,
    row_version bigint NOT NULL DEFAULT 1,
    UNIQUE (privacy_request_id, resource_id)
);
CREATE TABLE IF NOT EXISTS consent.privacy_deletion_asset (
    privacy_deletion_asset_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    privacy_request_id varchar(64) NOT NULL REFERENCES consent.privacy_request (privacy_request_id),
    file_asset_id varchar(64) NOT NULL,
    container_name varchar(128) NOT NULL,
    blob_path varchar(1024) NOT NULL,
    row_version bigint NOT NULL DEFAULT 1,
    UNIQUE (privacy_request_id, file_asset_id)
);

-- No new hash derivation is invented. Analytics owners register every actual pseudonym/key version.
CREATE TABLE IF NOT EXISTS analytics.member_privacy_state (
    member_privacy_state_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    member_id varchar(64) NOT NULL UNIQUE REFERENCES iam.member (member_id),
    legacy_verified_at timestamptz,
    erasure_completed_at timestamptz,
    row_version bigint NOT NULL DEFAULT 1
);
CREATE TABLE IF NOT EXISTS analytics.member_pseudonym (
    member_pseudonym_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    member_id varchar(64) NOT NULL REFERENCES iam.member (member_id),
    community_id varchar(64) NOT NULL REFERENCES core.community (community_id),
    member_pseudonym char(64) NOT NULL,
    source_code varchar(64) NOT NULL,
    row_version bigint NOT NULL DEFAULT 1,
    UNIQUE (community_id, member_pseudonym)
);
CREATE INDEX IF NOT EXISTS ix_member_pseudonym_member ON analytics.member_pseudonym (member_id);
CREATE INDEX IF NOT EXISTS ix_product_event_member_pseudonym ON analytics.product_event (community_id, member_pseudonym);
CREATE INDEX IF NOT EXISTS ix_privacy_request_attention ON consent.privacy_request (community_id, due_at, privacy_request_id)
    WHERE attention_required_at IS NOT NULL AND status = 'PROCESSING';

-- Existing members need a one-time verified mapping/absence check if legacy attributed events exist.
-- This is stored per member: another member's analytics never blocks a verified member's deletion.
INSERT INTO analytics.member_privacy_state (member_id, legacy_verified_at)
SELECT m.member_id, CASE WHEN NOT EXISTS (SELECT 1 FROM analytics.product_event WHERE member_pseudonym IS NOT NULL)
    THEN CURRENT_TIMESTAMP ELSE NULL END
FROM iam.member m ON CONFLICT (member_id) DO NOTHING;

CREATE OR REPLACE FUNCTION analytics.initialize_member_privacy_state() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, analytics AS $$
BEGIN
    INSERT INTO analytics.member_privacy_state (member_id, legacy_verified_at)
    VALUES (NEW.member_id, CURRENT_TIMESTAMP) ON CONFLICT (member_id) DO NOTHING;
    RETURN NEW;
END; $$;
CREATE OR REPLACE TRIGGER initialize_member_privacy_state AFTER INSERT ON iam.member
FOR EACH ROW EXECUTE FUNCTION analytics.initialize_member_privacy_state();

CREATE OR REPLACE FUNCTION analytics.protect_member_pseudonym() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND (NEW.member_id, NEW.community_id, NEW.member_pseudonym)
        IS DISTINCT FROM (OLD.member_id, OLD.community_id, OLD.member_pseudonym) THEN
        RAISE EXCEPTION 'Analytics attribution is immutable.' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(NEW.member_id, 0));
    IF NOT EXISTS (SELECT 1 FROM iam.member m WHERE m.member_id = NEW.member_id AND m.community_id = NEW.community_id
        AND (m.status = 'ACTIVE' AND m.deleted_at IS NULL OR EXISTS (
            SELECT 1 FROM consent.privacy_request r WHERE r.member_id = m.member_id AND r.request_type = 'DELETE'
              AND r.status = 'PROCESSING' AND NOT EXISTS (SELECT 1 FROM consent.privacy_request_task t
                  WHERE t.privacy_request_id = r.privacy_request_id AND t.domain_code = 'ANALYTICS' AND t.status = 'COMPLETED')))) THEN
        RAISE EXCEPTION 'Analytics member is inactive.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END; $$;
CREATE OR REPLACE TRIGGER protect_member_pseudonym BEFORE INSERT OR UPDATE ON analytics.member_pseudonym
FOR EACH ROW EXECUTE FUNCTION analytics.protect_member_pseudonym();

CREATE OR REPLACE FUNCTION analytics.require_product_event_attribution() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE v_member_id varchar(64);
BEGIN
    IF NEW.member_pseudonym IS NULL THEN RETURN NEW; END IF;
    SELECT member_id INTO v_member_id FROM analytics.member_pseudonym
    WHERE community_id = NEW.community_id AND member_pseudonym = NEW.member_pseudonym;
    IF v_member_id IS NULL THEN
        RAISE EXCEPTION 'Analytics attribution is required.' USING ERRCODE = '23514';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(v_member_id, 0));
    IF NOT EXISTS (SELECT 1 FROM iam.member WHERE member_id = v_member_id AND status = 'ACTIVE' AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'Analytics member is inactive.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END; $$;
CREATE OR REPLACE TRIGGER require_product_event_attribution BEFORE INSERT OR UPDATE ON analytics.product_event
FOR EACH ROW EXECUTE FUNCTION analytics.require_product_event_attribution();

-- Stale NLP requests/jobs cannot recreate erased text or vectors after a domain has completed.
CREATE OR REPLACE FUNCTION nlp.protect_deleted_member_content() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, nlp, iam AS $$
DECLARE v_member_id varchar(64);
BEGIN
    IF TG_TABLE_NAME = 'nlp_intent' THEN
        IF TG_OP = 'UPDATE' AND NEW.status = 'INACTIVE' AND NEW.original_text = '[deleted]' AND NEW.normalized_text = '[deleted]' THEN RETURN NEW; END IF;
        v_member_id := NEW.member_id;
    ELSE
        SELECT member_id INTO v_member_id FROM nlp.nlp_intent WHERE intent_id = NEW.intent_id;
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(v_member_id, 0));
    IF NOT EXISTS (SELECT 1 FROM iam.member WHERE member_id = v_member_id AND status = 'ACTIVE' AND deleted_at IS NULL) THEN
        RAISE EXCEPTION 'NLP member is inactive.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END; $$;
CREATE OR REPLACE TRIGGER protect_deleted_member_content BEFORE INSERT OR UPDATE ON nlp.nlp_intent
FOR EACH ROW EXECUTE FUNCTION nlp.protect_deleted_member_content();
CREATE OR REPLACE TRIGGER protect_deleted_member_content BEFORE INSERT OR UPDATE ON nlp.nlp_embedding
FOR EACH ROW EXECUTE FUNCTION nlp.protect_deleted_member_content();

CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON consent.privacy_deletion_resource
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON consent.privacy_deletion_asset
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON analytics.member_privacy_state
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON analytics.member_pseudonym
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();

GRANT SELECT, INSERT, UPDATE, DELETE ON consent.privacy_deletion_resource, consent.privacy_deletion_asset,
    analytics.member_privacy_state, analytics.member_pseudonym TO olga_dml_writer;
GRANT USAGE, SELECT ON SEQUENCE consent.privacy_deletion_resource_privacy_deletion_resource_id_seq,
    consent.privacy_deletion_asset_privacy_deletion_asset_id_seq,
    analytics.member_privacy_state_member_privacy_state_id_seq,
    analytics.member_pseudonym_member_pseudonym_id_seq TO olga_dml_writer;
GRANT SELECT ON consent.privacy_deletion_resource, consent.privacy_deletion_asset,
    analytics.member_privacy_state, analytics.member_pseudonym TO olga_reader;
REVOKE ALL ON FUNCTION analytics.initialize_member_privacy_state(), analytics.protect_member_pseudonym(),
    analytics.require_product_event_attribution(), nlp.protect_deleted_member_content() FROM PUBLIC;
-- END FULL SETUP BODY
COMMIT;
