-- Combined DEV deployment for migrations 017, 018 and 019.
-- Run this complete script once after migration 016 in olga_connect_dev.
-- The migration identity must be able to assume olga_ddl_admin.
BEGIN;
DO $dev_guard$
BEGIN
    IF current_database() <> 'olga_connect_dev' THEN
        RAISE EXCEPTION 'This deployment artifact targets olga_connect_dev; connected to %.', current_database();
    END IF;
END;
$dev_guard$;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- Migration 017_meeting_interactions.sql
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

-- Migration 018_repeat_commits.sql
-- The connection retains the original accepted_request_id. Subsequent event Commits refer to it explicitly.
ALTER TABLE social.connection_request ADD COLUMN IF NOT EXISTS repeat_connection_id varchar(64);
SELECT ops.add_constraint_if_missing('social','connection_request','fk_connection_request_repeat_connection',
    $constraint$FOREIGN KEY (repeat_connection_id) REFERENCES social.connection(connection_id) DEFERRABLE INITIALLY DEFERRED$constraint$);
SELECT ops.add_constraint_if_missing('social','connection_request','ck_connection_request_repeat_connection',
    $constraint$CHECK (repeat_connection_id IS NULL OR (status='ACCEPTED' AND context_id IS NOT NULL))$constraint$);
CREATE INDEX IF NOT EXISTS ix_connection_request_repeat_connection
    ON social.connection_request (repeat_connection_id, responded_at DESC) WHERE repeat_connection_id IS NOT NULL;

-- Preserve the deferred canonical-connection invariant while allowing an accepted event Commit
-- to reference an existing relationship for precisely the same member pair.
CREATE OR REPLACE FUNCTION social.validate_accepted_request_connection()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    v_old_request_id varchar(64);
    v_new_request_id varchar(64);
    v_request_id varchar(64);
    v_old_row jsonb;
    v_new_row jsonb;
BEGIN
    IF TG_TABLE_SCHEMA <> 'social' OR TG_TABLE_NAME NOT IN ('connection_request','connection') THEN
        RAISE EXCEPTION 'Unexpected relation for accepted-request validation: %.%.', TG_TABLE_SCHEMA,TG_TABLE_NAME USING ERRCODE='55000';
    END IF;
    IF TG_OP <> 'INSERT' THEN v_old_row := to_jsonb(OLD); END IF;
    IF TG_OP <> 'DELETE' THEN v_new_row := to_jsonb(NEW); END IF;
    IF TG_TABLE_NAME='connection_request' THEN
        v_old_request_id := v_old_row->>'connection_request_id';
        v_new_request_id := v_new_row->>'connection_request_id';
    ELSE
        v_old_request_id := v_old_row->>'accepted_request_id';
        v_new_request_id := v_new_row->>'accepted_request_id';
    END IF;
    FOR v_request_id IN
        SELECT DISTINCT affected_id FROM (
            SELECT unnest(ARRAY[v_old_request_id,v_new_request_id]) AS affected_id
            UNION ALL
            SELECT r.connection_request_id FROM social.connection_request r
            WHERE TG_TABLE_NAME='connection' AND r.repeat_connection_id IN (v_old_row->>'connection_id',v_new_row->>'connection_id')
        ) affected WHERE affected_id IS NOT NULL
    LOOP
        IF EXISTS (
            SELECT 1 FROM social.connection_request r WHERE r.connection_request_id=v_request_id AND r.status='ACCEPTED'
              AND NOT EXISTS (
                  SELECT 1 FROM social.connection c
                  WHERE c.member_low_id=LEAST(r.sender_member_id,r.recipient_member_id)
                    AND c.member_high_id=GREATEST(r.sender_member_id,r.recipient_member_id)
                    AND ((r.repeat_connection_id IS NULL AND c.accepted_request_id=r.connection_request_id)
                      OR (r.repeat_connection_id=c.connection_id AND c.accepted_request_id<>r.connection_request_id)))
        ) THEN
            RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='An accepted request must reference the canonical connection for its member pair.';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION social.accept_connection_request(
    p_connection_request_id varchar(64), p_recipient_member_id varchar(64),
    p_connection_id varchar(64), p_conversation_id varchar(64),
    p_idempotency_key varchar(128), p_request_hash char(64),
    p_idempotency_expires_at timestamptz, p_sync_expires_at timestamptz
)
RETURNS TABLE (connection_id varchar(64), conversation_id varchar(64))
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=pg_catalog,social,chat,ops,iam
AS $$
DECLARE
    v_sender_id varchar(64);
    v_community_id varchar(64);
    v_context_id varchar(64);
    v_request_version bigint;
    v_conversation_version bigint;
    v_existing_connection_id varchar(64);
    v_existing_conversation_id varchar(64);
    v_connection_status varchar(20);
    v_repeat_connection_id varchar(64);
    v_existing_hash char(64);
    v_idempotency_status smallint;
    v_response_ref text;
    v_claimed boolean := false;
BEGIN
    IF p_idempotency_key IS NULL OR btrim(p_idempotency_key)='' OR p_request_hash IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Idempotency key and request hash are required.';
    END IF;
    IF p_idempotency_expires_at<=CURRENT_TIMESTAMP OR p_sync_expires_at<=CURRENT_TIMESTAMP THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Idempotency and sync expiry must be in the future.';
    END IF;

    INSERT INTO ops.idempotency_record(scope,idempotency_key,actor_id,request_hash,expires_at)
    VALUES ('social.accept_connection_request',p_idempotency_key,p_recipient_member_id,p_request_hash,p_idempotency_expires_at)
    ON CONFLICT (scope,actor_id,idempotency_key) DO NOTHING RETURNING true INTO v_claimed;
    SELECT request_hash,status_code,response_ref INTO v_existing_hash,v_idempotency_status,v_response_ref
    FROM ops.idempotency_record
    WHERE scope='social.accept_connection_request' AND actor_id=p_recipient_member_id AND idempotency_key=p_idempotency_key
    FOR UPDATE;
    IF v_existing_hash IS DISTINCT FROM p_request_hash THEN
        RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='Idempotency key was already used with a different request.';
    END IF;
    IF NOT COALESCE(v_claimed,false) THEN
        IF v_idempotency_status IS NULL THEN
            RAISE EXCEPTION USING ERRCODE='55P03', MESSAGE='Idempotent operation is still in progress.';
        END IF;
        SELECT c.connection_id,cv.conversation_id,r.repeat_connection_id
        INTO v_existing_connection_id,v_existing_conversation_id,v_repeat_connection_id
        FROM social.connection_request r
        JOIN social.connection c ON c.accepted_request_id=r.connection_request_id OR c.connection_id=r.repeat_connection_id
        JOIN chat.conversation cv ON cv.connection_id=c.connection_id
        WHERE r.connection_request_id=p_connection_request_id AND r.recipient_member_id=p_recipient_member_id AND r.status='ACCEPTED';
        IF v_response_ref=v_existing_connection_id||':'||v_existing_conversation_id
            AND (v_repeat_connection_id IS NOT NULL OR (v_existing_connection_id=p_connection_id AND v_existing_conversation_id=p_conversation_id)) THEN
            RETURN QUERY SELECT v_existing_connection_id,v_existing_conversation_id;
            RETURN;
        END IF;
        RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='Idempotency result does not match the requested resource identifiers.';
    END IF;

    SELECT r.sender_member_id,sender.community_id,r.context_id INTO v_sender_id,v_community_id,v_context_id
    FROM social.connection_request r
    JOIN iam.member sender ON sender.member_id=r.sender_member_id AND sender.status='ACTIVE'
    JOIN iam.member recipient ON recipient.member_id=r.recipient_member_id AND recipient.status='ACTIVE' AND recipient.community_id=sender.community_id
    WHERE r.connection_request_id=p_connection_request_id AND r.recipient_member_id=p_recipient_member_id
      AND r.status='PENDING' AND r.expires_at>CURRENT_TIMESTAMP
    FOR UPDATE OF r;
    IF v_sender_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='Eligible pending connection request not found.';
    END IF;

    -- Serialize acceptance for the unordered member pair, including simultaneous first Commits.
    PERFORM pg_advisory_xact_lock(hashtextextended('social.connection.pair:'||LEAST(v_sender_id,p_recipient_member_id)||':'||GREATEST(v_sender_id,p_recipient_member_id),0));
    SELECT c.connection_id,c.status,cv.conversation_id INTO v_existing_connection_id,v_connection_status,v_existing_conversation_id
    FROM social.connection c LEFT JOIN chat.conversation cv ON cv.connection_id=c.connection_id
    WHERE c.member_low_id=LEAST(v_sender_id,p_recipient_member_id) AND c.member_high_id=GREATEST(v_sender_id,p_recipient_member_id)
    FOR UPDATE OF c;
    IF EXISTS (SELECT 1 FROM social.member_block WHERE removed_at IS NULL
        AND ((blocker_member_id=v_sender_id AND blocked_member_id=p_recipient_member_id)
          OR (blocker_member_id=p_recipient_member_id AND blocked_member_id=v_sender_id))) THEN
        RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Connection is not eligible.';
    END IF;

    IF v_existing_connection_id IS NOT NULL THEN
        IF v_connection_status<>'ACTIVE' OR v_existing_conversation_id IS NULL OR NOT EXISTS (
            SELECT 1 FROM event.event e WHERE e.event_id=v_context_id AND e.community_id=v_community_id) THEN
            RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Only event Commits can reuse an active connection.';
        END IF;
        v_repeat_connection_id := v_existing_connection_id;
        UPDATE social.connection_request SET status='ACCEPTED',responded_at=CURRENT_TIMESTAMP,updated_at=CURRENT_TIMESTAMP,
            repeat_connection_id=v_repeat_connection_id
        WHERE connection_request_id=p_connection_request_id RETURNING row_version INTO v_request_version;
        -- Signal the updated pinned meeting plan without creating or resetting the chat or its participants.
        UPDATE chat.conversation cv SET updated_at=CURRENT_TIMESTAMP
        WHERE cv.conversation_id=v_existing_conversation_id RETURNING cv.row_version INTO v_conversation_version;
        INSERT INTO ops.outbox_event(outbox_event_id,aggregate_type,aggregate_id,event_type,payload_json)
        VALUES (gen_random_uuid()::text,'CONNECTION_REQUEST',p_connection_request_id,'CommitAccepted.v1',
            jsonb_build_object('request_id',p_connection_request_id,'sender_member_id',v_sender_id,
                'recipient_member_id',p_recipient_member_id,'connection_id',v_existing_connection_id,'conversation_id',v_existing_conversation_id));
    ELSE
        UPDATE social.connection_request SET status='ACCEPTED',responded_at=CURRENT_TIMESTAMP,updated_at=CURRENT_TIMESTAMP
        WHERE connection_request_id=p_connection_request_id RETURNING row_version INTO v_request_version;
        INSERT INTO social.connection(connection_id,member_low_id,member_high_id,accepted_request_id)
        VALUES (p_connection_id,LEAST(v_sender_id,p_recipient_member_id),GREATEST(v_sender_id,p_recipient_member_id),p_connection_request_id);
        INSERT INTO chat.conversation(conversation_id,connection_id) VALUES (p_conversation_id,p_connection_id)
        RETURNING row_version INTO v_conversation_version;
        INSERT INTO chat.conversation_participant(conversation_id,member_id)
        VALUES (p_conversation_id,v_sender_id),(p_conversation_id,p_recipient_member_id);
        INSERT INTO ops.outbox_event(outbox_event_id,aggregate_type,aggregate_id,event_type,payload_json)
        VALUES (gen_random_uuid()::text,'CONNECTION',p_connection_id,'connection.accepted',
            jsonb_build_object('connectionId',p_connection_id,'conversationId',p_conversation_id));
        v_existing_connection_id := p_connection_id;
        v_existing_conversation_id := p_conversation_id;
    END IF;

    INSERT INTO ops.sync_change(community_id,member_scope_id,resource_type,resource_id,change_type,resource_version,payload_json,expires_at)
    SELECT v_community_id,member_id,'REQUEST',p_connection_request_id,'UPSERT',v_request_version,
           jsonb_build_object('requestId',p_connection_request_id,'status','ACCEPTED','conversationId',v_existing_conversation_id),p_sync_expires_at
    FROM (VALUES (v_sender_id),(p_recipient_member_id)) AS recipients(member_id)
    UNION ALL
    SELECT v_community_id,member_id,'CONVERSATION',v_existing_conversation_id,'UPSERT',v_conversation_version,
           jsonb_build_object('conversationId',v_existing_conversation_id,'connectionId',v_existing_connection_id),p_sync_expires_at
    FROM (VALUES (v_sender_id),(p_recipient_member_id)) AS recipients(member_id);
    UPDATE ops.idempotency_record SET status_code=200,response_ref=v_existing_connection_id||':'||v_existing_conversation_id
    WHERE scope='social.accept_connection_request' AND actor_id=p_recipient_member_id AND idempotency_key=p_idempotency_key;
    RETURN QUERY SELECT v_existing_connection_id,v_existing_conversation_id;
END;
$$;

-- Migration 019_waitlist_notifications.sql
INSERT INTO notification.notification_policy (
    community_id,purpose_code,channel,policy_version,status,member_opt_out_allowed,
    quiet_hours_behavior,dedupe_window_seconds,max_per_hour,max_per_day,max_per_week,
    rate_limit_bypass,max_attempts,retry_schedule_seconds,ttl_minutes,effective_from)
SELECT NULL,seed.purpose_code,'IN_APP',1,'ACTIVE',true,'BYPASS',300,
       32767,32767,32767,true,3,'60,300,1800',10080,CURRENT_TIMESTAMP
FROM (VALUES ('SCI_WAITLIST_ENTERED'),('SCI_WAITLIST_EXITED')) seed(purpose_code)
ON CONFLICT (community_id,purpose_code,channel,policy_version) DO NOTHING;

COMMIT;
