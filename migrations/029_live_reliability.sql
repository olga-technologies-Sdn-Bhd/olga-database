-- PostgreSQL 17. Apply once after 028, before rolling out Core and NLP.
BEGIN;
SET LOCAL lock_timeout = '5s';
-- BEGIN FULL SETUP BODY
-- Serialize legacy writes with installation of the trigger. Only the first
-- upgrade may infer grants from WANTs. A rerun must ignore newer private saves.
LOCK TABLE nlp.nlp_intent IN SHARE ROW EXCLUSIVE MODE;
DO $upgrade$
DECLARE
    first_upgrade boolean := NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema='core' AND table_name='live_preference' AND column_name='general_share_id');
BEGIN
    ALTER TABLE core.live_preference
        ADD COLUMN IF NOT EXISTS general_share_id varchar(64),
        ADD COLUMN IF NOT EXISTS privacy_initialized boolean NOT NULL DEFAULT false;
    IF first_upgrade THEN
        -- Legacy stops between 028 and 029 only inactivated the WANT.
        -- Reconcile untouched 028 grants before assigning any share IDs.
        WITH latest AS (
            SELECT DISTINCT ON (w.member_id) w.member_id,w.status,w.expires_at,w.updated_at
            FROM nlp.nlp_intent w JOIN iam.member m ON m.member_id=w.member_id
            WHERE w.context_id='GENERAL' AND w.intent_type='WANT'
              AND m.status='ACTIVE' AND m.deleted_at IS NULL
            ORDER BY w.member_id,w.updated_at DESC,w.intent_id DESC
        ), eligible AS (
            SELECT * FROM latest WHERE status IN ('MATCH_READY','PROCESSING')
              AND expires_at>CURRENT_TIMESTAMP+interval '2 minutes'
        ), reconcile AS (
            SELECT p.member_id,
                   CASE WHEN w.member_id IS NULL OR w.status IN ('INACTIVE','FAILED') OR w.expires_at<=CURRENT_TIMESTAMP
                             OR (w.updated_at>p.updated_at AND w.expires_at<p.general_until
                                 AND w.expires_at<=w.updated_at+interval '2 minutes')
                        THEN NULL
                        WHEN p.general_until<=CURRENT_TIMESTAMP AND w.updated_at>p.updated_at
                             AND w.status IN ('MATCH_READY','PROCESSING') AND w.expires_at>CURRENT_TIMESTAMP+interval '2 minutes'
                        THEN w.expires_at
                        ELSE LEAST(p.general_until,w.expires_at)
                   END AS until_at
            FROM core.live_preference p LEFT JOIN latest w ON w.member_id=p.member_id
            WHERE p.general_until IS NOT NULL AND p.row_version=1
              AND p.general_share_id IS NULL AND NOT p.privacy_initialized
              AND NOT p.paused AND p.commit_from='fits'
        ), refreshed AS (
            UPDATE core.live_preference p
            SET general_until=r.until_at,updated_at=CURRENT_TIMESTAMP
            FROM reconcile r
            WHERE p.member_id=r.member_id AND p.general_until IS DISTINCT FROM r.until_at
            RETURNING p.member_id
        )
        INSERT INTO core.live_preference(member_id,general_until)
        SELECT w.member_id,w.expires_at FROM eligible w
        WHERE NOT EXISTS (SELECT 1 FROM core.live_preference p WHERE p.member_id=w.member_id)
        ON CONFLICT (member_id) DO NOTHING;
    END IF;
END;
$upgrade$;

-- Preserve restrictive choices even if an earlier API revision already wrote them.
UPDATE core.live_preference SET privacy_initialized=true
WHERE NOT privacy_initialized AND (paused OR commit_from <> 'fits');

-- Persist the actual request selected when an invitation reuses an open pair.
ALTER TABLE social.invitation ADD COLUMN IF NOT EXISTS resolved_request_id varchar(64);

ALTER TABLE social.connection_request
    ADD COLUMN IF NOT EXISTS creation_hash varchar(64),
    ADD COLUMN IF NOT EXISTS nearby_id varchar(64);

CREATE UNIQUE INDEX IF NOT EXISTS ux_connection_request_sender_nearby
    ON social.connection_request(sender_member_id,nearby_id) WHERE nearby_id IS NOT NULL;

-- Old clients save a long-lived WANT without a separate publish call.
-- Only a client write can start sharing. An embedding completion cannot restart it.
CREATE OR REPLACE FUNCTION core.sync_legacy_general_sharing()
RETURNS trigger LANGUAGE plpgsql AS $legacy$
BEGIN
    IF NEW.context_id <> 'GENERAL' OR NEW.intent_type <> 'WANT'
       OR current_setting('olga.explicit_sharing',true) = 'on' THEN
        RETURN NEW;
    END IF;
    IF NEW.status = 'INACTIVE' THEN
        UPDATE core.live_preference SET general_until=NULL, general_share_id=NULL, updated_at=CURRENT_TIMESTAMP
        WHERE member_id=NEW.member_id AND general_until IS NOT NULL;
    ELSIF NEW.status = 'PROCESSING' AND NEW.expires_at > CURRENT_TIMESTAMP + interval '2 minutes' THEN
        INSERT INTO core.live_preference AS p(member_id,general_until,general_share_id)
        VALUES (NEW.member_id,NEW.expires_at,gen_random_uuid()::text)
        ON CONFLICT (member_id) DO UPDATE
            SET general_until=EXCLUDED.general_until, general_share_id=EXCLUDED.general_share_id, updated_at=CURRENT_TIMESTAMP
            WHERE NOT p.paused AND p.general_until IS DISTINCT FROM EXCLUDED.general_until;
    END IF;
    RETURN NEW;
END;
$legacy$;
CREATE OR REPLACE TRIGGER sync_legacy_general_sharing
AFTER INSERT OR UPDATE OF status,expires_at ON nlp.nlp_intent
FOR EACH ROW EXECUTE FUNCTION core.sync_legacy_general_sharing();

UPDATE core.live_preference SET general_share_id=gen_random_uuid()::text
WHERE general_until>CURRENT_TIMESTAMP AND general_share_id IS NULL;

CREATE INDEX IF NOT EXISTS ix_request_push_recovery
    ON notification.notification(resource_id,member_id)
    WHERE purpose_code='CONNECTION_REQUEST' AND channel='PUSH';
-- END FULL SETUP BODY
COMMIT;
