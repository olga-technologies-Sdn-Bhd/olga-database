\set ON_ERROR_STOP on
-- Disposable CI only. Runs the 028 -> 029 fixtures first, then the real 030 twice.
\ir verify_029_upgrade.sql
\ir ../migrations/030_sci_nearby_reliability.sql
-- Emulate the earlier schema only in the disposable empty-invitation fixture.
DO $fixture$
BEGIN
    IF EXISTS (SELECT 1 FROM social.invitation) OR NOT EXISTS (SELECT 1 FROM core.community WHERE community_id='upgrade029') THEN
        RAISE EXCEPTION 'Requires disposable upgrade fixtures';
    END IF;
    ALTER TABLE social.invitation RENAME COLUMN resolved_request_id TO fixture_previous_request_id;
END;
$fixture$;
BEGIN;
SELECT ops.set_audit_context('test-030-upgrade');
SELECT set_config('olga.explicit_sharing','on',true);
INSERT INTO iam.member(member_id,community_id,status)
SELECT 'u030-'||id,'upgrade029','ACTIVE' FROM generate_series(1,7) AS ids(id);
INSERT INTO core.live_preference(member_id,general_until,updated_at,privacy_initialized)
SELECT 'u030-'||id,CASE WHEN id<>6 THEN now()+interval '1 hour' END,now()-interval '3 hours',id=5
FROM generate_series(1,7) AS ids(id);
UPDATE core.live_preference SET general_share_id=member_id WHERE member_id LIKE 'u030-%' AND general_until IS NOT NULL;
INSERT INTO nlp.nlp_intent(intent_id,member_id,context_id,intent_type,original_text,normalized_text,
                            normalized_hash,expires_at,preprocessing_version,created_at,updated_at,status)
SELECT 'want030-'||id,'u030-'||id,'GENERAL','WANT','Test networking intent','test networking intent',
       repeat('a',64),now()+CASE id WHEN 1 THEN interval '-5 minutes' WHEN 2 THEN interval '1 minute'
         WHEN 4 THEN interval '20 minutes' ELSE interval '1 day' END,
       'test',now()-interval '4 hours',now(),CASE WHEN id IN (1,5) THEN 'INACTIVE' ELSE 'MATCH_READY' END
FROM generate_series(1,6) AS ids(id);
COMMIT;
\ir ../migrations/030_sci_nearby_reliability.sql
CREATE TEMP TABLE after_first AS SELECT * FROM core.live_preference;
\ir ../migrations/030_sci_nearby_reliability.sql
DO $checks$
BEGIN
    IF (SELECT count(*) FROM core.live_preference WHERE member_id IN ('u030-1','u030-2','u030-6','u030-7')
        AND general_until IS NULL AND general_share_id IS NULL)<>4
       OR (SELECT count(*) FROM core.live_preference WHERE member_id IN ('u030-3','u030-5')
           AND general_share_id=member_id AND row_version=2)<>2
       OR NOT EXISTS (SELECT 1 FROM core.live_preference p JOIN nlp.nlp_intent w USING(member_id)
           WHERE p.member_id='u030-4' AND p.general_until=w.expires_at AND p.general_share_id=p.member_id)
       OR EXISTS (SELECT * FROM core.live_preference EXCEPT SELECT * FROM after_first)
       OR EXISTS (SELECT * FROM after_first EXCEPT SELECT * FROM core.live_preference) THEN
        RAISE EXCEPTION '030 failed stop, draft, explicit preference, shortened grant or rerun checks';
    END IF;
    IF NOT has_function_privilege('olga_dml_writer','social.reconcile_pending_invitations(integer)','EXECUTE') THEN
        RAISE EXCEPTION 'SCI maintenance role cannot run reconciliation';
    END IF;
    PERFORM social.reconcile_pending_invitations(10);
    PERFORM resolved_request_id FROM social.invitation LIMIT 0;
END;
$checks$;
