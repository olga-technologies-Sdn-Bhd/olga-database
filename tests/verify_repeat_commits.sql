-- Development/test database only, after migration 018. All fixtures roll back.
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
SELECT ops.set_audit_context('test-repeat-commits');

INSERT INTO core.community(community_id,name) VALUES ('test-repeat-community','Repeat Commit fixture');
INSERT INTO iam.member(member_id,community_id,status) VALUES
    ('test-repeat-a','test-repeat-community','ACTIVE'),('test-repeat-b','test-repeat-community','ACTIVE');
INSERT INTO event.event(event_id,community_id,name,starts_at,ends_at,status,live_mode_enabled)
VALUES ('test-repeat-event','test-repeat-community','Repeat Commit event',CURRENT_TIMESTAMP-interval '1 hour',CURRENT_TIMESTAMP+interval '1 hour','ACTIVE',true);
INSERT INTO social.connection_request(connection_request_id,sender_member_id,recipient_member_id,status,expires_at)
VALUES ('test-repeat-original','test-repeat-a','test-repeat-b','PENDING',CURRENT_TIMESTAMP+interval '1 hour');

SELECT * FROM social.accept_connection_request('test-repeat-original','test-repeat-b','test-repeat-connection','test-repeat-chat',
    'test-repeat-first-key',repeat('a',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');
SELECT * FROM chat.save_message('test-repeat-message-1','test-repeat-chat','test-repeat-a','TEXT','Before another meeting',NULL::timestamptz,
    'test-repeat-message-key-1',repeat('b',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');

INSERT INTO social.connection_request(connection_request_id,sender_member_id,recipient_member_id,context_id,note,status,expires_at)
VALUES ('test-repeat-next','test-repeat-b','test-repeat-a','test-repeat-event','olga-plan:v1|THEIR_CHOICE||NEXT_BREAK','PENDING',CURRENT_TIMESTAMP+interval '1 hour');
SELECT * FROM chat.save_message('test-repeat-message-2','test-repeat-chat','test-repeat-b','TEXT','While the new Commit is pending',NULL::timestamptz,
    'test-repeat-message-key-2',repeat('c',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');

DO $$
DECLARE
    result record;
BEGIN
    SELECT * INTO result FROM social.accept_connection_request('test-repeat-next','test-repeat-a','test-repeat-unused-connection','test-repeat-unused-chat',
        'test-repeat-next-key',repeat('d',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');
    IF result.connection_id IS DISTINCT FROM 'test-repeat-connection' OR result.conversation_id IS DISTINCT FROM 'test-repeat-chat' THEN
        RAISE EXCEPTION 'Repeat Commit did not reuse the original connection and chat.';
    END IF;
    SELECT * INTO result FROM social.accept_connection_request('test-repeat-next','test-repeat-a','test-repeat-unused-connection','test-repeat-unused-chat',
        'test-repeat-next-key',repeat('d',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');
    IF result.connection_id IS DISTINCT FROM 'test-repeat-connection' OR result.conversation_id IS DISTINCT FROM 'test-repeat-chat' THEN
        RAISE EXCEPTION 'Repeat Commit replay did not resolve the same resources.';
    END IF;
END;
$$;

SELECT * FROM chat.save_message('test-repeat-message-3','test-repeat-chat','test-repeat-a','TEXT','After accepting',NULL::timestamptz,
    'test-repeat-message-key-3',repeat('e',64)::char(64),CURRENT_TIMESTAMP+interval '1 day',CURRENT_TIMESTAMP+interval '30 days');
SET CONSTRAINTS ALL IMMEDIATE;

DO $$
BEGIN
    IF (SELECT count(*) FROM social.connection WHERE member_low_id='test-repeat-a' AND member_high_id='test-repeat-b')<>1
       OR NOT EXISTS (SELECT 1 FROM social.connection WHERE connection_id='test-repeat-connection' AND accepted_request_id='test-repeat-original' AND status='ACTIVE')
       OR NOT EXISTS (SELECT 1 FROM social.connection_request WHERE connection_request_id='test-repeat-next' AND repeat_connection_id='test-repeat-connection' AND status='ACCEPTED') THEN
        RAISE EXCEPTION 'Repeat Commit altered or duplicated the canonical connection.';
    END IF;
    IF (SELECT count(*) FROM chat.conversation WHERE connection_id='test-repeat-connection')<>1
       OR (SELECT count(*) FROM chat.conversation_participant WHERE conversation_id='test-repeat-chat')<>2
       OR (SELECT count(*) FROM chat.message WHERE conversation_id='test-repeat-chat')<>3 THEN
        RAISE EXCEPTION 'Repeat Commit disrupted the existing chat.';
    END IF;
    IF (SELECT count(*) FROM ops.outbox_event WHERE aggregate_id='test-repeat-next' AND event_type='CommitAccepted.v1')<>1
       OR EXISTS (SELECT 1 FROM social.relationship_outcome WHERE initiated_by_member_id IN ('test-repeat-a','test-repeat-b')) THEN
        RAISE EXCEPTION 'Repeat Commit was recorded more than once or created a relationship outcome prematurely.';
    END IF;
END;
$$;
ROLLBACK;
