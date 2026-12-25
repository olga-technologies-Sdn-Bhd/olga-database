-- A new member can be active before submitting goals. Leave initial setup to the app.
BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL ROLE olga_ddl_admin;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
-- BEGIN FULL SETUP BODY
CREATE OR REPLACE VIEW notification.vw_intent_reminder AS
SELECT a.member_id, a.purpose_code, c.channel,
       'not_' || md5(a.member_id || ':' || a.purpose_code || ':' || c.channel || ':' || coalesce(a.intent_set_id,'initial')) AS notification_id
FROM (
    SELECT i.member_id,i.intent_set_id,
           CASE WHEN i.intent_status='READY' THEN 'INTENT_REVIEW' ELSE 'INTENT_MISSING' END AS purpose_code
    FROM social.vw_primary_intent i
    JOIN core.member_profile p ON p.member_id=i.member_id AND p.profile_status='ACTIVE'
    WHERE (i.intent_status IN ('MISSING','FAILED') AND p.created_at<=CURRENT_TIMESTAMP-interval '5 minutes'
           -- Only submitted goals have both fields. Removal preserves them on the expired revision.
           AND EXISTS (SELECT 1 FROM nlp.venture_intent_set submitted
                       WHERE submitted.owner_member_id=i.member_id
                         AND submitted.previewed_at IS NOT NULL AND submitted.tag_fingerprint IS NOT NULL))
       OR (i.intent_status='READY' AND i.submitted_at<=CURRENT_TIMESTAMP-interval '90 days'
           AND EXISTS (SELECT 1 FROM notification.notification_preference pref
                       WHERE pref.member_id=i.member_id AND pref.purpose_code='INTENT_REVIEW' AND pref.push_enabled))
) a CROSS JOIN (VALUES ('IN_APP'),('PUSH')) c(channel);
-- END FULL SETUP BODY
COMMIT;
