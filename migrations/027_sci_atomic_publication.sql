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
-- Reconcile membership and totals only. No score edits, projection version bumps or rescore jobs.
ALTER TABLE nlp.sci_scoring_job
    ADD COLUMN IF NOT EXISTS lease_id uuid,
    ADD COLUMN IF NOT EXISTS config_row_version bigint,
    ADD COLUMN IF NOT EXISTS skipped_links bigint[] NOT NULL DEFAULT '{}',
    ADD COLUMN IF NOT EXISTS scored_links bigint[] NOT NULL DEFAULT '{}',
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

GRANT UPDATE (lease_id, scored_count, skipped_count, failed_count, skipped_links, scored_links)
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
GRANT UPDATE (published_at, skipped_links, scored_links, trigger_member_id) ON nlp.sci_scoring_job TO olga_dml_writer;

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
REVOKE ALL ON FUNCTION social.clear_inactive_sci_layer() FROM PUBLIC;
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
  AND (p.visibility IN ('PUBLIC','MEMBERS') OR (p.visibility='CONNECTED' AND l.lifecycle_state='CONNECTED'
       AND l.display_state='ACTIVE' AND EXISTS (
           SELECT 1 FROM social.connection c WHERE c.connection_id=l.connection_id AND c.status='ACTIVE'
             AND c.member_low_id=least(l.owner_member_id,l.contact_member_id)
             AND c.member_high_id=greatest(l.owner_member_id,l.contact_member_id))))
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

-- An estimate describes the source of a score, not the connection status.
-- Only a live, matching connection can qualify. Never recalculate a score here.
ALTER TABLE social.sci_contact_projection DROP CONSTRAINT IF EXISTS ck_sci_contact_projection_membership;
ALTER TABLE social.sci_contact_projection ADD CONSTRAINT ck_sci_contact_projection_membership CHECK (
    NOT (counts_in_sci AND counts_in_potential)
    AND (NOT counts_in_sci OR (projection_state='ACTIVE' AND lifecycle_state='CONNECTED'
        AND band='NETWORK' AND (NOT is_estimated OR (match_score IS NOT NULL AND match_score>=30))))
    AND (NOT counts_in_potential OR (projection_state='ACTIVE' AND lifecycle_state NOT IN ('CONNECTED','REMOVED')
        AND band='NETWORK'))
);

ALTER TABLE social.sci_contact_projection DROP CONSTRAINT IF EXISTS ck_sci_contact_projection_state;
ALTER TABLE social.sci_contact_projection ADD CONSTRAINT ck_sci_contact_projection_state CHECK (
    (projection_state='ACTIVE' AND frozen_at IS NULL AND freeze_reason IS NULL)
    OR (projection_state IN ('FROZEN','FORMER_MEMBER') AND frozen_at IS NOT NULL
        AND freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER','CONTEXT_CHANGED','PROFILE_HIDDEN')
        AND NOT counts_in_sci AND NOT counts_in_potential)
);

CREATE OR REPLACE VIEW social.sci_active_connection AS
SELECT l.contact_link_pk,l.owner_member_id
FROM social.contact_link l
JOIN social.connection c ON c.connection_id=l.connection_id AND c.status='ACTIVE'
    AND c.member_low_id=least(l.owner_member_id,l.contact_member_id)
    AND c.member_high_id=greatest(l.owner_member_id,l.contact_member_id)
JOIN social.contact_record r ON r.contact_record_pk=l.contact_record_pk AND r.status='ACTIVE'
JOIN iam.member m ON m.member_id=l.contact_member_id AND m.status='ACTIVE' AND m.deleted_at IS NULL
WHERE l.lifecycle_state='CONNECTED' AND l.display_state='ACTIVE'
  AND NOT EXISTS (SELECT 1 FROM social.member_block b WHERE b.removed_at IS NULL
      AND ((b.blocker_member_id=l.owner_member_id AND b.blocked_member_id=l.contact_member_id)
        OR (b.blocker_member_id=l.contact_member_id AND b.blocked_member_id=l.owner_member_id)));

-- Imported estimates with no member are not sourced from a member profile.
CREATE OR REPLACE VIEW social.sci_visible_profile_link AS
SELECT l.contact_link_pk
FROM social.contact_link l
JOIN core.member_profile p ON p.member_id=l.contact_member_id AND p.profile_status='ACTIVE'
JOIN iam.member m ON m.member_id=p.member_id AND m.status='ACTIVE' AND m.deleted_at IS NULL
LEFT JOIN social.sci_active_connection a ON a.contact_link_pk=l.contact_link_pk
WHERE p.visibility IN ('PUBLIC','MEMBERS') OR (p.visibility='CONNECTED' AND a.contact_link_pk IS NOT NULL);

-- Apply profile visibility when reading older embeddings too.
CREATE OR REPLACE FUNCTION nlp.get_sci_v2_scoring_candidates(
    p_owner_member_id varchar(64),
    p_after_link_pk bigint DEFAULT 0,
    p_max_rows int DEFAULT 200
)
RETURNS TABLE (
    contact_link_pk bigint,
    link_id varchar(64),
    contact_member_id varchar(64),
    lifecycle_state varchar(20),
    owner_venture_pk bigint,
    owner_intent_set_pk bigint,
    contact_intent_set_pk bigint,
    owner_structured_intent jsonb,
    contact_structured_intent jsonb,
    forward_cosine_distance double precision,
    reverse_cosine_distance double precision,
    is_estimated boolean,
    contact_intent_updated_at timestamptz,
    model_version varchar(128),
    preprocessing_version varchar(128)
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, core, iam, social, nlp
AS $function$
BEGIN
    IF p_max_rows NOT BETWEEN 50 AND 200 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'max_rows must be between 50 and 200.';
    END IF;
    IF p_after_link_pk < 0 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'after_link_pk cannot be negative.';
    END IF;

    RETURN QUERY
    WITH owner_scope AS MATERIALIZED (
        SELECT state.primary_venture_pk AS venture_pk,
               intent_set.venture_intent_set_pk,
               intent_set.structured_intent_json,
               offer_embedding.embedding AS offer_embedding,
               want_embedding.embedding AS want_embedding,
               offer_embedding.model_version,
               offer_intent.preprocessing_version
        FROM social.sci_member_state state
        JOIN nlp.venture_intent_set intent_set
          ON intent_set.venture_intent_set_pk = state.primary_intent_set_pk
         AND intent_set.venture_pk = state.primary_venture_pk
         AND intent_set.owner_member_id = state.owner_member_id
         AND intent_set.status = 'ACTIVE'
        JOIN nlp.nlp_intent offer_intent
          ON offer_intent.venture_intent_set_pk = intent_set.venture_intent_set_pk
         AND offer_intent.intent_type = 'OFFER'
         AND offer_intent.status = 'MATCH_READY'
        JOIN nlp.nlp_embedding offer_embedding
          ON offer_embedding.intent_id = offer_intent.intent_id
         AND offer_embedding.status = 'ACTIVE'
         AND offer_embedding.normalized_hash = offer_intent.normalized_hash
        JOIN nlp.nlp_intent want_intent
          ON want_intent.venture_intent_set_pk = intent_set.venture_intent_set_pk
         AND want_intent.intent_type = 'WANT'
         AND want_intent.status = 'MATCH_READY'
         AND want_intent.preprocessing_version = offer_intent.preprocessing_version
        JOIN nlp.nlp_embedding want_embedding
          ON want_embedding.intent_id = want_intent.intent_id
         AND want_embedding.status = 'ACTIVE'
         AND want_embedding.normalized_hash = want_intent.normalized_hash
         AND want_embedding.model_version = offer_embedding.model_version
        JOIN nlp.nlp_model_version model
          ON model.model_version = offer_embedding.model_version
         AND model.status = 'ACTIVE'
         AND model.dimensions = 1536
         AND model.preprocessing_version = offer_intent.preprocessing_version
        WHERE state.owner_member_id = p_owner_member_id
          AND state.primary_venture_pk IS NOT NULL
          AND state.primary_intent_set_pk IS NOT NULL
        LIMIT 1
    ), eligible_links AS MATERIALIZED (
        SELECT link.contact_link_pk, link.link_id, link.contact_member_id, link.lifecycle_state
        FROM social.contact_link link
        JOIN social.contact_record record ON record.contact_record_pk = link.contact_record_pk
        CROSS JOIN owner_scope
        WHERE link.owner_member_id = p_owner_member_id
          AND link.lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED')
          AND record.status = 'ACTIVE'
          AND (link.lifecycle_state = 'CONNECTED' OR record.expires_at IS NULL OR record.expires_at > CURRENT_TIMESTAMP)
          AND link.contact_link_pk > p_after_link_pk
          AND NOT EXISTS (
              SELECT 1 FROM social.member_block block
              WHERE block.removed_at IS NULL
                AND link.contact_member_id IS NOT NULL
                AND ((block.blocker_member_id = p_owner_member_id AND block.blocked_member_id = link.contact_member_id)
                  OR (block.blocker_member_id = link.contact_member_id AND block.blocked_member_id = p_owner_member_id))
          )
        ORDER BY link.contact_link_pk
        LIMIT p_max_rows
    )
    SELECT link.contact_link_pk, link.link_id, link.contact_member_id, link.lifecycle_state,
           owner.venture_pk, owner.venture_intent_set_pk, real_contact.contact_intent_set_pk,
           owner.structured_intent_json, COALESCE(real_contact.structured_intent_json, estimated.structured_profile_json),
           COALESCE(real_contact.forward_distance, estimated.forward_distance), real_contact.reverse_distance,
           real_contact.contact_intent_set_pk IS NULL,
           real_contact.intent_updated_at,
           owner.model_version, owner.preprocessing_version
    FROM eligible_links link
    CROSS JOIN owner_scope owner
    LEFT JOIN LATERAL (
        SELECT contact_set.venture_intent_set_pk AS contact_intent_set_pk,
               contact_set.structured_intent_json,
               contact_set.updated_at AS intent_updated_at,
               (owner.want_embedding OPERATOR(public.<=>) contact_offer_embedding.embedding)::double precision AS forward_distance,
               (owner.offer_embedding OPERATOR(public.<=>) contact_want_embedding.embedding)::double precision AS reverse_distance
        FROM social.sci_member_state contact_state
        JOIN nlp.venture_intent_set contact_set
          ON contact_set.venture_intent_set_pk = contact_state.primary_intent_set_pk
         AND contact_set.venture_pk = contact_state.primary_venture_pk
         AND contact_set.owner_member_id = contact_state.owner_member_id
         AND contact_set.status = 'ACTIVE'
        JOIN nlp.nlp_intent contact_offer
          ON contact_offer.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND contact_offer.intent_type = 'OFFER'
         AND contact_offer.status = 'MATCH_READY'
         AND contact_offer.preprocessing_version = owner.preprocessing_version
        JOIN nlp.nlp_embedding contact_offer_embedding
          ON contact_offer_embedding.intent_id = contact_offer.intent_id
         AND contact_offer_embedding.model_version = owner.model_version
         AND contact_offer_embedding.normalized_hash = contact_offer.normalized_hash
         AND contact_offer_embedding.status = 'ACTIVE'
        JOIN nlp.nlp_intent contact_want
          ON contact_want.venture_intent_set_pk = contact_set.venture_intent_set_pk
         AND contact_want.intent_type = 'WANT'
         AND contact_want.status = 'MATCH_READY'
         AND contact_want.preprocessing_version = owner.preprocessing_version
        JOIN nlp.nlp_embedding contact_want_embedding
          ON contact_want_embedding.intent_id = contact_want.intent_id
         AND contact_want_embedding.model_version = owner.model_version
         AND contact_want_embedding.normalized_hash = contact_want.normalized_hash
         AND contact_want_embedding.status = 'ACTIVE'
        WHERE contact_state.owner_member_id = link.contact_member_id
        LIMIT 1
    ) real_contact ON link.contact_member_id IS NOT NULL
    LEFT JOIN LATERAL (
        SELECT embedding.structured_profile_json,
               (owner.want_embedding OPERATOR(public.<=>) embedding.embedding)::double precision AS forward_distance
        FROM nlp.sci_estimated_contact_embedding embedding
        WHERE embedding.contact_link_pk = link.contact_link_pk
          AND embedding.model_version = owner.model_version
          AND embedding.preprocessing_version = owner.preprocessing_version
          AND embedding.status = 'ACTIVE'
          AND (link.contact_member_id IS NULL OR EXISTS (
              SELECT 1 FROM social.sci_visible_profile_link visible
              WHERE visible.contact_link_pk=link.contact_link_pk))
        ORDER BY embedding.updated_at DESC, embedding.sci_estimated_contact_embedding_pk DESC
        LIMIT 1
    ) estimated ON real_contact.contact_intent_set_pk IS NULL
    ORDER BY link.contact_link_pk;
END;
$function$;

CREATE OR REPLACE VIEW social.sci_membership_drift AS
WITH expected AS (
    SELECT p.contact_link_pk,p.owner_member_id,p.is_estimated,p.counts_in_sci,
           a.contact_link_pk IS NOT NULL AND p.band='NETWORK'
             AND (NOT p.is_estimated OR coalesce(p.match_score>=30,false)) AS qualifies,
           CASE WHEN p.primary_venture_pk IS DISTINCT FROM s.primary_venture_pk
                     AND s.projection_status='READY' THEN 'CONTEXT_CHANGED'
                WHEN p.is_estimated AND l.contact_member_id IS NOT NULL AND v.contact_link_pk IS NULL
                     THEN 'PROFILE_HIDDEN' END AS exclusion
    FROM social.sci_contact_projection p
    JOIN social.contact_link l ON l.contact_link_pk=p.contact_link_pk
    JOIN social.sci_member_state s ON s.owner_member_id=p.owner_member_id
    LEFT JOIN social.sci_active_connection a ON a.contact_link_pk=p.contact_link_pk
    LEFT JOIN social.sci_visible_profile_link v ON v.contact_link_pk=p.contact_link_pk AND p.is_estimated
    WHERE p.projection_state='ACTIVE'
)
SELECT contact_link_pk,owner_member_id,qualifies AND exclusion IS NULL AS eligible,is_estimated,exclusion
FROM expected WHERE exclusion IS NOT NULL OR counts_in_sci IS DISTINCT FROM qualifies;

CREATE OR REPLACE VIEW social.sci_estimate_drift AS
SELECT contact_link_pk,owner_member_id,eligible FROM social.sci_membership_drift WHERE is_estimated;
GRANT SELECT ON social.sci_active_connection,social.sci_visible_profile_link,
    social.sci_membership_drift,social.sci_estimate_drift TO olga_dml_writer;

CREATE OR REPLACE VIEW social.sci_summary_drift AS
SELECT s.owner_member_id
FROM social.sci_member_state s
LEFT JOIN social.sci_summary_projection t ON t.owner_member_id=s.owner_member_id
LEFT JOIN social.sci_contact_projection p ON p.owner_member_id=s.owner_member_id AND p.projection_state='ACTIVE'
GROUP BY s.owner_member_id,t.owner_member_id,t.sci_count,t.potential_count,t.waitlist_count,
         t.repository_count,t.total_contact_count,t.core_count
HAVING (t.owner_member_id IS NOT NULL OR count(p.contact_link_pk)>0)
   AND (t.sci_count,t.potential_count,t.waitlist_count,t.repository_count,t.total_contact_count,t.core_count)
       IS DISTINCT FROM
       (count(*) FILTER (WHERE p.counts_in_sci),
        count(*) FILTER (WHERE p.band='NETWORK' AND NOT p.counts_in_sci),
        count(*) FILTER (WHERE p.band='WAITLIST'),count(*) FILTER (WHERE p.band='REPOSITORY'),
        count(p.contact_link_pk),count(*) FILTER (WHERE p.layer_ordinal=1));
GRANT SELECT ON social.sci_summary_drift TO olga_dml_writer;

-- Lock a summary before taking the count snapshot. An empty owner after a
-- cascading delete still needs a zero summary. Never restore a deleted owner.
CREATE OR REPLACE FUNCTION social.refresh_sci_totals(owners varchar[])
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $body$
BEGIN
    IF owners IS NULL THEN RETURN; END IF;
    PERFORM 1 FROM social.sci_summary_projection WHERE owner_member_id=ANY(owners)
        ORDER BY owner_member_id FOR UPDATE;
    INSERT INTO social.sci_summary_projection(summary_id,owner_member_id,sci_count,potential_count,
        waitlist_count,repository_count,total_contact_count,core_count,projection_version,projection_status,as_of)
    SELECT 'scs_'||md5(s.owner_member_id),s.owner_member_id,
           count(*) FILTER (WHERE p.counts_in_sci),
           count(*) FILTER (WHERE p.band='NETWORK' AND NOT p.counts_in_sci),
           count(*) FILTER (WHERE p.band='WAITLIST'),count(*) FILTER (WHERE p.band='REPOSITORY'),
           count(p.contact_link_pk),count(*) FILTER (WHERE p.layer_ordinal=1),coalesce(max(p.projection_version),s.current_projection_version),
           coalesce(s.projection_status,'RECALCULATING'),clock_timestamp()
    FROM social.sci_member_state s
    LEFT JOIN social.sci_contact_projection p ON p.owner_member_id=s.owner_member_id AND p.projection_state='ACTIVE'
    WHERE s.owner_member_id=ANY(owners)
    GROUP BY s.owner_member_id,s.projection_status,s.current_projection_version
    ON CONFLICT (owner_member_id) DO UPDATE SET
        sci_count=EXCLUDED.sci_count,potential_count=EXCLUDED.potential_count,
        waitlist_count=EXCLUDED.waitlist_count,repository_count=EXCLUDED.repository_count,
        total_contact_count=EXCLUDED.total_contact_count,core_count=EXCLUDED.core_count,
        as_of=EXCLUDED.as_of,updated_at=clock_timestamp();
END;
$body$;
REVOKE ALL ON FUNCTION social.refresh_sci_totals(varchar[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.refresh_sci_totals(varchar[]) TO olga_dml_writer;

CREATE OR REPLACE FUNCTION social.refresh_deleted_sci_contacts()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $body$
BEGIN
    PERFORM social.refresh_sci_totals(array_agg(DISTINCT owner_member_id))
    FROM removed_contacts WHERE projection_state='ACTIVE';
    RETURN NULL;
END;
$body$;
REVOKE ALL ON FUNCTION social.refresh_deleted_sci_contacts() FROM PUBLIC;
CREATE OR REPLACE TRIGGER refresh_deleted_sci_contacts
AFTER DELETE ON social.sci_contact_projection
REFERENCING OLD TABLE AS removed_contacts
FOR EACH STATEMENT EXECUTE FUNCTION social.refresh_deleted_sci_contacts();

CREATE OR REPLACE FUNCTION social.reconcile_sci_membership(p_owner varchar DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog AS $body$
DECLARE
    owners varchar[];
BEGIN
    -- Serialize with the publisher before reading the rows to reconcile.
    SELECT array_agg(owner_member_id) INTO owners FROM (
        SELECT s.owner_member_id FROM social.sci_member_state s
        WHERE (p_owner IS NULL OR s.owner_member_id=p_owner)
          AND (EXISTS (SELECT 1 FROM social.sci_membership_drift d WHERE d.owner_member_id=s.owner_member_id)
            OR EXISTS (SELECT 1 FROM social.sci_summary_drift t WHERE t.owner_member_id=s.owner_member_id))
        ORDER BY s.owner_member_id FOR UPDATE OF s
    ) locked;
    IF owners IS NULL THEN RETURN; END IF;
    UPDATE social.sci_contact_projection p
        SET counts_in_sci=d.eligible, counts_in_potential=false,
            projection_state=CASE WHEN d.exclusion IS NOT NULL THEN 'FROZEN' ELSE 'ACTIVE' END,
            frozen_at=CASE WHEN d.exclusion IS NOT NULL THEN clock_timestamp() END,
            freeze_reason=d.exclusion,
            lifecycle_state=CASE WHEN d.eligible THEN 'CONNECTED' ELSE p.lifecycle_state END,
            layer_code=CASE WHEN d.eligible AND p.outcome_points>0 AND r.projection_status='ACTIVE' THEN r.layer_code END,
            layer_ordinal=CASE WHEN d.eligible AND p.outcome_points>0 AND r.projection_status='ACTIVE' THEN r.layer_ordinal END,
            updated_at=clock_timestamp(), as_of=clock_timestamp()
        FROM social.sci_membership_drift d
        LEFT JOIN social.sci_relationship_projection r ON r.owner_member_id=d.owner_member_id
            AND r.contact_link_pk=d.contact_link_pk
        WHERE p.owner_member_id=ANY(owners) AND p.owner_member_id=d.owner_member_id AND p.contact_link_pk=d.contact_link_pk
          AND p.projection_state='ACTIVE'
          AND (d.exclusion IS NOT NULL OR p.counts_in_sci IS DISTINCT FROM d.eligible);

    PERFORM social.refresh_sci_totals(owners);
END;
$body$;
REVOKE ALL ON FUNCTION social.reconcile_sci_membership(varchar) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.reconcile_sci_membership(varchar) TO olga_dml_writer;
-- Invalidate estimates when access is revoked, even without a new scoring job.
CREATE OR REPLACE FUNCTION social.invalidate_sci_profile()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $body$
DECLARE
    affected varchar;
BEGIN
    IF TG_OP='UPDATE' AND OLD.profile_status=NEW.profile_status AND OLD.visibility=NEW.visibility THEN
        RETURN NULL;
    END IF;
    FOR affected IN
        SELECT DISTINCT l.owner_member_id FROM social.contact_link l
        JOIN social.sci_contact_projection p ON p.contact_link_pk=l.contact_link_pk
        WHERE l.contact_member_id=OLD.member_id AND p.is_estimated AND p.projection_state='ACTIVE'
        ORDER BY l.owner_member_id
    LOOP
        PERFORM social.reconcile_sci_membership(affected);
    END LOOP;
    RETURN NULL;
END;
$body$;
REVOKE ALL ON FUNCTION social.invalidate_sci_profile() FROM PUBLIC;
CREATE OR REPLACE TRIGGER invalidate_sci_profile
AFTER UPDATE OF profile_status,visibility OR DELETE ON core.member_profile
FOR EACH ROW EXECUTE FUNCTION social.invalidate_sci_profile();

-- Keep the entry point used by earlier Phase 2 maintenance workers.
CREATE OR REPLACE FUNCTION social.reconcile_sci_estimates()
RETURNS void LANGUAGE sql SET search_path=pg_catalog AS $body$
    SELECT social.reconcile_sci_membership(NULL::varchar);
$body$;
REVOKE ALL ON FUNCTION social.reconcile_sci_estimates() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.reconcile_sci_estimates() TO olga_dml_writer;
SELECT social.reconcile_sci_membership();

UPDATE social.sci_product_config
SET config_json=jsonb_set(config_json,'{sci_definition}','"CONNECTED_NETWORK_INCLUDING_ESTIMATES_AT_LEAST_30"'),
    updated_at=clock_timestamp()
WHERE product_config_id='SCI_PRODUCT_V1' AND config_json->>'sci_definition'='CONNECTED_PRIMARY_INTENT_MATCH_AT_LEAST_30';

-- Only aggregate health is visible to the NLP worker.
CREATE OR REPLACE VIEW nlp.sci_publication_health AS
SELECT count(*)::int AS awaiting_publication,
       count(*) FILTER (WHERE j.updated_at < CURRENT_TIMESTAMP - interval '10 minutes')::int AS overdue,
       (SELECT count(*)::int FROM social.sci_member_state
        WHERE projection_status='RECALCULATING'
          AND projection_started_at < CURRENT_TIMESTAMP - interval '10 minutes') AS stalled,
       (SELECT count(*) FROM social.sci_estimate_drift) AS estimate_mismatches,
       (SELECT count(*) FROM social.sci_membership_drift)
         + (SELECT count(*) FROM social.sci_summary_drift) AS membership_mismatches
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

-- Installation report. Counts describe the final state, not a delta on rerun.
SELECT current_database() AS database_name,
       count(DISTINCT owner_member_id) AS owners_counting_estimates,
       count(*) AS estimated_contributions,
       (SELECT count(*) FROM social.sci_membership_drift) AS membership_mismatches,
       (SELECT count(*) FROM social.sci_summary_drift) AS summary_mismatches
FROM social.sci_contact_projection
WHERE projection_state='ACTIVE' AND is_estimated AND counts_in_sci;
COMMIT;
