-- 015_push_notification_policies.sql
-- Push notification policies for event reminders and event changes.
--
-- Why: Olga.Core's Worker (feature/push-all-cases) now sends these as PUSH:
--   EVENT_REMINDER          "Starts in 30 min · <venue>" to registered members
--   EVENT_STARTED           "Happening now · <venue>" to registered members
--   EVENT_CANCELLED         also as a push (the IN_APP policy from 011 stays)
--   EVENT_DETAILS_CHANGED   also as a push (the IN_APP policy from 011 stays)
--   HOSTED_EVENT_INVITATION also as a push (the IN_APP policy from 010 stays)
--   MEETING_TIME            "Time to meet Priya", 10 min after a Commit agreed for "in 10 minutes"
--   MEETING_CONFIRM         "Did you meet Farid yesterday?", once per member at 9am Malaysia time
-- Core checks for an ACTIVE PUSH policy before queueing each of these, so until this runs
-- nothing is sent and nothing fails. Commit, accepted-Commit and chat pushes already have policies.
--
-- Same shape as 011_event_change_notifications.sql. Safe to run twice
-- The policy-version unique index uses NULLS NOT DISTINCT for community_id.

BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

INSERT INTO notification.notification_policy (
    community_id, purpose_code, channel, policy_version, status, member_opt_out_allowed,
    quiet_hours_behavior, dedupe_window_seconds, max_per_hour, max_per_day, max_per_week,
    rate_limit_bypass, max_attempts, retry_schedule_seconds, ttl_minutes, effective_from
)
SELECT NULL, seed.purpose_code, 'PUSH', 1, 'ACTIVE', true,
    seed.quiet_hours_behavior, 300, 32767, 32767, 32767,
    true, 3, '60,300,1800', seed.ttl_minutes, CURRENT_TIMESTAMP
FROM (VALUES
    -- Time-critical: ignore quiet hours, and drop the push once it is no longer true.
    ('EVENT_REMINDER',          'BYPASS',   30),
    ('EVENT_STARTED',           'BYPASS',   60),
    ('EVENT_CANCELLED',         'BYPASS', 1440),
    ('EVENT_DETAILS_CHANGED',   'BYPASS', 1440),
    ('MEETING_TIME',            'BYPASS',   20),
    -- Not urgent: wait for quiet hours to end.
    ('MEETING_CONFIRM',         'DEFER',   720),
    ('HOSTED_EVENT_INVITATION', 'DEFER', 10080)
) AS seed(purpose_code, quiet_hours_behavior, ttl_minutes)
ON CONFLICT (community_id, purpose_code, channel, policy_version) DO NOTHING;

COMMIT;

-- Check (expect 7 rows, all ACTIVE):
-- SELECT purpose_code, channel, status, quiet_hours_behavior, ttl_minutes
-- FROM notification.notification_policy
-- WHERE community_id IS NULL AND channel = 'PUSH' AND status = 'ACTIVE'
--   AND effective_from <= CURRENT_TIMESTAMP
--   AND (effective_to IS NULL OR effective_to > CURRENT_TIMESTAMP)
--   AND purpose_code IN
--   ('EVENT_REMINDER','EVENT_STARTED','EVENT_CANCELLED','EVENT_DETAILS_CHANGED','HOSTED_EVENT_INVITATION',
--    'MEETING_TIME','MEETING_CONFIRM');
--
-- Also check Go Live's existing MATCH push policy is there (Core already queues MATCH pushes;
-- expect 1 ACTIVE row). Confirm explicit activation if absent:
-- SELECT purpose_code, channel, status FROM notification.notification_policy
-- WHERE community_id IS NULL AND purpose_code = 'MATCH' AND channel = 'PUSH'
--   AND status = 'ACTIVE' AND effective_from <= CURRENT_TIMESTAMP
--   AND (effective_to IS NULL OR effective_to > CURRENT_TIMESTAMP);
