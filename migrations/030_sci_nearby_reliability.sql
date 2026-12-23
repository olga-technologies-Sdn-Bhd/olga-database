-- PostgreSQL 17. Apply after 029, before the Core rollout. No backfill of new sharing.
BEGIN;
SET LOCAL lock_timeout = '5s';
-- BEGIN FULL SETUP BODY
-- Required after every 029 revision. The guard skips only the legacy repair.
-- The SCI indexes and reconciliation function below always install.
-- Older installations have no invitation request mapping. Upgrade only those.
DO $compat$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns
               WHERE table_schema='social' AND table_name='invitation' AND column_name='resolved_request_id') THEN
        RETURN;
    END IF;
    -- Earlier 029 populated general_share_id even for an 028 grant stopped by a
    -- legacy NLP client. Only shorten or clear those untouched defaults. Never
    -- create, extend or reissue a grant. Keep the ID on a shortened live grant.
    LOCK TABLE nlp.nlp_intent IN SHARE ROW EXCLUSIVE MODE;
    WITH legacy AS (
        SELECT member_id,general_until,updated_at,row_version
        FROM core.live_preference
        WHERE general_until>CURRENT_TIMESTAMP AND row_version<=2
          AND NOT paused AND NOT privacy_initialized AND commit_from='fits'
    ), latest AS (
        SELECT DISTINCT ON (w.member_id) w.member_id,w.status,w.expires_at,w.updated_at
        FROM nlp.nlp_intent w JOIN legacy p ON p.member_id=w.member_id
        WHERE w.context_id='GENERAL' AND w.intent_type='WANT'
        ORDER BY w.member_id,w.updated_at DESC,w.intent_id DESC
    ), corrected AS (
        SELECT p.member_id,p.row_version,
               CASE WHEN w.member_id IS NULL OR w.status IN ('INACTIVE','FAILED') OR w.expires_at<=CURRENT_TIMESTAMP
                         OR (w.updated_at>p.updated_at AND w.expires_at<p.general_until
                             AND w.expires_at<=w.updated_at+interval '2 minutes')
                    THEN NULL ELSE LEAST(p.general_until,w.expires_at) END AS until_at
        FROM legacy p LEFT JOIN latest w ON w.member_id=p.member_id
    )
    UPDATE core.live_preference p
    SET general_until=c.until_at,
        general_share_id=CASE WHEN c.until_at IS NULL THEN NULL ELSE p.general_share_id END,
        updated_at=CURRENT_TIMESTAMP
    FROM corrected c
    WHERE p.member_id=c.member_id AND p.row_version=c.row_version
      AND p.general_until IS DISTINCT FROM c.until_at;

    -- A reused open request may have a different ID from an invitation-derived
    -- request. Existing accepted invitations retain their deterministic fallback.
    ALTER TABLE social.invitation ADD COLUMN IF NOT EXISTS resolved_request_id varchar(64);
END;
$compat$;

-- These changes apply to BOTH revisions of 029, including a fresh full setup.
CREATE INDEX IF NOT EXISTS ix_sci_pending_contact
    ON social.contact_link(contact_link_pk) WHERE lifecycle_state='REQUEST_PENDING';
CREATE INDEX IF NOT EXISTS ix_sci_pending_pair_expiry
    ON social.connection_request(sender_member_id,recipient_member_id,expires_at)
    WHERE status IN ('PENDING','DECLINED');

-- Never reveal a decline to the sender before the advertised expiry.
-- A newer, still-open request for the same pair also protects the pending state.
CREATE OR REPLACE FUNCTION social.reconcile_pending_invitations(p_limit integer)
RETURNS integer LANGUAGE sql SECURITY INVOKER AS $reconcile$
    WITH candidates AS (
        SELECT l.contact_link_pk
        FROM social.contact_link l
        WHERE l.lifecycle_state='REQUEST_PENDING' AND l.contact_member_id IS NOT NULL
          AND l.connection_id IS NULL AND l.history_frozen_at IS NULL
          AND NOT EXISTS (
              SELECT 1 FROM social.connection_request r
              WHERE r.sender_member_id=l.contact_member_id AND r.recipient_member_id=l.owner_member_id
                AND r.status IN ('PENDING','DECLINED') AND r.expires_at>CURRENT_TIMESTAMP)
          AND NOT EXISTS (
              SELECT 1 FROM social.connection c
              WHERE c.member_low_id=LEAST(l.owner_member_id,l.contact_member_id)
                AND c.member_high_id=GREATEST(l.owner_member_id,l.contact_member_id) AND c.status='ACTIVE')
        ORDER BY l.contact_link_pk
        LIMIT GREATEST(1,LEAST(COALESCE(p_limit,250),1000))
        FOR UPDATE OF l SKIP LOCKED
    ), changed AS (
        UPDATE social.contact_link l
        SET lifecycle_state='JOINED',last_transition_at=CURRENT_TIMESTAMP,updated_at=CURRENT_TIMESTAMP
        FROM candidates c
        WHERE l.contact_link_pk=c.contact_link_pk AND l.lifecycle_state='REQUEST_PENDING'
        RETURNING l.contact_link_pk,l.owner_member_id
    ), projected AS (
        UPDATE social.sci_contact_projection p
        SET lifecycle_state='JOINED',as_of=CURRENT_TIMESTAMP,updated_at=CURRENT_TIMESTAMP
        FROM changed c
        WHERE p.contact_link_pk=c.contact_link_pk AND p.owner_member_id=c.owner_member_id
          AND p.projection_state='ACTIVE' AND p.lifecycle_state='REQUEST_PENDING'
    )
    SELECT count(*)::integer FROM changed;
$reconcile$;
REVOKE ALL ON FUNCTION social.reconcile_pending_invitations(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.reconcile_pending_invitations(integer) TO olga_dml_writer;
-- END FULL SETUP BODY
COMMIT;
