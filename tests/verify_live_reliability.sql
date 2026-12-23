-- Isolated PostgreSQL 17 test database after 029. All fixtures roll back.
BEGIN;
SELECT ops.set_audit_context('test-live-reliability');
SELECT set_config('olga.explicit_sharing','off',true);
INSERT INTO core.community(community_id,name) VALUES ('test-live-community','Live reliability fixture');
INSERT INTO iam.member(member_id,community_id,status)
VALUES ('test-live-user','test-live-community','ACTIVE');
INSERT INTO nlp.nlp_intent(intent_id,member_id,context_id,intent_type,original_text,normalized_text,
                           normalized_hash,expires_at,preprocessing_version)
VALUES ('test-live-want','test-live-user','GENERAL','WANT','Test networking intent','test networking intent',
        repeat('a',64),CURRENT_TIMESTAMP+interval '1 minute','test');

DO $checks$
DECLARE
    first_id varchar(64);
    second_id varchar(64);
BEGIN
    IF EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='test-live-user') THEN
        RAISE EXCEPTION 'Draft published a grant';
    END IF;
    UPDATE nlp.nlp_intent SET expires_at=CURRENT_TIMESTAMP+interval '1 day' WHERE intent_id='test-live-want';
    SELECT general_share_id INTO first_id FROM core.live_preference WHERE member_id='test-live-user';
    IF first_id IS NULL THEN RAISE EXCEPTION 'Legacy start failed'; END IF;

    UPDATE nlp.nlp_intent SET status='INACTIVE' WHERE intent_id='test-live-want';
    IF EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='test-live-user'
               AND (general_share_id IS NOT NULL OR general_until IS NOT NULL)) THEN
        RAISE EXCEPTION 'Legacy stop failed';
    END IF;
    UPDATE nlp.nlp_intent SET status='PROCESSING' WHERE intent_id='test-live-want';
    SELECT general_share_id INTO second_id FROM core.live_preference WHERE member_id='test-live-user';
    IF second_id IS NULL OR first_id=second_id THEN RAISE EXCEPTION 'Legacy restart reused an old grant'; END IF;

    UPDATE core.live_preference SET paused=true,privacy_initialized=true,commit_from='sci',
        general_share_id=NULL,general_until=NULL WHERE member_id='test-live-user';
    UPDATE nlp.nlp_intent SET expires_at=CURRENT_TIMESTAMP+interval '2 days' WHERE intent_id='test-live-want';
    IF NOT EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='test-live-user' AND paused
                   AND privacy_initialized AND commit_from='sci' AND general_until IS NULL) THEN
        RAISE EXCEPTION 'Legacy publish bypassed pause';
    END IF;
    UPDATE core.live_preference SET paused=false WHERE member_id='test-live-user';
    PERFORM set_config('olga.explicit_sharing','on',true);
    UPDATE nlp.nlp_intent SET expires_at=CURRENT_TIMESTAMP+interval '3 days' WHERE intent_id='test-live-want';
    IF EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='test-live-user' AND general_until IS NOT NULL) THEN
        RAISE EXCEPTION 'Versioned save published before explicit confirmation';
    END IF;
END;
$checks$;
ROLLBACK;
