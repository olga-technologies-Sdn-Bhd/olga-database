-- Include accepted Nearby and Anywhere matches in the existing meeting response flow.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
-- Incremental installs can have a different view owner from fresh installs.
-- Keep the current role when possible. Any switch lasts only until COMMIT/ROLLBACK.
DO $view_role$
DECLARE
    owner_id oid;
    owner_name name;
BEGIN
    SELECT c.relowner, pg_catalog.pg_get_userbyid(c.relowner)
      INTO owner_id, owner_name
      FROM pg_catalog.pg_class AS c
      JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
     WHERE n.nspname = 'social' AND c.relname = 'vw_relationship_interaction' AND c.relkind = 'v';

    IF NOT FOUND THEN
        RAISE EXCEPTION '033 requires social.vw_relationship_interaction from migration 017. Check the database and migration history.';
    END IF;
    IF pg_catalog.pg_has_role(current_user, owner_id, 'USAGE') THEN
        RETURN;
    ELSIF pg_catalog.pg_has_role(session_user, owner_id, 'USAGE') THEN
        SET LOCAL ROLE NONE;
    ELSIF pg_catalog.pg_has_role(session_user, owner_id, 'SET') THEN
        EXECUTE format('SET LOCAL ROLE %I', owner_name);
    ELSE
        RAISE EXCEPTION '033 cannot replace social.vw_relationship_interaction. Existing owner: %, login: %, current role: %.',
            owner_name, session_user, current_user
            USING ERRCODE = '42501', HINT = 'Roll back and run the whole script with the existing owner or an authorized migration login.';
    END IF;
END;
$view_role$;
-- BEGIN FULL SETUP BODY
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
LEFT JOIN event.event e ON e.event_id=r.context_id
CROSS JOIN LATERAL (VALUES (r.sender_member_id,r.recipient_member_id),
                          (r.recipient_member_id,r.sender_member_id)) side(member_id,other_id)
WHERE r.status='ACCEPTED' AND r.responded_at IS NOT NULL
  AND (e.event_id IS NOT NULL OR (r.context_id IS NULL
       AND (r.nearby_id IS NOT NULL OR r.match_result_id IS NOT NULL OR r.note='Met nearby on Ol-ga')
       AND EXISTS (SELECT 1 FROM social.connection origin
                   WHERE origin.accepted_request_id=r.connection_request_id AND origin.status='ACTIVE')))
  AND NOT EXISTS (SELECT 1 FROM social.relationship_outcome o WHERE o.source_commit_id=r.connection_request_id);
-- END FULL SETUP BODY
COMMIT;
