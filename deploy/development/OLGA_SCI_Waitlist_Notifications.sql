-- Development deployment artifact for olga_connect_dev, after migration 018.
BEGIN;
DO $dev_guard$
BEGIN
    IF current_database() <> 'olga_connect_dev' THEN
        RAISE EXCEPTION 'This deployment artifact targets olga_connect_dev; connected to %.', current_database();
    END IF;
END;
$dev_guard$;
-- Apply after migration 018 before deploying the SCI Waitlist notification worker.
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
INSERT INTO notification.notification_policy (
    community_id,purpose_code,channel,policy_version,status,member_opt_out_allowed,
    quiet_hours_behavior,dedupe_window_seconds,max_per_hour,max_per_day,max_per_week,
    rate_limit_bypass,max_attempts,retry_schedule_seconds,ttl_minutes,effective_from)
SELECT NULL,seed.purpose_code,'IN_APP',1,'ACTIVE',true,'BYPASS',300,
       32767,32767,32767,true,3,'60,300,1800',10080,CURRENT_TIMESTAMP
FROM (VALUES ('SCI_WAITLIST_ENTERED'),('SCI_WAITLIST_EXITED')) seed(purpose_code)
ON CONFLICT (community_id,purpose_code,channel,policy_version) DO NOTHING;
-- END FULL SETUP BODY

COMMIT;
