-- Development deployment artifact for olga_connect_dev.
-- Apply this script as one transaction to an existing development database.
BEGIN;
DO $dev_guard$
BEGIN
    IF current_database() <> 'olga_connect_dev' THEN
        RAISE EXCEPTION 'This deployment artifact targets olga_connect_dev; connected to %.', current_database();
    END IF;
END;
$dev_guard$;
-- 017_meeting_interactions.sql
-- Apply as the database migration identity before deploying Core API and worker.
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
ALTER TABLE social.relationship_outcome
    ADD COLUMN IF NOT EXISTS source_commit_id varchar(64);
SELECT ops.add_constraint_if_missing('social','relationship_outcome','fk_relationship_outcome_source_commit',
    $constraint$FOREIGN KEY (source_commit_id) REFERENCES social.connection_request(connection_request_id) ON DELETE SET NULL$constraint$);
SELECT ops.add_constraint_if_missing('social','relationship_outcome','ck_relationship_outcome_source_commit',
    $constraint$CHECK (source_commit_id IS NULL OR outcome_type='MEETING')$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_relationship_outcome_source_commit
    ON social.relationship_outcome (source_commit_id) WHERE source_commit_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_relationship_outcome_source_commit_occurred
    ON social.relationship_outcome (occurred_at, source_commit_id) WHERE source_commit_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_relationship_outcome_party_member_outcome
    ON social.relationship_outcome_party (member_id, relationship_outcome_pk);
CREATE INDEX IF NOT EXISTS ix_connection_request_accepted_responded
    ON social.connection_request (responded_at, connection_request_id) WHERE status='ACCEPTED' AND context_id IS NOT NULL;

ALTER TABLE social.relationship_outcome_confirmation
    ADD COLUMN IF NOT EXISTS meeting_result_code varchar(32);
SELECT ops.add_constraint_if_missing('social','relationship_outcome_confirmation','ck_relationship_outcome_confirmation_meeting_result',
    $constraint$CHECK (
        meeting_result_code IS NULL OR (decision = 'CONFIRM' AND actor_type = 'MEMBER' AND
            meeting_result_code IN ('GOT_TO_KNOW','FOLLOW_UP','BUSINESS_OPPORTUNITY',
                'INTRODUCTION','COLLABORATION','NO_FURTHER_ACTION','STRONG_FIT','USEFUL','NOT_A_FIT')))$constraint$);
CREATE INDEX IF NOT EXISTS ix_relationship_outcome_confirmation_member_response
    ON social.relationship_outcome_confirmation (relationship_outcome_pk, actor_member_id, created_at DESC, relationship_outcome_confirmation_pk DESC)
    WHERE actor_type='MEMBER' AND decision IN ('CONFIRM','DENY');

-- Link historical outcomes only when both participants and the millisecond-precision
-- acceptance timestamp identify one Commit and one outcome. Preserve all existing scoring data.
WITH candidates AS (
    SELECT DISTINCT o.relationship_outcome_pk, r.connection_request_id
    FROM social.relationship_outcome o
    JOIN social.relationship_outcome_party a ON a.relationship_outcome_pk=o.relationship_outcome_pk
        AND a.party_role IN ('INITIATOR','PARTICIPANT')
    JOIN social.relationship_outcome_party b ON b.relationship_outcome_pk=o.relationship_outcome_pk
        AND b.party_role IN ('INITIATOR','PARTICIPANT') AND a.member_id<>b.member_id
    JOIN social.connection_request r ON r.sender_member_id=a.member_id AND r.recipient_member_id=b.member_id
        AND r.status='ACCEPTED' AND date_trunc('milliseconds',r.responded_at)=date_trunc('milliseconds',o.occurred_at)
    JOIN event.event e ON e.event_id=r.context_id
    WHERE o.outcome_type='MEETING' AND o.source_commit_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM social.relationship_outcome already WHERE already.source_commit_id=r.connection_request_id)
), unique_candidates AS (
    SELECT *,count(*) OVER (PARTITION BY relationship_outcome_pk) AS commits,
             count(*) OVER (PARTITION BY connection_request_id) AS outcomes
    FROM candidates
)
UPDATE social.relationship_outcome o SET source_commit_id=matched.connection_request_id
FROM unique_candidates matched WHERE matched.relationship_outcome_pk=o.relationship_outcome_pk
    AND matched.commits=1 AND matched.outcomes=1;

-- An interaction is either an existing relationship outcome or an accepted, unanswered Commit.
-- Qualitative results come only from the requesting member's confirmation, never the other party.
CREATE OR REPLACE VIEW social.vw_relationship_interaction WITH (security_invoker=true) AS
SELECT own.member_id AS owner_member_id, other.member_id AS contact_member_id,
       CASE WHEN o.source_commit_id IS NULL THEN o.outcome_id ELSE ('commit_meeting_'||md5(o.source_commit_id))::varchar(64) END AS interaction_id,
       o.outcome_id, o.source_commit_id AS commit_id,
       r.context_id AS event_id, e.name AS event_name, o.outcome_type, o.status,
       o.occurred_at, o.confirmation_due_at, o.verified_at, o.valid_until,
       decision.decision AS own_decision, decision.meeting_result_code, o.result_type,
       o.row_version,
       EXISTS (SELECT 1 FROM social.connection c JOIN social.contact_link l ON l.connection_id=c.connection_id
               WHERE c.status='ACTIVE' AND l.lifecycle_state='CONNECTED'
               AND l.owner_member_id=own.member_id AND l.contact_member_id=other.member_id
               AND c.member_low_id=LEAST(own.member_id,other.member_id)
               AND c.member_high_id=GREATEST(own.member_id,other.member_id))
       AND NOT EXISTS (SELECT 1 FROM social.member_block b WHERE b.removed_at IS NULL
               AND ((b.blocker_member_id=own.member_id AND b.blocked_member_id=other.member_id)
                 OR (b.blocker_member_id=other.member_id AND b.blocked_member_id=own.member_id))) AS active_connection
FROM social.relationship_outcome o
JOIN social.relationship_outcome_party own ON own.relationship_outcome_pk=o.relationship_outcome_pk
    AND own.party_role IN ('INITIATOR','PARTICIPANT')
JOIN social.relationship_outcome_party other ON other.relationship_outcome_pk=o.relationship_outcome_pk
    AND other.member_id<>own.member_id AND other.party_role IN ('INITIATOR','PARTICIPANT')
LEFT JOIN social.connection_request r ON r.connection_request_id=o.source_commit_id
LEFT JOIN event.event e ON e.event_id=r.context_id
LEFT JOIN LATERAL (
    SELECT confirmation.decision, confirmation.meeting_result_code
    FROM social.relationship_outcome_confirmation confirmation
    WHERE confirmation.relationship_outcome_pk=o.relationship_outcome_pk
      AND confirmation.actor_type='MEMBER' AND confirmation.actor_member_id=own.member_id
      AND confirmation.decision IN ('CONFIRM','DENY')
    ORDER BY confirmation.created_at DESC, confirmation.relationship_outcome_confirmation_pk DESC
    LIMIT 1
) decision ON true
UNION ALL
SELECT side.member_id, side.other_id,
       ('commit_meeting_'||md5(r.connection_request_id))::varchar(64), NULL::varchar(64), r.connection_request_id,
       r.context_id, e.name, 'MEETING'::varchar(20),
       CASE WHEN r.responded_at + interval '7 days' <= CURRENT_TIMESTAMP THEN 'EXPIRED' ELSE 'PENDING' END,
       r.responded_at, r.responded_at + interval '7 days', NULL::timestamptz, NULL::timestamptz,
       NULL::varchar(20), NULL::varchar(32), NULL::varchar(32), NULL::bigint,
       EXISTS (SELECT 1 FROM social.connection c JOIN social.contact_link l ON l.connection_id=c.connection_id
               WHERE c.status='ACTIVE' AND l.lifecycle_state='CONNECTED'
               AND l.owner_member_id=side.member_id AND l.contact_member_id=side.other_id
               AND c.member_low_id=LEAST(side.member_id,side.other_id)
               AND c.member_high_id=GREATEST(side.member_id,side.other_id))
       AND NOT EXISTS (SELECT 1 FROM social.member_block b WHERE b.removed_at IS NULL
               AND ((b.blocker_member_id=side.member_id AND b.blocked_member_id=side.other_id)
                 OR (b.blocker_member_id=side.other_id AND b.blocked_member_id=side.member_id)))
FROM social.connection_request r
JOIN event.event e ON e.event_id=r.context_id
CROSS JOIN LATERAL (VALUES (r.sender_member_id,r.recipient_member_id),
                          (r.recipient_member_id,r.sender_member_id)) side(member_id,other_id)
WHERE r.status='ACCEPTED' AND r.responded_at IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM social.relationship_outcome o WHERE o.source_commit_id=r.connection_request_id);

GRANT SELECT ON social.vw_relationship_interaction TO olga_dml_writer;

-- In-app meeting tasks remain available for the existing seven-day confirmation period.
INSERT INTO notification.notification_policy (
    community_id, purpose_code, channel, policy_version, status, member_opt_out_allowed,
    quiet_hours_behavior, dedupe_window_seconds, max_per_hour, max_per_day, max_per_week,
    rate_limit_bypass, max_attempts, retry_schedule_seconds, ttl_minutes, effective_from)
SELECT NULL, 'MEETING_CONFIRM', 'IN_APP', 1, 'ACTIVE', true,
       'BYPASS', 300, 32767, 32767, 32767, true, 3, '60,300,1800', 10080, CURRENT_TIMESTAMP
WHERE NOT EXISTS (SELECT 1 FROM notification.notification_policy
                  WHERE community_id IS NULL AND purpose_code='MEETING_CONFIRM' AND channel='IN_APP' AND policy_version=1);

-- END FULL SETUP BODY

COMMIT;
