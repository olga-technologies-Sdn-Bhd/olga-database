/* OLGA Connect v3.0 -> v3.1: member-hosted events, free-hosting phase 1. */
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));

DO $precheck$
BEGIN
    IF COALESCE(obj_description('ops'::regnamespace, 'pg_namespace'), '') NOT IN ('OLGA.SchemaVersion=3.0', 'OLGA.SchemaVersion=3.1') THEN
        RAISE EXCEPTION 'Member-hosting migration requires schema version 3.0 or 3.1; found %.',
            obj_description('ops'::regnamespace, 'pg_namespace');
    END IF;
END;
$precheck$;

SET LOCAL ROLE olga_ddl_admin;

CREATE TABLE IF NOT EXISTS event.venue_package (
    venue_package_pk bigint GENERATED ALWAYS AS IDENTITY NOT NULL,
    venue_package_id varchar(64) NOT NULL,
    venue_id varchar(64) NOT NULL,
    name varchar(120) NOT NULL,
    description varchar(500) NULL,
    price_minor int NOT NULL,
    currency char(3) NOT NULL,
    min_guests smallint NOT NULL,
    max_guests smallint NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    CONSTRAINT pk_venue_package PRIMARY KEY (venue_package_pk),
    CONSTRAINT ux_venue_package_id UNIQUE (venue_package_id),
    CONSTRAINT fk_venue_package_venue FOREIGN KEY (venue_id) REFERENCES event.venue (venue_id),
    CONSTRAINT ck_venue_package_values CHECK (
        price_minor >= 0 AND min_guests > 0 AND max_guests >= min_guests
        AND currency ~ '^[A-Z]{3}$' AND status IN ('ACTIVE','RETIRED'))
);

ALTER TABLE event.event
    ADD COLUMN IF NOT EXISTS host_member_id varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS origin varchar(16) NOT NULL DEFAULT 'ADMIN',
    ADD COLUMN IF NOT EXISTS capacity smallint NULL,
    ADD COLUMN IF NOT EXISTS min_attendees smallint NULL,
    ADD COLUMN IF NOT EXISTS theme varchar(120) NULL,
    ADD COLUMN IF NOT EXISTS venue_package_id varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS custom_venue_text varchar(300) NULL;

ALTER TABLE event.event_registration
    ADD COLUMN IF NOT EXISTS invited_by_member_id varchar(64) NULL;

ALTER TABLE ops.idempotency_record ADD COLUMN IF NOT EXISTS response_body text NULL;

ALTER TABLE event.event DROP CONSTRAINT IF EXISTS fk_event_host_member_id;
ALTER TABLE event.event ADD CONSTRAINT fk_event_host_member_id FOREIGN KEY (host_member_id) REFERENCES iam.member (member_id);
ALTER TABLE event.event DROP CONSTRAINT IF EXISTS fk_event_venue_package_id;
SELECT ops.add_constraint_if_missing('event', 'venue_package', 'ux_venue_package_id_venue', $constraint$UNIQUE (venue_package_id, venue_id)$constraint$);
ALTER TABLE event.event ADD CONSTRAINT fk_event_venue_package_id FOREIGN KEY (venue_package_id, venue_id) REFERENCES event.venue_package (venue_package_id, venue_id);
ALTER TABLE event.event DROP CONSTRAINT IF EXISTS ck_event_hosting_values;
ALTER TABLE event.event ADD CONSTRAINT ck_event_hosting_values CHECK (
    origin IN ('ADMIN','MEMBER')
    AND (origin <> 'MEMBER' OR host_member_id IS NOT NULL)
    AND (capacity IS NULL OR capacity > 0)
    AND (min_attendees IS NULL OR (min_attendees > 0 AND capacity IS NOT NULL AND min_attendees <= capacity))
    AND (venue_package_id IS NULL OR venue_id IS NOT NULL));

ALTER TABLE event.event_registration DROP CONSTRAINT IF EXISTS fk_event_registration_invited_by_member_id;
ALTER TABLE event.event_registration ADD CONSTRAINT fk_event_registration_invited_by_member_id FOREIGN KEY (invited_by_member_id) REFERENCES iam.member (member_id);
ALTER TABLE event.event_registration DROP CONSTRAINT IF EXISTS ck_event_registration_status;
ALTER TABLE event.event_registration ADD CONSTRAINT ck_event_registration_status CHECK (status IN ('INVITED','REGISTERED','CHECKED_IN','DECLINED','CANCELLED'));
ALTER TABLE event.event_registration DROP CONSTRAINT IF EXISTS ck_event_registration_source;
ALTER TABLE event.event_registration ADD CONSTRAINT ck_event_registration_source CHECK (source IN ('APP','ADMIN','IMPORT','HOST_INVITE'));

ALTER TABLE ops.sync_change DROP CONSTRAINT IF EXISTS ck_sync_change_values;
ALTER TABLE ops.sync_change ADD CONSTRAINT ck_sync_change_values CHECK (
    change_type IN ('UPSERT','DELETE')
    AND resource_type IN ('PROFILE','MATCH','REQUEST','CONVERSATION','MESSAGE','NOTIFICATION','EVENT','EVENT_REGISTRATION','CONSENT','LIVE_MODE','CONNECTION','PRIVACY_REQUEST')
    AND expires_at > occurred_at);

CREATE INDEX IF NOT EXISTS ix_event_host_member_starts_at ON event.event (host_member_id, starts_at) WHERE host_member_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS ix_event_registration_event_id_status ON event.event_registration (event_id, status);
CREATE INDEX IF NOT EXISTS ix_venue_package_venue_status ON event.venue_package (venue_id, status);

DROP TRIGGER IF EXISTS set_row_version ON event.venue_package;
CREATE TRIGGER set_row_version BEFORE UPDATE ON event.venue_package FOR EACH ROW EXECUTE FUNCTION ops.set_row_version();

GRANT SELECT, INSERT, UPDATE, DELETE ON event.venue_package TO olga_dml_writer;
GRANT USAGE, SELECT, UPDATE ON SEQUENCE event.venue_package_venue_package_pk_seq TO olga_dml_writer;
GRANT SELECT ON event.venue_package TO olga_reader;

INSERT INTO notification.notification_policy (
    community_id, purpose_code, channel, policy_version, status, member_opt_out_allowed,
    quiet_hours_behavior, dedupe_window_seconds, max_per_hour, max_per_day, max_per_week,
    rate_limit_bypass, max_attempts, retry_schedule_seconds, ttl_minutes, effective_from
)
VALUES (NULL, 'HOSTED_EVENT_INVITATION', 'IN_APP', 1, 'ACTIVE', true,
    'BYPASS', 300, 32767, 32767, 32767, true, 3, '60,300,1800', 10080, CURRENT_TIMESTAMP)
ON CONFLICT (community_id, purpose_code, channel, policy_version) DO NOTHING;

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=3.1';

DO $verify$
BEGIN
    IF to_regclass('event.venue_package') IS NULL
       OR NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema='event' AND table_name='event' AND column_name='host_member_id')
       OR NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid='event.venue_package'::regclass AND tgname='set_row_version' AND tgenabled <> 'D')
    THEN RAISE EXCEPTION 'Member-hosting migration verification failed.';
    END IF;
END;
$verify$;

COMMIT;
