-- 021_venue_availability.sql
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
-- Existing catalogue venues are now platform-wide. Subsequent creates default to community-specific.
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'event' AND table_name = 'venue' AND column_name = 'availability'
    ) THEN
        ALTER TABLE event.venue ADD COLUMN availability varchar(16) NOT NULL DEFAULT 'COMMUNITY';
        ALTER TABLE history.event_venue ADD COLUMN IF NOT EXISTS availability varchar(16) NOT NULL DEFAULT 'COMMUNITY';
        UPDATE event.venue SET availability = 'PLATFORM';
    END IF;
END $$;

ALTER TABLE event.venue DROP CONSTRAINT IF EXISTS ck_venue_availability;
ALTER TABLE event.venue ADD CONSTRAINT ck_venue_availability CHECK (availability IN ('COMMUNITY', 'PLATFORM'));

CREATE OR REPLACE VIEW history.event_venue_all AS
    SELECT * FROM event.venue
    UNION ALL
    SELECT * FROM history.event_venue;

ALTER TABLE event.event DROP CONSTRAINT IF EXISTS fk_event_venue_community;
ALTER TABLE event.event DROP CONSTRAINT IF EXISTS fk_event_venue_id;
ALTER TABLE event.event ADD CONSTRAINT fk_event_venue_id
    FOREIGN KEY (venue_id) REFERENCES event.venue (venue_id);

-- Existing event references remain valid after visibility changes.
CREATE OR REPLACE FUNCTION ops.enforce_event_venue_availability()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.venue_id IS NOT DISTINCT FROM OLD.venue_id
           AND NEW.community_id IS NOT DISTINCT FROM OLD.community_id THEN
            RETURN NEW;
        END IF;
    END IF;
    IF NEW.venue_id IS NOT NULL THEN
        PERFORM 1 FROM event.venue v
        WHERE v.venue_id = NEW.venue_id
          AND (v.community_id = NEW.community_id OR v.availability = 'PLATFORM')
        FOR SHARE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'venue is unavailable to event community' USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS enforce_event_venue_availability ON event.event;
CREATE TRIGGER enforce_event_venue_availability
    BEFORE INSERT OR UPDATE OF venue_id, community_id ON event.event
    FOR EACH ROW EXECUTE FUNCTION ops.enforce_event_venue_availability();

CREATE INDEX IF NOT EXISTS ix_event_venue_schedule
    ON event.event (venue_id, starts_at, ends_at)
    WHERE status IN ('PUBLISHED', 'ACTIVE');

-- END FULL SETUP BODY

COMMIT;
