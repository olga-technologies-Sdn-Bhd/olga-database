/*
OLGA Connect existing-database upgrade bundle: schema v2.4 -> v3.0.

Use this only when the database reports OLGA.SchemaVersion=2.4. Each contained
migration is transactional and advances the version before the next migration.
*/
-- ======================== migrations\003_v2_4_to_v2_5_profile_image.sql ========================
/*
OLGA Connect v2.4 -> v2.5: member profile-image metadata.

Run as the migration identity against an existing v2.4 database. Image bytes remain
in object storage; PostgreSQL stores only blob paths and processing metadata. The
script is transactional and rerunnable.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.4', 'OLGA.SchemaVersion=2.5') THEN
        RAISE EXCEPTION 'Profile-image migration requires schema version 2.4 or 2.5; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

CREATE TABLE IF NOT EXISTS core.member_profile_image (
    profile_image_id bigint GENERATED ALWAYS AS IDENTITY,
    image_api_id varchar(64) NOT NULL,
    member_id varchar(64) NOT NULL,
    source_blob_path varchar(1024) NOT NULL,
    display_blob_path varchar(1024) NULL,
    thumbnail_blob_path varchar(1024) NULL,
    content_type varchar(100) NOT NULL,
    size_bytes bigint NOT NULL,
    content_sha256 char(64) NOT NULL,
    status varchar(24) NOT NULL DEFAULT 'PENDING',
    rejection_reason varchar(240) NULL,
    processed_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_member_profile_image PRIMARY KEY (profile_image_id),
    CONSTRAINT ux_member_profile_image_api_id UNIQUE (image_api_id)
);

ALTER TABLE core.member_profile
    ADD COLUMN IF NOT EXISTS profile_image_id bigint NULL;

DO $constraints$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'core.member_profile_image'::regclass
          AND conname = 'fk_member_profile_image_member_id'
    ) THEN
        ALTER TABLE core.member_profile_image
            ADD CONSTRAINT fk_member_profile_image_member_id
            FOREIGN KEY (member_id) REFERENCES iam.member (member_id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'core.member_profile'::regclass
          AND conname = 'fk_member_profile_profile_image_id'
    ) THEN
        ALTER TABLE core.member_profile
            ADD CONSTRAINT fk_member_profile_profile_image_id
            FOREIGN KEY (profile_image_id)
            REFERENCES core.member_profile_image (profile_image_id);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'core.member_profile_image'::regclass
          AND conname = 'ck_member_profile_image_status'
    ) THEN
        ALTER TABLE core.member_profile_image
            ADD CONSTRAINT ck_member_profile_image_status
            CHECK (status IN ('PENDING','PROCESSING','APPROVED','REJECTED','FAILED'));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'core.member_profile_image'::regclass
          AND conname = 'ck_member_profile_image_size_bytes'
    ) THEN
        ALTER TABLE core.member_profile_image
            ADD CONSTRAINT ck_member_profile_image_size_bytes
            CHECK (size_bytes > 0);
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'core.member_profile_image'::regclass
          AND conname = 'ck_member_profile_image_content_type'
    ) THEN
        ALTER TABLE core.member_profile_image
            ADD CONSTRAINT ck_member_profile_image_content_type
            CHECK (content_type IN ('image/jpeg','image/png','image/webp'));
    END IF;
END;
$constraints$;

CREATE INDEX IF NOT EXISTS ix_member_profile_image_member_id
    ON core.member_profile_image (member_id);
CREATE INDEX IF NOT EXISTS ix_member_profile_image_status
    ON core.member_profile_image (status);
CREATE INDEX IF NOT EXISTS ix_member_profile_image_cleanup
    ON core.member_profile_image (status, processed_at)
    WHERE status IN ('APPROVED','REJECTED','FAILED') AND processed_at IS NOT NULL;

DROP TRIGGER IF EXISTS set_audit_actor ON core.member_profile_image;
CREATE TRIGGER set_audit_actor
BEFORE INSERT OR UPDATE ON core.member_profile_image
FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor();

DROP TRIGGER IF EXISTS set_row_version ON core.member_profile_image;
CREATE TRIGGER set_row_version
BEFORE UPDATE ON core.member_profile_image
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();

GRANT SELECT, INSERT, UPDATE, DELETE ON core.member_profile_image TO olga_dml_writer;
GRANT USAGE, SELECT, UPDATE ON SEQUENCE core.member_profile_image_profile_image_id_seq TO olga_dml_writer;
GRANT SELECT ON core.member_profile_image TO olga_reader;

REVOKE ALL PRIVILEGES ON core.member_profile_image FROM olga_nlp_worker;
REVOKE ALL PRIVILEGES ON SEQUENCE core.member_profile_image_profile_image_id_seq FROM olga_nlp_worker;

DO $verification$
BEGIN
    IF to_regclass('core.member_profile_image') IS NULL THEN
        RAISE EXCEPTION 'Required table core.member_profile_image is missing.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'core'
          AND table_name = 'member_profile'
          AND column_name = 'profile_image_id'
          AND data_type = 'bigint'
          AND is_nullable = 'YES'
    ) THEN
        RAISE EXCEPTION 'core.member_profile.profile_image_id is missing or invalid.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'core.member_profile_image'::regclass
          AND tgname = 'set_row_version'
          AND tgfoid = 'ops.set_row_version()'::regprocedure
          AND tgenabled <> 'D'
    ) THEN
        RAISE EXCEPTION 'core.member_profile_image row_version trigger is missing or disabled.';
    END IF;

    IF NOT has_table_privilege('olga_dml_writer', 'core.member_profile_image', 'SELECT')
       OR NOT has_table_privilege('olga_dml_writer', 'core.member_profile_image', 'INSERT')
       OR NOT has_table_privilege('olga_dml_writer', 'core.member_profile_image', 'UPDATE')
       OR NOT has_table_privilege('olga_dml_writer', 'core.member_profile_image', 'DELETE')
       OR NOT has_sequence_privilege('olga_dml_writer', 'core.member_profile_image_profile_image_id_seq', 'USAGE')
       OR NOT has_table_privilege('olga_reader', 'core.member_profile_image', 'SELECT')
       OR has_table_privilege('olga_nlp_worker', 'core.member_profile_image', 'SELECT')
       OR has_table_privilege('olga_nlp_worker', 'core.member_profile_image', 'INSERT')
       OR has_table_privilege('olga_nlp_worker', 'core.member_profile_image', 'UPDATE')
       OR has_table_privilege('olga_nlp_worker', 'core.member_profile_image', 'DELETE')
       OR has_sequence_privilege('olga_nlp_worker', 'core.member_profile_image_profile_image_id_seq', 'USAGE') THEN
        RAISE EXCEPTION 'Profile-image privileges are missing or exceed the approved boundary.';
    END IF;
END;
$verification$;

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=2.5';

RESET ROLE;
COMMIT;

-- ======================== migrations\004_v2_5_to_v2_6_core_outbox_leasing.sql ========================
/*
OLGA Connect v2.5 -> v2.6: reliable Core outbox leasing.

Run as the migration identity against an existing v2.5 database. This migration
adds only worker-coordination state to ops.outbox_event. It does not change chat,
NLP, notification, file-scanning, roles, grants, ownership, or identities.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.5', 'OLGA.SchemaVersion=2.6') THEN
        RAISE EXCEPTION 'Core outbox-leasing migration requires schema version 2.5 or 2.6; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

ALTER TABLE ops.outbox_event
    ADD COLUMN IF NOT EXISTS lease_id varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS leased_until timestamptz NULL,
    ADD COLUMN IF NOT EXISTS last_attempt_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS exhausted_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS last_error_code varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS last_error_summary varchar(512) NULL,
    ADD COLUMN IF NOT EXISTS row_version bigint NOT NULL DEFAULT 1;

DO $constraints$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_attempt_count'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_attempt_count
            CHECK (attempt_count >= 0) NOT VALID;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_lease_pair'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_lease_pair
            CHECK ((lease_id IS NULL) = (leased_until IS NULL)) NOT VALID;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_published_not_leased'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_published_not_leased
            CHECK (published_at IS NULL OR (lease_id IS NULL AND leased_until IS NULL)) NOT VALID;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_exhausted_state'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_exhausted_state
            CHECK (
                exhausted_at IS NULL
                OR (published_at IS NULL AND lease_id IS NULL AND leased_until IS NULL)
            ) NOT VALID;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_error_code'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_error_code
            CHECK (
                last_error_code IS NULL
                OR last_error_code ~ '^[A-Z0-9][A-Z0-9_.-]{0,63}$'
            ) NOT VALID;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'ops.outbox_event'::regclass
          AND conname = 'ck_outbox_event_error_summary'
    ) THEN
        ALTER TABLE ops.outbox_event
            ADD CONSTRAINT ck_outbox_event_error_summary
            CHECK (
                last_error_summary IS NULL
                OR (
                    char_length(last_error_summary) <= 512
                    AND last_error_summary !~ '[[:cntrl:]]'
                )
            ) NOT VALID;
    END IF;
END;
$constraints$;

ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_attempt_count;
ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_lease_pair;
ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_published_not_leased;
ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_exhausted_state;
ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_error_code;
ALTER TABLE ops.outbox_event VALIDATE CONSTRAINT ck_outbox_event_error_summary;

CREATE OR REPLACE TRIGGER set_row_version
BEFORE UPDATE ON ops.outbox_event
FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();

-- The predicate contains only immutable row-state tests. Eligibility timestamps
-- remain parameterized in the claim query; the trailing keys support its stable order.
CREATE INDEX IF NOT EXISTS ix_outbox_event_core_claim
    ON ops.outbox_event (next_attempt_at, leased_until, occurred_at, outbox_event_id)
    WHERE published_at IS NULL AND exhausted_at IS NULL;

DO $verification$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM information_schema.columns
        WHERE table_schema = 'ops'
          AND table_name = 'outbox_event'
          AND column_name IN (
              'lease_id', 'leased_until', 'last_attempt_at', 'exhausted_at',
              'last_error_code', 'last_error_summary', 'row_version'
          )
        GROUP BY table_schema, table_name
        HAVING count(*) <> 7
    ) OR (
        SELECT count(*)
        FROM information_schema.columns
        WHERE table_schema = 'ops'
          AND table_name = 'outbox_event'
          AND column_name IN (
              'lease_id', 'leased_until', 'last_attempt_at', 'exhausted_at',
              'last_error_code', 'last_error_summary', 'row_version'
          )
    ) <> 7 THEN
        RAISE EXCEPTION 'One or more required ops.outbox_event leasing columns are missing.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_trigger
        WHERE tgrelid = 'ops.outbox_event'::regclass
          AND tgname = 'set_row_version'
          AND tgfoid = 'ops.set_row_version()'::regprocedure
          AND tgenabled <> 'D'
    ) THEN
        RAISE EXCEPTION 'ops.outbox_event row_version trigger is missing or disabled.';
    END IF;

    IF to_regclass('ops.ix_outbox_event_core_claim') IS NULL THEN
        RAISE EXCEPTION 'Required Core outbox claim index is missing.';
    END IF;
END;
$verification$;

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=2.6';

RESET ROLE;
COMMIT;

-- ======================== migrations\005_v2_6_to_v2_7_chat_outbox_contract.sql ========================
/*
OLGA Connect v2.6 -> v2.7: canonical chat message outbox contract.

Run as the migration identity against an existing v2.6 database. This migration
updates only the two controlled chat write functions. It is transactional and
rerunnable at schema version v2.7.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.6', 'OLGA.SchemaVersion=2.7') THEN
        RAISE EXCEPTION 'Chat outbox-contract migration requires schema version 2.6 or 2.7; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

CREATE OR REPLACE FUNCTION chat.save_message(
    p_message_id varchar(64), p_conversation_id varchar(64), p_sender_member_id varchar(64),
    p_message_type varchar(20), p_body text, p_client_sent_at timestamptz,
    p_idempotency_key varchar(128), p_request_hash char(64),
    p_idempotency_expires_at timestamptz, p_sync_expires_at timestamptz
)
RETURNS SETOF chat.message
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, chat, ops, iam
AS $$
DECLARE
    v_message chat.message%ROWTYPE;
    v_existing_hash char(64);
    v_idempotency_status smallint;
    v_claimed boolean := false;
    v_community_id varchar(64);
    v_recipient_member_id varchar(64);
BEGIN
    IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' OR p_request_hash IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Idempotency key and request hash are required.';
    END IF;
    IF p_idempotency_expires_at <= CURRENT_TIMESTAMP OR p_sync_expires_at <= CURRENT_TIMESTAMP THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Idempotency and sync expiry must be in the future.';
    END IF;
    IF p_message_type NOT IN ('TEXT','FILE','SYSTEM') THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Unsupported message type.';
    END IF;

    INSERT INTO ops.idempotency_record(scope, idempotency_key, actor_id, request_hash, expires_at)
    VALUES ('chat.save_message', p_idempotency_key, p_sender_member_id, p_request_hash, p_idempotency_expires_at)
    ON CONFLICT (scope, actor_id, idempotency_key) DO NOTHING
    RETURNING true INTO v_claimed;
    SELECT request_hash, status_code
    INTO v_existing_hash, v_idempotency_status
    FROM ops.idempotency_record
    WHERE scope = 'chat.save_message'
      AND actor_id = p_sender_member_id
      AND idempotency_key = p_idempotency_key
    FOR UPDATE;
    IF v_existing_hash IS DISTINCT FROM p_request_hash THEN
        RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Idempotency key was already used with a different request.';
    END IF;
    IF NOT COALESCE(v_claimed, false) THEN
        IF v_idempotency_status IS NULL THEN
            RAISE EXCEPTION USING ERRCODE = '55P03', MESSAGE = 'Idempotent operation is still in progress.';
        END IF;
        SELECT * INTO v_message FROM chat.message WHERE message_id = p_message_id;
        IF NOT FOUND OR v_message.conversation_id IS DISTINCT FROM p_conversation_id
           OR v_message.sender_member_id IS DISTINCT FROM p_sender_member_id
           OR v_message.message_type IS DISTINCT FROM p_message_type
           OR v_message.body IS DISTINCT FROM p_body
           OR v_message.client_sent_at IS DISTINCT FROM p_client_sent_at THEN
            RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Idempotency result does not match the message request.';
        END IF;
        RETURN NEXT v_message;
        RETURN;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM chat.vw_authorized_conversation
        WHERE conversation_id = p_conversation_id AND member_id = p_sender_member_id AND can_send
    ) THEN
        RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Member is not authorized to send to this conversation.';
    END IF;
    PERFORM 1 FROM chat.conversation WHERE conversation_id = p_conversation_id FOR UPDATE;
    IF EXISTS (SELECT 1 FROM chat.message WHERE message_id = p_message_id) THEN
        RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'message_id is already bound to another idempotent operation.';
    END IF;
    INSERT INTO chat.message(message_id, conversation_id, sender_member_id, message_type, body, client_sent_at)
    VALUES (p_message_id, p_conversation_id, p_sender_member_id, p_message_type, p_body, p_client_sent_at)
    RETURNING * INTO v_message;

    UPDATE chat.conversation
    SET last_message_at = CURRENT_TIMESTAMP, updated_at = CURRENT_TIMESTAMP
    WHERE conversation_id = p_conversation_id;

    SELECT sender.community_id, recipient.member_id
    INTO v_community_id, v_recipient_member_id
    FROM iam.member sender
    JOIN chat.conversation_participant recipient
      ON recipient.conversation_id = p_conversation_id
     AND recipient.member_id <> p_sender_member_id
    WHERE sender.member_id = p_sender_member_id;

    INSERT INTO ops.outbox_event(outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json)
    VALUES (gen_random_uuid()::text, 'MESSAGE', p_message_id, 'MessageCreated.v1',
            jsonb_build_object(
                'message_id', p_message_id,
                'conversation_id', p_conversation_id,
                'sender_member_id', p_sender_member_id,
                'recipient_member_id', v_recipient_member_id,
                'server_sequence', v_message.server_sequence
            ));
    INSERT INTO ops.sync_change(
        community_id, member_scope_id, resource_type, resource_id, change_type,
        resource_version, payload_json, expires_at
    )
    SELECT v_community_id, cp.member_id, 'MESSAGE', p_message_id, 'UPSERT',
           v_message.row_version,
           jsonb_build_object(
               'messageId', p_message_id,
               'conversationId', p_conversation_id,
               'senderMemberId', p_sender_member_id,
               'serverSequence', v_message.server_sequence
           ),
           p_sync_expires_at
    FROM chat.conversation_participant cp
    WHERE cp.conversation_id = p_conversation_id;

    UPDATE ops.idempotency_record
    SET status_code = 200, response_ref = p_message_id
    WHERE scope = 'chat.save_message'
      AND actor_id = p_sender_member_id
      AND idempotency_key = p_idempotency_key;
    RETURN NEXT v_message;
END;
$$;

CREATE OR REPLACE FUNCTION chat.save_message_receipt(
    p_message_id varchar(64), p_member_id varchar(64),
    p_delivered_at timestamptz, p_read_at timestamptz,
    p_idempotency_key varchar(128), p_request_hash char(64),
    p_idempotency_expires_at timestamptz, p_sync_expires_at timestamptz
)
RETURNS SETOF chat.message_receipt
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, chat, ops, iam
AS $$
DECLARE
    v_receipt chat.message_receipt%ROWTYPE;
    v_existing_hash char(64);
    v_idempotency_status smallint;
    v_claimed boolean := false;
    v_changed boolean := false;
    v_delivered_at timestamptz := COALESCE(p_delivered_at, p_read_at);
    v_conversation_id varchar(64);
    v_community_id varchar(64);
    v_message_version bigint;
BEGIN
    IF p_idempotency_key IS NULL OR btrim(p_idempotency_key) = '' OR p_request_hash IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Idempotency key and request hash are required.';
    END IF;
    IF p_idempotency_expires_at <= CURRENT_TIMESTAMP OR p_sync_expires_at <= CURRENT_TIMESTAMP THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Idempotency and sync expiry must be in the future.';
    END IF;
    IF v_delivered_at IS NULL AND p_read_at IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'A delivered or read timestamp is required.';
    END IF;

    INSERT INTO ops.idempotency_record(scope, idempotency_key, actor_id, request_hash, expires_at)
    VALUES ('chat.save_message_receipt', p_idempotency_key, p_member_id, p_request_hash, p_idempotency_expires_at)
    ON CONFLICT (scope, actor_id, idempotency_key) DO NOTHING
    RETURNING true INTO v_claimed;
    SELECT request_hash, status_code
    INTO v_existing_hash, v_idempotency_status
    FROM ops.idempotency_record
    WHERE scope = 'chat.save_message_receipt'
      AND actor_id = p_member_id
      AND idempotency_key = p_idempotency_key
    FOR UPDATE;
    IF v_existing_hash IS DISTINCT FROM p_request_hash THEN
        RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Idempotency key was already used with a different request.';
    END IF;
    IF NOT COALESCE(v_claimed, false) THEN
        IF v_idempotency_status IS NULL THEN
            RAISE EXCEPTION USING ERRCODE = '55P03', MESSAGE = 'Idempotent operation is still in progress.';
        END IF;
        SELECT * INTO v_receipt
        FROM chat.message_receipt
        WHERE message_id = p_message_id AND member_id = p_member_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'Idempotency result does not match the receipt request.';
        END IF;
        RETURN NEXT v_receipt;
        RETURN;
    END IF;

    SELECT msg.conversation_id, msg.row_version, sender.community_id
    INTO v_conversation_id, v_message_version, v_community_id
    FROM chat.message msg
    JOIN iam.member sender ON sender.member_id = msg.sender_member_id
    WHERE msg.message_id = p_message_id
    FOR UPDATE OF msg;
    IF v_conversation_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Message not found.';
    END IF;

    INSERT INTO chat.message_receipt(message_id, member_id, delivered_at, read_at)
    VALUES (p_message_id, p_member_id, v_delivered_at, p_read_at)
    ON CONFLICT (message_id, member_id) DO UPDATE
    SET delivered_at = COALESCE(chat.message_receipt.delivered_at, EXCLUDED.delivered_at),
        read_at = COALESCE(chat.message_receipt.read_at, EXCLUDED.read_at),
        updated_at = CURRENT_TIMESTAMP
    WHERE (chat.message_receipt.delivered_at IS NULL AND EXCLUDED.delivered_at IS NOT NULL)
       OR (chat.message_receipt.read_at IS NULL AND EXCLUDED.read_at IS NOT NULL)
    RETURNING * INTO v_receipt;
    v_changed := FOUND;
    IF NOT v_changed THEN
        SELECT * INTO v_receipt
        FROM chat.message_receipt
        WHERE message_id = p_message_id AND member_id = p_member_id;
    END IF;

    IF p_read_at IS NOT NULL THEN
        UPDATE chat.conversation_participant cp
        SET last_read_message_id = p_message_id
        WHERE cp.conversation_id = v_conversation_id
          AND cp.member_id = p_member_id
          AND (
              cp.last_read_message_id IS NULL
              OR (SELECT old_message.server_sequence FROM chat.message old_message
                  WHERE old_message.message_id = cp.last_read_message_id) <=
                 (SELECT current_message.server_sequence FROM chat.message current_message
                  WHERE current_message.message_id = p_message_id)
          );
    END IF;

    IF v_changed THEN
        INSERT INTO ops.sync_change(
            community_id, member_scope_id, resource_type, resource_id, change_type,
            resource_version, payload_json, expires_at
        )
        SELECT v_community_id, cp.member_id, 'MESSAGE', p_message_id, 'UPSERT',
               v_message_version,
               jsonb_build_object(
                   'messageId', p_message_id,
                   'receiptMemberId', p_member_id,
                   'isDelivered', v_receipt.delivered_at IS NOT NULL,
                   'isRead', v_receipt.read_at IS NOT NULL
               ),
               p_sync_expires_at
        FROM chat.conversation_participant cp
        WHERE cp.conversation_id = v_conversation_id;
    END IF;

    UPDATE ops.idempotency_record
    SET status_code = 200, response_ref = p_message_id || ':' || p_member_id
    WHERE scope = 'chat.save_message_receipt'
      AND actor_id = p_member_id
      AND idempotency_key = p_idempotency_key;
    RETURN NEXT v_receipt;
END;
$$;

DO $verification$
DECLARE
    save_message_definition text := pg_get_functiondef(
        'chat.save_message(character varying, character varying, character varying, character varying, text, timestamp with time zone, character varying, character, timestamp with time zone, timestamp with time zone)'::regprocedure
    );
    save_receipt_definition text := pg_get_functiondef(
        'chat.save_message_receipt(character varying, character varying, timestamp with time zone, timestamp with time zone, character varying, character, timestamp with time zone, timestamp with time zone)'::regprocedure
    );
BEGIN
    IF save_message_definition NOT LIKE '%MessageCreated.v1%'
       OR save_message_definition NOT LIKE '%recipient_member_id%'
       OR save_message_definition NOT LIKE '%server_sequence%' THEN
        RAISE EXCEPTION 'chat.save_message does not expose the canonical message-created contract.';
    END IF;
    IF save_receipt_definition LIKE '%INSERT INTO ops.outbox_event%' THEN
        RAISE EXCEPTION 'chat.save_message_receipt still publishes an outbox event.';
    END IF;
END;
$verification$;

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=2.7';

RESET ROLE;
COMMIT;

-- ======================== migrations\006_v2_7_to_v2_8_industry_questionnaire.sql ========================
/*
OLGA Connect v2.7 -> v2.8: controlled industries and versioned member-profile questionnaires.

Run as the migration identity against an existing v2.7 development database. The script is
transactional, takes the shared migration lock, is rerunnable at v2.8, and does not delete member data.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.7', 'OLGA.SchemaVersion=2.8') THEN
        RAISE EXCEPTION 'Industry-questionnaire migration requires schema version 2.7 or 2.8; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

-- The full setup drops this deployment-only helper after creating its constraints, so the
-- incremental migration recreates it transactionally and removes it again below.
CREATE OR REPLACE FUNCTION ops.add_constraint_if_missing(
    p_schema name, p_table name, p_constraint name, p_definition text
)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = p_schema AND t.relname = p_table AND c.conname = p_constraint
    ) THEN
        EXECUTE format('ALTER TABLE %I.%I ADD CONSTRAINT %I %s', p_schema, p_table, p_constraint, p_definition);
    END IF;
END;
$$;

ALTER TABLE core.member_sector
    ADD COLUMN IF NOT EXISTS custom_sector_name varchar(150) NULL;

-- core.sector_questionnaire: Current published questionnaire definition for a sector.
CREATE TABLE IF NOT EXISTS core.sector_questionnaire (
        sector_questionnaire_id bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL, -- Internal key.
        questionnaire_api_id varchar(64) NOT NULL, -- Stable API identifier.
        sector_code varchar(64) NOT NULL, -- FK controlled sector taxonomy.
        definition_version int NOT NULL CONSTRAINT df_sector_questionnaire_definition_version DEFAULT (1), -- Incremented whenever the published question set changes.
        status varchar(16) NOT NULL CONSTRAINT df_sector_questionnaire_status DEFAULT ('ACTIVE'), -- DRAFT, ACTIVE or RETIRED.
        created_at timestamptz NOT NULL CONSTRAINT df_sector_questionnaire_created_at DEFAULT (CURRENT_TIMESTAMP),
        updated_at timestamptz NOT NULL CONSTRAINT df_sector_questionnaire_updated_at DEFAULT (CURRENT_TIMESTAMP),
        row_version bigint NOT NULL DEFAULT 1,
        CONSTRAINT pk_sector_questionnaire PRIMARY KEY (sector_questionnaire_id),
        CONSTRAINT ux_sector_questionnaire_api_id UNIQUE (questionnaire_api_id)
    );
-- core.profile_question: Versioned generic or sector-specific member-profile question.
CREATE TABLE IF NOT EXISTS core.profile_question (
        profile_question_id bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL, -- Internal immutable question-version key.
        question_api_id varchar(64) NOT NULL, -- Stable API identifier for this question version.
        sector_code varchar(64) NULL, -- Null means the question is generic for every sector.
        question_code varchar(64) NOT NULL, -- Stable business code across question versions.
        question_version int NOT NULL CONSTRAINT df_profile_question_question_version DEFAULT (1),
        prompt varchar(500) NOT NULL,
        answer_type varchar(24) NOT NULL, -- SINGLE_SELECT, MULTI_SELECT, TEXT, NUMBER or BOOLEAN.
        is_required boolean NOT NULL CONSTRAINT df_profile_question_is_required DEFAULT (false),
        sort_order int NOT NULL CONSTRAINT df_profile_question_sort_order DEFAULT (0),
        configuration_json jsonb NOT NULL CONSTRAINT df_profile_question_configuration_json DEFAULT ('{}'::jsonb), -- Options and bounded validation metadata.
        status varchar(16) NOT NULL CONSTRAINT df_profile_question_status DEFAULT ('ACTIVE'), -- DRAFT, ACTIVE or RETIRED.
        created_at timestamptz NOT NULL CONSTRAINT df_profile_question_created_at DEFAULT (CURRENT_TIMESTAMP),
        updated_at timestamptz NOT NULL CONSTRAINT df_profile_question_updated_at DEFAULT (CURRENT_TIMESTAMP),
        row_version bigint NOT NULL DEFAULT 1,
        CONSTRAINT pk_profile_question PRIMARY KEY (profile_question_id),
        CONSTRAINT ux_profile_question_api_id UNIQUE (question_api_id)
    );
-- core.sector_questionnaire_question: Immutable membership of question versions in a questionnaire definition.
CREATE TABLE IF NOT EXISTS core.sector_questionnaire_question (
        sector_questionnaire_question_id bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
        sector_questionnaire_id bigint NOT NULL,
        definition_version int NOT NULL,
        profile_question_id bigint NOT NULL,
        is_required boolean NOT NULL,
        sort_order int NOT NULL,
        created_at timestamptz NOT NULL CONSTRAINT df_sector_questionnaire_question_created_at DEFAULT (CURRENT_TIMESTAMP),
        CONSTRAINT pk_sector_questionnaire_question PRIMARY KEY (sector_questionnaire_question_id)
    );
-- core.member_questionnaire_response: Member response to one exact sector-questionnaire definition.
CREATE TABLE IF NOT EXISTS core.member_questionnaire_response (
        member_questionnaire_response_id bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
        response_api_id varchar(64) NOT NULL,
        member_id varchar(64) NOT NULL,
        sector_questionnaire_id bigint NOT NULL,
        definition_version int NOT NULL,
        status varchar(20) NOT NULL CONSTRAINT df_member_questionnaire_response_status DEFAULT ('DRAFT'), -- DRAFT, COMPLETED or SUPERSEDED.
        completed_at timestamptz NULL,
        created_at timestamptz NOT NULL CONSTRAINT df_member_questionnaire_response_created_at DEFAULT (CURRENT_TIMESTAMP),
        updated_at timestamptz NOT NULL CONSTRAINT df_member_questionnaire_response_updated_at DEFAULT (CURRENT_TIMESTAMP),
        row_version bigint NOT NULL DEFAULT 1,
        CONSTRAINT pk_member_questionnaire_response PRIMARY KEY (member_questionnaire_response_id),
        CONSTRAINT ux_member_questionnaire_response_api_id UNIQUE (response_api_id)
    );
-- core.member_question_answer: Validated answer to the exact immutable question version shown to the member.
CREATE TABLE IF NOT EXISTS core.member_question_answer (
        member_question_answer_id bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
        answer_api_id varchar(64) NOT NULL,
        member_questionnaire_response_id bigint NOT NULL,
        profile_question_id bigint NOT NULL,
        answer_json jsonb NOT NULL,
        created_at timestamptz NOT NULL CONSTRAINT df_member_question_answer_created_at DEFAULT (CURRENT_TIMESTAMP),
        updated_at timestamptz NOT NULL CONSTRAINT df_member_question_answer_updated_at DEFAULT (CURRENT_TIMESTAMP),
        row_version bigint NOT NULL DEFAULT 1,
        CONSTRAINT pk_member_question_answer PRIMARY KEY (member_question_answer_id),
        CONSTRAINT ux_member_question_answer_api_id UNIQUE (answer_api_id)
    );

SELECT ops.add_constraint_if_missing('core', 'sector_questionnaire', 'fk_sector_questionnaire_sector_code', $constraint$FOREIGN KEY (sector_code) REFERENCES core.sector (sector_code)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'profile_question', 'fk_profile_question_sector_code', $constraint$FOREIGN KEY (sector_code) REFERENCES core.sector (sector_code)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'sector_questionnaire_question', 'fk_sector_questionnaire_question_questionnaire_id', $constraint$FOREIGN KEY (sector_questionnaire_id) REFERENCES core.sector_questionnaire (sector_questionnaire_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'sector_questionnaire_question', 'fk_sector_questionnaire_question_question_id', $constraint$FOREIGN KEY (profile_question_id) REFERENCES core.profile_question (profile_question_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_questionnaire_response', 'fk_member_questionnaire_response_member_id', $constraint$FOREIGN KEY (member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_questionnaire_response', 'fk_member_questionnaire_response_questionnaire_id', $constraint$FOREIGN KEY (sector_questionnaire_id) REFERENCES core.sector_questionnaire (sector_questionnaire_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_question_answer', 'fk_member_question_answer_response_id', $constraint$FOREIGN KEY (member_questionnaire_response_id) REFERENCES core.member_questionnaire_response (member_questionnaire_response_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_question_answer', 'fk_member_question_answer_question_id', $constraint$FOREIGN KEY (profile_question_id) REFERENCES core.profile_question (profile_question_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_sector', 'ck_member_sector_custom_name', $constraint$CHECK ((sector_code = 'OTHER' AND custom_sector_name IS NOT NULL AND btrim(custom_sector_name) <> '') OR (sector_code <> 'OTHER' AND custom_sector_name IS NULL))$constraint$);
SELECT ops.add_constraint_if_missing('core', 'sector_questionnaire', 'ck_sector_questionnaire_values', $constraint$CHECK (definition_version > 0 AND status IN ('DRAFT','ACTIVE','RETIRED'))$constraint$);
SELECT ops.add_constraint_if_missing('core', 'profile_question', 'ck_profile_question_values', $constraint$CHECK (question_version > 0 AND answer_type IN ('SINGLE_SELECT','MULTI_SELECT','TEXT','NUMBER','BOOLEAN') AND status IN ('DRAFT','ACTIVE','RETIRED') AND jsonb_typeof(configuration_json) = 'object')$constraint$);
SELECT ops.add_constraint_if_missing('core', 'sector_questionnaire_question', 'ck_sector_questionnaire_question_values', $constraint$CHECK (definition_version > 0)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_questionnaire_response', 'ck_member_questionnaire_response_values', $constraint$CHECK (definition_version > 0 AND status IN ('DRAFT','COMPLETED','SUPERSEDED') AND (status <> 'COMPLETED' OR completed_at IS NOT NULL))$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_question_answer', 'ck_member_question_answer_object', $constraint$CHECK (jsonb_typeof(answer_json) = 'object')$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sector_questionnaire_active ON core.sector_questionnaire (sector_code) WHERE status = 'ACTIVE';
CREATE UNIQUE INDEX IF NOT EXISTS ux_profile_question_scope_version ON core.profile_question (sector_code, question_code, question_version) NULLS NOT DISTINCT;
CREATE UNIQUE INDEX IF NOT EXISTS ux_profile_question_active ON core.profile_question (sector_code, question_code) NULLS NOT DISTINCT WHERE status = 'ACTIVE';
CREATE UNIQUE INDEX IF NOT EXISTS ux_sector_questionnaire_question_version ON core.sector_questionnaire_question (sector_questionnaire_id, definition_version, profile_question_id);
CREATE UNIQUE INDEX IF NOT EXISTS ux_member_questionnaire_response_version ON core.member_questionnaire_response (member_id, sector_questionnaire_id, definition_version);
CREATE UNIQUE INDEX IF NOT EXISTS ux_member_question_answer_question ON core.member_question_answer (member_questionnaire_response_id, profile_question_id);
CREATE INDEX IF NOT EXISTS ix_profile_question_sector_status_sort ON core.profile_question (sector_code, status, sort_order);
CREATE INDEX IF NOT EXISTS ix_sector_questionnaire_question_definition ON core.sector_questionnaire_question (sector_questionnaire_id, definition_version, sort_order);
CREATE INDEX IF NOT EXISTS ix_member_questionnaire_response_member_status ON core.member_questionnaire_response (member_id, status, updated_at);
CREATE INDEX IF NOT EXISTS ix_member_question_answer_response ON core.member_question_answer (member_questionnaire_response_id);

DROP FUNCTION ops.add_constraint_if_missing(name, name, name, text);

DO $audit_triggers$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.sector_questionnaire'::regclass,
        'core.profile_question'::regclass,
        'core.member_questionnaire_response'::regclass,
        'core.member_question_answer'::regclass
    ]
    LOOP
        EXECUTE format('ALTER TABLE %s ADD COLUMN IF NOT EXISTS created_by varchar(64)', target);
        EXECUTE format('ALTER TABLE %s ADD COLUMN IF NOT EXISTS updated_by varchar(64)', target);
        EXECUTE format('UPDATE %s SET created_by = COALESCE(created_by, %L), updated_by = COALESCE(updated_by, created_by, %L) WHERE created_by IS NULL OR updated_by IS NULL', target, 'legacy_unknown', 'legacy_unknown');
        EXECUTE format('ALTER TABLE %s ALTER COLUMN created_by SET DEFAULT ops.current_audit_actor_id()', target);
        EXECUTE format('ALTER TABLE %s ALTER COLUMN updated_by SET DEFAULT ops.current_audit_actor_id()', target);
        EXECUTE format('ALTER TABLE %s ALTER COLUMN created_by SET NOT NULL', target);
        EXECUTE format('ALTER TABLE %s ALTER COLUMN updated_by SET NOT NULL', target);
        EXECUTE format('DROP TRIGGER IF EXISTS set_audit_actor ON %s', target);
        EXECUTE format('CREATE TRIGGER set_audit_actor BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor()', target);
        EXECUTE format('DROP TRIGGER IF EXISTS set_row_version ON %s', target);
        EXECUTE format('CREATE TRIGGER set_row_version BEFORE UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_row_version()', target);
    END LOOP;
END;
$audit_triggers$;

-- QA and early development databases used four short sector codes before the canonical API
-- taxonomy was approved. Reconcile only the exact known aliases and fail closed if a member or
-- child sector now depends on one of them. Organization.industry_code is textual, so update it too.
DO $legacy_sector_aliases$
DECLARE
    alias record;
BEGIN
    FOR alias IN
        SELECT * FROM (VALUES
            ('GOV'::varchar(64), 'GOVERNMENT'::varchar(64), 'Government & Public Sector'::varchar(150)),
            ('HEALTH'::varchar(64), 'HEALTHCARE'::varchar(64), 'Healthcare & Life Sciences'::varchar(150)),
            ('MFG'::varchar(64), 'MANUFACTURING'::varchar(64), 'Manufacturing & Industrial'::varchar(150)),
            ('TELCO'::varchar(64), 'TELECOMMUNICATIONS'::varchar(64), 'Telecommunications'::varchar(150))
        ) AS aliases(legacy_code, canonical_code, expected_name)
    LOOP
        IF EXISTS (
            SELECT 1 FROM core.sector
            WHERE sector_code = alias.legacy_code AND name = alias.expected_name
        ) THEN
            IF EXISTS (SELECT 1 FROM core.member_sector WHERE sector_code = alias.legacy_code)
               OR EXISTS (SELECT 1 FROM core.sector WHERE parent_sector_code = alias.legacy_code)
               OR EXISTS (SELECT 1 FROM core.sector_questionnaire WHERE sector_code = alias.legacy_code)
               OR EXISTS (SELECT 1 FROM core.profile_question WHERE sector_code = alias.legacy_code) THEN
                RAISE EXCEPTION 'Legacy sector % has dependent references and cannot be automatically canonicalized.', alias.legacy_code;
            END IF;
            UPDATE core.organization
            SET industry_code = alias.canonical_code, updated_at = CURRENT_TIMESTAMP
            WHERE industry_code = alias.legacy_code;
            DELETE FROM core.sector WHERE sector_code = alias.legacy_code;
        END IF;
    END LOOP;
END;
$legacy_sector_aliases$;

-- Controlled industry taxonomy and the first published profile questionnaire definition.
-- Question option codes are stable matching features; labels are presentation text for locale en.
INSERT INTO core.sector(sector_code, parent_sector_code, name, status, sort_order) VALUES
    ('TECHNOLOGY',NULL,'Technology, Software & AI','ACTIVE',10),
    ('FINANCIAL_SERVICES',NULL,'Financial Services, Fintech & Insurance','ACTIVE',20),
    ('HEALTHCARE',NULL,'Healthcare & Life Sciences','ACTIVE',30),
    ('EDUCATION',NULL,'Education & Training','ACTIVE',40),
    ('GOVERNMENT',NULL,'Government & Public Sector','ACTIVE',50),
    ('MANUFACTURING',NULL,'Manufacturing & Industrial','ACTIVE',60),
    ('RETAIL',NULL,'Retail, Consumer Goods & E-commerce','ACTIVE',70),
    ('TELECOMMUNICATIONS',NULL,'Telecommunications','ACTIVE',80),
    ('MEDIA',NULL,'Media, Marketing & Creative','ACTIVE',90),
    ('ENERGY',NULL,'Energy, Utilities & Climate','ACTIVE',100),
    ('CONSTRUCTION',NULL,'Construction, Real Estate & Infrastructure','ACTIVE',110),
    ('LOGISTICS',NULL,'Logistics, Supply Chain & Mobility','ACTIVE',120),
    ('PROFESSIONAL_SERVICES',NULL,'Professional & Business Services','ACTIVE',130),
    ('AGRICULTURE',NULL,'Agriculture & Food','ACTIVE',140),
    ('TRAVEL',NULL,'Travel, Hospitality & Events','ACTIVE',150),
    ('NONPROFIT',NULL,'Nonprofit & Social Impact','ACTIVE',160),
    ('OTHER',NULL,'Other / Not listed','ACTIVE',999)
ON CONFLICT (sector_code) DO UPDATE SET
    name = EXCLUDED.name, status = 'ACTIVE', sort_order = EXCLUDED.sort_order, updated_at = CURRENT_TIMESTAMP;

INSERT INTO core.sector_questionnaire(questionnaire_api_id, sector_code, definition_version, status)
SELECT 'sq_' || lower(sector_code), sector_code, 1, 'ACTIVE'
FROM core.sector
WHERE sector_code IN (
    'TECHNOLOGY','FINANCIAL_SERVICES','HEALTHCARE','EDUCATION','GOVERNMENT','MANUFACTURING','RETAIL',
    'TELECOMMUNICATIONS','MEDIA','ENERGY','CONSTRUCTION','LOGISTICS','PROFESSIONAL_SERVICES',
    'AGRICULTURE','TRAVEL','NONPROFIT','OTHER'
)
ON CONFLICT (questionnaire_api_id) DO UPDATE SET status = 'ACTIVE', updated_at = CURRENT_TIMESTAMP;

WITH question_seed(question_api_id, sector_code, question_code, prompt, answer_type, is_required, sort_order, options_text) AS (VALUES
    ('q_role_v1',NULL,'ROLE','What best describes your role?','SINGLE_SELECT',true,10,'FOUNDER:Founder or business owner|EXECUTIVE:Executive or senior leader|BUSINESS_DEVELOPMENT:Sales or business development|PRODUCT:Product or programme management|TECHNOLOGY:Technology or engineering|OPERATIONS:Operations or supply chain|MARKETING:Marketing or communications|FINANCE:Finance|INVESTOR:Investor|ADVISOR:Advisor or consultant|RESEARCHER:Researcher or academic|POLICYMAKER:Government or policymaker|OTHER:Other'),
    ('q_organization_provides_v1',NULL,'ORGANIZATION_PROVIDES','What does your organization primarily provide?','MULTI_SELECT',true,20,'PRODUCTS:Physical products|SOFTWARE:Software or technology|SERVICES:Professional services|MANUFACTURING:Manufacturing|DISTRIBUTION:Distribution or logistics|FUNDING:Funding or investment|RESEARCH:Research or intellectual property|EDUCATION:Education or training|INFRASTRUCTURE:Infrastructure|PUBLIC_SERVICES:Public services|SOCIAL_SERVICES:Nonprofit or social services|OTHER:Other'),
    ('q_customer_segments_v1',NULL,'CUSTOMER_SEGMENTS','Who do you primarily serve?','MULTI_SELECT',true,30,'CONSUMERS:Consumers|STARTUPS:Startups|SMES:Small and medium businesses|ENTERPRISES:Large enterprises|GOVERNMENT:Government|NONPROFITS:Nonprofit organizations|INVESTORS:Investors|EDUCATION:Educational institutions|HEALTHCARE:Healthcare organizations|OTHER:Other'),
    ('q_offers_v1',NULL,'OFFERS','What can you help other members with?','MULTI_SELECT',true,40,'EXPERTISE:Industry expertise|INTRODUCTIONS:Business introductions|FUNDING:Investment or funding|TECHNOLOGY:Technology|DISTRIBUTION:Sales or distribution|MARKET_ACCESS:Market access|TALENT:Hiring or talent|PROCUREMENT:Procurement or suppliers|RESEARCH:Research|ADVISORY:Mentoring or advisory|POLICY:Government or policy connections|OTHER:Other'),
    ('q_needs_v1',NULL,'NEEDS','What are you currently looking for?','MULTI_SELECT',true,50,'CLIENTS:Clients or customers|SUPPLIERS:Suppliers|DISTRIBUTORS:Distributors|FUNDING:Investors or funding|INVESTMENTS:Investment opportunities|TECHNOLOGY:Technology partners|PARTNERS:Business partners|TALENT:Talent|ADVISORS:Advisors or mentors|RESEARCH:Research partners|POLICY:Government or policy connections|COFOUNDERS:Co-founders|OTHER:Other'),
    ('q_markets_v1',NULL,'MARKETS','Which markets do you operate in or want to enter?','TEXT',false,60,NULL),

    ('q_technology_product_v1','TECHNOLOGY','TECH_PRODUCT','What type of technology or product do you provide?','MULTI_SELECT',true,110,'SAAS:SaaS|AI_ML:AI / ML|CYBERSECURITY:Cybersecurity|CLOUD:Cloud|DATA:Data and analytics|HARDWARE:Hardware|MARKETPLACE:Marketplace|DEV_TOOLS:Developer tools|ENTERPRISE_SOFTWARE:Enterprise software|CONSUMER_APP:Consumer application|OTHER:Other'),
    ('q_technology_buyer_v1','TECHNOLOGY','TECH_BUYER','Who normally buys or uses your solution?','MULTI_SELECT',true,120,'CONSUMERS:Consumers|STARTUPS:Startups|SMES:SMEs|ENTERPRISES:Enterprises|GOVERNMENT:Government|DEVELOPERS:Developers|OTHER:Industry-specific organizations'),
    ('q_technology_stage_v1','TECHNOLOGY','TECH_STAGE','What stage is the product or business?','SINGLE_SELECT',true,130,'IDEA:Idea|PROTOTYPE:Prototype|LAUNCHED:Launched|EARLY_REVENUE:Early revenue|GROWTH:Growth|ESTABLISHED:Established'),

    ('q_finance_segment_v1','FINANCIAL_SERVICES','FINANCE_SEGMENT','Which financial-services segment best describes your work?','MULTI_SELECT',true,110,'BANKING:Banking|PAYMENTS:Payments|LENDING:Lending|INSURANCE:Insurance|WEALTH:Wealth management|CAPITAL_MARKETS:Capital markets|REGTECH:Regtech|FINTECH_INFRA:Fintech infrastructure|OTHER:Other'),
    ('q_finance_model_v1','FINANCIAL_SERVICES','FINANCE_MODEL','What is your operating model?','MULTI_SELECT',true,120,'REGULATED:Regulated institution|TECH_PROVIDER:Technology provider|INTERMEDIARY:Intermediary|ADVISOR:Advisor|INVESTOR:Investor|SERVICE_PROVIDER:Service provider'),
    ('q_finance_seeking_v1','FINANCIAL_SERVICES','FINANCE_SEEKING','What type of partnership are you seeking?','MULTI_SELECT',true,130,'CUSTOMERS:Customers|REGULATED_PARTNERS:Regulated partners|DISTRIBUTION:Distribution|INTEGRATION:Technology integration|FUNDING:Funding|INVESTMENTS:Investment opportunities|MARKET_ACCESS:Market access'),

    ('q_healthcare_area_v1','HEALTHCARE','HEALTHCARE_AREA','Which healthcare area best describes your work?','MULTI_SELECT',true,110,'PROVIDER:Healthcare provider|PHARMA:Pharmaceutical|BIOTECH:Biotechnology|MEDTECH:Medical devices|DIAGNOSTICS:Diagnostics|HEALTHTECH:Health technology|WELLNESS:Wellness|SERVICES:Healthcare services|OTHER:Other'),
    ('q_healthcare_value_chain_v1','HEALTHCARE','HEALTHCARE_VALUE_CHAIN','Where do you operate in the healthcare value chain?','MULTI_SELECT',true,120,'RESEARCH:Research|DEVELOPMENT:Development|MANUFACTURING:Manufacturing|CLINICAL:Clinical delivery|DISTRIBUTION:Distribution|TECHNOLOGY:Technology|CONSULTING:Consulting|INVESTMENT:Investment'),
    ('q_healthcare_seeking_v1','HEALTHCARE','HEALTHCARE_SEEKING','What type of collaboration are you seeking?','MULTI_SELECT',true,130,'RESEARCH:Research|CLINICAL:Clinical partners|PROVIDERS:Providers|DISTRIBUTORS:Distributors|INVESTORS:Investors|TECHNOLOGY:Technology partners|SUPPLIERS:Suppliers|MARKET_ACCESS:Market access'),

    ('q_education_segment_v1','EDUCATION','EDUCATION_SEGMENT','Which education segment do you serve?','MULTI_SELECT',true,110,'K12:K-12|HIGHER_ED:Higher education|VOCATIONAL:Vocational training|CORPORATE:Corporate learning|CERTIFICATION:Professional certification|EDTECH:Edtech|OTHER:Other'),
    ('q_education_delivery_v1','EDUCATION','EDUCATION_DELIVERY','How is the education or training delivered?','MULTI_SELECT',true,120,'ONLINE:Online|IN_PERSON:In person|HYBRID:Hybrid|LICENSING:Institutional licensing|EMPLOYER:Employer-sponsored'),
    ('q_education_seeking_v1','EDUCATION','EDUCATION_SEEKING','What type of partner are you looking for?','MULTI_SELECT',true,130,'INSTITUTIONS:Educational institutions|EMPLOYERS:Employers|TRAINERS:Trainers|CONTENT:Content providers|TECHNOLOGY:Technology providers|FUNDERS:Funders|GOVERNMENT:Government'),

    ('q_government_area_v1','GOVERNMENT','GOVERNMENT_AREA','Which public-service or policy areas are relevant to your work?','MULTI_SELECT',true,110,'ECONOMIC_DEVELOPMENT:Economic development|HEALTHCARE:Healthcare|EDUCATION:Education|INFRASTRUCTURE:Infrastructure|DIGITAL_GOVERNMENT:Digital government|SUSTAINABILITY:Sustainability|PUBLIC_SAFETY:Public safety|INVESTMENT_PROMOTION:Investment promotion|OTHER:Other'),
    ('q_government_role_v1','GOVERNMENT','GOVERNMENT_ROLE','What best describes your current public-sector role?','MULTI_SELECT',true,120,'POLICY:Policymaking|SERVICE_DELIVERY:Service delivery|PROGRAMME:Programme management|PROCUREMENT:Procurement|REGULATION:Regulation|ECOSYSTEM:Ecosystem development|ADVISORY:Advisory'),
    ('q_government_seeking_v1','GOVERNMENT','GOVERNMENT_SEEKING','What external support or collaboration is relevant?','MULTI_SELECT',true,130,'TECHNOLOGY:Technology|SUPPLIERS:Suppliers|RESEARCH:Research|INVESTMENT:Investment|EXPERTISE:Industry expertise|IMPLEMENTATION:Implementation partners|PPP:Public-private partnerships'),

    ('q_manufacturing_product_v1','MANUFACTURING','MANUFACTURING_PRODUCT','What do you manufacture or support?','MULTI_SELECT',true,110,'CONSUMER_GOODS:Consumer goods|INDUSTRIAL_EQUIPMENT:Industrial equipment|ELECTRONICS:Electronics|AUTOMOTIVE:Automotive|CHEMICALS:Chemicals|PHARMA:Pharmaceuticals|MATERIALS:Materials|PACKAGING:Packaging|OTHER:Other'),
    ('q_manufacturing_capability_v1','MANUFACTURING','MANUFACTURING_CAPABILITY','Which capabilities do you provide?','MULTI_SELECT',true,120,'DESIGN:Product design|COMPONENTS:Component manufacturing|ASSEMBLY:Assembly|CONTRACT:Contract manufacturing|TESTING:Quality testing|AUTOMATION:Automation|MAINTENANCE:Maintenance|DISTRIBUTION:Distribution'),
    ('q_manufacturing_seeking_v1','MANUFACTURING','MANUFACTURING_SEEKING','What are you currently seeking?','MULTI_SELECT',true,130,'BUYERS:Buyers|SUPPLIERS:Suppliers|CONTRACT_MANUFACTURERS:Contract manufacturers|AUTOMATION:Automation|FINANCING:Financing|TECHNOLOGY:Technology|DISTRIBUTORS:Distributors|EXPANSION:Market expansion'),

    ('q_retail_category_v1','RETAIL','RETAIL_CATEGORY','Which product categories are relevant?','MULTI_SELECT',true,110,'FOOD_BEVERAGE:Food and beverage|FASHION:Fashion|BEAUTY:Beauty|ELECTRONICS:Electronics|HOME:Home|HEALTH:Health|LUXURY:Luxury|GENERAL:General merchandise|OTHER:Other'),
    ('q_retail_channel_v1','RETAIL','RETAIL_CHANNEL','Which sales channels do you use?','MULTI_SELECT',true,120,'PHYSICAL:Physical retail|OWN_ECOMMERCE:Own e-commerce|MARKETPLACES:Marketplaces|WHOLESALE:Wholesale|DISTRIBUTORS:Distributors|SOCIAL:Social commerce'),
    ('q_retail_seeking_v1','RETAIL','RETAIL_SEEKING','What type of partner are you seeking?','MULTI_SELECT',true,130,'BRANDS:Brands|RETAILERS:Retailers|DISTRIBUTORS:Distributors|MARKETPLACES:Marketplaces|LOGISTICS:Logistics|MARKETING:Marketing|TECHNOLOGY:Technology|INVESTORS:Investors'),

    ('q_telecom_area_v1','TELECOMMUNICATIONS','TELECOM_AREA','Which telecommunications area best describes your work?','MULTI_SELECT',true,110,'OPERATOR:Network operator|INFRASTRUCTURE:Infrastructure|CONNECTIVITY:Connectivity|ENTERPRISE:Enterprise solutions|DEVICES:Devices|IOT:IoT|SOFTWARE:Telecom software|OTHER:Other'),
    ('q_telecom_customer_v1','TELECOMMUNICATIONS','TELECOM_CUSTOMER','Which customer segments do you serve?','MULTI_SELECT',true,120,'CONSUMERS:Consumers|SMES:SMEs|ENTERPRISES:Enterprises|GOVERNMENT:Government|OPERATORS:Operators|TECH_PROVIDERS:Technology providers'),
    ('q_telecom_seeking_v1','TELECOMMUNICATIONS','TELECOM_SEEKING','What type of partnership is relevant?','MULTI_SELECT',true,130,'INFRASTRUCTURE:Infrastructure|TECHNOLOGY:Technology|CUSTOMERS:Enterprise customers|DISTRIBUTION:Distribution|INTEGRATION:Integration|INVESTMENT:Investment|GOVERNMENT:Government relationships'),

    ('q_media_capability_v1','MEDIA','MEDIA_CAPABILITY','Which capabilities do you provide?','MULTI_SELECT',true,110,'ADVERTISING:Advertising|BRANDING:Branding|PR:Public relations|CONTENT:Content creation|PUBLISHING:Publishing|PRODUCTION:Film or video production|EVENTS:Events|INFLUENCER:Influencer marketing|OTHER:Other'),
    ('q_media_platform_v1','MEDIA','MEDIA_PLATFORM','Which audiences or platforms are most relevant?','MULTI_SELECT',true,120,'CONSUMER:Consumer|B2B:B2B|TELEVISION:Television|PRINT:Print|DIGITAL:Digital|SOCIAL:Social media|STREAMING:Streaming|LIVE:Live events'),
    ('q_media_seeking_v1','MEDIA','MEDIA_SEEKING','What type of collaboration are you seeking?','MULTI_SELECT',true,130,'CLIENTS:Clients|SPONSORS:Sponsors|CREATORS:Creators|DISTRIBUTION:Distribution|PRODUCTION:Production partners|TECHNOLOGY:Technology|INVESTMENT:Investment'),

    ('q_energy_area_v1','ENERGY','ENERGY_AREA','Which area best describes your work?','MULTI_SELECT',true,110,'RENEWABLE:Renewable energy|CONVENTIONAL:Conventional energy|GRID:Grid|STORAGE:Energy storage|WATER:Water|WASTE:Waste|CARBON:Carbon management|CLIMATE_TECH:Climate technology|OTHER:Other'),
    ('q_energy_stage_v1','ENERGY','ENERGY_STAGE','What project stage do you support?','MULTI_SELECT',true,120,'RESEARCH:Research|DEVELOPMENT:Development|FINANCING:Financing|CONSTRUCTION:Construction|OPERATIONS:Operations|TECHNOLOGY:Technology|ADVISORY:Advisory'),
    ('q_energy_seeking_v1','ENERGY','ENERGY_SEEKING','What are you seeking?','MULTI_SELECT',true,130,'CAPITAL:Project capital|SITES:Sites|CUSTOMERS:Customers|TECHNOLOGY:Technology|SUPPLIERS:Suppliers|IMPLEMENTATION:Implementation partners|GOVERNMENT:Government relationships'),

    ('q_construction_asset_v1','CONSTRUCTION','CONSTRUCTION_ASSET','Which asset classes are relevant?','MULTI_SELECT',true,110,'RESIDENTIAL:Residential|COMMERCIAL:Commercial|INDUSTRIAL:Industrial|HOSPITALITY:Hospitality|MIXED_USE:Mixed-use|PUBLIC_INFRA:Public infrastructure'),
    ('q_construction_role_v1','CONSTRUCTION','CONSTRUCTION_ROLE','What is your role in the project lifecycle?','MULTI_SELECT',true,120,'DEVELOPMENT:Development|INVESTMENT:Investment|DESIGN:Design|CONSTRUCTION:Construction|SUPPLY:Supply|OPERATIONS:Operations|TECHNOLOGY:Technology|ADVISORY:Advisory'),
    ('q_construction_seeking_v1','CONSTRUCTION','CONSTRUCTION_SEEKING','What are you seeking?','MULTI_SELECT',true,130,'PROJECTS:Projects|CAPITAL:Capital|CONTRACTORS:Contractors|SUPPLIERS:Suppliers|TECHNOLOGY:Technology|TENANTS:Tenants|BUYERS:Buyers|GOVERNMENT:Government relationships'),

    ('q_logistics_service_v1','LOGISTICS','LOGISTICS_SERVICE','Which logistics or mobility services do you provide?','MULTI_SELECT',true,110,'FREIGHT:Freight|WAREHOUSING:Warehousing|LAST_MILE:Last-mile delivery|COLD_CHAIN:Cold chain|CUSTOMS:Customs|FLEET:Fleet services|MOBILITY:Mobility|SOFTWARE:Supply-chain software'),
    ('q_logistics_mode_v1','LOGISTICS','LOGISTICS_MODE','Which transport modes do you support?','MULTI_SELECT',true,120,'ROAD:Road|AIR:Air|SEA:Sea|RAIL:Rail|MULTIMODAL:Multimodal'),
    ('q_logistics_seeking_v1','LOGISTICS','LOGISTICS_SEEKING','What are you currently seeking?','MULTI_SELECT',true,130,'SHIPPERS:Shippers|CARRIERS:Carriers|WAREHOUSE:Warehouse capacity|TECHNOLOGY:Technology|INFRASTRUCTURE:Infrastructure|FINANCING:Financing|EXPANSION:Market expansion'),

    ('q_professional_discipline_v1','PROFESSIONAL_SERVICES','PROFESSIONAL_DISCIPLINE','Which professional discipline best describes your work?','MULTI_SELECT',true,110,'CONSULTING:Consulting|LEGAL:Legal|ACCOUNTING:Accounting|RECRUITMENT:Recruitment|HR:HR|DESIGN:Design|OUTSOURCING:Outsourced operations|COMPLIANCE:Compliance|OTHER:Other'),
    ('q_professional_client_v1','PROFESSIONAL_SERVICES','PROFESSIONAL_CLIENT','Which types of clients do you primarily serve?','MULTI_SELECT',true,120,'STARTUPS:Startups|SMES:SMEs|ENTERPRISES:Enterprises|GOVERNMENT:Government|NONPROFITS:Nonprofits|INDIVIDUALS:Individuals'),
    ('q_professional_seeking_v1','PROFESSIONAL_SERVICES','PROFESSIONAL_SEEKING','What type of opportunities are relevant?','MULTI_SELECT',true,130,'CLIENTS:Clients|REFERRALS:Referral partners|DELIVERY:Delivery partners|EXPERTISE:Specialist expertise|GEOGRAPHY:Geographic coverage|PARTNERSHIPS:Strategic partnerships'),

    ('q_agriculture_value_chain_v1','AGRICULTURE','AGRICULTURE_VALUE_CHAIN','Where do you operate in the value chain?','MULTI_SELECT',true,110,'FARMING:Farming|INPUTS:Inputs|PROCESSING:Processing|INGREDIENTS:Ingredients|MANUFACTURING:Food manufacturing|DISTRIBUTION:Distribution|BRANDS:Food brands|FOOD_SERVICE:Food service|AGTECH:Agtech'),
    ('q_agriculture_category_v1','AGRICULTURE','AGRICULTURE_CATEGORY','Which product categories are relevant?','TEXT',true,120,NULL),
    ('q_agriculture_seeking_v1','AGRICULTURE','AGRICULTURE_SEEKING','What are you currently seeking?','MULTI_SELECT',true,130,'BUYERS:Buyers|SUPPLIERS:Suppliers|TECHNOLOGY:Technology|FINANCING:Financing|PROCESSING:Processing capacity|DISTRIBUTORS:Distributors|CERTIFICATION:Certification support|MARKET_ACCESS:Market access'),

    ('q_travel_segment_v1','TRAVEL','TRAVEL_SEGMENT','Which segment best describes your work?','MULTI_SELECT',true,110,'ACCOMMODATION:Accommodation|TOURISM:Tourism|TRAVEL_SERVICES:Travel services|TRAVEL_TECH:Travel technology|VENUES:Venues|EVENTS:Corporate events|DESTINATION:Destination services'),
    ('q_travel_customer_v1','TRAVEL','TRAVEL_CUSTOMER','Which customer groups do you serve?','MULTI_SELECT',true,120,'LEISURE:Leisure travellers|BUSINESS:Business travellers|GROUPS:Groups|ENTERPRISES:Enterprises|ORGANIZERS:Event organizers|GOVERNMENT:Government'),
    ('q_travel_seeking_v1','TRAVEL','TRAVEL_SEEKING','What type of partnership are you seeking?','MULTI_SELECT',true,130,'DISTRIBUTION:Distribution|CORPORATE_CLIENTS:Corporate clients|SUPPLIERS:Suppliers|VENUES:Venues|SPONSORS:Sponsors|TECHNOLOGY:Technology|DESTINATIONS:Destination partners'),

    ('q_nonprofit_cause_v1','NONPROFIT','NONPROFIT_CAUSE','Which cause areas are relevant?','MULTI_SELECT',true,110,'EDUCATION:Education|HEALTH:Health|ENVIRONMENT:Environment|POVERTY:Poverty reduction|YOUTH:Youth|INCLUSION:Inclusion|HUMANITARIAN:Humanitarian support|COMMUNITY:Community development'),
    ('q_nonprofit_model_v1','NONPROFIT','NONPROFIT_MODEL','What is your operating model?','MULTI_SELECT',true,120,'DIRECT_SERVICE:Direct service|ADVOCACY:Advocacy|GRANTMAKING:Grantmaking|RESEARCH:Research|CAPACITY:Capacity building|SOCIAL_ENTERPRISE:Social enterprise'),
    ('q_nonprofit_seeking_v1','NONPROFIT','NONPROFIT_SEEKING','What type of support are you seeking?','MULTI_SELECT',true,130,'FUNDING:Funding|VOLUNTEERS:Volunteers|CORPORATE:Corporate partners|GOVERNMENT:Government relationships|TECHNOLOGY:Technology|EXPERTISE:Expertise|DELIVERY:Delivery partners'),

    ('q_other_industry_v1','OTHER','OTHER_INDUSTRY','How would you describe your industry or field?','TEXT',true,110,NULL),
    ('q_other_work_v1','OTHER','OTHER_WORK','What does your organization do?','TEXT',true,120,NULL),
    ('q_other_counterpart_v1','OTHER','OTHER_COUNTERPART','What type of people or organizations would be useful to meet?','TEXT',true,130,NULL)
)
INSERT INTO core.profile_question(
    question_api_id, sector_code, question_code, question_version, prompt, answer_type,
    is_required, sort_order, configuration_json, status
)
SELECT question_api_id, sector_code, question_code, 1, prompt, answer_type, is_required, sort_order,
       CASE
           WHEN options_text IS NULL THEN jsonb_build_object('max_length', 1000)
           ELSE jsonb_build_object(
               'options', (
                   SELECT jsonb_agg(
                       jsonb_build_object('code', split_part(option_value, ':', 1), 'label', split_part(option_value, ':', 2))
                       ORDER BY option_order
                   )
                   FROM unnest(string_to_array(options_text, '|')) WITH ORDINALITY AS option_row(option_value, option_order)
               ),
               'min_selections', 1,
               'max_selections', CASE WHEN answer_type = 'SINGLE_SELECT' THEN 1 WHEN sort_order < 100 THEN 8 ELSE 5 END
           )
       END,
       'ACTIVE'
FROM question_seed
ON CONFLICT (question_api_id) DO NOTHING;

INSERT INTO core.sector_questionnaire_question(
    sector_questionnaire_id, definition_version, profile_question_id, is_required, sort_order
)
SELECT sq.sector_questionnaire_id, sq.definition_version, q.profile_question_id, q.is_required, q.sort_order
FROM core.sector_questionnaire sq
JOIN core.profile_question q ON q.status = 'ACTIVE' AND (q.sector_code IS NULL OR q.sector_code = sq.sector_code)
WHERE sq.status = 'ACTIVE'
ON CONFLICT (sector_questionnaire_id, definition_version, profile_question_id) DO NOTHING;

-- Conservative legacy backfill: only exact controlled codes are migrated. Ambiguous role_category
-- values remain untouched for product review instead of being silently reclassified.
INSERT INTO core.member_sector(member_id, sector_code, is_primary)
SELECT p.member_id, s.sector_code, true
FROM core.member_profile p
JOIN core.sector s ON s.sector_code = upper(btrim(p.role_category)) AND s.status = 'ACTIVE'
WHERE p.role_category IS NOT NULL
  AND s.sector_code <> 'OTHER'
  AND NOT EXISTS (SELECT 1 FROM core.member_sector ms WHERE ms.member_id = p.member_id AND ms.is_primary)
ON CONFLICT (member_id, sector_code) DO NOTHING;

REVOKE INSERT, UPDATE, DELETE ON
    core.sector, core.sector_questionnaire, core.profile_question, core.sector_questionnaire_question
FROM olga_dml_writer;
GRANT SELECT ON
    core.sector, core.sector_questionnaire, core.profile_question, core.sector_questionnaire_question
TO olga_dml_writer;
GRANT SELECT, INSERT, UPDATE, DELETE ON
    core.member_questionnaire_response, core.member_question_answer
TO olga_dml_writer;
GRANT SELECT ON
    core.sector_questionnaire, core.profile_question, core.sector_questionnaire_question,
    core.member_questionnaire_response, core.member_question_answer
TO olga_reader;
REVOKE ALL PRIVILEGES ON
    core.sector_questionnaire, core.profile_question, core.sector_questionnaire_question,
    core.member_questionnaire_response, core.member_question_answer
FROM olga_nlp_worker;
DO $questionnaire_sequence_privileges$
DECLARE
    sequence_name text;
    runtime_writable boolean;
BEGIN
    FOR sequence_name, runtime_writable IN
        SELECT * FROM (VALUES
            (pg_get_serial_sequence('core.sector_questionnaire', 'sector_questionnaire_id'), false),
            (pg_get_serial_sequence('core.profile_question', 'profile_question_id'), false),
            (pg_get_serial_sequence('core.sector_questionnaire_question', 'sector_questionnaire_question_id'), false),
            (pg_get_serial_sequence('core.member_questionnaire_response', 'member_questionnaire_response_id'), true),
            (pg_get_serial_sequence('core.member_question_answer', 'member_question_answer_id'), true)
        ) AS sequences(name, writable)
    LOOP
        IF sequence_name IS NULL THEN
            RAISE EXCEPTION 'Questionnaire identity sequence could not be resolved.';
        END IF;
        IF runtime_writable THEN
            EXECUTE format('GRANT USAGE, SELECT, UPDATE ON SEQUENCE %s TO olga_dml_writer', sequence_name);
        ELSE
            EXECUTE format('REVOKE ALL PRIVILEGES ON SEQUENCE %s FROM olga_dml_writer', sequence_name);
        END IF;
        EXECUTE format('GRANT SELECT ON SEQUENCE %s TO olga_reader', sequence_name);
        EXECUTE format('REVOKE ALL PRIVILEGES ON SEQUENCE %s FROM olga_nlp_worker', sequence_name);
    END LOOP;
END;
$questionnaire_sequence_privileges$;

DO $verify$
DECLARE
    target regclass;
BEGIN
    IF (SELECT count(*) FROM core.sector_questionnaire WHERE status = 'ACTIVE') <> 17
       OR (SELECT count(*) FROM core.profile_question WHERE sector_code IS NULL AND status = 'ACTIVE') <> 6
       OR NOT EXISTS (SELECT 1 FROM core.sector WHERE sector_code = 'OTHER' AND status = 'ACTIVE')
       OR EXISTS (
            SELECT 1 FROM core.sector_questionnaire sq
            WHERE sq.status = 'ACTIVE'
              AND NOT EXISTS (
                  SELECT 1 FROM core.sector_questionnaire_question sqq
                  WHERE sqq.sector_questionnaire_id = sq.sector_questionnaire_id
                    AND sqq.definition_version = sq.definition_version
              )
       ) THEN
        RAISE EXCEPTION 'Industry questionnaire reference data is missing or inconsistent.';
    END IF;
    IF NOT has_table_privilege('olga_dml_writer', 'core.sector_questionnaire', 'SELECT')
       OR NOT has_table_privilege('olga_dml_writer', 'core.profile_question', 'SELECT')
       OR NOT has_table_privilege('olga_dml_writer', 'core.sector_questionnaire_question', 'SELECT')
       OR has_table_privilege('olga_dml_writer', 'core.sector_questionnaire', 'UPDATE')
       OR has_table_privilege('olga_dml_writer', 'core.profile_question', 'UPDATE')
       OR has_table_privilege('olga_dml_writer', 'core.sector_questionnaire_question', 'INSERT') THEN
        RAISE EXCEPTION 'Questionnaire-definition privileges exceed the approved runtime boundary.';
    END IF;
    FOREACH target IN ARRAY ARRAY[
        'core.sector_questionnaire'::regclass,
        'core.profile_question'::regclass,
        'core.member_questionnaire_response'::regclass,
        'core.member_question_answer'::regclass
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = target AND tgname = 'set_row_version' AND tgenabled <> 'D'
        ) THEN
            RAISE EXCEPTION 'Required row-version trigger is missing for %.', target;
        END IF;
    END LOOP;
END;
$verify$;

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=2.8';
RESET ROLE;
COMMIT;

-- ======================== migrations\007_v2_8_to_v2_9_social_capital_index.sql ========================
/*
OLGA Connect v2.8 -> v2.9: ventures, imported-contact vault, invitation consent,
and the intent-gated Social Capital Index.

Run as the migration identity against an existing v2.8 development database. The
script is transactional, takes the shared migration lock, is rerunnable at v2.9,
and does not delete member data. The SCI scoring configuration is installed as
DRAFT and must not be activated until calibration is reviewed.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.8', 'OLGA.SchemaVersion=2.9') THEN
        RAISE EXCEPTION 'SCI migration requires schema version 2.8 or 2.9; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

/*
OLGA Connect Social Capital Index database extension.

This module is included by the current full setup and embedded verbatim in the
v2.8 -> v2.9 migration. It intentionally reuses the existing Core, Social, NLP,
outbox, audit, and worker boundaries; it does not introduce a new service or an
approximate vector index.
*/

CREATE OR REPLACE FUNCTION ops.add_constraint_if_missing(
    p_schema name, p_table name, p_constraint name, p_definition text
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = p_schema AND t.relname = p_table AND c.conname = p_constraint
    ) THEN
        EXECUTE format('ALTER TABLE %I.%I ADD CONSTRAINT %I %s', p_schema, p_table, p_constraint, p_definition);
    END IF;
END;
$function$;

-- A venture is a member-owned business context. It is deliberately distinct from
-- core.organization, which remains the canonical professional organization record.
CREATE TABLE IF NOT EXISTS core.venture (
    venture_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    venture_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    organization_id varchar(64) NULL,
    name varchar(250) NOT NULL,
    industry_code varchar(64) NULL,
    stage_code varchar(32) NULL,
    revenue_band_code varchar(32) NULL,
    team_size_band_code varchar(32) NULL,
    status varchar(20) NOT NULL DEFAULT 'ACTIVE',
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_venture PRIMARY KEY (venture_pk),
    CONSTRAINT ux_venture_id UNIQUE (venture_id)
);

CREATE TABLE IF NOT EXISTS core.venture_geography (
    venture_pk bigint NOT NULL,
    geography_code varchar(64) NOT NULL,
    is_primary boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_venture_geography PRIMARY KEY (venture_pk, geography_code)
);

CREATE TABLE IF NOT EXISTS core.venture_qualification (
    venture_qualification_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    qualification_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    qualification_code varchar(64) NOT NULL,
    comparison_operator varchar(16) NOT NULL,
    required_value_json jsonb NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_venture_qualification PRIMARY KEY (venture_qualification_pk),
    CONSTRAINT ux_venture_qualification_id UNIQUE (qualification_id)
);

-- One versioned structured intent set groups the WANT and OFFER nlp_intent rows
-- for a venture. Event-specific intents continue to use the existing context flow.
CREATE TABLE IF NOT EXISTS nlp.venture_intent_set (
    venture_intent_set_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    intent_set_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    intent_version int NOT NULL,
    raw_text varchar(4000) NOT NULL,
    structured_intent_json jsonb NOT NULL,
    valid_until timestamptz NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'PROCESSING',
    supersedes_intent_set_pk bigint NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_venture_intent_set PRIMARY KEY (venture_intent_set_pk),
    CONSTRAINT ux_venture_intent_set_id UNIQUE (intent_set_id)
);

ALTER TABLE nlp.nlp_intent
    ADD COLUMN IF NOT EXISTS venture_intent_set_pk bigint NULL;

-- Owner-scoped imported-contact vault. No raw non-member identifier is persisted.
CREATE TABLE IF NOT EXISTS social.contact_record (
    contact_record_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    contact_record_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    label_ciphertext bytea NOT NULL,
    source_type varchar(24) NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    first_imported_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    last_refreshed_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_contact_record PRIMARY KEY (contact_record_pk),
    CONSTRAINT ux_contact_record_id UNIQUE (contact_record_id),
    CONSTRAINT ux_contact_record_owner_pair UNIQUE (contact_record_pk, owner_member_id)
);

CREATE TABLE IF NOT EXISTS social.contact_identifier (
    contact_identifier_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    contact_record_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    identifier_type varchar(16) NOT NULL,
    identifier_hash char(64) NOT NULL,
    hash_key_version varchar(32) NOT NULL,
    source_type varchar(24) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_contact_identifier PRIMARY KEY (contact_identifier_pk)
);

-- The link holds import/join/consent lifecycle. SCI placement remains per venture
-- in nlp.sci_link_score so one contact can be in one SCI and outside another.
CREATE TABLE IF NOT EXISTS social.contact_link (
    contact_link_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    link_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_record_pk bigint NOT NULL,
    contact_member_id varchar(64) NULL,
    connection_id varchar(64) NULL,
    origin_type varchar(16) NOT NULL DEFAULT 'IMPORT',
    lifecycle_state varchar(20) NOT NULL DEFAULT 'IMPORTED',
    consent_at timestamptz NULL,
    joined_at timestamptz NULL,
    pinned_at timestamptz NULL,
    hidden_at timestamptz NULL,
    last_transition_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_contact_link PRIMARY KEY (contact_link_pk),
    CONSTRAINT ux_contact_link_id UNIQUE (link_id),
    CONSTRAINT ux_contact_link_owner_pair UNIQUE (contact_link_pk, owner_member_id),
    CONSTRAINT ux_contact_link_record UNIQUE (contact_record_pk)
);

CREATE TABLE IF NOT EXISTS social.invite_batch (
    invite_batch_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    batch_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    venture_pk bigint NULL,
    status varchar(16) NOT NULL DEFAULT 'DRAFT',
    approved_at timestamptz NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_invite_batch PRIMARY KEY (invite_batch_pk),
    CONSTRAINT ux_invite_batch_id UNIQUE (batch_id),
    CONSTRAINT ux_invite_batch_owner_pair UNIQUE (invite_batch_pk, owner_member_id)
);

CREATE TABLE IF NOT EXISTS social.invitation (
    invitation_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    invitation_id varchar(64) NOT NULL,
    invite_batch_pk bigint NOT NULL,
    contact_link_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    batch_position smallint NOT NULL,
    token_hash char(64) NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'APPROVED',
    first_opened_at timestamptz NULL,
    accepted_at timestamptz NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_invitation PRIMARY KEY (invitation_pk),
    CONSTRAINT ux_invitation_id UNIQUE (invitation_id),
    CONSTRAINT ux_invitation_token_hash UNIQUE (token_hash),
    CONSTRAINT ux_invitation_batch_position UNIQUE (invite_batch_pk, batch_position),
    CONSTRAINT ux_invitation_batch_link UNIQUE (invite_batch_pk, contact_link_pk)
);

-- A confirmed encounter requires one evidence row from each member in the accepted
-- Commit/connection request. Revocation preserves the evidence trail.
CREATE TABLE IF NOT EXISTS social.meeting_confirmation (
    meeting_confirmation_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    confirmation_id varchar(64) NOT NULL,
    connection_request_id varchar(64) NOT NULL,
    confirmer_member_id varchar(64) NOT NULL,
    idempotency_key varchar(128) NOT NULL,
    confirmed_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    revoked_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_meeting_confirmation PRIMARY KEY (meeting_confirmation_pk),
    CONSTRAINT ux_meeting_confirmation_id UNIQUE (confirmation_id),
    CONSTRAINT ux_meeting_confirmation_member UNIQUE (connection_request_id, confirmer_member_id),
    CONSTRAINT ux_meeting_confirmation_idempotency UNIQUE (confirmer_member_id, idempotency_key)
);

CREATE TABLE IF NOT EXISTS social.contact_link_event (
    contact_link_event_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    link_event_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    venture_pk bigint NULL,
    event_type varchar(32) NOT NULL,
    from_state varchar(20) NULL,
    to_state varchar(20) NULL,
    from_score numeric(5,2) NULL,
    to_score numeric(5,2) NULL,
    from_role varchar(32) NULL,
    to_role varchar(32) NULL,
    details_json jsonb NULL,
    occurred_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_contact_link_event PRIMARY KEY (contact_link_event_pk),
    CONSTRAINT ux_contact_link_event_id UNIQUE (link_event_id)
);

CREATE TABLE IF NOT EXISTS nlp.sci_scoring_config (
    sci_scoring_config_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    scoring_config_id varchar(64) NOT NULL,
    region_code varchar(16) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    semantic_weight numeric(6,5) NOT NULL DEFAULT 0.55,
    taxonomy_weight numeric(6,5) NOT NULL DEFAULT 0.30,
    recency_weight numeric(6,5) NOT NULL DEFAULT 0.15,
    geography_mismatch_multiplier numeric(6,5) NOT NULL DEFAULT 0.60,
    qualification_score_cap numeric(5,2) NOT NULL DEFAULT 9,
    entry_threshold numeric(5,2) NOT NULL DEFAULT 10,
    exit_threshold numeric(5,2) NOT NULL DEFAULT 7,
    exit_consecutive_count smallint NOT NULL DEFAULT 2,
    status varchar(16) NOT NULL DEFAULT 'DRAFT',
    effective_from timestamptz NULL,
    effective_to timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_scoring_config PRIMARY KEY (sci_scoring_config_pk),
    CONSTRAINT ux_sci_scoring_config_id UNIQUE (scoring_config_id)
);

CREATE TABLE IF NOT EXISTS nlp.sci_calibration (
    sci_calibration_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    calibration_id varchar(64) NOT NULL,
    sci_scoring_config_pk bigint NOT NULL,
    calibration_method varchar(20) NOT NULL,
    f50 numeric(8,7) NULL,
    f99 numeric(8,7) NULL,
    model_payload_json jsonb NULL,
    sample_count int NOT NULL DEFAULT 0,
    status varchar(16) NOT NULL DEFAULT 'DRAFT',
    effective_from timestamptz NULL,
    effective_to timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_calibration PRIMARY KEY (sci_calibration_pk),
    CONSTRAINT ux_sci_calibration_id UNIQUE (calibration_id)
);

CREATE TABLE IF NOT EXISTS nlp.sci_scoring_job (
    sci_scoring_job_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    job_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    trigger_member_id varchar(64) NULL,
    trigger_type varchar(32) NOT NULL,
    dedupe_key varchar(256) NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'PENDING',
    after_link_pk bigint NOT NULL DEFAULT 0,
    processed_count int NOT NULL DEFAULT 0,
    attempt_count int NOT NULL DEFAULT 0,
    available_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    locked_until timestamptz NULL,
    error_code varchar(64) NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_scoring_job PRIMARY KEY (sci_scoring_job_pk),
    CONSTRAINT ux_sci_scoring_job_id UNIQUE (job_id),
    CONSTRAINT ux_sci_scoring_job_dedupe UNIQUE (dedupe_key)
);

CREATE TABLE IF NOT EXISTS nlp.sci_link_score (
    sci_link_score_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    score_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    venture_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_venture_pk bigint NULL,
    owner_intent_set_pk bigint NOT NULL,
    contact_intent_set_pk bigint NULL,
    sci_scoring_config_pk bigint NOT NULL,
    raw_fit numeric(8,7) NOT NULL,
    calibrated_score numeric(5,2) NOT NULL,
    relationship_role varchar(32) NOT NULL,
    competitor_overlay boolean NOT NULL DEFAULT false,
    qualification_met boolean NOT NULL DEFAULT true,
    placement_state varchar(20) NOT NULL,
    below_exit_count smallint NOT NULL DEFAULT 0,
    is_stale boolean NOT NULL DEFAULT false,
    model_version varchar(128) NOT NULL,
    preprocessing_version varchar(128) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    scored_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_link_score PRIMARY KEY (sci_link_score_pk),
    CONSTRAINT ux_sci_link_score_id UNIQUE (score_id),
    CONSTRAINT ux_sci_link_score_link_venture UNIQUE (contact_link_pk, venture_pk)
);

CREATE TABLE IF NOT EXISTS social.sci_rollup (
    sci_rollup_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    rollup_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    industry_code varchar(64) NOT NULL,
    contact_count int NOT NULL DEFAULT 0,
    emerging_count int NOT NULL DEFAULT 0,
    relevant_count int NOT NULL DEFAULT 0,
    strong_count int NOT NULL DEFAULT 0,
    exact_count int NOT NULL DEFAULT 0,
    refreshed_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_rollup PRIMARY KEY (sci_rollup_pk),
    CONSTRAINT ux_sci_rollup_id UNIQUE (rollup_id),
    CONSTRAINT ux_sci_rollup_scope UNIQUE (owner_member_id, venture_pk, industry_code)
);

-- Referential integrity, controlled values, and business invariants.
SELECT ops.add_constraint_if_missing('core', 'venture', 'fk_venture_owner_member',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture', 'fk_venture_organization',
    $constraint$FOREIGN KEY (organization_id) REFERENCES core.organization (organization_id)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture', 'fk_venture_industry',
    $constraint$FOREIGN KEY (industry_code) REFERENCES core.sector (sector_code)$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture', 'ck_venture_status',
    $constraint$CHECK (status IN ('ACTIVE','INACTIVE','ARCHIVED'))$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture', 'ck_venture_name',
    $constraint$CHECK (btrim(name) <> '')$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_owner_key ON core.venture (venture_pk, owner_member_id);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_owner_active_name
    ON core.venture (owner_member_id, lower(name)) WHERE status = 'ACTIVE';

SELECT ops.add_constraint_if_missing('core', 'venture_geography', 'fk_venture_geography_venture',
    $constraint$FOREIGN KEY (venture_pk) REFERENCES core.venture (venture_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture_qualification', 'fk_venture_qualification_venture',
    $constraint$FOREIGN KEY (venture_pk) REFERENCES core.venture (venture_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture_qualification', 'ck_venture_qualification_operator',
    $constraint$CHECK (comparison_operator IN ('EQ','NE','GT','GTE','LT','LTE','IN','CONTAINS'))$constraint$);
SELECT ops.add_constraint_if_missing('core', 'venture_qualification', 'ck_venture_qualification_status',
    $constraint$CHECK (status IN ('ACTIVE','INACTIVE'))$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_qualification_active_code
    ON core.venture_qualification (venture_pk, qualification_code) WHERE status = 'ACTIVE';

SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'fk_venture_intent_set_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'fk_venture_intent_set_supersedes',
    $constraint$FOREIGN KEY (supersedes_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'ck_venture_intent_set_version',
    $constraint$CHECK (intent_version > 0)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'ck_venture_intent_set_status',
    $constraint$CHECK (status IN ('DRAFT','PROCESSING','ACTIVE','SUPERSEDED','FAILED','EXPIRED'))$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'ck_venture_intent_set_expiry',
    $constraint$CHECK (valid_until > created_at)$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_intent_set_version
    ON nlp.venture_intent_set (venture_pk, intent_version);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_intent_set_active
    ON nlp.venture_intent_set (venture_pk) WHERE status = 'ACTIVE';
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_intent_set_owner_key
    ON nlp.venture_intent_set (venture_intent_set_pk, owner_member_id);
SELECT ops.add_constraint_if_missing('nlp', 'nlp_intent', 'fk_nlp_intent_venture_intent_set',
    $constraint$FOREIGN KEY (venture_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_nlp_intent_venture_component
    ON nlp.nlp_intent (venture_intent_set_pk, intent_type) WHERE venture_intent_set_pk IS NOT NULL;

SELECT ops.add_constraint_if_missing('social', 'contact_record', 'fk_contact_record_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_record', 'ck_contact_record_source',
    $constraint$CHECK (source_type IN ('PHONE','GOOGLE','LINKEDIN','MANUAL'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_record', 'ck_contact_record_status',
    $constraint$CHECK (status IN ('ACTIVE','EXPIRED','REMOVED'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_record', 'ck_contact_record_expiry',
    $constraint$CHECK (expires_at > first_imported_at)$constraint$);
CREATE INDEX IF NOT EXISTS ix_contact_record_owner_status_expiry
    ON social.contact_record (owner_member_id, status, expires_at, contact_record_pk);

SELECT ops.add_constraint_if_missing('social', 'contact_identifier', 'fk_contact_identifier_record_owner',
    $constraint$FOREIGN KEY (contact_record_pk, owner_member_id) REFERENCES social.contact_record (contact_record_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_identifier', 'ck_contact_identifier_type',
    $constraint$CHECK (identifier_type IN ('PHONE','EMAIL'))$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_contact_identifier_owner_hash
    ON social.contact_identifier (owner_member_id, identifier_type, identifier_hash, hash_key_version);
CREATE INDEX IF NOT EXISTS ix_contact_identifier_lookup
    ON social.contact_identifier (identifier_type, identifier_hash, hash_key_version);

SELECT ops.add_constraint_if_missing('social', 'contact_link', 'fk_contact_link_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'fk_contact_link_record_owner',
    $constraint$FOREIGN KEY (contact_record_pk, owner_member_id) REFERENCES social.contact_record (contact_record_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'fk_contact_link_contact_member',
    $constraint$FOREIGN KEY (contact_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'fk_contact_link_connection',
    $constraint$FOREIGN KEY (connection_id) REFERENCES social.connection (connection_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_origin',
    $constraint$CHECK (origin_type IN ('IMPORT','DISCOVERY','ENCOUNTER'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_state',
    $constraint$CHECK (lifecycle_state IN ('IMPORTED','INVITED','JOINED','CONNECTED','REMOVED'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_join_state',
    $constraint$CHECK (lifecycle_state NOT IN ('JOINED','CONNECTED') OR contact_member_id IS NOT NULL)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_connected_state',
    $constraint$CHECK (lifecycle_state <> 'CONNECTED' OR (contact_member_id IS NOT NULL AND connection_id IS NOT NULL AND consent_at IS NOT NULL))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_distinct_members',
    $constraint$CHECK (contact_member_id IS NULL OR contact_member_id <> owner_member_id)$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_contact_link_owner_member
    ON social.contact_link (owner_member_id, contact_member_id) WHERE contact_member_id IS NOT NULL AND lifecycle_state <> 'REMOVED';
CREATE INDEX IF NOT EXISTS ix_contact_link_contact_member
    ON social.contact_link (contact_member_id, contact_link_pk) WHERE contact_member_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_contact_link_owner_state
    ON social.contact_link (owner_member_id, lifecycle_state, contact_link_pk);

SELECT ops.add_constraint_if_missing('social', 'invite_batch', 'fk_invite_batch_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invite_batch', 'fk_invite_batch_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invite_batch', 'ck_invite_batch_status',
    $constraint$CHECK (status IN ('DRAFT','APPROVED','CANCELLED','EXPIRED'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invite_batch', 'ck_invite_batch_approval',
    $constraint$CHECK ((status = 'APPROVED' AND approved_at IS NOT NULL) OR status <> 'APPROVED')$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invite_batch', 'ck_invite_batch_expiry',
    $constraint$CHECK (expires_at > created_at)$constraint$);

SELECT ops.add_constraint_if_missing('social', 'invitation', 'fk_invitation_batch_owner',
    $constraint$FOREIGN KEY (invite_batch_pk, owner_member_id) REFERENCES social.invite_batch (invite_batch_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invitation', 'fk_invitation_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_batch_position',
    $constraint$CHECK (batch_position BETWEEN 1 AND 20)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_status',
    $constraint$CHECK (status IN ('APPROVED','OPENED','ACCEPTED','EXPIRED','REVOKED'))$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_acceptance',
    $constraint$CHECK ((status = 'ACCEPTED' AND accepted_at IS NOT NULL) OR status <> 'ACCEPTED')$constraint$);
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_expiry',
    $constraint$CHECK (expires_at > created_at)$constraint$);
CREATE INDEX IF NOT EXISTS ix_invitation_link_status
    ON social.invitation (contact_link_pk, status, expires_at);

SELECT ops.add_constraint_if_missing('social', 'meeting_confirmation', 'fk_meeting_confirmation_request',
    $constraint$FOREIGN KEY (connection_request_id) REFERENCES social.connection_request (connection_request_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'meeting_confirmation', 'fk_meeting_confirmation_member',
    $constraint$FOREIGN KEY (confirmer_member_id) REFERENCES iam.member (member_id)$constraint$);

SELECT ops.add_constraint_if_missing('social', 'contact_link_event', 'fk_contact_link_event_link',
    $constraint$FOREIGN KEY (contact_link_pk) REFERENCES social.contact_link (contact_link_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link_event', 'fk_contact_link_event_venture',
    $constraint$FOREIGN KEY (venture_pk) REFERENCES core.venture (venture_pk)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link_event', 'ck_contact_link_event_scores',
    $constraint$CHECK ((from_score IS NULL OR from_score BETWEEN 0 AND 100) AND (to_score IS NULL OR to_score BETWEEN 0 AND 100))$constraint$);
CREATE INDEX IF NOT EXISTS ix_contact_link_event_history
    ON social.contact_link_event (contact_link_pk, occurred_at DESC, contact_link_event_pk DESC);

SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_config', 'ck_sci_scoring_config_weights',
    $constraint$CHECK (semantic_weight BETWEEN 0 AND 1 AND taxonomy_weight BETWEEN 0 AND 1 AND recency_weight BETWEEN 0 AND 1 AND semantic_weight + taxonomy_weight + recency_weight = 1)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_config', 'ck_sci_scoring_config_thresholds',
    $constraint$CHECK (geography_mismatch_multiplier BETWEEN 0 AND 1 AND qualification_score_cap BETWEEN 0 AND 100 AND exit_threshold >= 0 AND entry_threshold <= 100 AND exit_threshold < entry_threshold AND exit_consecutive_count > 0)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_config', 'ck_sci_scoring_config_status',
    $constraint$CHECK (status IN ('DRAFT','ACTIVE','RETIRED','ROLLED_BACK') AND (effective_to IS NULL OR effective_from IS NOT NULL AND effective_to > effective_from))$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_scoring_config_active_region
    ON nlp.sci_scoring_config (region_code) WHERE status = 'ACTIVE';

SELECT ops.add_constraint_if_missing('nlp', 'sci_calibration', 'fk_sci_calibration_config',
    $constraint$FOREIGN KEY (sci_scoring_config_pk) REFERENCES nlp.sci_scoring_config (sci_scoring_config_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_calibration', 'ck_sci_calibration_method',
    $constraint$CHECK (calibration_method IN ('LINEAR','ISOTONIC'))$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_calibration', 'ck_sci_calibration_values',
    $constraint$CHECK (sample_count >= 0 AND (calibration_method <> 'LINEAR' OR status = 'DRAFT' OR (f50 IS NOT NULL AND f99 IS NOT NULL AND f99 > f50)))$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_calibration', 'ck_sci_calibration_status',
    $constraint$CHECK (status IN ('DRAFT','ACTIVE','RETIRED') AND (effective_to IS NULL OR effective_from IS NOT NULL AND effective_to > effective_from))$constraint$);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_calibration_active_config
    ON nlp.sci_calibration (sci_scoring_config_pk) WHERE status = 'ACTIVE';

SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'fk_sci_scoring_job_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'fk_sci_scoring_job_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'fk_sci_scoring_job_trigger_member',
    $constraint$FOREIGN KEY (trigger_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'ck_sci_scoring_job_status',
    $constraint$CHECK (status IN ('PENDING','RUNNING','SUCCEEDED','FAILED','DEAD'))$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'ck_sci_scoring_job_counters',
    $constraint$CHECK (after_link_pk >= 0 AND processed_count >= 0 AND attempt_count >= 0)$constraint$);
CREATE INDEX IF NOT EXISTS ix_sci_scoring_job_due
    ON nlp.sci_scoring_job (status, available_at, sci_scoring_job_pk);

SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_contact_venture',
    $constraint$FOREIGN KEY (contact_venture_pk) REFERENCES core.venture (venture_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_owner_intent',
    $constraint$FOREIGN KEY (owner_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_contact_intent',
    $constraint$FOREIGN KEY (contact_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'fk_sci_link_score_config',
    $constraint$FOREIGN KEY (sci_scoring_config_pk) REFERENCES nlp.sci_scoring_config (sci_scoring_config_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'ck_sci_link_score_values',
    $constraint$CHECK (raw_fit BETWEEN 0 AND 1 AND calibrated_score BETWEEN 0 AND 100 AND below_exit_count >= 0)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'ck_sci_link_score_placement',
    $constraint$CHECK (placement_state IN ('BELOW_GATE','IN_SCI'))$constraint$);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_ranked
    ON nlp.sci_link_score (owner_member_id, venture_pk, placement_state, calibrated_score DESC, contact_link_pk);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_contact_intent
    ON nlp.sci_link_score (contact_intent_set_pk) WHERE contact_intent_set_pk IS NOT NULL;

SELECT ops.add_constraint_if_missing('social', 'sci_rollup', 'fk_sci_rollup_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_rollup', 'fk_sci_rollup_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_rollup', 'ck_sci_rollup_counts',
    $constraint$CHECK (contact_count >= 0 AND emerging_count >= 0 AND relevant_count >= 0 AND strong_count >= 0 AND exact_count >= 0 AND emerging_count + relevant_count + strong_count + exact_count <= contact_count)$constraint$);

-- Append-only confirmation evidence can only be recorded by one of the two
-- members on an accepted connection request.
CREATE OR REPLACE FUNCTION social.enforce_meeting_confirmation()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
DECLARE
    request_row social.connection_request%ROWTYPE;
BEGIN
    IF TG_OP = 'UPDATE' AND (
        NEW.confirmation_id IS DISTINCT FROM OLD.confirmation_id
        OR NEW.connection_request_id IS DISTINCT FROM OLD.connection_request_id
        OR NEW.confirmer_member_id IS DISTINCT FROM OLD.confirmer_member_id
        OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key
        OR NEW.confirmed_at IS DISTINCT FROM OLD.confirmed_at
        OR OLD.revoked_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'Meeting confirmation evidence is immutable except for one revocation.' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO request_row
    FROM social.connection_request
    WHERE connection_request_id = NEW.connection_request_id;

    IF NOT FOUND OR request_row.status <> 'ACCEPTED' THEN
        RAISE EXCEPTION 'Meeting confirmation requires an accepted connection request.' USING ERRCODE = '23514';
    END IF;
    IF NEW.confirmer_member_id NOT IN (request_row.sender_member_id, request_row.recipient_member_id) THEN
        RAISE EXCEPTION 'Meeting confirmer must be a member of the accepted request.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS enforce_meeting_confirmation ON social.meeting_confirmation;
CREATE TRIGGER enforce_meeting_confirmation
BEFORE INSERT OR UPDATE ON social.meeting_confirmation
FOR EACH ROW EXECUTE FUNCTION social.enforce_meeting_confirmation();

-- ENCOUNTER origin is permanent SCI eligibility and therefore requires two-sided
-- meeting evidence linked through the accepted connection.
CREATE OR REPLACE FUNCTION social.enforce_encounter_origin()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
DECLARE
    confirmation_count int;
BEGIN
    IF NEW.origin_type <> 'ENCOUNTER' THEN
        RETURN NEW;
    END IF;
    IF NEW.connection_id IS NULL OR NEW.lifecycle_state <> 'CONNECTED' THEN
        RAISE EXCEPTION 'Encounter links require an active connected relationship.' USING ERRCODE = '23514';
    END IF;

    SELECT count(DISTINCT mc.confirmer_member_id)
      INTO confirmation_count
    FROM social.connection c
    JOIN social.meeting_confirmation mc
      ON mc.connection_request_id = c.accepted_request_id
     AND mc.revoked_at IS NULL
    WHERE c.connection_id = NEW.connection_id
      AND c.status = 'ACTIVE';

    IF confirmation_count <> 2 THEN
        RAISE EXCEPTION 'Encounter links require two active meeting confirmations.' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS enforce_encounter_origin ON social.contact_link;
CREATE TRIGGER enforce_encounter_origin
BEFORE INSERT OR UPDATE OF origin_type, connection_id, lifecycle_state ON social.contact_link
FOR EACH ROW EXECUTE FUNCTION social.enforce_encounter_origin();

-- Core enqueues an SCI job in the same database transaction as the venture,
-- contact, consent, or intent change. The NLP worker leases it using the same
-- polling pattern as nlp_processing_job; no additional request queue is needed.
CREATE OR REPLACE FUNCTION nlp.enqueue_sci_scoring_job(
    p_job_id varchar(64),
    p_owner_member_id varchar(64),
    p_venture_id varchar(64),
    p_trigger_member_id varchar(64),
    p_trigger_type varchar(32),
    p_dedupe_key varchar(256),
    p_available_at timestamptz DEFAULT CURRENT_TIMESTAMP
)
RETURNS varchar(64)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, core, iam, nlp
AS $function$
DECLARE
    v_venture_pk bigint;
    v_job_id varchar(64);
BEGIN
    IF p_job_id IS NULL OR btrim(p_job_id) = ''
       OR p_dedupe_key IS NULL OR btrim(p_dedupe_key) = ''
       OR p_trigger_type IS NULL OR btrim(p_trigger_type) = '' THEN
        RAISE EXCEPTION 'SCI job ID, dedupe key, and trigger type are required.' USING ERRCODE = '22023';
    END IF;

    SELECT venture_pk INTO v_venture_pk
    FROM core.venture
    WHERE venture_id = p_venture_id
      AND owner_member_id = p_owner_member_id
      AND status = 'ACTIVE';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Active SCI venture was not found for the owner.' USING ERRCODE = '23503';
    END IF;
    IF p_trigger_member_id IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM iam.member WHERE member_id = p_trigger_member_id) THEN
        RAISE EXCEPTION 'SCI trigger member does not exist.' USING ERRCODE = '23503';
    END IF;

    INSERT INTO nlp.sci_scoring_job (
        job_id, owner_member_id, venture_pk, trigger_member_id,
        trigger_type, dedupe_key, available_at
    ) VALUES (
        p_job_id, p_owner_member_id, v_venture_pk, p_trigger_member_id,
        p_trigger_type, p_dedupe_key, p_available_at
    )
    ON CONFLICT (dedupe_key) DO NOTHING
    RETURNING job_id INTO v_job_id;

    IF v_job_id IS NULL THEN
        SELECT job_id INTO v_job_id
        FROM nlp.sci_scoring_job
        WHERE dedupe_key = p_dedupe_key;
    END IF;
    RETURN v_job_id;
END;
$function$;

-- Eligibility is materialized and capped before exact cosine distance is applied.
-- The lateral selection chooses the contact venture with the strongest directional
-- semantic fit for this scoring pass; the application adds taxonomy, geography,
-- recency, and qualification features using the returned structured intent.
CREATE OR REPLACE FUNCTION nlp.get_sci_scoring_candidates(
    p_owner_member_id varchar(64),
    p_venture_id varchar(64),
    p_after_link_pk bigint DEFAULT 0,
    p_max_rows int DEFAULT 200
)
RETURNS TABLE (
    contact_link_pk bigint,
    link_id varchar(64),
    contact_member_id varchar(64),
    owner_venture_pk bigint,
    owner_intent_set_pk bigint,
    contact_venture_pk bigint,
    contact_venture_id varchar(64),
    contact_intent_set_pk bigint,
    contact_offer_intent_id varchar(64),
    contact_offer_embedding vector(1536),
    contact_want_intent_id varchar(64),
    contact_want_embedding vector(1536),
    client_cosine_distance double precision,
    supplier_cosine_distance double precision,
    contact_structured_intent jsonb,
    contact_valid_until timestamptz,
    model_version varchar(128),
    preprocessing_version varchar(128)
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, core, iam, social, nlp
AS $function$
BEGIN
    IF p_max_rows NOT BETWEEN 50 AND 200 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'max_rows must be between 50 and 200.';
    END IF;
    IF p_after_link_pk < 0 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'after_link_pk cannot be negative.';
    END IF;

    RETURN QUERY
    WITH owner_scope AS MATERIALIZED (
        SELECT v.venture_pk, vis.venture_intent_set_pk,
               offer_embedding.embedding AS offer_embedding,
               want_embedding.embedding AS want_embedding,
               offer_embedding.model_version,
               offer_intent.preprocessing_version
        FROM core.venture v
        JOIN nlp.venture_intent_set vis
          ON vis.venture_pk = v.venture_pk
         AND vis.owner_member_id = v.owner_member_id
         AND vis.status = 'ACTIVE'
         AND vis.valid_until > CURRENT_TIMESTAMP
        JOIN nlp.nlp_intent offer_intent
          ON offer_intent.venture_intent_set_pk = vis.venture_intent_set_pk
         AND offer_intent.intent_type = 'OFFER'
         AND offer_intent.status = 'MATCH_READY'
         AND offer_intent.expires_at > CURRENT_TIMESTAMP
        JOIN nlp.nlp_embedding offer_embedding
          ON offer_embedding.intent_id = offer_intent.intent_id
         AND offer_embedding.status = 'ACTIVE'
         AND offer_embedding.normalized_hash = offer_intent.normalized_hash
        JOIN nlp.nlp_intent want_intent
          ON want_intent.venture_intent_set_pk = vis.venture_intent_set_pk
         AND want_intent.intent_type = 'WANT'
         AND want_intent.status = 'MATCH_READY'
         AND want_intent.expires_at > CURRENT_TIMESTAMP
         AND want_intent.preprocessing_version = offer_intent.preprocessing_version
        JOIN nlp.nlp_embedding want_embedding
          ON want_embedding.intent_id = want_intent.intent_id
         AND want_embedding.status = 'ACTIVE'
         AND want_embedding.normalized_hash = want_intent.normalized_hash
         AND want_embedding.model_version = offer_embedding.model_version
        JOIN nlp.nlp_model_version mv
          ON mv.model_version = offer_embedding.model_version
         AND mv.status = 'ACTIVE'
         AND mv.dimensions = 1536
         AND mv.preprocessing_version = offer_intent.preprocessing_version
        WHERE v.venture_id = p_venture_id
          AND v.owner_member_id = p_owner_member_id
          AND v.status = 'ACTIVE'
        LIMIT 1
    ), eligible_links AS MATERIALIZED (
        SELECT l.contact_link_pk, l.link_id, l.contact_member_id
        FROM social.contact_link l
        CROSS JOIN owner_scope
        JOIN iam.member m ON m.member_id = l.contact_member_id AND m.status = 'ACTIVE'
        JOIN social.connection c ON c.connection_id = l.connection_id AND c.status = 'ACTIVE'
        WHERE l.owner_member_id = p_owner_member_id
          AND l.lifecycle_state = 'CONNECTED'
          AND l.consent_at IS NOT NULL
          AND l.contact_link_pk > p_after_link_pk
          AND NOT EXISTS (
              SELECT 1
              FROM social.member_block b
              WHERE b.removed_at IS NULL
                AND ((b.blocker_member_id = p_owner_member_id AND b.blocked_member_id = l.contact_member_id)
                  OR (b.blocker_member_id = l.contact_member_id AND b.blocked_member_id = p_owner_member_id))
          )
        ORDER BY l.contact_link_pk
        LIMIT p_max_rows
    )
    SELECT links.contact_link_pk, links.link_id, links.contact_member_id,
           owner_scope.venture_pk, owner_scope.venture_intent_set_pk,
           best.contact_venture_pk, best.contact_venture_id, best.contact_intent_set_pk,
           best.offer_intent_id, best.offer_embedding,
           best.want_intent_id, best.want_embedding,
           best.client_distance, best.supplier_distance,
           best.structured_intent_json, best.valid_until,
           owner_scope.model_version, owner_scope.preprocessing_version
    FROM eligible_links links
    CROSS JOIN owner_scope
    JOIN LATERAL (
        SELECT contact_venture.venture_pk AS contact_venture_pk,
               contact_venture.venture_id AS contact_venture_id,
               contact_set.venture_intent_set_pk AS contact_intent_set_pk,
               offer_intent.intent_id AS offer_intent_id,
               offer_embedding.embedding AS offer_embedding,
               want_intent.intent_id AS want_intent_id,
               want_embedding.embedding AS want_embedding,
               (owner_scope.offer_embedding <=> want_embedding.embedding)::double precision AS client_distance,
               (owner_scope.want_embedding <=> offer_embedding.embedding)::double precision AS supplier_distance,
               contact_set.structured_intent_json,
               contact_set.valid_until
        FROM core.venture contact_venture
        JOIN nlp.venture_intent_set contact_set
          ON contact_set.venture_pk = contact_venture.venture_pk
         AND contact_set.owner_member_id = links.contact_member_id
         AND contact_set.status = 'ACTIVE'
         AND contact_set.valid_until > CURRENT_TIMESTAMP
        JOIN nlp.nlp_intent offer_intent
          ON offer_intent.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND offer_intent.intent_type = 'OFFER'
         AND offer_intent.status = 'MATCH_READY'
         AND offer_intent.expires_at > CURRENT_TIMESTAMP
         AND offer_intent.preprocessing_version = owner_scope.preprocessing_version
        JOIN nlp.nlp_embedding offer_embedding
          ON offer_embedding.intent_id = offer_intent.intent_id
         AND offer_embedding.status = 'ACTIVE'
         AND offer_embedding.normalized_hash = offer_intent.normalized_hash
         AND offer_embedding.model_version = owner_scope.model_version
        JOIN nlp.nlp_intent want_intent
          ON want_intent.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND want_intent.intent_type = 'WANT'
         AND want_intent.status = 'MATCH_READY'
         AND want_intent.expires_at > CURRENT_TIMESTAMP
         AND want_intent.preprocessing_version = owner_scope.preprocessing_version
        JOIN nlp.nlp_embedding want_embedding
          ON want_embedding.intent_id = want_intent.intent_id
         AND want_embedding.status = 'ACTIVE'
         AND want_embedding.normalized_hash = want_intent.normalized_hash
         AND want_embedding.model_version = owner_scope.model_version
        WHERE contact_venture.owner_member_id = links.contact_member_id
          AND contact_venture.status = 'ACTIVE'
        ORDER BY LEAST(owner_scope.offer_embedding <=> want_embedding.embedding,
                       owner_scope.want_embedding <=> offer_embedding.embedding),
                 contact_set.updated_at DESC,
                 contact_set.venture_intent_set_pk
        LIMIT 1
    ) best ON true
    ORDER BY links.contact_link_pk;
END;
$function$;

-- One controlled mutation owns qualification capping, entry/exit hysteresis,
-- encounter permanence, immutable history, and the completion outbox event.
CREATE OR REPLACE FUNCTION nlp.apply_sci_link_score(
    p_score_id varchar(64),
    p_contact_link_pk bigint,
    p_venture_pk bigint,
    p_contact_venture_pk bigint,
    p_owner_intent_set_pk bigint,
    p_contact_intent_set_pk bigint,
    p_scoring_config_id varchar(64),
    p_raw_fit numeric,
    p_calibrated_score numeric,
    p_relationship_role varchar(32),
    p_competitor_overlay boolean,
    p_qualification_met boolean,
    p_model_version varchar(128),
    p_preprocessing_version varchar(128),
    p_scorer_version varchar(128),
    p_scored_at timestamptz,
    p_outbox_event_id varchar(64)
)
RETURNS TABLE (placement_state varchar(20), below_exit_count smallint, state_changed boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, core, iam, social, nlp, ops
AS $function$
DECLARE
    link_row social.contact_link%ROWTYPE;
    config_row nlp.sci_scoring_config%ROWTYPE;
    existing_row nlp.sci_link_score%ROWTYPE;
    v_score numeric(5,2);
    v_state varchar(20);
    v_below_count smallint := 0;
    v_changed boolean;
    v_event_type varchar(32);
BEGIN
    IF p_score_id IS NULL OR btrim(p_score_id) = '' OR p_outbox_event_id IS NULL OR btrim(p_outbox_event_id) = '' THEN
        RAISE EXCEPTION 'Score and outbox event IDs are required.' USING ERRCODE = '22023';
    END IF;
    IF p_raw_fit NOT BETWEEN 0 AND 1 OR p_calibrated_score NOT BETWEEN 0 AND 100 THEN
        RAISE EXCEPTION 'SCI score values are outside their supported range.' USING ERRCODE = '22023';
    END IF;

    -- A retried worker delivery must not advance the two-strike exit counter twice.
    IF EXISTS (SELECT 1 FROM ops.outbox_event WHERE outbox_event_id = p_outbox_event_id) THEN
        SELECT * INTO existing_row
        FROM nlp.sci_link_score
        WHERE contact_link_pk = p_contact_link_pk AND venture_pk = p_venture_pk;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'SCI score replay has an outbox event but no persisted score.' USING ERRCODE = '23514';
        END IF;
        RETURN QUERY SELECT existing_row.placement_state, existing_row.below_exit_count, false;
        RETURN;
    END IF;

    SELECT * INTO link_row
    FROM social.contact_link
    WHERE contact_link_pk = p_contact_link_pk
    FOR UPDATE;
    IF NOT FOUND OR link_row.lifecycle_state <> 'CONNECTED' OR link_row.consent_at IS NULL THEN
        RAISE EXCEPTION 'SCI scoring requires a consented connected contact link.' USING ERRCODE = '23514';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM core.venture v
        WHERE v.venture_pk = p_venture_pk
          AND v.owner_member_id = link_row.owner_member_id
          AND v.status = 'ACTIVE'
    ) THEN
        RAISE EXCEPTION 'SCI venture does not belong to the link owner or is inactive.' USING ERRCODE = '23514';
    END IF;

    SELECT * INTO config_row
    FROM nlp.sci_scoring_config
    WHERE scoring_config_id = p_scoring_config_id
      AND status = 'ACTIVE'
      AND effective_from <= p_scored_at
      AND (effective_to IS NULL OR effective_to > p_scored_at);
    IF NOT FOUND OR config_row.scorer_version <> p_scorer_version THEN
        RAISE EXCEPTION 'Active SCI scoring configuration was not found for scorer version %.', p_scorer_version USING ERRCODE = '23514';
    END IF;

    SELECT * INTO existing_row
    FROM nlp.sci_link_score
    WHERE contact_link_pk = p_contact_link_pk AND venture_pk = p_venture_pk
    FOR UPDATE;

    v_score := round((CASE WHEN p_qualification_met THEN p_calibrated_score ELSE LEAST(p_calibrated_score, config_row.qualification_score_cap) END)::numeric, 2);

    IF link_row.origin_type = 'ENCOUNTER' OR v_score >= config_row.entry_threshold THEN
        v_state := 'IN_SCI';
        v_below_count := 0;
    ELSIF existing_row.sci_link_score_pk IS NOT NULL AND existing_row.placement_state = 'IN_SCI' THEN
        IF v_score < config_row.exit_threshold THEN
            v_below_count := existing_row.below_exit_count + 1;
            v_state := CASE WHEN v_below_count >= config_row.exit_consecutive_count THEN 'BELOW_GATE' ELSE 'IN_SCI' END;
        ELSE
            v_state := 'IN_SCI';
            v_below_count := 0;
        END IF;
    ELSE
        v_state := 'BELOW_GATE';
        v_below_count := 0;
    END IF;

    v_changed := existing_row.sci_link_score_pk IS NULL
        OR existing_row.placement_state IS DISTINCT FROM v_state
        OR existing_row.calibrated_score IS DISTINCT FROM v_score
        OR existing_row.relationship_role IS DISTINCT FROM p_relationship_role
        OR existing_row.competitor_overlay IS DISTINCT FROM p_competitor_overlay
        OR existing_row.is_stale;

    INSERT INTO nlp.sci_link_score (
        score_id, contact_link_pk, venture_pk, owner_member_id, contact_venture_pk,
        owner_intent_set_pk, contact_intent_set_pk, sci_scoring_config_pk,
        raw_fit, calibrated_score, relationship_role, competitor_overlay,
        qualification_met, placement_state, below_exit_count, is_stale,
        model_version, preprocessing_version, scorer_version, scored_at
    ) VALUES (
        p_score_id, p_contact_link_pk, p_venture_pk, link_row.owner_member_id, p_contact_venture_pk,
        p_owner_intent_set_pk, p_contact_intent_set_pk, config_row.sci_scoring_config_pk,
        p_raw_fit, v_score, p_relationship_role, p_competitor_overlay,
        p_qualification_met, v_state, v_below_count, false,
        p_model_version, p_preprocessing_version, p_scorer_version, p_scored_at
    )
    ON CONFLICT (contact_link_pk, venture_pk) DO UPDATE SET
        contact_venture_pk = EXCLUDED.contact_venture_pk,
        owner_intent_set_pk = EXCLUDED.owner_intent_set_pk,
        contact_intent_set_pk = EXCLUDED.contact_intent_set_pk,
        sci_scoring_config_pk = EXCLUDED.sci_scoring_config_pk,
        raw_fit = EXCLUDED.raw_fit,
        calibrated_score = EXCLUDED.calibrated_score,
        relationship_role = EXCLUDED.relationship_role,
        competitor_overlay = EXCLUDED.competitor_overlay,
        qualification_met = EXCLUDED.qualification_met,
        placement_state = EXCLUDED.placement_state,
        below_exit_count = EXCLUDED.below_exit_count,
        is_stale = false,
        model_version = EXCLUDED.model_version,
        preprocessing_version = EXCLUDED.preprocessing_version,
        scorer_version = EXCLUDED.scorer_version,
        scored_at = EXCLUDED.scored_at,
        updated_at = CURRENT_TIMESTAMP;

    IF v_changed THEN
        v_event_type := CASE
            WHEN existing_row.sci_link_score_pk IS NULL AND v_state = 'IN_SCI' THEN 'ENTERED_SCI'
            WHEN existing_row.placement_state = 'BELOW_GATE' AND v_state = 'IN_SCI' THEN 'ENTERED_SCI'
            WHEN existing_row.placement_state = 'IN_SCI' AND v_state = 'BELOW_GATE' THEN 'LEFT_SCI'
            WHEN existing_row.relationship_role IS DISTINCT FROM p_relationship_role THEN 'ROLE_CHANGED'
            ELSE 'SCORE_CHANGED'
        END;

        INSERT INTO social.contact_link_event (
            link_event_id, contact_link_pk, venture_pk, event_type,
            from_state, to_state, from_score, to_score, from_role, to_role,
            details_json, occurred_at
        ) VALUES (
            p_outbox_event_id, p_contact_link_pk, p_venture_pk, v_event_type,
            existing_row.placement_state, v_state, existing_row.calibrated_score, v_score,
            existing_row.relationship_role, p_relationship_role,
            jsonb_build_object('competitor_overlay', p_competitor_overlay, 'scorer_version', p_scorer_version),
            p_scored_at
        ) ON CONFLICT (link_event_id) DO NOTHING;

        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json, occurred_at
        ) VALUES (
            p_outbox_event_id, 'SCI_LINK', link_row.link_id, 'SciLinkScoreChanged.v1',
            jsonb_build_object(
                'link_id', link_row.link_id,
                'venture_pk', p_venture_pk,
                'owner_member_id', link_row.owner_member_id,
                'placement_state', v_state,
                'score', v_score,
                'relationship_role', p_relationship_role,
                'event_type', v_event_type,
                'scorer_version', p_scorer_version
            ),
            p_scored_at
        ) ON CONFLICT (outbox_event_id) DO NOTHING;
    END IF;

    RETURN QUERY SELECT v_state, v_below_count, v_changed;
END;
$function$;

-- Intent expiry freezes the last score and placement. It never consumes an exit
-- strike and never demotes a link solely because the intent became stale.
CREATE OR REPLACE FUNCTION nlp.mark_sci_scores_stale(
    p_intent_set_pk bigint,
    p_scope varchar(16),
    p_outbox_event_id varchar(64),
    p_occurred_at timestamptz DEFAULT CURRENT_TIMESTAMP
)
RETURNS int
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, nlp, ops
AS $function$
DECLARE
    v_count int;
BEGIN
    IF p_scope NOT IN ('OWNER','CONTACT') THEN
        RAISE EXCEPTION 'SCI stale scope must be OWNER or CONTACT.' USING ERRCODE = '22023';
    END IF;
    IF p_outbox_event_id IS NULL OR btrim(p_outbox_event_id) = '' THEN
        RAISE EXCEPTION 'SCI stale outbox event ID is required.' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT 1 FROM ops.outbox_event WHERE outbox_event_id = p_outbox_event_id) THEN
        RETURN 0;
    END IF;

    UPDATE nlp.sci_link_score
       SET is_stale = true,
           updated_at = CURRENT_TIMESTAMP
     WHERE NOT is_stale
       AND ((p_scope = 'OWNER' AND owner_intent_set_pk = p_intent_set_pk)
         OR (p_scope = 'CONTACT' AND contact_intent_set_pk = p_intent_set_pk));
    GET DIAGNOSTICS v_count = ROW_COUNT;

    INSERT INTO ops.outbox_event (
        outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json, occurred_at
    ) VALUES (
        p_outbox_event_id, 'SCI_INTENT_SET', p_intent_set_pk::text, 'SciScoresMarkedStale.v1',
        jsonb_build_object('intent_set_pk', p_intent_set_pk, 'scope', p_scope, 'affected_count', v_count),
        p_occurred_at
    );
    RETURN v_count;
END;
$function$;

-- Owner-scoped read model. APIs must always predicate owner_member_id and use
-- opaque cursor pagination over (calibrated_score, contact_link_pk).
CREATE OR REPLACE VIEW social.vw_sci_contact
AS
SELECT l.owner_member_id,
       v.venture_id,
       l.contact_link_pk,
       l.link_id,
       l.contact_member_id,
       r.contact_record_id,
       r.label_ciphertext,
       s.calibrated_score,
       s.relationship_role,
       s.competitor_overlay,
       s.is_stale,
       l.origin_type,
       l.hidden_at,
       l.pinned_at,
       s.scored_at,
       s.row_version AS score_row_version
FROM nlp.sci_link_score s
JOIN social.contact_link l ON l.contact_link_pk = s.contact_link_pk
JOIN social.contact_record r ON r.contact_record_pk = l.contact_record_pk
JOIN core.venture v ON v.venture_pk = s.venture_pk
WHERE s.placement_state = 'IN_SCI'
  AND l.lifecycle_state = 'CONNECTED'
  AND l.consent_at IS NOT NULL;

-- All mutable SCI resources use the shared audit and row-version triggers even
-- when this module is applied after the original full setup.
DO $audit_triggers$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.venture'::regclass,
        'core.venture_qualification'::regclass,
        'nlp.venture_intent_set'::regclass,
        'social.contact_record'::regclass,
        'social.contact_link'::regclass,
        'social.invite_batch'::regclass,
        'social.invitation'::regclass,
        'nlp.sci_scoring_config'::regclass,
        'nlp.sci_calibration'::regclass,
        'nlp.sci_scoring_job'::regclass,
        'nlp.sci_link_score'::regclass,
        'social.sci_rollup'::regclass
    ]
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS set_audit_actor ON %s', target);
        EXECUTE format('CREATE TRIGGER set_audit_actor BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor()', target);
        EXECUTE format('DROP TRIGGER IF EXISTS set_row_version ON %s', target);
        EXECUTE format('CREATE TRIGGER set_row_version BEFORE UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_row_version()', target);
    END LOOP;
END;
$audit_triggers$;

-- Business defaults are deployment-managed and remain DRAFT until a reviewed
-- calibration row is available. Activating a config is an explicit release step.
INSERT INTO nlp.sci_scoring_config (
    scoring_config_id, region_code, scorer_version,
    semantic_weight, taxonomy_weight, recency_weight,
    geography_mismatch_multiplier, qualification_score_cap,
    entry_threshold, exit_threshold, exit_consecutive_count, status
) VALUES (
    'SCI_GLOBAL_V1', 'GLOBAL', 'sci-v1',
    0.55, 0.30, 0.15,
    0.60, 9,
    10, 7, 2, 'DRAFT'
) ON CONFLICT (scoring_config_id) DO NOTHING;

REVOKE EXECUTE ON FUNCTION nlp.get_sci_scoring_candidates(varchar, varchar, bigint, int) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION nlp.enqueue_sci_scoring_job(varchar, varchar, varchar, varchar, varchar, varchar, timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION nlp.apply_sci_link_score(varchar, bigint, bigint, bigint, bigint, bigint, varchar, numeric, numeric, varchar, boolean, boolean, varchar, varchar, varchar, timestamptz, varchar) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION nlp.mark_sci_scores_stale(bigint, varchar, varchar, timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION social.enforce_meeting_confirmation() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION social.enforce_encounter_origin() FROM PUBLIC;

GRANT EXECUTE ON FUNCTION nlp.get_sci_scoring_candidates(varchar, varchar, bigint, int) TO olga_dml_writer, olga_nlp_worker;
GRANT EXECUTE ON FUNCTION nlp.enqueue_sci_scoring_job(varchar, varchar, varchar, varchar, varchar, varchar, timestamptz) TO olga_dml_writer;
GRANT EXECUTE ON FUNCTION nlp.apply_sci_link_score(varchar, bigint, bigint, bigint, bigint, bigint, varchar, numeric, numeric, varchar, boolean, boolean, varchar, varchar, varchar, timestamptz, varchar) TO olga_dml_writer, olga_nlp_worker;
GRANT EXECUTE ON FUNCTION nlp.mark_sci_scores_stale(bigint, varchar, varchar, timestamptz) TO olga_dml_writer, olga_nlp_worker;

-- The NLP worker receives only controlled candidate access and its SCI job/score
-- state. It cannot read imported identifiers, labels, invitations, or connections.
REVOKE ALL PRIVILEGES ON
    social.contact_record, social.contact_identifier, social.contact_link,
    social.invite_batch, social.invitation, social.meeting_confirmation,
    social.contact_link_event, social.sci_rollup
FROM olga_nlp_worker;
GRANT SELECT ON
    nlp.venture_intent_set, nlp.sci_scoring_config, nlp.sci_calibration,
    nlp.sci_scoring_job, nlp.sci_link_score
TO olga_nlp_worker;
GRANT SELECT (venture_pk, venture_id) ON core.venture TO olga_nlp_worker;
GRANT UPDATE (status, after_link_pk, processed_count, attempt_count, available_at, locked_until, error_code, updated_at)
    ON nlp.sci_scoring_job TO olga_nlp_worker;

GRANT SELECT ON social.vw_sci_contact TO olga_dml_writer, olga_reader;
REVOKE UPDATE, DELETE ON social.contact_link_event FROM olga_dml_writer;
GRANT SELECT, INSERT ON social.contact_link_event TO olga_dml_writer;

DO $sci_verify$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.venture'::regclass,
        'core.venture_qualification'::regclass,
        'nlp.venture_intent_set'::regclass,
        'social.contact_record'::regclass,
        'social.contact_link'::regclass,
        'social.invite_batch'::regclass,
        'social.invitation'::regclass,
        'nlp.sci_scoring_config'::regclass,
        'nlp.sci_calibration'::regclass,
        'nlp.sci_scoring_job'::regclass,
        'nlp.sci_link_score'::regclass,
        'social.sci_rollup'::regclass
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = target AND tgname = 'set_row_version' AND tgenabled <> 'D'
        ) THEN
            RAISE EXCEPTION 'SCI row-version trigger is missing for %.', target;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conrelid = 'social.invitation'::regclass
          AND conname = 'ck_invitation_batch_position'
          AND contype = 'c'
          AND convalidated
    ) THEN
        RAISE EXCEPTION 'The database-enforced invitation batch cap is missing.';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM nlp.sci_scoring_config
        WHERE scoring_config_id = 'SCI_GLOBAL_V1'
    ) THEN
        RAISE EXCEPTION 'The review-gated SCI scoring configuration seed is missing.';
    END IF;
    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.get_sci_scoring_candidates(varchar,varchar,bigint,integer)'::regprocedure)
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.enqueue_sci_scoring_job(varchar,varchar,varchar,varchar,varchar,varchar,timestamp with time zone)'::regprocedure)
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.apply_sci_link_score(varchar,bigint,bigint,bigint,bigint,bigint,varchar,numeric,numeric,varchar,boolean,boolean,varchar,varchar,varchar,timestamp with time zone,varchar)'::regprocedure)
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.mark_sci_scores_stale(bigint,varchar,varchar,timestamp with time zone)'::regprocedure) THEN
        RAISE EXCEPTION 'SCI controlled functions must remain SECURITY DEFINER.';
    END IF;
    IF NOT has_function_privilege('olga_nlp_worker', 'nlp.get_sci_scoring_candidates(varchar,varchar,bigint,integer)', 'EXECUTE')
       OR NOT has_function_privilege('olga_nlp_worker', 'nlp.apply_sci_link_score(varchar,bigint,bigint,bigint,bigint,bigint,varchar,numeric,numeric,varchar,boolean,boolean,varchar,varchar,varchar,timestamp with time zone,varchar)', 'EXECUTE')
       OR NOT has_function_privilege('olga_nlp_worker', 'nlp.mark_sci_scores_stale(bigint,varchar,varchar,timestamp with time zone)', 'EXECUTE')
       OR has_function_privilege('olga_nlp_worker', 'nlp.enqueue_sci_scoring_job(varchar,varchar,varchar,varchar,varchar,varchar,timestamp with time zone)', 'EXECUTE')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_identifier', 'SELECT')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_record', 'SELECT') THEN
        RAISE EXCEPTION 'SCI NLP-worker privileges are missing or exceed the approved boundary.';
    END IF;
END;
$sci_verify$;

DROP FUNCTION ops.add_constraint_if_missing(name, name, name, text);
COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=2.9';
RESET ROLE;
COMMIT;

-- ======================== migrations\008_v2_9_to_v3_0_sci_product.sql ========================
/*
OLGA Connect schema v2.9 -> v3.0: approved SCI product model.
Deployment profile: ORDERED_MIGRATION

Run as the migration identity against one environment at a time. The script is
transactional, takes the shared migration lock, is rerunnable at v3.0, and
activates the product-owner-approved initial SCI configuration. Legal-gated
retention policies remain DRAFT.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SELECT set_config('app.deployment_environment', 'ORDERED_MIGRATION', true);


DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.9', 'OLGA.SchemaVersion=3.0') THEN
        RAISE EXCEPTION 'SCI product migration requires schema version 2.9 or 3.0; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

/*
OLGA Connect SCI product model (schema v3.0 body).

This file is intentionally transaction-neutral. The environment-specific deployment
scripts and the ordered migration wrap it in a transaction, take the shared migration
lock, enforce the source schema version, and advance the schema version.

The product rules represented here are the final SCI business decisions supplied by
the product owner on 2026-11-22. Runtime
services remain responsible for authorization and orchestration. This module provides
the durable state, integrity constraints, projections, bounded exact-vector contract,
and versioned scoring mutation needed by those services.
*/

CREATE OR REPLACE FUNCTION ops.add_constraint_if_missing(
    p_schema name, p_table name, p_constraint name, p_definition text
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = p_schema
          AND t.relname = p_table
          AND c.conname = p_constraint
    ) THEN
        EXECUTE format('ALTER TABLE %I.%I ADD CONSTRAINT %I %s',
            p_schema, p_table, p_constraint, p_definition);
    END IF;
END;
$function$;

-- Imported-contact data stays encrypted at rest. Hashes remain separate lookup keys.
-- Member-backed Connected links contain no imported PII and therefore have no
-- import expiry; their display identity is resolved from the member profile.
ALTER TABLE social.contact_record
    ALTER COLUMN expires_at DROP NOT NULL,
    ADD COLUMN IF NOT EXISTS email_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS phone_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS job_title_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS company_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS industry_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS city_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS source_connection_id varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS source_removed_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS deletion_due_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS estimation_input_version varchar(64) NULL;

-- v2.9 called the first state IMPORTED. The approved product name is ESTIMATED.
-- Remove the v2.9 constraint before converting existing rows; it does not permit
-- ESTIMATED and would reject the migration update.
ALTER TABLE social.contact_link DROP CONSTRAINT IF EXISTS ck_contact_link_state;

UPDATE social.contact_link
SET lifecycle_state = 'ESTIMATED', updated_at = CURRENT_TIMESTAMP
WHERE lifecycle_state = 'IMPORTED';

SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_state',
    $constraint$CHECK (lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED','REMOVED'))$constraint$);
ALTER TABLE social.contact_link DROP CONSTRAINT IF EXISTS ck_contact_link_join_state;
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_join_state',
    $constraint$CHECK (lifecycle_state NOT IN ('JOINED','REQUEST_PENDING','CONNECTED') OR contact_member_id IS NOT NULL)$constraint$);
ALTER TABLE social.contact_link ALTER COLUMN lifecycle_state SET DEFAULT 'ESTIMATED';

-- A removal or block freezes relationship history instead of deleting it. Account
-- deletion replaces the member-facing identity with the non-PII Former member state.
ALTER TABLE social.contact_link
    ADD COLUMN IF NOT EXISTS history_frozen_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS history_freeze_reason varchar(24) NULL,
    ADD COLUMN IF NOT EXISTS display_state varchar(20) NOT NULL DEFAULT 'ACTIVE',
    ADD COLUMN IF NOT EXISTS former_member_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_history_freeze',
    $constraint$CHECK (
        (history_frozen_at IS NULL AND history_freeze_reason IS NULL)
        OR (history_frozen_at IS NOT NULL AND history_freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER'))
    )$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_display_state',
    $constraint$CHECK (
        display_state IN ('ACTIVE','FROZEN','FORMER_MEMBER')
        AND (display_state <> 'FORMER_MEMBER' OR former_member_at IS NOT NULL)
    )$constraint$);

ALTER TABLE social.invitation
    ADD COLUMN IF NOT EXISTS resend_count smallint NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS joined_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_resend_count',
    $constraint$CHECK (resend_count BETWEEN 0 AND 1)$constraint$);

ALTER TABLE nlp.sci_scoring_config
    ADD COLUMN IF NOT EXISTS cosine_floor numeric(8,7) NOT NULL DEFAULT 0.20,
    ADD COLUMN IF NOT EXISTS cosine_span numeric(8,7) NOT NULL DEFAULT 0.60,
    ADD COLUMN IF NOT EXISTS estimated_score_cap smallint NOT NULL DEFAULT 85,
    ADD COLUMN IF NOT EXISTS waitlist_threshold smallint NOT NULL DEFAULT 10,
    ADD COLUMN IF NOT EXISTS network_threshold smallint NOT NULL DEFAULT 30,
    ADD COLUMN IF NOT EXISTS recency_full_days smallint NOT NULL DEFAULT 30,
    ADD COLUMN IF NOT EXISTS recency_decay_days smallint NOT NULL DEFAULT 365,
    ADD COLUMN IF NOT EXISTS estimated_recency numeric(6,5) NOT NULL DEFAULT 0.50,
    ADD COLUMN IF NOT EXISTS config_json jsonb NULL,
    ADD COLUMN IF NOT EXISTS approval_required boolean NULL,
    ADD COLUMN IF NOT EXISTS approved_by_cto varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS approved_at timestamptz NULL;

-- The product owner confirmed on 2026-11-22 that all initial configurations are
-- approved. Record that explicit initial approval for pre-v3 rows without treating
-- it as approval for any future configuration or calibration change.
UPDATE nlp.sci_scoring_config
SET approval_required = true,
    approved_by_cto = COALESCE(approved_by_cto, 'initial_cto_approval_2026_11_22'),
    approved_at = COALESCE(approved_at, CURRENT_TIMESTAMP)
WHERE approval_required IS NULL
   OR (NOT approval_required AND approved_by_cto IS NULL AND approved_at IS NULL);
ALTER TABLE nlp.sci_scoring_config
    ALTER COLUMN approval_required SET DEFAULT true,
    ALTER COLUMN approval_required SET NOT NULL;

SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_config', 'ck_sci_scoring_config_v2_values',
    $constraint$CHECK (
        cosine_floor BETWEEN -1 AND 1
        AND cosine_span > 0 AND cosine_span <= 2
        AND estimated_score_cap BETWEEN 0 AND 100
        AND waitlist_threshold BETWEEN 0 AND 99
        AND network_threshold BETWEEN 1 AND 100
        AND waitlist_threshold < network_threshold
        AND recency_full_days > 0
        AND recency_decay_days > recency_full_days
        AND estimated_recency BETWEEN 0 AND 1
        AND (NOT approval_required OR status <> 'ACTIVE' OR approved_by_cto IS NOT NULL AND approved_at IS NOT NULL)
    )$constraint$);

ALTER TABLE nlp.sci_scoring_job
    ADD COLUMN IF NOT EXISTS is_full_rescore boolean NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS approved_by_cto varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS approved_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'ck_sci_scoring_job_full_rescore_approval',
    $constraint$CHECK (NOT is_full_rescore OR approved_by_cto IS NOT NULL AND approved_at IS NOT NULL)$constraint$);

ALTER TABLE nlp.sci_link_score
    ADD COLUMN IF NOT EXISTS match_score smallint NULL,
    ADD COLUMN IF NOT EXISTS band varchar(16) NULL,
    ADD COLUMN IF NOT EXISTS semantic_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS complementarity_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS recency_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS is_estimated boolean NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS explanation_json jsonb NULL,
    ADD COLUMN IF NOT EXISTS cause_event_id varchar(64) NULL;

SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'ck_sci_link_score_v2_values',
    $constraint$CHECK (
        (match_score IS NULL OR match_score BETWEEN 0 AND 100)
        AND (band IS NULL OR band IN ('REPOSITORY','WAITLIST','NETWORK'))
        AND (semantic_component IS NULL OR semantic_component BETWEEN 0 AND 1)
        AND (complementarity_component IS NULL OR complementarity_component BETWEEN 0 AND 1)
        AND (recency_component IS NULL OR recency_component BETWEEN 0 AND 1)
    )$constraint$);

ALTER TABLE nlp.venture_intent_set
    ADD COLUMN IF NOT EXISTS tag_fingerprint char(64) NULL,
    ADD COLUMN IF NOT EXISTS previewed_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'ck_venture_intent_set_tag_fingerprint',
    $constraint$CHECK (tag_fingerprint IS NULL OR tag_fingerprint ~ '^[0-9a-f]{64}$')$constraint$);

ALTER TABLE notification.notification_policy
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS max_per_week smallint NOT NULL DEFAULT 32767,
    ADD COLUMN IF NOT EXISTS rate_limit_bypass boolean NOT NULL DEFAULT false;
ALTER TABLE history.notification_notification_policy
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS max_per_week smallint NOT NULL DEFAULT 32767,
    ADD COLUMN IF NOT EXISTS rate_limit_bypass boolean NOT NULL DEFAULT false;

CREATE OR REPLACE VIEW history.notification_notification_policy_all AS
    SELECT * FROM notification.notification_policy
    UNION ALL
    SELECT * FROM history.notification_notification_policy;
SELECT ops.add_constraint_if_missing('notification', 'notification_policy', 'ck_notification_policy_weekly_limit',
    $constraint$CHECK (max_per_week > 0)$constraint$);

ALTER TABLE notification.notification
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL;
CREATE INDEX IF NOT EXISTS ix_notification_group_rate_limit
    ON notification.notification (member_id, rate_limit_group, created_at)
    WHERE rate_limit_group IS NOT NULL;

ALTER TABLE notification.notification_preference
    ALTER COLUMN quiet_start_local SET DEFAULT time '22:00',
    ALTER COLUMN quiet_end_local SET DEFAULT time '08:00',
    ALTER COLUMN timezone_id SET DEFAULT 'UTC';
SELECT ops.add_constraint_if_missing('notification', 'notification_preference', 'ck_notification_preference_quiet_hours',
    $constraint$CHECK (
        (quiet_start_local IS NULL AND quiet_end_local IS NULL)
        OR (quiet_start_local IS NOT NULL AND quiet_end_local IS NOT NULL AND timezone_id IS NOT NULL AND quiet_start_local <> quiet_end_local)
    )$constraint$);

-- A global suppression is a privacy control, not a match suppression. It prevents a
-- non-member identifier from being imported or invited by any owner.
CREATE TABLE IF NOT EXISTS social.contact_suppression (
    contact_suppression_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    suppression_id varchar(64) NOT NULL,
    identifier_type varchar(16) NOT NULL,
    identifier_hash char(64) NOT NULL,
    hash_key_version varchar(32) NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    deletion_completed_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_contact_suppression PRIMARY KEY (contact_suppression_pk),
    CONSTRAINT ux_contact_suppression_id UNIQUE (suppression_id),
    CONSTRAINT ux_contact_suppression_identifier UNIQUE (identifier_type, identifier_hash, hash_key_version),
    CONSTRAINT ck_contact_suppression_type CHECK (identifier_type IN ('PHONE','EMAIL'))
);

-- Phone/email discovery is fail-closed. Absence of a row also means false; this row
-- exists to support explicit member opt-in with normal ETag/audit semantics.
CREATE TABLE IF NOT EXISTS core.member_discovery_preference (
    member_discovery_preference_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    discovery_preference_id varchar(64) NOT NULL,
    member_id varchar(64) NOT NULL,
    find_by_phone boolean NOT NULL DEFAULT false,
    find_by_email boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_member_discovery_preference PRIMARY KEY (member_discovery_preference_pk),
    CONSTRAINT ux_member_discovery_preference_id UNIQUE (discovery_preference_id),
    CONSTRAINT ux_member_discovery_preference_member UNIQUE (member_id)
);

-- Founder-controlled product rules are separate from NLP calibration. The proposed
-- post-1,500 increment remains NULL until the product owner confirms it.
CREATE TABLE IF NOT EXISTS social.sci_product_config (
    sci_product_config_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    product_config_id varchar(64) NOT NULL,
    config_version int NOT NULL,
    initial_goal_value int NOT NULL DEFAULT 1500,
    next_goal_increment int NULL,
    relationship_inactivity_days smallint NOT NULL DEFAULT 180,
    outcome_validity_days smallint NOT NULL DEFAULT 365,
    reach_out_default_threshold smallint NOT NULL DEFAULT 70,
    status varchar(16) NOT NULL DEFAULT 'DRAFT',
    effective_from timestamptz NULL,
    approved_by varchar(64) NULL,
    approved_at timestamptz NULL,
    config_json jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_product_config PRIMARY KEY (sci_product_config_pk),
    CONSTRAINT ux_sci_product_config_id UNIQUE (product_config_id),
    CONSTRAINT ux_sci_product_config_version UNIQUE (config_version),
    CONSTRAINT ck_sci_product_config_values CHECK (
        config_version > 0 AND initial_goal_value >= 1500
        AND (next_goal_increment IS NULL OR next_goal_increment > 0)
        AND relationship_inactivity_days > 0 AND outcome_validity_days > 0
        AND reach_out_default_threshold BETWEEN 30 AND 100
    ),
    CONSTRAINT ck_sci_product_config_status CHECK (status IN ('DRAFT','ACTIVE','RETIRED')),
    CONSTRAINT ck_sci_product_config_approval CHECK (
        status <> 'ACTIVE' OR effective_from IS NOT NULL AND approved_by IS NOT NULL AND approved_at IS NOT NULL
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_product_config_active
    ON social.sci_product_config (status) WHERE status = 'ACTIVE';

-- Durable one-step workflow for SCI administrative changes. The initiating
-- administrator is the approving actor; authentication is handled separately.
CREATE TABLE IF NOT EXISTS ops.sci_change_approval (
    sci_change_approval_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    change_approval_id varchar(64) NOT NULL,
    change_type varchar(32) NOT NULL,
    resource_type varchar(64) NOT NULL,
    resource_id varchar(64) NOT NULL,
    payload_json jsonb NOT NULL DEFAULT '{}'::jsonb,
    payload_hash char(64) NOT NULL,
    requested_by varchar(64) NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    first_approved_by varchar(64) NULL,
    first_approved_at timestamptz NULL,
    second_approved_by varchar(64) NULL,
    second_approved_at timestamptz NULL,
    status varchar(20) NOT NULL DEFAULT 'PENDING',
    applied_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_change_approval PRIMARY KEY (sci_change_approval_pk),
    CONSTRAINT ux_sci_change_approval_id UNIQUE (change_approval_id),
    CONSTRAINT ux_sci_change_approval_resource_hash UNIQUE (resource_type, resource_id, payload_hash),
    CONSTRAINT ck_sci_change_approval_type CHECK (change_type IN ('CORE_RULE','OPERATIONAL_SETTING','SCORING_CALIBRATION','FULL_RESCORE','OUTCOME_CORRECTION')),
    CONSTRAINT ck_sci_change_approval_status CHECK (status IN ('PENDING','FIRST_APPROVED','APPROVED','REJECTED','APPLIED','CANCELLED')),
    CONSTRAINT ck_sci_change_approval_separation CHECK (
        (first_approved_by IS NULL) = (first_approved_at IS NULL)
        AND (second_approved_by IS NULL) = (second_approved_at IS NULL)
        AND (status <> 'APPLIED' OR applied_at IS NOT NULL)
    )
);
ALTER TABLE ops.sci_change_approval ADD COLUMN IF NOT EXISTS payload_json jsonb NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE ops.sci_change_approval DROP CONSTRAINT IF EXISTS ck_sci_change_approval_separation;
SELECT ops.add_constraint_if_missing('ops', 'sci_change_approval', 'ck_sci_change_approval_separation',
    $constraint$CHECK (
        (first_approved_by IS NULL) = (first_approved_at IS NULL)
        AND (second_approved_by IS NULL) = (second_approved_at IS NULL)
        AND (status <> 'APPLIED' OR applied_at IS NOT NULL)
    )$constraint$);

-- One row per member anchors the single primary SCI context and the consistent
-- projection version exposed to clients.
CREATE TABLE IF NOT EXISTS social.sci_member_state (
    sci_member_state_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    state_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    primary_venture_pk bigint NULL,
    primary_intent_set_pk bigint NULL,
    primary_context_changed_at timestamptz NULL,
    projection_status varchar(20) NOT NULL DEFAULT 'EMPTY',
    current_projection_version bigint NOT NULL DEFAULT 0,
    projection_started_at timestamptz NULL,
    projection_completed_at timestamptz NULL,
    projection_error_code varchar(64) NULL,
    reach_out_threshold smallint NOT NULL DEFAULT 70,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_member_state PRIMARY KEY (sci_member_state_pk),
    CONSTRAINT ux_sci_member_state_id UNIQUE (state_id),
    CONSTRAINT ux_sci_member_state_owner UNIQUE (owner_member_id),
    CONSTRAINT ux_sci_member_state_owner_pair UNIQUE (sci_member_state_pk, owner_member_id),
    CONSTRAINT ck_sci_member_state_projection_status CHECK (projection_status IN ('EMPTY','READY','RECALCULATING','FAILED')),
    CONSTRAINT ck_sci_member_state_projection_version CHECK (current_projection_version >= 0),
    CONSTRAINT ck_sci_member_state_primary_pair CHECK ((primary_venture_pk IS NULL) = (primary_intent_set_pk IS NULL)),
    CONSTRAINT ck_sci_member_state_reach_out_threshold CHECK (reach_out_threshold BETWEEN 30 AND 100)
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_intent_set_sci_scope
    ON nlp.venture_intent_set (venture_intent_set_pk, venture_pk, owner_member_id);

CREATE OR REPLACE FUNCTION social.enforce_primary_sci_intent_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, social, nlp
AS $function$
DECLARE
    old_fingerprint char(64);
    new_fingerprint char(64);
    new_previewed_at timestamptz;
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.primary_intent_set_pk IS NOT DISTINCT FROM OLD.primary_intent_set_pk THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.primary_intent_set_pk IS NOT NULL
       AND NEW.primary_intent_set_pk IS NULL THEN
        RAISE EXCEPTION 'A primary SCI intent is required once established.';
    END IF;

    IF NEW.primary_intent_set_pk IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT intent_set.tag_fingerprint, intent_set.previewed_at
      INTO new_fingerprint, new_previewed_at
    FROM nlp.venture_intent_set intent_set
    WHERE intent_set.venture_intent_set_pk = NEW.primary_intent_set_pk
      AND intent_set.venture_pk = NEW.primary_venture_pk
      AND intent_set.owner_member_id = NEW.owner_member_id;

    IF new_fingerprint IS NULL OR new_previewed_at IS NULL THEN
        RAISE EXCEPTION 'A previewed intent with a canonical tag fingerprint is required.';
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.primary_intent_set_pk IS NOT NULL THEN
        SELECT intent_set.tag_fingerprint INTO old_fingerprint
        FROM nlp.venture_intent_set intent_set
        WHERE intent_set.venture_intent_set_pk = OLD.primary_intent_set_pk;

        IF old_fingerprint IS NOT NULL AND old_fingerprint = new_fingerprint THEN
            NEW.primary_context_changed_at := OLD.primary_context_changed_at;
            RETURN NEW;
        END IF;

        IF OLD.primary_context_changed_at IS NOT NULL
           AND OLD.primary_context_changed_at > CURRENT_TIMESTAMP - interval '24 hours' THEN
            RAISE EXCEPTION 'Primary SCI intent can change at most once every 24 hours.';
        END IF;
    END IF;

    NEW.primary_context_changed_at := CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS enforce_primary_sci_intent_change ON social.sci_member_state;
CREATE TRIGGER enforce_primary_sci_intent_change
BEFORE INSERT OR UPDATE
ON social.sci_member_state
FOR EACH ROW EXECUTE FUNCTION social.enforce_primary_sci_intent_change();

CREATE TABLE IF NOT EXISTS social.sci_goal (
    sci_goal_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    goal_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    goal_value int NOT NULL DEFAULT 1500,
    goal_sequence int NOT NULL DEFAULT 1,
    goal_source varchar(16) NOT NULL DEFAULT 'SYSTEM',
    owner_type varchar(20) NOT NULL DEFAULT 'INDIVIDUAL',
    product_config_id varchar(64) NOT NULL DEFAULT 'SCI_PRODUCT_V1',
    target_at timestamptz NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    achieved_at timestamptz NULL,
    replaced_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_goal PRIMARY KEY (sci_goal_pk),
    CONSTRAINT ux_sci_goal_id UNIQUE (goal_id),
    CONSTRAINT ux_sci_goal_owner_sequence UNIQUE (owner_member_id, goal_sequence),
    CONSTRAINT ck_sci_goal_value CHECK (goal_value >= 1500),
    CONSTRAINT ck_sci_goal_sequence CHECK (goal_sequence > 0),
    CONSTRAINT ck_sci_goal_source CHECK (goal_source = 'SYSTEM'),
    CONSTRAINT ck_sci_goal_owner_type CHECK (owner_type = 'INDIVIDUAL'),
    CONSTRAINT ck_sci_goal_status CHECK (status IN ('ACTIVE','REPLACED','COMPLETED'))
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_goal_active_owner
    ON social.sci_goal (owner_member_id) WHERE status = 'ACTIVE';

CREATE TABLE IF NOT EXISTS social.sci_goal_milestone (
    sci_goal_milestone_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    milestone_id varchar(64) NOT NULL,
    sci_goal_pk bigint NOT NULL,
    milestone_percent smallint NOT NULL,
    reached_at timestamptz NOT NULL,
    notification_id varchar(64) NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_goal_milestone PRIMARY KEY (sci_goal_milestone_pk),
    CONSTRAINT ux_sci_goal_milestone_id UNIQUE (milestone_id),
    CONSTRAINT ux_sci_goal_milestone_goal_percent UNIQUE (sci_goal_pk, milestone_percent),
    CONSTRAINT ck_sci_goal_milestone_percent CHECK (milestone_percent IN (25,50,75,100))
);

CREATE TABLE IF NOT EXISTS social.sci_contact_projection (
    sci_contact_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    projection_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    primary_venture_pk bigint NOT NULL,
    lifecycle_state varchar(20) NOT NULL,
    match_score smallint NULL,
    band varchar(16) NOT NULL,
    is_estimated boolean NOT NULL DEFAULT false,
    counts_in_sci boolean NOT NULL DEFAULT false,
    counts_in_potential boolean NOT NULL DEFAULT false,
    projection_state varchar(20) NOT NULL DEFAULT 'ACTIVE',
    frozen_at timestamptz NULL,
    freeze_reason varchar(24) NULL,
    layer_code varchar(32) NULL,
    layer_ordinal smallint NULL,
    outcome_points numeric(8,2) NOT NULL DEFAULT 0,
    tie_strength numeric(6,3) NOT NULL DEFAULT 0,
    reason_code varchar(64) NULL,
    explanation_json jsonb NULL,
    scorer_version varchar(128) NULL,
    scoring_config_id varchar(64) NULL,
    score_row_version bigint NULL,
    projection_version bigint NOT NULL,
    score_calculated_at timestamptz NULL,
    last_activity_at timestamptz NULL,
    as_of timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_contact_projection PRIMARY KEY (sci_contact_projection_pk),
    CONSTRAINT ux_sci_contact_projection_id UNIQUE (projection_id),
    CONSTRAINT ux_sci_contact_projection_owner_link UNIQUE (owner_member_id, contact_link_pk),
    CONSTRAINT ck_sci_contact_projection_lifecycle CHECK (lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED','REMOVED')),
    CONSTRAINT ck_sci_contact_projection_score CHECK (match_score IS NULL OR match_score BETWEEN 0 AND 100),
    CONSTRAINT ck_sci_contact_projection_band CHECK (band IN ('REPOSITORY','WAITLIST','NETWORK')),
    CONSTRAINT ck_sci_contact_projection_membership CHECK (
        NOT (counts_in_sci AND counts_in_potential)
        AND (NOT counts_in_sci OR projection_state = 'ACTIVE' AND lifecycle_state = 'CONNECTED' AND band = 'NETWORK' AND NOT is_estimated)
        AND (NOT counts_in_potential OR projection_state = 'ACTIVE' AND lifecycle_state <> 'CONNECTED' AND lifecycle_state <> 'REMOVED' AND band = 'NETWORK')
    ),
    CONSTRAINT ck_sci_contact_projection_state CHECK (
        (projection_state = 'ACTIVE' AND frozen_at IS NULL AND freeze_reason IS NULL)
        OR (projection_state IN ('FROZEN','FORMER_MEMBER') AND frozen_at IS NOT NULL AND freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER') AND NOT counts_in_sci AND NOT counts_in_potential)
    ),
    CONSTRAINT ck_sci_contact_projection_layer CHECK (
        (layer_code IS NULL AND layer_ordinal IS NULL)
        OR (counts_in_sci AND outcome_points > 0 AND layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK') AND layer_ordinal BETWEEN 1 AND 5)
    ),
    CONSTRAINT ck_sci_contact_projection_values CHECK (outcome_points >= 0 AND tie_strength BETWEEN 0 AND 100 AND projection_version > 0)
);
CREATE INDEX IF NOT EXISTS ix_sci_contact_projection_owner_band
    ON social.sci_contact_projection (owner_member_id, band, match_score DESC, sci_contact_projection_pk DESC);
CREATE INDEX IF NOT EXISTS ix_sci_contact_projection_owner_layer
    ON social.sci_contact_projection (owner_member_id, layer_ordinal, tie_strength DESC, sci_contact_projection_pk DESC)
    WHERE layer_ordinal IS NOT NULL;

CREATE TABLE IF NOT EXISTS social.sci_summary_projection (
    sci_summary_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    summary_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    sci_count int NOT NULL DEFAULT 0,
    potential_count int NOT NULL DEFAULT 0,
    waitlist_count int NOT NULL DEFAULT 0,
    repository_count int NOT NULL DEFAULT 0,
    total_contact_count int NOT NULL DEFAULT 0,
    core_count int NOT NULL DEFAULT 0,
    month_change int NOT NULL DEFAULT 0,
    intent_update_count int NOT NULL DEFAULT 0,
    projection_status varchar(20) NOT NULL DEFAULT 'EMPTY',
    projection_version bigint NOT NULL DEFAULT 0,
    scorer_version varchar(128) NULL,
    scoring_config_id varchar(64) NULL,
    as_of timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_summary_projection PRIMARY KEY (sci_summary_projection_pk),
    CONSTRAINT ux_sci_summary_projection_id UNIQUE (summary_id),
    CONSTRAINT ux_sci_summary_projection_owner UNIQUE (owner_member_id),
    CONSTRAINT ck_sci_summary_projection_counts CHECK (
        sci_count >= 0 AND potential_count >= 0 AND waitlist_count >= 0 AND repository_count >= 0
        AND total_contact_count >= 0 AND core_count >= 0 AND intent_update_count >= 0
        AND sci_count + potential_count + waitlist_count + repository_count = total_contact_count
    ),
    CONSTRAINT ck_sci_summary_projection_status CHECK (projection_status IN ('EMPTY','READY','RECALCULATING','FAILED')),
    CONSTRAINT ck_sci_summary_projection_version CHECK (projection_version >= 0)
);

CREATE TABLE IF NOT EXISTS social.sci_snapshot (
    sci_snapshot_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    snapshot_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    snapshot_kind varchar(20) NOT NULL,
    snapshot_bucket_at timestamptz NOT NULL,
    primary_intent_set_pk bigint NULL,
    sci_count int NOT NULL,
    potential_count int NOT NULL,
    waitlist_count int NOT NULL,
    repository_count int NOT NULL,
    core_count int NOT NULL,
    projection_version bigint NOT NULL,
    scoring_config_id varchar(64) NULL,
    captured_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_snapshot PRIMARY KEY (sci_snapshot_pk),
    CONSTRAINT ux_sci_snapshot_id UNIQUE (snapshot_id),
    CONSTRAINT ck_sci_snapshot_kind CHECK (snapshot_kind IN ('DAILY','INTENT_CHANGE','CONNECTION_CHANGE')),
    CONSTRAINT ck_sci_snapshot_counts CHECK (
        sci_count >= 0 AND potential_count >= 0 AND waitlist_count >= 0
        AND repository_count >= 0 AND core_count >= 0 AND projection_version > 0
    )
);
CREATE INDEX IF NOT EXISTS ix_sci_snapshot_owner_time
    ON social.sci_snapshot (owner_member_id, snapshot_bucket_at DESC, sci_snapshot_pk DESC);

CREATE TABLE IF NOT EXISTS social.sci_band_change (
    sci_band_change_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    band_change_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    cause_event_id varchar(64) NOT NULL,
    from_score smallint NULL,
    to_score smallint NULL,
    from_band varchar(16) NULL,
    to_band varchar(16) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    scoring_config_id varchar(64) NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_band_change PRIMARY KEY (sci_band_change_pk),
    CONSTRAINT ux_sci_band_change_id UNIQUE (band_change_id),
    CONSTRAINT ux_sci_band_change_event_link UNIQUE (cause_event_id, contact_link_pk),
    CONSTRAINT ck_sci_band_change_scores CHECK ((from_score IS NULL OR from_score BETWEEN 0 AND 100) AND (to_score IS NULL OR to_score BETWEEN 0 AND 100)),
    CONSTRAINT ck_sci_band_change_bands CHECK ((from_band IS NULL OR from_band IN ('REPOSITORY','WAITLIST','NETWORK')) AND to_band IN ('REPOSITORY','WAITLIST','NETWORK'))
);
CREATE INDEX IF NOT EXISTS ix_sci_band_change_owner_time
    ON social.sci_band_change (owner_member_id, occurred_at DESC, sci_band_change_pk DESC);

CREATE TABLE IF NOT EXISTS social.relationship_outcome (
    relationship_outcome_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    outcome_id varchar(64) NOT NULL,
    outcome_type varchar(20) NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'PENDING',
    initiated_by_member_id varchar(64) NOT NULL,
    occurred_at timestamptz NOT NULL,
    confirmation_due_at timestamptz NOT NULL,
    verified_at timestamptz NULL,
    withdrawal_due_at timestamptz NULL,
    valid_until timestamptz NULL,
    optional_value_ciphertext bytea NULL,
    result_type varchar(32) NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_relationship_outcome PRIMARY KEY (relationship_outcome_pk),
    CONSTRAINT ux_relationship_outcome_id UNIQUE (outcome_id),
    CONSTRAINT ck_relationship_outcome_type CHECK (outcome_type IN ('MEETING','INTRODUCTION','RESULT')),
    CONSTRAINT ck_relationship_outcome_status CHECK (status IN ('PENDING','VERIFIED','DENIED','WITHDRAWN','CORRECTED','EXPIRED')),
    CONSTRAINT ck_relationship_outcome_dates CHECK (
        confirmation_due_at = occurred_at + CASE outcome_type
            WHEN 'MEETING' THEN interval '7 days'
            WHEN 'INTRODUCTION' THEN interval '14 days'
            WHEN 'RESULT' THEN interval '30 days'
        END
        AND (
            status IN ('PENDING','DENIED','EXPIRED')
            OR verified_at IS NOT NULL
               AND withdrawal_due_at = verified_at + interval '30 days'
               AND valid_until = verified_at + interval '12 months'
        )
    ),
    CONSTRAINT ck_relationship_outcome_result CHECK ((outcome_type = 'RESULT') = (result_type IS NOT NULL))
);

CREATE TABLE IF NOT EXISTS social.relationship_outcome_party (
    relationship_outcome_party_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_outcome_pk bigint NOT NULL,
    member_id varchar(64) NOT NULL,
    party_role varchar(24) NOT NULL,
    points_awarded numeric(6,2) NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_relationship_outcome_party PRIMARY KEY (relationship_outcome_party_pk),
    CONSTRAINT ux_relationship_outcome_party UNIQUE (relationship_outcome_pk, member_id, party_role),
    CONSTRAINT ck_relationship_outcome_party_role CHECK (party_role IN ('INITIATOR','PARTICIPANT','INTRODUCER','COMPANY_APPROVER')),
    CONSTRAINT ck_relationship_outcome_party_points CHECK (points_awarded IN (0,1,2,3))
);

CREATE TABLE IF NOT EXISTS social.relationship_outcome_confirmation (
    relationship_outcome_confirmation_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    confirmation_id varchar(64) NOT NULL,
    relationship_outcome_pk bigint NOT NULL,
    actor_member_id varchar(64) NULL,
    second_actor_member_id varchar(64) NULL,
    actor_type varchar(24) NOT NULL,
    decision varchar(16) NOT NULL,
    idempotency_key varchar(128) NOT NULL,
    evidence_ciphertext bytea NULL,
    parties_notified_at timestamptz NULL,
    decided_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_relationship_outcome_confirmation PRIMARY KEY (relationship_outcome_confirmation_pk),
    CONSTRAINT ux_relationship_outcome_confirmation_id UNIQUE (confirmation_id),
    CONSTRAINT ck_relationship_outcome_confirmation_actor CHECK (actor_type IN ('MEMBER','COMPANY_APPROVER','SUPPORT')),
    CONSTRAINT ck_relationship_outcome_confirmation_decision CHECK (decision IN ('CONFIRM','DENY','WITHDRAW','CORRECT')),
    CONSTRAINT ck_relationship_outcome_confirmation_member CHECK (
        actor_type NOT IN ('MEMBER','SUPPORT') OR actor_member_id IS NOT NULL
    ),
    CONSTRAINT ck_relationship_outcome_confirmation_support CHECK (
        actor_type <> 'SUPPORT'
        OR second_actor_member_id IS NOT NULL AND second_actor_member_id <> actor_member_id AND parties_notified_at IS NOT NULL
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_relationship_outcome_confirmation_idempotency
    ON social.relationship_outcome_confirmation (actor_type, actor_member_id, idempotency_key) NULLS NOT DISTINCT;

CREATE TABLE IF NOT EXISTS social.sci_relationship_projection (
    sci_relationship_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_projection_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    rolling_points numeric(8,2) NOT NULL DEFAULT 0,
    verified_outcome_count int NOT NULL DEFAULT 0,
    has_introduction boolean NOT NULL DEFAULT false,
    has_result boolean NOT NULL DEFAULT false,
    tie_strength numeric(6,3) NOT NULL DEFAULT 0,
    layer_code varchar(32) NULL,
    layer_ordinal smallint NULL,
    last_activity_at timestamptz NULL,
    quiet_since timestamptz NULL,
    projection_status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    frozen_at timestamptz NULL,
    freeze_reason varchar(24) NULL,
    calculated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_relationship_projection PRIMARY KEY (sci_relationship_projection_pk),
    CONSTRAINT ux_sci_relationship_projection_id UNIQUE (relationship_projection_id),
    CONSTRAINT ux_sci_relationship_projection_owner_link UNIQUE (owner_member_id, contact_link_pk),
    CONSTRAINT ck_sci_relationship_projection_values CHECK (rolling_points >= 0 AND verified_outcome_count >= 0 AND tie_strength BETWEEN 0 AND 100),
    CONSTRAINT ck_sci_relationship_projection_layer CHECK (
        (layer_code IS NULL AND layer_ordinal IS NULL AND verified_outcome_count = 0)
        OR (verified_outcome_count > 0 AND rolling_points > 0
            AND layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK')
            AND layer_ordinal BETWEEN 1 AND 5)
    ),
    CONSTRAINT ck_sci_relationship_projection_status CHECK (
        (projection_status = 'ACTIVE' AND frozen_at IS NULL AND freeze_reason IS NULL)
        OR (projection_status = 'FROZEN' AND frozen_at IS NOT NULL AND freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER'))
    )
);

-- Non-PII frozen history survives removal of operational contact/account rows. Core
-- writes this snapshot in the same transaction that freezes or anonymizes a link.
CREATE TABLE IF NOT EXISTS social.sci_relationship_history (
    sci_relationship_history_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_history_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    subject_reference_id varchar(64) NOT NULL,
    former_contact_link_id varchar(64) NULL,
    display_state varchar(20) NOT NULL,
    freeze_reason varchar(24) NOT NULL,
    last_match_score smallint NULL,
    last_band varchar(16) NULL,
    last_layer_code varchar(32) NULL,
    last_layer_ordinal smallint NULL,
    last_outcome_points numeric(8,2) NOT NULL DEFAULT 0,
    last_activity_at timestamptz NULL,
    frozen_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_relationship_history PRIMARY KEY (sci_relationship_history_pk),
    CONSTRAINT ux_sci_relationship_history_id UNIQUE (relationship_history_id),
    CONSTRAINT ux_sci_relationship_history_owner_subject UNIQUE (owner_member_id, subject_reference_id),
    CONSTRAINT ck_sci_relationship_history_display CHECK (display_state IN ('FROZEN','FORMER_MEMBER')),
    CONSTRAINT ck_sci_relationship_history_reason CHECK (freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER')),
    CONSTRAINT ck_sci_relationship_history_values CHECK (
        (last_match_score IS NULL OR last_match_score BETWEEN 0 AND 100)
        AND (last_band IS NULL OR last_band IN ('REPOSITORY','WAITLIST','NETWORK'))
        AND (
            last_layer_code IS NULL AND last_layer_ordinal IS NULL
            OR last_layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK')
               AND last_layer_ordinal BETWEEN 1 AND 5
        )
        AND last_outcome_points >= 0
    )
);
CREATE INDEX IF NOT EXISTS ix_sci_relationship_history_owner_time
    ON social.sci_relationship_history (owner_member_id, frozen_at DESC, sci_relationship_history_pk DESC);

CREATE TABLE IF NOT EXISTS social.sci_reach_out_projection (
    sci_reach_out_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    recommendation_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    projection_version bigint NOT NULL,
    generated_at timestamptz NOT NULL,
    reason_code varchar(32) NOT NULL,
    match_score smallint NOT NULL,
    relevance_score numeric(8,7) NOT NULL,
    member_threshold smallint NOT NULL,
    rank int NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    dismissed_until timestamptz NULL,
    acted_at timestamptz NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_reach_out_projection PRIMARY KEY (sci_reach_out_projection_pk),
    CONSTRAINT ux_sci_reach_out_projection_id UNIQUE (recommendation_id),
    CONSTRAINT ux_sci_reach_out_projection_version_rank UNIQUE (owner_member_id, projection_version, rank),
    CONSTRAINT ux_sci_reach_out_projection_version_contact UNIQUE (owner_member_id, projection_version, contact_link_pk),
    CONSTRAINT ck_sci_reach_out_projection_reason CHECK (reason_code IN ('INTENT_UPDATED','SHARED_EVENT','QUIET_TIE')),
    CONSTRAINT ck_sci_reach_out_projection_score CHECK (
        match_score BETWEEN 30 AND 100 AND match_score >= member_threshold
        AND relevance_score BETWEEN 0 AND 1 AND member_threshold BETWEEN 30 AND 100
    ),
    CONSTRAINT ck_sci_reach_out_projection_rank CHECK (rank > 0 AND projection_version > 0),
    CONSTRAINT ck_sci_reach_out_projection_status CHECK (status IN ('ACTIVE','DISMISSED','ACTED','EXPIRED')),
    CONSTRAINT ck_sci_reach_out_projection_expiry CHECK (expires_at > generated_at)
);
CREATE INDEX IF NOT EXISTS ix_sci_reach_out_projection_owner_active
    ON social.sci_reach_out_projection (owner_member_id, projection_version DESC, rank)
    WHERE status = 'ACTIVE';

-- Blocking is a synchronous privacy/business boundary. Freeze both directional
-- relationship projections in the member-block transaction; removing the block
-- deliberately has no reverse transition and therefore never reconnects.
CREATE OR REPLACE FUNCTION social.freeze_sci_on_member_block()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, social
AS $function$
BEGIN
    INSERT INTO social.sci_relationship_history (
        relationship_history_id, owner_member_id, subject_reference_id,
        former_contact_link_id, display_state, freeze_reason, last_match_score,
        last_band, last_layer_code, last_layer_ordinal, last_outcome_points,
        last_activity_at, frozen_at)
    SELECT 'history_' || substr(md5(link.owner_member_id || ':' || link.contact_member_id),1,32),
           link.owner_member_id, link.contact_member_id, link.link_id, 'FROZEN', 'BLOCKED',
           contact.match_score, contact.band, relationship.layer_code,
           relationship.layer_ordinal, COALESCE(relationship.rolling_points,0),
           relationship.last_activity_at, CURRENT_TIMESTAMP
    FROM social.contact_link link
    LEFT JOIN social.sci_contact_projection contact
      ON contact.owner_member_id=link.owner_member_id AND contact.contact_link_pk=link.contact_link_pk
    LEFT JOIN social.sci_relationship_projection relationship
      ON relationship.owner_member_id=link.owner_member_id AND relationship.contact_link_pk=link.contact_link_pk
    WHERE (link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
       OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id)
    ON CONFLICT (owner_member_id, subject_reference_id) DO UPDATE SET
        former_contact_link_id=EXCLUDED.former_contact_link_id,
        display_state='FROZEN', freeze_reason='BLOCKED',
        last_match_score=EXCLUDED.last_match_score, last_band=EXCLUDED.last_band,
        last_layer_code=EXCLUDED.last_layer_code, last_layer_ordinal=EXCLUDED.last_layer_ordinal,
        last_outcome_points=EXCLUDED.last_outcome_points,
        last_activity_at=EXCLUDED.last_activity_at, frozen_at=EXCLUDED.frozen_at;

    UPDATE social.contact_link
    SET lifecycle_state='REMOVED', history_frozen_at=CURRENT_TIMESTAMP,
        history_freeze_reason='BLOCKED', display_state='FROZEN',
        last_transition_at=CURRENT_TIMESTAMP, updated_at=CURRENT_TIMESTAMP
    WHERE (owner_member_id=NEW.blocker_member_id AND contact_member_id=NEW.blocked_member_id)
       OR (owner_member_id=NEW.blocked_member_id AND contact_member_id=NEW.blocker_member_id);

    UPDATE social.sci_contact_projection projection
    SET lifecycle_state='REMOVED', counts_in_sci=false, counts_in_potential=false,
        projection_state='FROZEN', frozen_at=CURRENT_TIMESTAMP,
        freeze_reason='BLOCKED', as_of=CURRENT_TIMESTAMP, updated_at=CURRENT_TIMESTAMP
    FROM social.contact_link link
    WHERE link.contact_link_pk=projection.contact_link_pk
      AND link.owner_member_id=projection.owner_member_id
      AND ((link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
        OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id));

    UPDATE social.sci_relationship_projection projection
    SET projection_status='FROZEN', frozen_at=CURRENT_TIMESTAMP,
        freeze_reason='BLOCKED', updated_at=CURRENT_TIMESTAMP
    FROM social.contact_link link
    WHERE link.contact_link_pk=projection.contact_link_pk
      AND link.owner_member_id=projection.owner_member_id
      AND ((link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
        OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id));

    UPDATE social.sci_summary_projection summary
    SET sci_count=totals.sci_count,
        potential_count=totals.potential_count,
        waitlist_count=totals.waitlist_count,
        repository_count=totals.repository_count,
        total_contact_count=totals.total_contact_count,
        core_count=totals.core_count,
        as_of=CURRENT_TIMESTAMP,
        updated_at=CURRENT_TIMESTAMP
    FROM (
        SELECT owner.owner_member_id,
               count(contact.contact_link_pk) FILTER (WHERE contact.counts_in_sci)::int AS sci_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='NETWORK' AND NOT contact.counts_in_sci)::int AS potential_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='WAITLIST')::int AS waitlist_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='REPOSITORY')::int AS repository_count,
               count(contact.contact_link_pk)::int AS total_contact_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.layer_ordinal=1)::int AS core_count
        FROM (VALUES (NEW.blocker_member_id),(NEW.blocked_member_id)) owner(owner_member_id)
        LEFT JOIN social.sci_contact_projection contact
          ON contact.owner_member_id=owner.owner_member_id AND contact.projection_state='ACTIVE'
        GROUP BY owner.owner_member_id
    ) totals
    WHERE summary.owner_member_id=totals.owner_member_id;

    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS freeze_sci_on_member_block ON social.member_block;
CREATE TRIGGER freeze_sci_on_member_block
AFTER INSERT ON social.member_block
FOR EACH ROW EXECUTE FUNCTION social.freeze_sci_on_member_block();

-- Derived estimation data contains no name, phone or email. It is the only imported-
-- contact data the NLP worker can access directly.
CREATE TABLE IF NOT EXISTS nlp.sci_estimated_contact_embedding (
    sci_estimated_contact_embedding_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    estimated_embedding_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    input_hash char(64) NOT NULL,
    model_version varchar(128) NOT NULL,
    preprocessing_version varchar(128) NOT NULL,
    dimensions int NOT NULL DEFAULT 1536,
    embedding vector(1536) NOT NULL,
    structured_profile_json jsonb NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'ACTIVE',
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_estimated_contact_embedding PRIMARY KEY (sci_estimated_contact_embedding_pk),
    CONSTRAINT ux_sci_estimated_contact_embedding_id UNIQUE (estimated_embedding_id),
    CONSTRAINT ux_sci_estimated_contact_embedding_version UNIQUE (contact_link_pk, model_version, input_hash),
    CONSTRAINT ck_sci_estimated_contact_embedding_dimensions CHECK (dimensions = 1536),
    CONSTRAINT ck_sci_estimated_contact_embedding_status CHECK (status IN ('ACTIVE','SUPERSEDED','FAILED'))
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_estimated_contact_embedding_active
    ON nlp.sci_estimated_contact_embedding (contact_link_pk, model_version)
    WHERE status = 'ACTIVE';

-- Immutable score-run evidence allows v2 to shadow v1 without overwriting the
-- production score row. Promotion to the current score is explicit.
CREATE TABLE IF NOT EXISTS nlp.sci_link_score_history (
    sci_link_score_history_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    score_run_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    owner_intent_set_pk bigint NOT NULL,
    contact_intent_set_pk bigint NULL,
    sci_scoring_config_pk bigint NOT NULL,
    semantic_component numeric(8,7) NOT NULL,
    complementarity_component numeric(8,7) NOT NULL,
    recency_component numeric(8,7) NOT NULL,
    raw_fit numeric(8,7) NOT NULL,
    match_score smallint NOT NULL,
    band varchar(16) NOT NULL,
    is_estimated boolean NOT NULL DEFAULT false,
    explanation_json jsonb NULL,
    model_version varchar(128) NOT NULL,
    preprocessing_version varchar(128) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    cause_event_id varchar(64) NOT NULL,
    promoted_to_current boolean NOT NULL DEFAULT false,
    scored_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_link_score_history PRIMARY KEY (sci_link_score_history_pk),
    CONSTRAINT ux_sci_link_score_history_run UNIQUE (score_run_id),
    CONSTRAINT ck_sci_link_score_history_components CHECK (
        semantic_component BETWEEN 0 AND 1 AND complementarity_component BETWEEN 0 AND 1
        AND recency_component BETWEEN 0 AND 1 AND raw_fit BETWEEN 0 AND 1 AND match_score BETWEEN 0 AND 100
    ),
    CONSTRAINT ck_sci_link_score_history_band CHECK (band IN ('REPOSITORY','WAITLIST','NETWORK'))
);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_history_owner_time
    ON nlp.sci_link_score_history (owner_member_id, scored_at DESC, sci_link_score_history_pk DESC);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_history_link_version
    ON nlp.sci_link_score_history (contact_link_pk, scorer_version, scored_at DESC);

-- Foreign keys are added after table creation so the body remains rerunnable.
SELECT ops.add_constraint_if_missing('core', 'member_discovery_preference', 'fk_member_discovery_preference_member',
    $constraint$FOREIGN KEY (member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_venture_owner',
    $constraint$FOREIGN KEY (primary_venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_intent_owner',
    $constraint$FOREIGN KEY (primary_intent_set_pk, owner_member_id) REFERENCES nlp.venture_intent_set (venture_intent_set_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_primary_scope',
    $constraint$FOREIGN KEY (primary_intent_set_pk, primary_venture_pk, owner_member_id) REFERENCES nlp.venture_intent_set (venture_intent_set_pk, venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal', 'fk_sci_goal_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal_milestone', 'fk_sci_goal_milestone_goal',
    $constraint$FOREIGN KEY (sci_goal_pk) REFERENCES social.sci_goal (sci_goal_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal_milestone', 'fk_sci_goal_milestone_notification',
    $constraint$FOREIGN KEY (notification_id) REFERENCES notification.notification (notification_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_contact_projection', 'fk_sci_contact_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_contact_projection', 'fk_sci_contact_projection_venture_owner',
    $constraint$FOREIGN KEY (primary_venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_summary_projection', 'fk_sci_summary_projection_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_snapshot', 'fk_sci_snapshot_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_snapshot', 'fk_sci_snapshot_intent',
    $constraint$FOREIGN KEY (primary_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_band_change', 'fk_sci_band_change_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome', 'fk_relationship_outcome_initiator',
    $constraint$FOREIGN KEY (initiated_by_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_party', 'fk_relationship_outcome_party_outcome',
    $constraint$FOREIGN KEY (relationship_outcome_pk) REFERENCES social.relationship_outcome (relationship_outcome_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_party', 'fk_relationship_outcome_party_member',
    $constraint$FOREIGN KEY (member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_outcome',
    $constraint$FOREIGN KEY (relationship_outcome_pk) REFERENCES social.relationship_outcome (relationship_outcome_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_member',
    $constraint$FOREIGN KEY (actor_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_second_member',
    $constraint$FOREIGN KEY (second_actor_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_relationship_projection', 'fk_sci_relationship_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_relationship_history', 'fk_sci_relationship_history_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_reach_out_projection', 'fk_sci_reach_out_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_estimated_contact_embedding', 'fk_sci_estimated_embedding_link',
    $constraint$FOREIGN KEY (contact_link_pk) REFERENCES social.contact_link (contact_link_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_estimated_contact_embedding', 'fk_sci_estimated_embedding_model',
    $constraint$FOREIGN KEY (model_version) REFERENCES nlp.nlp_model_version (model_version)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_owner_intent',
    $constraint$FOREIGN KEY (owner_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_contact_intent',
    $constraint$FOREIGN KEY (contact_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_config',
    $constraint$FOREIGN KEY (sci_scoring_config_pk) REFERENCES nlp.sci_scoring_config (sci_scoring_config_pk)$constraint$);

-- Eligibility is bounded before exact cosine is applied. Both Connected and
-- Potential lifecycle states are returned; lifecycle determines whether a Network
-- score counts in SCI after scoring, not whether the contact may be scored.
CREATE OR REPLACE FUNCTION nlp.get_sci_v2_scoring_candidates(
    p_owner_member_id varchar(64),
    p_after_link_pk bigint DEFAULT 0,
    p_max_rows int DEFAULT 200
)
RETURNS TABLE (
    contact_link_pk bigint,
    link_id varchar(64),
    contact_member_id varchar(64),
    lifecycle_state varchar(20),
    owner_venture_pk bigint,
    owner_intent_set_pk bigint,
    contact_intent_set_pk bigint,
    owner_structured_intent jsonb,
    contact_structured_intent jsonb,
    forward_cosine_distance double precision,
    reverse_cosine_distance double precision,
    is_estimated boolean,
    contact_intent_updated_at timestamptz,
    model_version varchar(128),
    preprocessing_version varchar(128)
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, core, iam, social, nlp
AS $function$
BEGIN
    IF p_max_rows NOT BETWEEN 50 AND 200 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'max_rows must be between 50 and 200.';
    END IF;
    IF p_after_link_pk < 0 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'after_link_pk cannot be negative.';
    END IF;

    RETURN QUERY
    WITH owner_scope AS MATERIALIZED (
        SELECT state.primary_venture_pk AS venture_pk,
               intent_set.venture_intent_set_pk,
               intent_set.structured_intent_json,
               offer_embedding.embedding AS offer_embedding,
               want_embedding.embedding AS want_embedding,
               offer_embedding.model_version,
               offer_intent.preprocessing_version
        FROM social.sci_member_state state
        JOIN nlp.venture_intent_set intent_set
          ON intent_set.venture_intent_set_pk = state.primary_intent_set_pk
         AND intent_set.venture_pk = state.primary_venture_pk
         AND intent_set.owner_member_id = state.owner_member_id
         AND intent_set.status = 'ACTIVE'
        JOIN nlp.nlp_intent offer_intent
          ON offer_intent.venture_intent_set_pk = intent_set.venture_intent_set_pk
         AND offer_intent.intent_type = 'OFFER'
         AND offer_intent.status = 'MATCH_READY'
        JOIN nlp.nlp_embedding offer_embedding
          ON offer_embedding.intent_id = offer_intent.intent_id
         AND offer_embedding.status = 'ACTIVE'
         AND offer_embedding.normalized_hash = offer_intent.normalized_hash
        JOIN nlp.nlp_intent want_intent
          ON want_intent.venture_intent_set_pk = intent_set.venture_intent_set_pk
         AND want_intent.intent_type = 'WANT'
         AND want_intent.status = 'MATCH_READY'
         AND want_intent.preprocessing_version = offer_intent.preprocessing_version
        JOIN nlp.nlp_embedding want_embedding
          ON want_embedding.intent_id = want_intent.intent_id
         AND want_embedding.status = 'ACTIVE'
         AND want_embedding.normalized_hash = want_intent.normalized_hash
         AND want_embedding.model_version = offer_embedding.model_version
        JOIN nlp.nlp_model_version model
          ON model.model_version = offer_embedding.model_version
         AND model.status = 'ACTIVE'
         AND model.dimensions = 1536
         AND model.preprocessing_version = offer_intent.preprocessing_version
        WHERE state.owner_member_id = p_owner_member_id
          AND state.primary_venture_pk IS NOT NULL
          AND state.primary_intent_set_pk IS NOT NULL
        LIMIT 1
    ), eligible_links AS MATERIALIZED (
        SELECT link.contact_link_pk, link.link_id, link.contact_member_id, link.lifecycle_state
        FROM social.contact_link link
        JOIN social.contact_record record ON record.contact_record_pk = link.contact_record_pk
        CROSS JOIN owner_scope
        WHERE link.owner_member_id = p_owner_member_id
          AND link.lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED')
          AND record.status = 'ACTIVE'
          AND (link.lifecycle_state = 'CONNECTED' OR record.expires_at IS NULL OR record.expires_at > CURRENT_TIMESTAMP)
          AND link.contact_link_pk > p_after_link_pk
          AND NOT EXISTS (
              SELECT 1 FROM social.member_block block
              WHERE block.removed_at IS NULL
                AND link.contact_member_id IS NOT NULL
                AND ((block.blocker_member_id = p_owner_member_id AND block.blocked_member_id = link.contact_member_id)
                  OR (block.blocker_member_id = link.contact_member_id AND block.blocked_member_id = p_owner_member_id))
          )
        ORDER BY link.contact_link_pk
        LIMIT p_max_rows
    )
    SELECT link.contact_link_pk, link.link_id, link.contact_member_id, link.lifecycle_state,
           owner.venture_pk, owner.venture_intent_set_pk, real_contact.contact_intent_set_pk,
           owner.structured_intent_json, COALESCE(real_contact.structured_intent_json, estimated.structured_profile_json),
           COALESCE(real_contact.forward_distance, estimated.forward_distance), real_contact.reverse_distance,
           real_contact.contact_intent_set_pk IS NULL,
           real_contact.intent_updated_at,
           owner.model_version, owner.preprocessing_version
    FROM eligible_links link
    CROSS JOIN owner_scope owner
    LEFT JOIN LATERAL (
        SELECT contact_set.venture_intent_set_pk AS contact_intent_set_pk,
               contact_set.structured_intent_json,
               contact_set.updated_at AS intent_updated_at,
               (owner.want_embedding <=> contact_offer_embedding.embedding)::double precision AS forward_distance,
               (owner.offer_embedding <=> contact_want_embedding.embedding)::double precision AS reverse_distance
        FROM social.sci_member_state contact_state
        JOIN nlp.venture_intent_set contact_set
          ON contact_set.venture_intent_set_pk = contact_state.primary_intent_set_pk
         AND contact_set.venture_pk = contact_state.primary_venture_pk
         AND contact_set.owner_member_id = contact_state.owner_member_id
         AND contact_set.status = 'ACTIVE'
        JOIN nlp.nlp_intent contact_offer
          ON contact_offer.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND contact_offer.intent_type = 'OFFER'
         AND contact_offer.status = 'MATCH_READY'
         AND contact_offer.preprocessing_version = owner.preprocessing_version
        JOIN nlp.nlp_embedding contact_offer_embedding
          ON contact_offer_embedding.intent_id = contact_offer.intent_id
         AND contact_offer_embedding.model_version = owner.model_version
         AND contact_offer_embedding.normalized_hash = contact_offer.normalized_hash
         AND contact_offer_embedding.status = 'ACTIVE'
        JOIN nlp.nlp_intent contact_want
          ON contact_want.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND contact_want.intent_type = 'WANT'
         AND contact_want.status = 'MATCH_READY'
         AND contact_want.preprocessing_version = owner.preprocessing_version
        JOIN nlp.nlp_embedding contact_want_embedding
          ON contact_want_embedding.intent_id = contact_want.intent_id
         AND contact_want_embedding.model_version = owner.model_version
         AND contact_want_embedding.normalized_hash = contact_want.normalized_hash
         AND contact_want_embedding.status = 'ACTIVE'
        WHERE contact_state.owner_member_id = link.contact_member_id
        LIMIT 1
    ) real_contact ON link.contact_member_id IS NOT NULL
    LEFT JOIN LATERAL (
        SELECT embedding.structured_profile_json,
               (owner.want_embedding <=> embedding.embedding)::double precision AS forward_distance
        FROM nlp.sci_estimated_contact_embedding embedding
        WHERE embedding.contact_link_pk = link.contact_link_pk
          AND embedding.model_version = owner.model_version
          AND embedding.preprocessing_version = owner.preprocessing_version
          AND embedding.status = 'ACTIVE'
        ORDER BY embedding.updated_at DESC, embedding.sci_estimated_contact_embedding_pk DESC
        LIMIT 1
    ) estimated ON real_contact.contact_intent_set_pk IS NULL
    ORDER BY link.contact_link_pk;
END;
$function$;

-- The database recomputes the weighted score and half-up rounding so a worker
-- cannot accidentally apply different thresholds. p_promote_to_current=false is
-- shadow mode; true updates the current score and publishes the v2 event.
CREATE OR REPLACE FUNCTION nlp.apply_sci_link_score_v2(
    p_score_run_id varchar(64),
    p_contact_link_pk bigint,
    p_venture_pk bigint,
    p_owner_intent_set_pk bigint,
    p_contact_intent_set_pk bigint,
    p_scoring_config_id varchar(64),
    p_semantic_component numeric,
    p_complementarity_component numeric,
    p_recency_component numeric,
    p_is_estimated boolean,
    p_explanation_json jsonb,
    p_model_version varchar(128),
    p_preprocessing_version varchar(128),
    p_scorer_version varchar(128),
    p_cause_event_id varchar(64),
    p_scored_at timestamptz,
    p_promote_to_current boolean DEFAULT false
)
RETURNS TABLE (match_score smallint, band varchar(16), promoted boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, core, social, nlp, ops
AS $function$
DECLARE
    v_config nlp.sci_scoring_config%ROWTYPE;
    v_owner_member_id varchar(64);
    v_raw numeric(8,7);
    v_match smallint;
    v_band varchar(16);
BEGIN
    IF p_semantic_component NOT BETWEEN 0 AND 1
       OR p_complementarity_component NOT BETWEEN 0 AND 1
       OR p_recency_component NOT BETWEEN 0 AND 1 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'SCI components must be between zero and one.';
    END IF;

    SELECT * INTO v_config
    FROM nlp.sci_scoring_config
    WHERE scoring_config_id = p_scoring_config_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '23503', MESSAGE = 'SCI scoring configuration not found.';
    END IF;
    IF p_scorer_version <> v_config.scorer_version THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'SCI scorer version does not match its configuration.';
    END IF;
    IF p_promote_to_current AND v_config.status <> 'ACTIVE' THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'Only an active SCI configuration can publish a current score.';
    END IF;
    IF p_is_estimated AND p_recency_component <> v_config.estimated_recency THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Estimated SCI recency must use the configured fixed value.';
    END IF;

    SELECT link.owner_member_id INTO v_owner_member_id
    FROM social.contact_link link
    JOIN core.venture venture
      ON venture.venture_pk = p_venture_pk
     AND venture.owner_member_id = link.owner_member_id
    WHERE link.contact_link_pk = p_contact_link_pk;
    IF v_owner_member_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '23503', MESSAGE = 'SCI link and owner venture do not match.';
    END IF;

    v_raw := round((p_semantic_component * v_config.semantic_weight
                  + p_complementarity_component * v_config.taxonomy_weight
                  + p_recency_component * v_config.recency_weight)::numeric, 7);
    v_match := floor(v_raw * 100 + 0.5)::smallint;
    IF p_is_estimated THEN
        v_match := LEAST(v_match, v_config.estimated_score_cap);
    END IF;
    v_band := CASE
        WHEN v_match >= v_config.network_threshold THEN 'NETWORK'
        WHEN v_match >= v_config.waitlist_threshold THEN 'WAITLIST'
        ELSE 'REPOSITORY'
    END;

    INSERT INTO nlp.sci_link_score_history (
        score_run_id, contact_link_pk, owner_member_id, venture_pk,
        owner_intent_set_pk, contact_intent_set_pk, sci_scoring_config_pk,
        semantic_component, complementarity_component, recency_component,
        raw_fit, match_score, band, is_estimated, explanation_json,
        model_version, preprocessing_version, scorer_version, cause_event_id,
        promoted_to_current, scored_at
    ) VALUES (
        p_score_run_id, p_contact_link_pk, v_owner_member_id, p_venture_pk,
        p_owner_intent_set_pk, p_contact_intent_set_pk, v_config.sci_scoring_config_pk,
        p_semantic_component, p_complementarity_component, p_recency_component,
        v_raw, v_match, v_band, p_is_estimated, p_explanation_json,
        p_model_version, p_preprocessing_version, p_scorer_version, p_cause_event_id,
        p_promote_to_current, p_scored_at
    ) ON CONFLICT (score_run_id) DO NOTHING;

    IF p_promote_to_current THEN
        INSERT INTO nlp.sci_link_score (
            score_id, contact_link_pk, venture_pk, owner_member_id,
            contact_venture_pk, owner_intent_set_pk, contact_intent_set_pk,
            sci_scoring_config_pk, raw_fit, calibrated_score, relationship_role,
            competitor_overlay, qualification_met, placement_state, below_exit_count,
            is_stale, model_version, preprocessing_version, scorer_version, scored_at,
            match_score, band, semantic_component, complementarity_component,
            recency_component, is_estimated, explanation_json, cause_event_id
        ) VALUES (
            'score_' || substr(md5(p_score_run_id), 1, 32), p_contact_link_pk,
            p_venture_pk, v_owner_member_id, NULL, p_owner_intent_set_pk,
            p_contact_intent_set_pk, v_config.sci_scoring_config_pk, v_raw, v_match,
            CASE WHEN p_is_estimated THEN 'ESTIMATED' ELSE 'COMPLEMENTARY' END,
            false, true, CASE WHEN v_band = 'NETWORK' THEN 'IN_SCI' ELSE 'BELOW_GATE' END,
            0, false, p_model_version, p_preprocessing_version, p_scorer_version,
            p_scored_at, v_match, v_band, p_semantic_component,
            p_complementarity_component, p_recency_component, p_is_estimated,
            p_explanation_json, p_cause_event_id
        ) ON CONFLICT (contact_link_pk, venture_pk) DO UPDATE SET
            owner_intent_set_pk = EXCLUDED.owner_intent_set_pk,
            contact_intent_set_pk = EXCLUDED.contact_intent_set_pk,
            sci_scoring_config_pk = EXCLUDED.sci_scoring_config_pk,
            raw_fit = EXCLUDED.raw_fit,
            calibrated_score = EXCLUDED.calibrated_score,
            relationship_role = EXCLUDED.relationship_role,
            placement_state = EXCLUDED.placement_state,
            below_exit_count = 0,
            is_stale = false,
            model_version = EXCLUDED.model_version,
            preprocessing_version = EXCLUDED.preprocessing_version,
            scorer_version = EXCLUDED.scorer_version,
            scored_at = EXCLUDED.scored_at,
            match_score = EXCLUDED.match_score,
            band = EXCLUDED.band,
            semantic_component = EXCLUDED.semantic_component,
            complementarity_component = EXCLUDED.complementarity_component,
            recency_component = EXCLUDED.recency_component,
            is_estimated = EXCLUDED.is_estimated,
            explanation_json = EXCLUDED.explanation_json,
            cause_event_id = EXCLUDED.cause_event_id,
            updated_at = CURRENT_TIMESTAMP;

        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type,
            payload_json, occurred_at
        )
        SELECT 'sciv2_' || substr(md5(p_score_run_id), 1, 32),
               'SCI_LINK', link.link_id, 'SciLinkScoreChanged.v2',
               jsonb_build_object(
                   'link_id', link.link_id,
                   'owner_member_id', v_owner_member_id,
                   'venture_pk', p_venture_pk,
                   'score', v_match,
                   'band', v_band,
                   'is_estimated', p_is_estimated,
                   'semantic_component', p_semantic_component,
                   'complementarity_component', p_complementarity_component,
                   'recency_component', p_recency_component,
                   'scorer_version', p_scorer_version,
                   'scoring_config_id', p_scoring_config_id,
                   'cause_event_id', p_cause_event_id
               ), p_scored_at
        FROM social.contact_link link
        WHERE link.contact_link_pk = p_contact_link_pk
        ON CONFLICT (outbox_event_id) DO NOTHING;
    END IF;

    RETURN QUERY SELECT v_match, v_band, p_promote_to_current;
END;
$function$;

-- Notification policy v2 adds a shared group budget and weekly cap while retaining
-- the existing signature used by Core.
CREATE OR REPLACE FUNCTION notification.try_enqueue(
    p_notification_id varchar(64), p_member_id varchar(64), p_purpose_code varchar(64), p_channel varchar(16),
    p_resource_type varchar(32), p_resource_id varchar(64), p_template_code varchar(64), p_dedupe_key varchar(160),
    p_context_id varchar(64) DEFAULT NULL, p_source_confidence numeric(6,5) DEFAULT NULL
)
RETURNS TABLE (
    notification_id varchar(64), status varchar(20), scheduled_at timestamptz,
    expires_at timestamptz, suppression_reason varchar(64)
)
LANGUAGE plpgsql
AS $function$
DECLARE
    v_now timestamptz := CURRENT_TIMESTAMP;
    v_community_id varchar(64);
    v_policy_id bigint;
    v_opt_out boolean;
    v_quiet_behavior varchar(16);
    v_dedupe_seconds int;
    v_max_hour smallint;
    v_max_day smallint;
    v_max_week smallint;
    v_rate_group varchar(64);
    v_rate_bypass boolean;
    v_ttl int;
    v_event_policy_id bigint;
    v_alert_threshold numeric(6,5);
    v_event_max_hour smallint;
    v_event_max_total smallint;
    v_min_interval smallint;
    v_suppression varchar(64);
    v_scheduled_at timestamptz := v_now;
    v_bucket_start timestamptz;
    v_push_enabled boolean := true;
    v_email_enabled boolean := false;
    v_quiet_start time;
    v_quiet_end time;
    v_timezone_id varchar(64);
    v_local_now timestamp;
    v_local_time time;
    v_target_date date;
BEGIN
    SELECT member.community_id INTO v_community_id
    FROM iam.member member
    WHERE member.member_id = p_member_id AND member.status = 'ACTIVE';
    IF v_community_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Active member not found.';
    END IF;

    SELECT policy.notification_policy_id, policy.member_opt_out_allowed,
           policy.quiet_hours_behavior, policy.dedupe_window_seconds,
           policy.max_per_hour, policy.max_per_day, policy.max_per_week,
           policy.rate_limit_group, policy.rate_limit_bypass, policy.ttl_minutes
    INTO v_policy_id, v_opt_out, v_quiet_behavior, v_dedupe_seconds,
         v_max_hour, v_max_day, v_max_week, v_rate_group, v_rate_bypass, v_ttl
    FROM notification.notification_policy policy
    WHERE policy.status = 'ACTIVE'
      AND policy.purpose_code = p_purpose_code
      AND policy.channel = p_channel
      AND (policy.community_id = v_community_id OR policy.community_id IS NULL)
      AND policy.effective_from <= v_now
      AND (policy.effective_to IS NULL OR policy.effective_to > v_now)
    ORDER BY CASE WHEN policy.community_id = v_community_id THEN 0 ELSE 1 END,
             policy.policy_version DESC
    LIMIT 1;
    IF v_policy_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'No active notification policy.';
    END IF;

    IF p_context_id IS NOT NULL AND p_context_id <> 'GENERAL' THEN
        SELECT policy.event_matching_policy_id, policy.alert_confidence_threshold,
               policy.max_match_alerts_per_hour, policy.max_match_alerts_per_event,
               policy.minimum_alert_interval_minutes
        INTO v_event_policy_id, v_alert_threshold, v_event_max_hour,
             v_event_max_total, v_min_interval
        FROM event.event_matching_policy policy
        WHERE policy.event_id = p_context_id
          AND policy.status = 'ACTIVE'
          AND policy.effective_from <= v_now
          AND (policy.effective_to IS NULL OR policy.effective_to > v_now)
        ORDER BY policy.policy_version DESC
        LIMIT 1;
        IF p_purpose_code = 'MATCH'
           AND (v_event_policy_id IS NULL OR p_source_confidence IS NULL) THEN
            v_suppression := 'POLICY';
        END IF;
    END IF;

    SELECT preference.push_enabled, preference.email_enabled,
           preference.quiet_start_local, preference.quiet_end_local,
           preference.timezone_id
    INTO v_push_enabled, v_email_enabled, v_quiet_start, v_quiet_end, v_timezone_id
    FROM notification.notification_preference preference
    WHERE preference.member_id = p_member_id
      AND preference.purpose_code = p_purpose_code;
    IF NOT FOUND THEN
        v_push_enabled := true;
        v_email_enabled := false;
        v_quiet_start := time '22:00';
        v_quiet_end := time '08:00';
        v_timezone_id := 'UTC';
    END IF;

    v_bucket_start := to_timestamp(floor(extract(epoch FROM v_now) / v_dedupe_seconds) * v_dedupe_seconds);
    PERFORM pg_advisory_xact_lock(hashtextextended(
        p_member_id || ':' || COALESCE(v_rate_group, v_policy_id::text), 0));

    RETURN QUERY
    SELECT existing.notification_id, existing.status, existing.scheduled_at,
           existing.expires_at, existing.suppression_reason
    FROM notification.notification existing
    WHERE existing.member_id = p_member_id
      AND existing.channel = p_channel
      AND existing.dedupe_key = p_dedupe_key
      AND existing.dedupe_bucket_start = v_bucket_start;
    IF FOUND THEN RETURN; END IF;

    IF v_suppression IS NULL AND v_opt_out
       AND ((p_channel = 'PUSH' AND NOT v_push_enabled)
         OR (p_channel = 'EMAIL' AND NOT v_email_enabled)) THEN
        v_suppression := 'OPT_OUT';
    ELSIF v_suppression IS NULL AND v_event_policy_id IS NOT NULL
       AND p_source_confidence IS NOT NULL
       AND p_source_confidence < v_alert_threshold THEN
        v_suppression := 'BELOW_THRESHOLD';
    ELSIF v_suppression IS NULL AND NOT v_rate_bypass AND (
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '1 hour'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_hour
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '1 day'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_day
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '7 days'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_week
    ) THEN
        v_suppression := 'RATE_LIMIT';
    ELSIF v_suppression IS NULL AND v_event_policy_id IS NOT NULL AND (
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND queued.event_matching_policy_id = v_event_policy_id
           AND queued.created_at > v_now - interval '1 hour'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_event_max_hour
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND queued.event_matching_policy_id = v_event_policy_id
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_event_max_total
        OR EXISTS (
            SELECT 1 FROM notification.notification queued
            WHERE queued.member_id = p_member_id
              AND queued.event_matching_policy_id = v_event_policy_id
              AND queued.created_at > v_now - make_interval(mins => v_min_interval)
              AND queued.status IN ('PENDING','SENT','DELIVERED'))
    ) THEN
        v_suppression := 'RATE_LIMIT';
    END IF;

    IF v_suppression IS NULL AND NOT v_rate_bypass
       AND v_quiet_start IS NOT NULL AND v_quiet_end IS NOT NULL
       AND v_timezone_id IS NOT NULL THEN
        v_local_now := v_now AT TIME ZONE v_timezone_id;
        v_local_time := v_local_now::time;
        IF (v_quiet_start < v_quiet_end AND v_local_time >= v_quiet_start AND v_local_time < v_quiet_end)
           OR (v_quiet_start > v_quiet_end AND (v_local_time >= v_quiet_start OR v_local_time < v_quiet_end)) THEN
            IF v_quiet_behavior = 'SUPPRESS' THEN
                v_suppression := 'QUIET_HOURS';
            ELSIF v_quiet_behavior = 'DEFER' THEN
                v_target_date := CASE WHEN v_local_time < v_quiet_end
                    THEN v_local_now::date ELSE v_local_now::date + 1 END;
                v_scheduled_at := (v_target_date + v_quiet_end) AT TIME ZONE v_timezone_id;
            END IF;
        END IF;
    END IF;

    INSERT INTO notification.notification (
        notification_id, member_id, notification_policy_id,
        event_matching_policy_id, purpose_code, channel, resource_type,
        resource_id, template_code, dedupe_key, dedupe_bucket_start,
        source_confidence, context_id, rate_limit_group, status,
        scheduled_at, expires_at, suppression_reason
    ) VALUES (
        p_notification_id, p_member_id, v_policy_id, v_event_policy_id,
        p_purpose_code, p_channel, p_resource_type, p_resource_id,
        p_template_code, p_dedupe_key, v_bucket_start, p_source_confidence,
        p_context_id, v_rate_group,
        CASE WHEN v_suppression IS NULL THEN 'PENDING' ELSE 'SUPPRESSED' END,
        v_scheduled_at, v_now + make_interval(mins => v_ttl), v_suppression
    );

    IF v_suppression IS NULL THEN
        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json
        ) VALUES (
            gen_random_uuid()::text, 'NOTIFICATION', p_notification_id,
            'notification.queued', jsonb_build_object('notificationId', p_notification_id)
        );
    END IF;

    RETURN QUERY
    SELECT queued.notification_id, queued.status, queued.scheduled_at,
           queued.expires_at, queued.suppression_reason
    FROM notification.notification queued
    WHERE queued.notification_id = p_notification_id;
END;
$function$;

CREATE OR REPLACE VIEW social.vw_sci_contact_v2 AS
SELECT projection.owner_member_id,
       projection.projection_id,
       link.link_id,
       link.contact_member_id,
       record.contact_record_id,
       record.label_ciphertext,
       projection.lifecycle_state,
       projection.match_score,
       projection.band,
       projection.is_estimated,
       projection.counts_in_sci,
       projection.counts_in_potential,
       projection.projection_state,
       projection.frozen_at,
       projection.freeze_reason,
       projection.layer_code,
       projection.layer_ordinal,
       projection.outcome_points,
       projection.tie_strength,
       projection.reason_code,
       projection.explanation_json,
       projection.scorer_version,
       projection.scoring_config_id,
       projection.score_calculated_at,
       projection.last_activity_at,
       projection.projection_version,
       projection.as_of,
       projection.row_version
FROM social.sci_contact_projection projection
JOIN social.contact_link link
  ON link.contact_link_pk = projection.contact_link_pk
 AND link.owner_member_id = projection.owner_member_id
JOIN social.contact_record record
  ON record.contact_record_pk = link.contact_record_pk;

CREATE OR REPLACE VIEW social.vw_sci_summary_v2 AS
SELECT summary.owner_member_id,
       summary.sci_count,
       summary.potential_count,
       summary.waitlist_count,
       summary.repository_count,
       summary.total_contact_count,
       summary.core_count,
       summary.month_change,
       summary.intent_update_count,
       goal.goal_id,
       goal.goal_value,
       goal.goal_sequence,
       goal.goal_source,
       goal.owner_type AS goal_owner_type,
       goal.target_at AS goal_target_at,
       state.primary_context_changed_at,
       summary.projection_status,
       summary.projection_version,
       summary.scorer_version,
       summary.scoring_config_id,
       summary.as_of,
       summary.row_version
FROM social.sci_summary_projection summary
JOIN social.sci_member_state state ON state.owner_member_id = summary.owner_member_id
LEFT JOIN social.sci_goal goal
  ON goal.owner_member_id = summary.owner_member_id
 AND goal.status = 'ACTIVE';

-- The product owner approved the initial SCI rules on 22 November 2026. Install
-- them active so the coordinated application deployment works immediately.
UPDATE nlp.sci_scoring_config
SET status = 'RETIRED',
    effective_from = COALESCE(effective_from, created_at),
    effective_to = CURRENT_TIMESTAMP,
    updated_at = CURRENT_TIMESTAMP
WHERE region_code = 'GLOBAL' AND status = 'ACTIVE' AND scoring_config_id <> 'SCI_GLOBAL_V2';

INSERT INTO nlp.sci_scoring_config (
    scoring_config_id, region_code, scorer_version,
    semantic_weight, taxonomy_weight, recency_weight,
    geography_mismatch_multiplier, qualification_score_cap,
    entry_threshold, exit_threshold, exit_consecutive_count,
    cosine_floor, cosine_span, estimated_score_cap,
    waitlist_threshold, network_threshold, recency_full_days,
    recency_decay_days, estimated_recency, approval_required,
    approved_by_cto, approved_at, status, effective_from, config_json
) VALUES (
    'SCI_GLOBAL_V2', 'GLOBAL', 'sci-v2',
    0.55, 0.30, 0.15,
    1.00, 100,
    10, 7, 1,
    0.20, 0.60, 85,
    10, 30, 30,
    365, 0.50, true,
    'initial_cto_approval_2026_11_22', CURRENT_TIMESTAMP, 'ACTIVE', CURRENT_TIMESTAMP,
    '{"rounding":"HALF_UP","buffer_zone":false,"primary_intent_only":true}'::jsonb
) ON CONFLICT (scoring_config_id) DO UPDATE SET
    approved_by_cto = EXCLUDED.approved_by_cto,
    approved_at = COALESCE(nlp.sci_scoring_config.approved_at, EXCLUDED.approved_at),
    status = 'ACTIVE',
    effective_from = COALESCE(nlp.sci_scoring_config.effective_from, EXCLUDED.effective_from),
    effective_to = NULL,
    updated_at = CURRENT_TIMESTAMP;

INSERT INTO social.sci_product_config (
    product_config_id, config_version, initial_goal_value, next_goal_increment,
    relationship_inactivity_days, outcome_validity_days, reach_out_default_threshold,
    status, effective_from, approved_by, approved_at, config_json
) VALUES (
    'SCI_PRODUCT_V1', 1, 1500, NULL,
    180, 365, 70, 'ACTIVE', CURRENT_TIMESTAMP,
    'initial_founder_approval_2026_11_22', CURRENT_TIMESTAMP,
    '{"goal_eligible_owner_types":["INDIVIDUAL"],"goal_increment_decision":"PENDING","layer_entry":"VERIFIED_OUTCOMES_ONLY","layer_sizes":[5,15,50,150,1500],"sci_definition":"CONNECTED_PRIMARY_INTENT_MATCH_AT_LEAST_30","sci_cap":null,"peer_comparison":false,"reach_out_initial_page_size":3}'::jsonb
) ON CONFLICT (product_config_id) DO UPDATE SET
    approved_by = EXCLUDED.approved_by,
    approved_at = COALESCE(social.sci_product_config.approved_at, EXCLUDED.approved_at),
    status = 'ACTIVE',
    effective_from = COALESCE(social.sci_product_config.effective_from, EXCLUDED.effective_from),
    config_json = social.sci_product_config.config_json || EXCLUDED.config_json,
    updated_at = CURRENT_TIMESTAMP;

-- Legal review is still a launch gate, so these operational deadlines are installed
-- as DRAFT policies and must not be activated without privacy/legal approval.
INSERT INTO ops.retention_policy (
    resource_type, policy_version, status, retention_days, disposition_action,
    legal_hold_supported, effective_from, approved_by
)
SELECT seed.resource_type, 1, 'DRAFT', seed.retention_days, seed.disposition_action,
       seed.legal_hold_supported, CURRENT_TIMESTAMP, NULL
FROM (VALUES
    ('SCI_ESTIMATED_CONTACT_REMOVED', 30, 'DELETE', false),
    ('SCI_ESTIMATED_CONTACT_SOURCE_DISCONNECTED', 30, 'DELETE', false),
    ('SCI_DELETED_MEMBER_PERSONAL_DATA', 1, 'ANONYMIZE', true)
) AS seed(resource_type, retention_days, disposition_action, legal_hold_supported)
WHERE NOT EXISTS (
    SELECT 1 FROM ops.retention_policy policy
    WHERE policy.resource_type = seed.resource_type AND policy.policy_version = 1
);

-- Product-owner-approved member notification policies are active immediately.
-- Non-member invitation delivery is intentionally absent and remains legal-gated.
INSERT INTO notification.notification_policy (
    community_id, purpose_code, channel, policy_version, status,
    member_opt_out_allowed, quiet_hours_behavior, dedupe_window_seconds,
    max_per_hour, max_per_day, max_per_week, rate_limit_group,
    rate_limit_bypass, max_attempts, retry_schedule_seconds, ttl_minutes,
    effective_from
)
SELECT NULL, seed.purpose_code, seed.channel, 1, 'ACTIVE', seed.member_opt_out_allowed,
       seed.quiet_hours_behavior, seed.dedupe_window_seconds,
       seed.max_per_hour, seed.max_per_day, seed.max_per_week,
       seed.rate_limit_group, seed.rate_limit_bypass, 3, '60,300,1800',
       seed.ttl_minutes, CURRENT_TIMESTAMP
FROM (VALUES
    ('CONNECTION_REQUEST','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('CONNECTION_ACCEPTED','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('INTRODUCTION_REQUEST','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('SCI_HIGH_MATCH','PUSH',true,'DEFER',86400,1::smallint,3::smallint,10::smallint,'SCI_NON_TRANSACTIONAL',false,1440),
    ('SCI_GOAL_MILESTONE','PUSH',true,'DEFER',86400,1::smallint,3::smallint,10::smallint,'SCI_NON_TRANSACTIONAL',false,10080),
    ('SCI_IN_APP','IN_APP',true,'BYPASS',300,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,10080)
) AS seed(purpose_code,channel,member_opt_out_allowed,quiet_hours_behavior,dedupe_window_seconds,max_per_hour,max_per_day,max_per_week,rate_limit_group,rate_limit_bypass,ttl_minutes)
ON CONFLICT (community_id, purpose_code, channel, policy_version) DO UPDATE SET
    status = 'ACTIVE', member_opt_out_allowed = EXCLUDED.member_opt_out_allowed,
    quiet_hours_behavior = EXCLUDED.quiet_hours_behavior,
    dedupe_window_seconds = EXCLUDED.dedupe_window_seconds,
    max_per_hour = EXCLUDED.max_per_hour, max_per_day = EXCLUDED.max_per_day,
    max_per_week = EXCLUDED.max_per_week, rate_limit_group = EXCLUDED.rate_limit_group,
    rate_limit_bypass = EXCLUDED.rate_limit_bypass, ttl_minutes = EXCLUDED.ttl_minutes,
    effective_from = COALESCE(notification.notification_policy.effective_from, EXCLUDED.effective_from),
    effective_to = NULL, updated_at = CURRENT_TIMESTAMP;

-- Mutable resources participate in the common audit and ETag mechanism.
DO $sci_v2_triggers$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.member_discovery_preference'::regclass,
        'ops.sci_change_approval'::regclass,
        'social.contact_suppression'::regclass,
        'social.sci_product_config'::regclass,
        'social.sci_member_state'::regclass,
        'social.sci_goal'::regclass,
        'social.sci_contact_projection'::regclass,
        'social.sci_summary_projection'::regclass,
        'social.relationship_outcome'::regclass,
        'social.sci_relationship_projection'::regclass,
        'social.sci_reach_out_projection'::regclass,
        'nlp.sci_estimated_contact_embedding'::regclass
    ]
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS set_audit_actor ON %s', target);
        EXECUTE format('CREATE TRIGGER set_audit_actor BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor()', target);
        EXECUTE format('DROP TRIGGER IF EXISTS set_row_version ON %s', target);
        EXECUTE format('CREATE TRIGGER set_row_version BEFORE UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_row_version()', target);
    END LOOP;
END;
$sci_v2_triggers$;

REVOKE EXECUTE ON FUNCTION nlp.get_sci_v2_scoring_candidates(varchar, bigint, int) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION nlp.apply_sci_link_score_v2(varchar, bigint, bigint, bigint, bigint, varchar, numeric, numeric, numeric, boolean, jsonb, varchar, varchar, varchar, varchar, timestamptz, boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION social.enforce_primary_sci_intent_change() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION nlp.get_sci_v2_scoring_candidates(varchar, bigint, int) TO olga_nlp_worker;
GRANT EXECUTE ON FUNCTION nlp.apply_sci_link_score_v2(varchar, bigint, bigint, bigint, bigint, varchar, numeric, numeric, numeric, boolean, jsonb, varchar, varchar, varchar, varchar, timestamptz, boolean) TO olga_nlp_worker;

GRANT SELECT, INSERT, UPDATE ON nlp.sci_estimated_contact_embedding TO olga_nlp_worker;
DO $estimated_embedding_sequence_grant$
DECLARE
    sequence_name text := pg_get_serial_sequence(
        'nlp.sci_estimated_contact_embedding', 'sci_estimated_contact_embedding_pk');
BEGIN
    IF sequence_name IS NULL THEN
        RAISE EXCEPTION 'SCI estimated-contact identity sequence was not found.';
    END IF;
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO olga_nlp_worker', sequence_name);
END;
$estimated_embedding_sequence_grant$;
GRANT SELECT ON social.vw_sci_contact_v2, social.vw_sci_summary_v2 TO olga_dml_writer, olga_reader;

GRANT SELECT, INSERT, UPDATE, DELETE ON
    core.member_discovery_preference,
    ops.sci_change_approval,
    social.contact_suppression,
    social.sci_product_config,
    social.sci_member_state,
    social.sci_goal,
    social.sci_contact_projection,
    social.sci_summary_projection,
    social.relationship_outcome,
    social.sci_relationship_projection,
    social.sci_reach_out_projection
TO olga_dml_writer;

GRANT SELECT, INSERT ON
    social.sci_goal_milestone,
    social.sci_snapshot,
    social.sci_band_change,
    social.sci_relationship_history,
    social.relationship_outcome_party,
    social.relationship_outcome_confirmation
TO olga_dml_writer;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA core, social, ops TO olga_dml_writer;

-- The NLP worker still cannot read raw imported-contact data.
REVOKE ALL PRIVILEGES ON social.contact_record, social.contact_identifier, social.contact_suppression FROM olga_nlp_worker;

DO $sci_v2_verify$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.member_discovery_preference'::regclass,
        'ops.sci_change_approval'::regclass,
        'social.sci_product_config'::regclass,
        'social.sci_member_state'::regclass,
        'social.sci_goal'::regclass,
        'social.sci_contact_projection'::regclass,
        'social.sci_summary_projection'::regclass,
        'social.relationship_outcome'::regclass,
        'nlp.sci_estimated_contact_embedding'::regclass
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = target AND tgname = 'set_row_version' AND tgenabled <> 'D'
        ) THEN
            RAISE EXCEPTION 'SCI v2 row-version trigger is missing for %.', target;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM nlp.sci_scoring_config
        WHERE scoring_config_id = 'SCI_GLOBAL_V2'
          AND status = 'ACTIVE'
          AND scorer_version = 'sci-v2'
          AND semantic_weight = 0.55
          AND taxonomy_weight = 0.30
          AND recency_weight = 0.15
          AND waitlist_threshold = 10
          AND network_threshold = 30
          AND estimated_score_cap = 85
          AND approval_required
    ) THEN
        RAISE EXCEPTION 'Approved SCI v2 configuration is missing or inconsistent.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM social.sci_product_config
        WHERE product_config_id = 'SCI_PRODUCT_V1' AND status = 'ACTIVE'
          AND approved_by = 'initial_founder_approval_2026_11_22'
    ) THEN
        RAISE EXCEPTION 'Approved SCI product configuration is not active.';
    END IF;

    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.get_sci_v2_scoring_candidates(varchar,bigint,integer)'::regprocedure)
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.apply_sci_link_score_v2(varchar,bigint,bigint,bigint,bigint,varchar,numeric,numeric,numeric,boolean,jsonb,varchar,varchar,varchar,varchar,timestamp with time zone,boolean)'::regprocedure) THEN
        RAISE EXCEPTION 'SCI v2 controlled functions must remain SECURITY DEFINER.';
    END IF;

    IF NOT has_function_privilege('olga_nlp_worker', 'nlp.get_sci_v2_scoring_candidates(varchar,bigint,integer)', 'EXECUTE')
       OR NOT has_function_privilege('olga_nlp_worker', 'nlp.apply_sci_link_score_v2(varchar,bigint,bigint,bigint,bigint,varchar,numeric,numeric,numeric,boolean,jsonb,varchar,varchar,varchar,varchar,timestamp with time zone,boolean)', 'EXECUTE')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_record', 'SELECT')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_suppression', 'SELECT') THEN
        RAISE EXCEPTION 'SCI v2 NLP-worker privileges are missing or exceed the approved boundary.';
    END IF;
END;
$sci_v2_verify$;
COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=3.0';
RESET ROLE;
COMMIT;
