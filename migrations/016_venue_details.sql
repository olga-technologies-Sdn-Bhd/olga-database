-- 016_venue_details.sql
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
ALTER TABLE event.venue
    ADD COLUMN IF NOT EXISTS venue_type varchar(80),
    ADD COLUMN IF NOT EXISTS cuisines text[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS description varchar(500),
    ADD COLUMN IF NOT EXISTS venue_group varchar(120),
    ADD COLUMN IF NOT EXISTS locality varchar(120),
    ADD COLUMN IF NOT EXISTS address varchar(300),
    ADD COLUMN IF NOT EXISTS latitude double precision,
    ADD COLUMN IF NOT EXISTS longitude double precision,
    ADD COLUMN IF NOT EXISTS contact_phone varchar(32);

-- The existing versioning trigger archives the complete venue row by column order.
-- Legacy community migrations may have added community_id only to the live table.
ALTER TABLE history.event_venue
    ADD COLUMN IF NOT EXISTS community_id varchar(64),
    ADD COLUMN IF NOT EXISTS venue_type varchar(80),
    ADD COLUMN IF NOT EXISTS cuisines text[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS description varchar(500),
    ADD COLUMN IF NOT EXISTS venue_group varchar(120),
    ADD COLUMN IF NOT EXISTS locality varchar(120),
    ADD COLUMN IF NOT EXISTS address varchar(300),
    ADD COLUMN IF NOT EXISTS latitude double precision,
    ADD COLUMN IF NOT EXISTS longitude double precision,
    ADD COLUMN IF NOT EXISTS contact_phone varchar(32);

CREATE OR REPLACE VIEW history.event_venue_all AS
    SELECT * FROM event.venue
    UNION ALL
    SELECT * FROM history.event_venue;

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'event.venue'::regclass AND conname = 'ck_venue_coordinates') THEN
        ALTER TABLE event.venue ADD CONSTRAINT ck_venue_coordinates CHECK (
            (latitude IS NULL AND longitude IS NULL) OR
            (latitude IS NOT NULL AND longitude IS NOT NULL AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'event.venue'::regclass AND conname = 'ck_venue_cuisines_count') THEN
        ALTER TABLE event.venue ADD CONSTRAINT ck_venue_cuisines_count CHECK (cardinality(cuisines) <= 8);
    END IF;
END $$;

-- END FULL SETUP BODY

COMMIT;
