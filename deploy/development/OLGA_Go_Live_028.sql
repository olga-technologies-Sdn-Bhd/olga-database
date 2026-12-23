-- PostgreSQL 17. Apply after 027, before deploying Core and NLP.
BEGIN;
-- BEGIN FULL SETUP BODY
-- Visibility is opt-in. Expiring intent text alone never grants presence.
CREATE TABLE IF NOT EXISTS core.live_preference (
    member_id varchar(64) PRIMARY KEY REFERENCES iam.member(member_id) ON DELETE CASCADE,
    paused boolean NOT NULL DEFAULT false,
    commit_from varchar(16) NOT NULL DEFAULT 'fits' CHECK (commit_from IN ('fits','above70','sci')),
    general_until timestamptz,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    CHECK (NOT paused OR general_until IS NULL)
);
CREATE OR REPLACE TRIGGER set_row_version BEFORE UPDATE ON core.live_preference
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();
GRANT SELECT, INSERT, UPDATE, DELETE ON core.live_preference TO olga_dml_writer;

-- Preserve only already active sharing, never short-lived onboarding drafts.
-- ON CONFLICT prevents rerunning the migration from restoring stopped members.
INSERT INTO core.live_preference(member_id,general_until)
SELECT w.member_id,max(w.expires_at)
FROM nlp.nlp_intent w JOIN iam.member m ON m.member_id=w.member_id
WHERE w.context_id='GENERAL' AND w.intent_type='WANT' AND w.status='MATCH_READY'
  AND w.expires_at>CURRENT_TIMESTAMP+interval '2 minutes' AND m.status='ACTIVE'
  AND m.deleted_at IS NULL AND EXISTS (
    SELECT 1 FROM nlp.nlp_intent o WHERE o.member_id=w.member_id AND o.context_id='GENERAL'
    AND o.intent_type='OFFER' AND o.status='MATCH_READY' AND o.expires_at>CURRENT_TIMESTAMP)
GROUP BY w.member_id ON CONFLICT (member_id) DO NOTHING;

CREATE INDEX IF NOT EXISTS ix_outbox_request_recovery ON ops.outbox_event(occurred_at DESC)
WHERE exhausted_at IS NOT NULL AND event_type='ConnectionRequestCreated.v1';

CREATE OR REPLACE VIEW nlp.vw_member_context_eligibility
AS
WITH latest_consent AS MATERIALIZED (
    SELECT DISTINCT ON (mc.member_id, cp.purpose_code)
           mc.member_consent_id, mc.member_id, cp.purpose_code, mc.decision, mc.withdrawn_at
    FROM consent.member_consent mc
    JOIN consent.consent_policy cp ON cp.policy_id = mc.policy_id
    WHERE cp.effective_from <= CURRENT_TIMESTAMP AND cp.retired_at IS NULL
    ORDER BY mc.member_id, cp.purpose_code, mc.captured_at DESC, mc.member_consent_id DESC
), granted_consent AS (
    SELECT member_id, purpose_code
    FROM latest_consent
    WHERE decision = 'GRANTED' AND withdrawn_at IS NULL
), active_event_policy AS (
    SELECT p.*
    FROM event.event_matching_policy p
    WHERE p.status = 'ACTIVE' AND p.effective_from <= CURRENT_TIMESTAMP
      AND (p.effective_to IS NULL OR p.effective_to > CURRENT_TIMESTAMP)
), valid_live_session AS MATERIALIZED (
    SELECT ls.live_session_id, ls.event_id, ls.member_id, ls.active_until
    FROM event.live_mode_session ls
    JOIN latest_consent lc
      ON lc.member_consent_id = ls.consent_record_id
     AND lc.member_id = ls.member_id
     AND lc.purpose_code = 'LIVE_MODE'
     AND lc.decision = 'GRANTED'
     AND lc.withdrawn_at IS NULL
    WHERE ls.status = 'ACTIVE'
      AND ls.active_until > CURRENT_TIMESTAMP
)
SELECT m.member_id, CAST('GENERAL' AS varchar(64)) AS context_id,
       COALESCE(NOT pref.paused AND pref.general_until > CURRENT_TIMESTAMP AND EXISTS (
           SELECT 1 FROM nlp.nlp_intent w
           WHERE w.member_id=m.member_id AND w.context_id='GENERAL' AND w.intent_type='WANT'
             AND w.status='MATCH_READY' AND w.expires_at>CURRENT_TIMESTAMP
       ), false) AS is_live,
       (CASE WHEN m.status = 'ACTIVE' AND p.profile_status = 'ACTIVE' AND p.visibility <> 'HIDDEN' THEN true ELSE false END) AS is_visible,
       EXISTS (SELECT 1 FROM granted_consent gc WHERE gc.member_id = m.member_id AND gc.purpose_code IN ('MATCH','MATCHING')) AS has_consent,
       (CASE WHEN m.status = 'SUSPENDED' OR m.suspended_at IS NOT NULL THEN true ELSE false END) AS is_suspended,
       (CASE WHEN m.status = 'DELETED' OR m.deleted_at IS NOT NULL THEN true ELSE false END) AS is_deleted,
       m.community_id
FROM iam.member m
JOIN core.member_profile p ON p.member_id = m.member_id
LEFT JOIN core.live_preference pref ON pref.member_id=m.member_id
UNION ALL
SELECT m.member_id, e.event_id,
       (CASE WHEN (ep.live_mode_required IS FALSE OR ls.live_session_id IS NOT NULL)
                   AND (ep.proximity_mode <> 'COARSE_CELL' OR EXISTS (
                       SELECT 1 FROM event.event_presence pr
                       WHERE pr.live_session_id = ls.live_session_id
                         AND pr.observed_at >= CURRENT_TIMESTAMP - make_interval(mins => ep.max_presence_age_minutes)
                         AND pr.expires_at > CURRENT_TIMESTAMP
                   )) THEN true ELSE false END) AS is_live,
       (CASE WHEN m.status = 'ACTIVE' AND p.profile_status = 'ACTIVE' AND p.visibility <> 'HIDDEN' THEN true ELSE false END) AS is_visible,
       EXISTS (SELECT 1 FROM granted_consent gc WHERE gc.member_id = m.member_id AND gc.purpose_code IN ('MATCH','MATCHING')) AS has_consent,
       (CASE WHEN m.status = 'SUSPENDED' OR m.suspended_at IS NOT NULL THEN true ELSE false END) AS is_suspended,
       (CASE WHEN m.status = 'DELETED' OR m.deleted_at IS NOT NULL THEN true ELSE false END) AS is_deleted,
       m.community_id
FROM event.event e
JOIN active_event_policy ep ON ep.event_id = e.event_id
JOIN event.event_registration er ON er.event_id = e.event_id
JOIN iam.member m ON m.member_id = er.member_id AND m.community_id = e.community_id
JOIN core.member_profile p ON p.member_id = m.member_id
LEFT JOIN core.live_preference pref ON pref.member_id=m.member_id
LEFT JOIN valid_live_session ls ON ls.event_id = e.event_id AND ls.member_id = m.member_id
WHERE e.status = 'ACTIVE' AND e.live_mode_enabled AND NOT COALESCE(pref.paused,false)
  AND CURRENT_TIMESTAMP >= e.starts_at AND CURRENT_TIMESTAMP < e.ends_at
  AND (ep.registration_required IS FALSE OR er.status IN ('REGISTERED','CHECKED_IN'))
  AND (ep.check_in_required IS FALSE OR er.status = 'CHECKED_IN');
-- END FULL SETUP BODY
COMMIT;
