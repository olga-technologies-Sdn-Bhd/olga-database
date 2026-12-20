-- Development deployment artifact for olga_connect_dev.
-- Run after migration 017 as a single transaction.
BEGIN;
DO $dev_guard$
BEGIN
    IF current_database() <> 'olga_connect_dev' THEN
        RAISE EXCEPTION 'This deployment artifact targets olga_connect_dev; connected to %.', current_database();
    END IF;
END;
$dev_guard$;
-- 018_repeat_commits.sql
-- Run after migration 017 before deploying the repeat-Commit API and worker.
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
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
-- END FULL SETUP BODY

COMMIT;
