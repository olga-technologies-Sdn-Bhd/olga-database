-- Restore the temporal history shape after the SCI rate-limit columns were added.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;
DO $$
BEGIN
    IF current_database() NOT IN ('olga_connect_dev', 'olga_connect_prod') THEN
        RAISE EXCEPTION 'Unexpected database: %', current_database();
    END IF;
END $$;

ALTER TABLE history.notification_notification_policy
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS max_per_week smallint NOT NULL DEFAULT 32767,
    ADD COLUMN IF NOT EXISTS rate_limit_bypass boolean NOT NULL DEFAULT false;

CREATE OR REPLACE VIEW history.notification_notification_policy_all AS
    SELECT * FROM notification.notification_policy
    UNION ALL
    SELECT * FROM history.notification_notification_policy;

DO $$
BEGIN
    IF (SELECT array_agg(format('%I:%s', attname, format_type(atttypid, atttypmod)) ORDER BY attnum)
        FROM pg_attribute WHERE attrelid = 'notification.notification_policy'::regclass AND attnum > 0 AND NOT attisdropped)
        IS DISTINCT FROM
       (SELECT array_agg(format('%I:%s', attname, format_type(atttypid, atttypmod)) ORDER BY attnum)
        FROM pg_attribute WHERE attrelid = 'history.notification_notification_policy'::regclass AND attnum > 0 AND NOT attisdropped) THEN
        RAISE EXCEPTION 'Notification policy history schema does not match the live table';
    END IF;
END $$;

COMMIT;
