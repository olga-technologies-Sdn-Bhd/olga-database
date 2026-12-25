\set ON_ERROR_STOP on
-- Disposable PostgreSQL 17 CI database at 028 ONLY. Migration commits fixtures.
DO $guard$
BEGIN
    IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='core'
               AND table_name='live_preference' AND column_name='general_share_id')
       OR EXISTS (SELECT 1 FROM iam.member) THEN
        RAISE EXCEPTION 'Requires an empty disposable database at 028';
    END IF;
END;
$guard$;
BEGIN;
SELECT ops.set_audit_context('test-029-upgrade');
INSERT INTO core.community(community_id,name) VALUES ('upgrade029','Upgrade fixture');
INSERT INTO iam.member(member_id,community_id,status)
SELECT 'u029-'||id,'upgrade029','ACTIVE' FROM generate_series(1,12) AS ids(id);
INSERT INTO core.live_preference(member_id,general_until,updated_at,paused,commit_from)
SELECT 'u029-'||id,
       CASE WHEN id IN (2,3) THEN NULL WHEN id IN (4,11,12) THEN now()+interval '1 hour' ELSE now()-interval '1 hour' END,
       CASE WHEN id=5 THEN now() ELSE now()-interval '3 hours' END,
       id=2,CASE WHEN id=6 THEN 'sci' ELSE 'fits' END
FROM generate_series(1,12) AS ids(id) WHERE id<>10;
UPDATE core.live_preference SET updated_at=now()-interval '2 hours' WHERE member_id='u029-9';
INSERT INTO nlp.nlp_intent(intent_id,member_id,context_id,intent_type,original_text,normalized_text,
                           normalized_hash,expires_at,preprocessing_version,updated_at,status)
SELECT 'want029-'||id,'u029-'||id,'GENERAL','WANT','Test networking intent','test networking intent',
       repeat('a',64),now()+CASE WHEN id=11 THEN interval '-5 minutes' WHEN id IN (7,12) THEN interval '1 minute' ELSE interval '1 day' END,
       'test',CASE WHEN id=12 THEN now() ELSE now()-interval '10 minutes' END,CASE WHEN id IN (8,11) THEN 'INACTIVE' ELSE 'PROCESSING' END
FROM generate_series(1,12) AS ids(id);
COMMIT;
\ir ../migrations/029_live_reliability.sql
DO $check$
BEGIN
    IF (SELECT count(*) FROM core.live_preference WHERE member_id IN ('u029-1','u029-10')
        AND general_until>now()+interval '23 hours' AND general_share_id IS NOT NULL) <> 2
       OR EXISTS (SELECT 1 FROM core.live_preference WHERE member_id IN ('u029-2','u029-3')
                  AND general_until IS NOT NULL)
       OR (SELECT count(*) FROM core.live_preference WHERE member_id IN ('u029-11','u029-12')
           AND general_until IS NULL AND general_share_id IS NULL) <> 2
       OR NOT EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='u029-4'
                      AND general_until BETWEEN now() AND now()+interval '1 hour')
       OR EXISTS (SELECT 1 FROM core.live_preference WHERE member_id IN ('u029-5','u029-6','u029-7','u029-8','u029-9')
                  AND (general_until>now() OR general_share_id IS NOT NULL)) THEN
        RAISE EXCEPTION 'Incorrect grant restoration';
    END IF;
END;
$check$;
DELETE FROM core.live_preference WHERE member_id='u029-10';
\ir ../migrations/029_live_reliability.sql
DO $check$
BEGIN
    IF EXISTS (SELECT 1 FROM core.live_preference WHERE member_id='u029-10') THEN
        RAISE EXCEPTION 'Rerun granted sharing';
    END IF;
END;
$check$;
