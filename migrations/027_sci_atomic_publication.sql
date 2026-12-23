-- Apply once per existing DEV or PROD database before Core, then NLP.
BEGIN;
SET LOCAL lock_timeout = '10s';
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;
DO $guard$
BEGIN
    IF current_database() NOT IN ('olga_connect_dev','olga_connect_prod') THEN
        RAISE EXCEPTION 'Unexpected database %', current_database();
    END IF;
END;
$guard$;

-- BEGIN FULL SETUP BODY
-- NULL scored_count identifies legacy deliveries, including partially processed jobs.
-- No backfill, score writes, version bumps or rescore jobs on installation.
ALTER TABLE nlp.sci_scoring_job
    ADD COLUMN IF NOT EXISTS lease_id uuid,
    ADD COLUMN IF NOT EXISTS config_row_version bigint,
    ADD COLUMN IF NOT EXISTS skipped_links bigint[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS scored_count integer,
    ADD COLUMN IF NOT EXISTS skipped_count integer NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS failed_count integer NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS published_at timestamptz;

ALTER TABLE social.sci_member_state
    ADD COLUMN IF NOT EXISTS published_job_pk bigint;

DO $constraints$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='nlp.sci_scoring_job'::regclass
                   AND conname='ck_sci_page_counts') THEN
        ALTER TABLE nlp.sci_scoring_job ADD CONSTRAINT ck_sci_page_counts
        CHECK (skipped_count >= 0 AND failed_count >= 0
        AND (scored_count IS NULL OR (scored_count >= 0 AND processed_count = scored_count + skipped_count))
        AND (published_at IS NULL OR (status = 'SUCCEEDED' AND failed_count = 0 AND scored_count IS NOT NULL)));
    END IF;
END;
$constraints$;

CREATE INDEX IF NOT EXISTS ix_sci_history_job_link
    ON nlp.sci_link_score_history (cause_event_id, contact_link_pk) WHERE NOT promoted_to_current;
CREATE INDEX IF NOT EXISTS ix_sci_unpublished_owner_job
    ON nlp.sci_scoring_job (owner_member_id, sci_scoring_job_pk DESC)
    WHERE status='SUCCEEDED' AND scored_count IS NOT NULL AND published_at IS NULL;
CREATE INDEX IF NOT EXISTS ix_sci_unfinished_owner_version
    ON nlp.sci_scoring_job (owner_member_id, projection_version, sci_scoring_job_pk)
    WHERE status IN ('PENDING','RUNNING','FAILED');

GRANT UPDATE (lease_id, scored_count, skipped_count, failed_count, skipped_links)
    ON nlp.sci_scoring_job TO olga_nlp_worker;
GRANT SELECT ON nlp.sci_link_score_history, nlp.sci_scoring_job TO olga_dml_writer;
GRANT UPDATE (promoted_to_current) ON nlp.sci_link_score_history TO olga_dml_writer;
GRANT SELECT, INSERT, UPDATE ON nlp.sci_link_score TO olga_dml_writer;
DO $sequence$
BEGIN
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO olga_dml_writer',
        pg_get_serial_sequence('nlp.sci_link_score','sci_link_score_pk'));
END;
$sequence$;
GRANT UPDATE (published_at, skipped_links) ON nlp.sci_scoring_job TO olga_dml_writer;

-- A zero-row page can also mean the owner embeddings are missing. Lock the
-- current revision even for a zero-contact owner and distinguish these cases.
CREATE OR REPLACE FUNCTION nlp.lock_sci_job_inputs(p_job_id varchar, p_lease_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $body$
DECLARE
    intent_pk bigint;
    config_version bigint;
    pinned_version bigint;
    lease_deadline timestamptz;
BEGIN
    SELECT s.primary_intent_set_pk, j.config_row_version, j.locked_until INTO intent_pk, pinned_version, lease_deadline
    FROM nlp.sci_scoring_job j
    JOIN social.sci_member_state s ON s.owner_member_id = j.owner_member_id
        AND s.current_projection_version = j.projection_version AND s.primary_venture_pk = j.venture_pk
    WHERE j.job_id = p_job_id AND j.status = 'RUNNING' AND j.lease_id = p_lease_id
      AND (s.published_job_pk IS NULL OR s.published_job_pk < j.sci_scoring_job_pk)
    FOR SHARE OF s FOR UPDATE OF j;
    IF intent_pk IS NULL THEN RETURN false; END IF;
    IF lease_deadline IS NULL OR lease_deadline <= clock_timestamp() THEN
        RAISE EXCEPTION 'SCI_LEASE_LOST' USING ERRCODE = 'P0273';
    END IF;
    SELECT row_version INTO STRICT config_version FROM nlp.sci_scoring_config
    WHERE scoring_config_id='SCI_GLOBAL_V2' AND status='ACTIVE' FOR SHARE;
    IF pinned_version IS NULL THEN
        UPDATE nlp.sci_scoring_job SET config_row_version=config_version WHERE job_id=p_job_id;
    ELSIF pinned_version <> config_version THEN
        RAISE EXCEPTION 'SCI_CONFIG_CHANGED' USING ERRCODE = 'P0272';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM nlp.venture_intent_set v
        JOIN nlp.nlp_intent i ON i.venture_intent_set_pk = v.venture_intent_set_pk
        JOIN nlp.nlp_embedding e ON e.intent_id = i.intent_id AND e.normalized_hash = i.normalized_hash
        JOIN nlp.nlp_model_version m ON m.model_version = e.model_version
            AND m.preprocessing_version = i.preprocessing_version
        WHERE v.venture_intent_set_pk = intent_pk AND v.status = 'ACTIVE'
          AND i.intent_type IN ('OFFER','WANT') AND i.status = 'MATCH_READY'
          AND e.status = 'ACTIVE' AND m.status = 'ACTIVE' AND m.dimensions = 1536
        GROUP BY m.model_version, m.preprocessing_version HAVING count(DISTINCT i.intent_type) = 2
    ) THEN
        RAISE EXCEPTION 'SCI_OWNER_INPUTS_MISSING' USING ERRCODE = 'P0271';
    END IF;
    RETURN true;
END;
$body$;
REVOKE ALL ON FUNCTION nlp.lock_sci_job_inputs(varchar, uuid) FROM PUBLIC, olga_dml_writer;
GRANT EXECUTE ON FUNCTION nlp.lock_sci_job_inputs(varchar, uuid) TO olga_nlp_worker, olga_dml_writer;

-- Frozen rows retain score history, but cannot retain an active relationship layer.
CREATE OR REPLACE FUNCTION social.clear_inactive_sci_layer()
RETURNS trigger LANGUAGE plpgsql SET search_path = pg_catalog AS $body$
BEGIN
    NEW.layer_code := NULL;
    NEW.layer_ordinal := NULL;
    RETURN NEW;
END;
$body$;
CREATE OR REPLACE TRIGGER clear_inactive_sci_layer
BEFORE UPDATE ON social.sci_contact_projection
FOR EACH ROW WHEN (NOT NEW.counts_in_sci OR NEW.outcome_points <= 0)
EXECUTE FUNCTION social.clear_inactive_sci_layer();

-- The NLP role can read only eligible general profiles. It has no direct
-- contact/member table access and cannot insert arbitrary scoring jobs.
CREATE OR REPLACE VIEW nlp.sci_profile_embedding_inputs WITH (security_barrier=true) AS
SELECT l.contact_link_pk,l.owner_member_id,l.contact_member_id,s.primary_venture_pk,
       p.headline,p.role_category,p.professional_summary,p.updated_at
FROM social.contact_link l
JOIN social.contact_record r ON r.contact_record_pk=l.contact_record_pk AND r.status='ACTIVE'
JOIN iam.member m ON m.member_id=l.contact_member_id AND m.status='ACTIVE' AND m.deleted_at IS NULL
JOIN core.member_profile p ON p.member_id=m.member_id AND p.profile_status='ACTIVE'
JOIN social.sci_member_state s ON s.owner_member_id=l.owner_member_id AND s.primary_intent_set_pk IS NOT NULL
WHERE l.lifecycle_state IN ('INVITED','JOINED','REQUEST_PENDING','CONNECTED')
  AND (l.lifecycle_state='CONNECTED' OR r.expires_at IS NULL OR r.expires_at>CURRENT_TIMESTAMP)
  AND (p.visibility IN ('PUBLIC','MEMBERS') OR (p.visibility='CONNECTED' AND l.lifecycle_state='CONNECTED'))
  AND concat_ws('',p.headline,p.role_category,p.professional_summary)<>''
  AND NOT EXISTS (SELECT 1 FROM social.sci_member_state c
                  WHERE c.owner_member_id=l.contact_member_id AND c.primary_intent_set_pk IS NOT NULL)
  AND NOT EXISTS (SELECT 1 FROM social.member_block b WHERE b.removed_at IS NULL
      AND ((b.blocker_member_id=l.owner_member_id AND b.blocked_member_id=l.contact_member_id)
        OR (b.blocker_member_id=l.contact_member_id AND b.blocked_member_id=l.owner_member_id)));
REVOKE ALL ON nlp.sci_profile_embedding_inputs FROM PUBLIC, olga_reader, olga_dml_writer;
GRANT SELECT ON nlp.sci_profile_embedding_inputs TO olga_nlp_worker, olga_dml_writer;

CREATE OR REPLACE FUNCTION nlp.queue_sci_profile_if_current(
    p_link bigint, p_owner varchar, p_contact varchar, p_venture bigint, p_updated timestamptz,
    p_job varchar, p_dedupe varchar)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $body$
BEGIN
    PERFORM 1 FROM social.contact_link WHERE contact_link_pk=p_link AND owner_member_id=p_owner
        AND contact_member_id=p_contact FOR UPDATE;
    IF NOT FOUND THEN RETURN false; END IF;
    PERFORM 1 FROM nlp.sci_profile_embedding_inputs i
    JOIN core.member_profile p ON p.member_id=i.contact_member_id AND p.updated_at=p_updated
    JOIN social.sci_member_state s ON s.owner_member_id=i.owner_member_id AND s.primary_venture_pk=p_venture
    WHERE i.contact_link_pk=p_link AND i.updated_at=p_updated AND i.primary_venture_pk=p_venture
    FOR SHARE OF p,s;
    IF NOT FOUND THEN RETURN false; END IF;
    INSERT INTO nlp.sci_scoring_job(job_id,owner_member_id,venture_pk,trigger_member_id,trigger_type,dedupe_key)
    VALUES(p_job,p_owner,p_venture,p_contact,'CONTACT_PROFILE_CHANGED',p_dedupe)
    ON CONFLICT(dedupe_key) DO NOTHING;
    RETURN true;
END;
$body$;
REVOKE ALL ON FUNCTION nlp.queue_sci_profile_if_current(bigint,varchar,varchar,bigint,timestamptz,varchar,varchar)
    FROM PUBLIC, olga_dml_writer;
GRANT EXECUTE ON FUNCTION nlp.queue_sci_profile_if_current(bigint,varchar,varchar,bigint,timestamptz,varchar,varchar)
    TO olga_nlp_worker, olga_dml_writer;

-- Only aggregate health is visible to the NLP worker.
CREATE OR REPLACE VIEW nlp.sci_publication_health AS
SELECT count(*)::int AS awaiting_publication,
       count(*) FILTER (WHERE j.updated_at < CURRENT_TIMESTAMP - interval '10 minutes')::int AS overdue,
       (SELECT count(*)::int FROM social.sci_member_state
        WHERE projection_status='RECALCULATING'
          AND projection_started_at < CURRENT_TIMESTAMP - interval '10 minutes') AS stalled
FROM nlp.sci_scoring_job j
JOIN social.sci_member_state s ON s.owner_member_id=j.owner_member_id
    AND s.current_projection_version=j.projection_version AND s.primary_venture_pk=j.venture_pk
WHERE j.status='SUCCEEDED' AND j.scored_count IS NOT NULL AND j.published_at IS NULL
  AND (s.published_job_pk IS NULL OR j.sci_scoring_job_pk > s.published_job_pk);
GRANT SELECT ON nlp.sci_publication_health TO olga_nlp_worker, olga_dml_writer;

DO $verify$
BEGIN
    IF NOT has_column_privilege('olga_nlp_worker','nlp.sci_scoring_job','lease_id','UPDATE')
       OR NOT has_column_privilege('olga_nlp_worker','nlp.sci_scoring_job','processed_count','UPDATE')
       OR NOT has_table_privilege('olga_nlp_worker','nlp.sci_scoring_job','SELECT')
       OR NOT has_table_privilege('olga_nlp_worker','nlp.sci_profile_embedding_inputs','SELECT')
       OR NOT has_table_privilege('olga_nlp_worker','ops.outbox_event','INSERT')
       OR NOT has_column_privilege('olga_dml_writer','social.sci_member_state','published_job_pk','UPDATE')
       OR NOT has_column_privilege('olga_dml_writer','nlp.sci_scoring_job','published_at','UPDATE')
       OR NOT has_table_privilege('olga_dml_writer','nlp.sci_link_score_history','SELECT') THEN
        RAISE EXCEPTION 'SCI publication role permissions are incomplete';
    END IF;
END;
$verify$;
-- END FULL SETUP BODY
COMMIT;
