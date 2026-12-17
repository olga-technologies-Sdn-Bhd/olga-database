BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- A venture intent set stores both 4,000-character components and their labels.
ALTER TABLE nlp.venture_intent_set ALTER COLUMN raw_text TYPE text;

-- NULL identifies legacy jobs whose projection cannot be established safely.
ALTER TABLE nlp.sci_scoring_job ADD COLUMN IF NOT EXISTS projection_version bigint;

CREATE OR REPLACE FUNCTION nlp.set_sci_scoring_job_projection_version()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
BEGIN
    SELECT NULLIF(state.current_projection_version, 0) INTO NEW.projection_version
    FROM social.sci_member_state state
    WHERE state.owner_member_id = NEW.owner_member_id AND state.primary_venture_pk = NEW.venture_pk
      AND state.primary_intent_set_pk IS NOT NULL;
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION nlp.set_sci_scoring_job_projection_version() FROM PUBLIC;
DROP TRIGGER IF EXISTS set_sci_scoring_job_projection_version ON nlp.sci_scoring_job;
CREATE TRIGGER set_sci_scoring_job_projection_version BEFORE INSERT ON nlp.sci_scoring_job
FOR EACH ROW EXECUTE FUNCTION nlp.set_sci_scoring_job_projection_version();

CREATE OR REPLACE FUNCTION nlp.is_current_sci_scoring_job(
    p_job_id varchar, p_intent_set_pk bigint, p_lock_projection boolean)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    v_query_result boolean;
BEGIN
    IF p_lock_projection THEN
        SELECT true INTO v_query_result
        FROM nlp.sci_scoring_job job
        JOIN social.sci_member_state state ON state.owner_member_id = job.owner_member_id
          AND state.primary_venture_pk = job.venture_pk AND state.current_projection_version = job.projection_version
        WHERE job.job_id = p_job_id AND job.status = 'RUNNING' AND state.primary_intent_set_pk = p_intent_set_pk
        FOR SHARE OF state;
    ELSE
        SELECT true INTO v_query_result
        FROM nlp.sci_scoring_job job
        JOIN social.sci_member_state state ON state.owner_member_id = job.owner_member_id
          AND state.primary_venture_pk = job.venture_pk AND state.current_projection_version = job.projection_version
        WHERE job.job_id = p_job_id AND job.status = 'RUNNING' AND state.primary_intent_set_pk IS NOT NULL;
    END IF;
    RETURN COALESCE(v_query_result, false);
END;
$function$;

REVOKE ALL ON FUNCTION nlp.is_current_sci_scoring_job(varchar, bigint, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION nlp.is_current_sci_scoring_job(varchar, bigint, boolean) TO olga_nlp_worker, olga_dml_writer;

-- Activate a fully embedded venture revision without granting the worker direct SCI writes.
CREATE OR REPLACE FUNCTION nlp.activate_ready_venture_intent(p_intent_id varchar)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog
AS $function$
DECLARE
    v_intent_set_id varchar(64);
    v_owner_member_id varchar(64);
    v_venture_id varchar(64);
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended(i.member_id, 0))
    FROM nlp.nlp_intent i WHERE i.intent_id=p_intent_id AND i.venture_intent_set_pk IS NOT NULL;
    IF NOT FOUND THEN RETURN; END IF;

    WITH ready AS (
        SELECT vis.venture_intent_set_pk, vis.owner_member_id, vis.venture_pk, vis.intent_set_id, vis.intent_version
          FROM nlp.venture_intent_set vis
         WHERE vis.venture_intent_set_pk=(SELECT venture_intent_set_pk FROM nlp.nlp_intent WHERE intent_id=p_intent_id)
           AND vis.status='PROCESSING'
           AND 2=(SELECT count(DISTINCT i.intent_type) FROM nlp.nlp_intent i
                  WHERE i.venture_intent_set_pk=vis.venture_intent_set_pk AND i.intent_type IN ('OFFER','WANT')
                    AND i.status='MATCH_READY' AND i.expires_at>CURRENT_TIMESTAMP)
           AND NOT EXISTS (SELECT 1 FROM nlp.venture_intent_set newer
                           WHERE newer.venture_pk=vis.venture_pk AND newer.status IN ('PROCESSING','ACTIVE')
                             AND newer.intent_version>vis.intent_version)
    ), superseded AS (
        UPDATE nlp.venture_intent_set previous
           SET status='SUPERSEDED', updated_at=CURRENT_TIMESTAMP
          FROM ready r
         WHERE previous.venture_pk=r.venture_pk AND previous.intent_version<r.intent_version
           AND previous.status IN ('ACTIVE','PROCESSING')
        RETURNING previous.venture_intent_set_pk
    ), activated AS (
        UPDATE nlp.venture_intent_set vis SET status='ACTIVE', updated_at=CURRENT_TIMESTAMP
        FROM ready r CROSS JOIN (SELECT count(*) FROM superseded) completed
        WHERE vis.venture_intent_set_pk=r.venture_intent_set_pk
        RETURNING vis.venture_intent_set_pk, vis.owner_member_id, vis.venture_pk, vis.intent_set_id
    ), state_changed AS (
        INSERT INTO social.sci_member_state (
            state_id, owner_member_id, primary_venture_pk, primary_intent_set_pk,
            projection_status, current_projection_version, projection_started_at)
        SELECT 'state_' || substr(md5(a.owner_member_id),1,32), a.owner_member_id,
               a.venture_pk, a.venture_intent_set_pk, 'RECALCULATING', 1, CURRENT_TIMESTAMP
        FROM activated a
        ON CONFLICT (owner_member_id) DO UPDATE SET
            primary_venture_pk=EXCLUDED.primary_venture_pk,
            primary_intent_set_pk=EXCLUDED.primary_intent_set_pk,
            projection_status='RECALCULATING',
            current_projection_version=social.sci_member_state.current_projection_version + 1,
            projection_started_at=CURRENT_TIMESTAMP,
            projection_completed_at=NULL,
            projection_error_code=NULL,
            updated_at=CURRENT_TIMESTAMP
        RETURNING owner_member_id, current_projection_version
    ), published AS (
        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json, occurred_at)
        SELECT 'intent_' || substr(md5(a.intent_set_id),1,32), 'SCI_INTENT', a.intent_set_id,
               'SciPrimaryIntentChanged.v1',
               jsonb_build_object(
                   'owner_member_id', a.owner_member_id,
                   'intent_set_id', a.intent_set_id,
                   'projection_version', s.current_projection_version),
               CURRENT_TIMESTAMP
        FROM activated a JOIN state_changed s ON s.owner_member_id=a.owner_member_id
        ON CONFLICT (outbox_event_id) DO NOTHING
        RETURNING aggregate_id
    )
    SELECT a.intent_set_id, a.owner_member_id, v.venture_id
    INTO v_intent_set_id, v_owner_member_id, v_venture_id
    FROM activated a
    JOIN core.venture v ON v.venture_pk=a.venture_pk
    JOIN state_changed s ON s.owner_member_id=a.owner_member_id
    CROSS JOIN (SELECT count(*) FROM published) emitted;

    -- Enqueue in a separate statement so the job trigger sees the new projection version.
    IF FOUND THEN
        PERFORM nlp.enqueue_sci_scoring_job(
            'sci_' || substr(md5(v_intent_set_id),1,32), v_owner_member_id, v_venture_id, v_owner_member_id,
            'OWNER_INTENT_READY', 'intent-ready:' || v_intent_set_id, CURRENT_TIMESTAMP);
    END IF;
END;
$function$;

REVOKE ALL ON FUNCTION nlp.activate_ready_venture_intent(varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION nlp.activate_ready_venture_intent(varchar) TO olga_nlp_worker, olga_dml_writer;

-- On upgrade, queue a fresh pass for projections with unfinished legacy work.
-- Keep existing READY summaries visible during recovery.
UPDATE social.sci_member_state
SET current_projection_version = 1
WHERE current_projection_version = 0 AND primary_venture_pk IS NOT NULL AND primary_intent_set_pk IS NOT NULL;

INSERT INTO nlp.sci_scoring_job (job_id, owner_member_id, venture_pk, trigger_type, dedupe_key)
SELECT 'sci_repair_' || md5(state.owner_member_id || ':' || state.current_projection_version),
       state.owner_member_id, state.primary_venture_pk, 'PROJECTION_VERSION_REPAIR',
       'projection-version-repair:' || state.owner_member_id || ':' || state.current_projection_version
FROM social.sci_member_state state
WHERE state.primary_venture_pk IS NOT NULL AND state.primary_intent_set_pk IS NOT NULL
  AND (state.projection_status = 'RECALCULATING' OR EXISTS (
       SELECT 1 FROM nlp.sci_scoring_job legacy
       WHERE legacy.owner_member_id = state.owner_member_id AND legacy.venture_pk = state.primary_venture_pk
         AND legacy.projection_version IS NULL AND legacy.status IN ('PENDING','RUNNING','FAILED')))
ON CONFLICT (dedupe_key) DO NOTHING;

COMMIT;
