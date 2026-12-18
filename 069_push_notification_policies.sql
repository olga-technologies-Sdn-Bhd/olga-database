-- Seed product PUSH notification policies (version 1).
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
