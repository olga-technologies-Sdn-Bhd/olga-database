-- CI/deployment verification after migration 024. Every fixture is rolled back.
BEGIN;
DO $test$
DECLARE
    v_community varchar(64) := 'test_' || replace(gen_random_uuid()::text, '-', '');
    v_member varchar(64) := 'test_' || replace(gen_random_uuid()::text, '-', '');
    v_session varchar(64) := 'test_' || replace(gen_random_uuid()::text, '-', '');
    v_hash text;
    v_actor varchar(64);
BEGIN
    v_hash := encode(sha256(convert_to(v_session, 'UTF8')), 'hex');
    INSERT INTO core.community(community_id,name) VALUES(v_community,'Session verification');
    PERFORM ops.set_audit_context(v_member);
    INSERT INTO iam.member(member_id,community_id,status) VALUES(v_member,v_community,'ACTIVE');
    INSERT INTO iam.auth_session(session_id,member_id,identity_provider,token_hash,expires_at)
        VALUES(v_session,v_member,'PHONE',v_hash,CURRENT_TIMESTAMP + interval '1 day');
    IF NOT EXISTS(SELECT 1 FROM iam.resolve_member_session(v_hash) WHERE member_id=v_member) THEN
        RAISE EXCEPTION 'Active member session was not resolved';
    END IF;
    UPDATE iam.member SET locale='en-GB' WHERE member_id=v_member;
    SELECT updated_by INTO v_actor FROM iam.member WHERE member_id=v_member;
    IF v_actor IS DISTINCT FROM v_member THEN RAISE EXCEPTION 'updated_by did not record the member'; END IF;
    PERFORM ops.set_audit_context('test_admin');
    UPDATE iam.member SET locale='en' WHERE member_id=v_member;
    SELECT updated_by INTO v_actor FROM iam.member WHERE member_id=v_member;
    IF v_actor IS DISTINCT FROM 'test_admin' THEN RAISE EXCEPTION 'updated_by did not record the admin'; END IF;
    UPDATE iam.auth_session SET revoked_at=CURRENT_TIMESTAMP WHERE session_id=v_session;
    IF EXISTS(SELECT 1 FROM iam.resolve_member_session(v_hash)) THEN RAISE EXCEPTION 'Revoked session was accepted'; END IF;
    UPDATE iam.auth_session SET revoked_at=NULL,issued_at=CURRENT_TIMESTAMP - interval '2 days',expires_at=CURRENT_TIMESTAMP - interval '1 day' WHERE session_id=v_session;
    IF EXISTS(SELECT 1 FROM iam.resolve_member_session(v_hash)) THEN RAISE EXCEPTION 'Expired session was accepted'; END IF;
    UPDATE iam.auth_session SET expires_at=CURRENT_TIMESTAMP + interval '1 day' WHERE session_id=v_session;
    UPDATE iam.member SET status='SUSPENDED',suspended_at=CURRENT_TIMESTAMP WHERE member_id=v_member;
    IF EXISTS(SELECT 1 FROM iam.resolve_member_session(v_hash)) THEN RAISE EXCEPTION 'Suspended member was accepted'; END IF;
    UPDATE iam.member SET status='ACTIVE',suspended_at=NULL,deleted_at=CURRENT_TIMESTAMP WHERE member_id=v_member;
    IF EXISTS(SELECT 1 FROM iam.resolve_member_session(v_hash)) THEN RAISE EXCEPTION 'Deleting member was accepted'; END IF;
END;
$test$;
ROLLBACK;
