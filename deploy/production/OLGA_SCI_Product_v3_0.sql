/*
OLGA Connect schema v2.9 -> v3.0: approved SCI product model.
Deployment profile: PRODUCTION

Run as the migration identity against one environment at a time. The script is
transactional, takes the shared migration lock, is rerunnable at v3.0, and
activates the product-owner-approved initial SCI configuration. Legal-gated
retention policies remain DRAFT.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SELECT set_config('app.deployment_environment', 'PRODUCTION', true);

DO $target_database_guard$
BEGIN
    IF current_database() <> 'olga_connect_prod' THEN
        RAISE EXCEPTION 'This deployment artifact targets olga_connect_prod; connected to %.', current_database();
    END IF;
END;
$target_database_guard$;

DO $version_guard$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.9', 'OLGA.SchemaVersion=3.0') THEN
        RAISE EXCEPTION 'SCI product migration requires schema version 2.9 or 3.0; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
$version_guard$;

SET ROLE olga_ddl_admin;

/*
OLGA Connect SCI product model (schema v3.0 body).

This file is intentionally transaction-neutral. The environment-specific deployment
scripts and the ordered migration wrap it in a transaction, take the shared migration
lock, enforce the source schema version, and advance the schema version.

The product rules represented here are the final SCI business decisions supplied by
the product owner on 2026-11-22. Runtime
services remain responsible for authorization and orchestration. This module provides
the durable state, integrity constraints, projections, bounded exact-vector contract,
and versioned scoring mutation needed by those services.
*/

CREATE OR REPLACE FUNCTION ops.add_constraint_if_missing(
    p_schema name, p_table name, p_constraint name, p_definition text
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint c
        JOIN pg_class t ON t.oid = c.conrelid
        JOIN pg_namespace n ON n.oid = t.relnamespace
        WHERE n.nspname = p_schema
          AND t.relname = p_table
          AND c.conname = p_constraint
    ) THEN
        EXECUTE format('ALTER TABLE %I.%I ADD CONSTRAINT %I %s',
            p_schema, p_table, p_constraint, p_definition);
    END IF;
END;
$function$;

-- Imported-contact data stays encrypted at rest. Hashes remain separate lookup keys.
-- Member-backed Connected links contain no imported PII and therefore have no
-- import expiry; their display identity is resolved from the member profile.
ALTER TABLE social.contact_record
    ALTER COLUMN expires_at DROP NOT NULL,
    ADD COLUMN IF NOT EXISTS email_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS phone_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS job_title_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS company_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS industry_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS city_ciphertext bytea NULL,
    ADD COLUMN IF NOT EXISTS source_connection_id varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS source_removed_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS deletion_due_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS estimation_input_version varchar(64) NULL;

-- v2.9 called the first state IMPORTED. The approved product name is ESTIMATED.
-- Remove the v2.9 constraint before converting existing rows; it does not permit
-- ESTIMATED and would reject the migration update.
ALTER TABLE social.contact_link DROP CONSTRAINT IF EXISTS ck_contact_link_state;

UPDATE social.contact_link
SET lifecycle_state = 'ESTIMATED', updated_at = CURRENT_TIMESTAMP
WHERE lifecycle_state = 'IMPORTED';

SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_state',
    $constraint$CHECK (lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED','REMOVED'))$constraint$);
ALTER TABLE social.contact_link DROP CONSTRAINT IF EXISTS ck_contact_link_join_state;
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_join_state',
    $constraint$CHECK (lifecycle_state NOT IN ('JOINED','REQUEST_PENDING','CONNECTED') OR contact_member_id IS NOT NULL)$constraint$);
ALTER TABLE social.contact_link ALTER COLUMN lifecycle_state SET DEFAULT 'ESTIMATED';

-- A removal or block freezes relationship history instead of deleting it. Account
-- deletion replaces the member-facing identity with the non-PII Former member state.
ALTER TABLE social.contact_link
    ADD COLUMN IF NOT EXISTS history_frozen_at timestamptz NULL,
    ADD COLUMN IF NOT EXISTS history_freeze_reason varchar(24) NULL,
    ADD COLUMN IF NOT EXISTS display_state varchar(20) NOT NULL DEFAULT 'ACTIVE',
    ADD COLUMN IF NOT EXISTS former_member_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_history_freeze',
    $constraint$CHECK (
        (history_frozen_at IS NULL AND history_freeze_reason IS NULL)
        OR (history_frozen_at IS NOT NULL AND history_freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER'))
    )$constraint$);
SELECT ops.add_constraint_if_missing('social', 'contact_link', 'ck_contact_link_display_state',
    $constraint$CHECK (
        display_state IN ('ACTIVE','FROZEN','FORMER_MEMBER')
        AND (display_state <> 'FORMER_MEMBER' OR former_member_at IS NOT NULL)
    )$constraint$);

ALTER TABLE social.invitation
    ADD COLUMN IF NOT EXISTS resend_count smallint NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS joined_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('social', 'invitation', 'ck_invitation_resend_count',
    $constraint$CHECK (resend_count BETWEEN 0 AND 1)$constraint$);

ALTER TABLE nlp.sci_scoring_config
    ADD COLUMN IF NOT EXISTS cosine_floor numeric(8,7) NOT NULL DEFAULT 0.20,
    ADD COLUMN IF NOT EXISTS cosine_span numeric(8,7) NOT NULL DEFAULT 0.60,
    ADD COLUMN IF NOT EXISTS estimated_score_cap smallint NOT NULL DEFAULT 85,
    ADD COLUMN IF NOT EXISTS waitlist_threshold smallint NOT NULL DEFAULT 10,
    ADD COLUMN IF NOT EXISTS network_threshold smallint NOT NULL DEFAULT 30,
    ADD COLUMN IF NOT EXISTS recency_full_days smallint NOT NULL DEFAULT 30,
    ADD COLUMN IF NOT EXISTS recency_decay_days smallint NOT NULL DEFAULT 365,
    ADD COLUMN IF NOT EXISTS estimated_recency numeric(6,5) NOT NULL DEFAULT 0.50,
    ADD COLUMN IF NOT EXISTS config_json jsonb NULL,
    ADD COLUMN IF NOT EXISTS approval_required boolean NULL,
    ADD COLUMN IF NOT EXISTS approved_by_cto varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS approved_at timestamptz NULL;

-- The product owner confirmed on 2026-11-22 that all initial configurations are
-- approved. Record that explicit initial approval for pre-v3 rows without treating
-- it as approval for any future configuration or calibration change.
UPDATE nlp.sci_scoring_config
SET approval_required = true,
    approved_by_cto = COALESCE(approved_by_cto, 'initial_cto_approval_2026_11_22'),
    approved_at = COALESCE(approved_at, CURRENT_TIMESTAMP)
WHERE approval_required IS NULL
   OR (NOT approval_required AND approved_by_cto IS NULL AND approved_at IS NULL);
ALTER TABLE nlp.sci_scoring_config
    ALTER COLUMN approval_required SET DEFAULT true,
    ALTER COLUMN approval_required SET NOT NULL;

SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_config', 'ck_sci_scoring_config_v2_values',
    $constraint$CHECK (
        cosine_floor BETWEEN -1 AND 1
        AND cosine_span > 0 AND cosine_span <= 2
        AND estimated_score_cap BETWEEN 0 AND 100
        AND waitlist_threshold BETWEEN 0 AND 99
        AND network_threshold BETWEEN 1 AND 100
        AND waitlist_threshold < network_threshold
        AND recency_full_days > 0
        AND recency_decay_days > recency_full_days
        AND estimated_recency BETWEEN 0 AND 1
        AND (NOT approval_required OR status <> 'ACTIVE' OR approved_by_cto IS NOT NULL AND approved_at IS NOT NULL)
    )$constraint$);

ALTER TABLE nlp.sci_scoring_job
    ADD COLUMN IF NOT EXISTS is_full_rescore boolean NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS approved_by_cto varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS approved_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('nlp', 'sci_scoring_job', 'ck_sci_scoring_job_full_rescore_approval',
    $constraint$CHECK (NOT is_full_rescore OR approved_by_cto IS NOT NULL AND approved_at IS NOT NULL)$constraint$);

ALTER TABLE nlp.sci_link_score
    ADD COLUMN IF NOT EXISTS match_score smallint NULL,
    ADD COLUMN IF NOT EXISTS band varchar(16) NULL,
    ADD COLUMN IF NOT EXISTS semantic_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS complementarity_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS recency_component numeric(8,7) NULL,
    ADD COLUMN IF NOT EXISTS is_estimated boolean NOT NULL DEFAULT false,
    ADD COLUMN IF NOT EXISTS explanation_json jsonb NULL,
    ADD COLUMN IF NOT EXISTS cause_event_id varchar(64) NULL;

SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score', 'ck_sci_link_score_v2_values',
    $constraint$CHECK (
        (match_score IS NULL OR match_score BETWEEN 0 AND 100)
        AND (band IS NULL OR band IN ('REPOSITORY','WAITLIST','NETWORK'))
        AND (semantic_component IS NULL OR semantic_component BETWEEN 0 AND 1)
        AND (complementarity_component IS NULL OR complementarity_component BETWEEN 0 AND 1)
        AND (recency_component IS NULL OR recency_component BETWEEN 0 AND 1)
    )$constraint$);

ALTER TABLE nlp.venture_intent_set
    ADD COLUMN IF NOT EXISTS tag_fingerprint char(64) NULL,
    ADD COLUMN IF NOT EXISTS previewed_at timestamptz NULL;
SELECT ops.add_constraint_if_missing('nlp', 'venture_intent_set', 'ck_venture_intent_set_tag_fingerprint',
    $constraint$CHECK (tag_fingerprint IS NULL OR tag_fingerprint ~ '^[0-9a-f]{64}$')$constraint$);

ALTER TABLE notification.notification_policy
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS max_per_week smallint NOT NULL DEFAULT 32767,
    ADD COLUMN IF NOT EXISTS rate_limit_bypass boolean NOT NULL DEFAULT false;
ALTER TABLE history.notification_notification_policy
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL,
    ADD COLUMN IF NOT EXISTS max_per_week smallint NOT NULL DEFAULT 32767,
    ADD COLUMN IF NOT EXISTS rate_limit_bypass boolean NOT NULL DEFAULT false;

CREATE OR REPLACE VIEW history.notification_notification_policy_all AS
    SELECT * FROM notification.notification_policy
    UNION ALL
    SELECT * FROM history.notification_notification_policy;
SELECT ops.add_constraint_if_missing('notification', 'notification_policy', 'ck_notification_policy_weekly_limit',
    $constraint$CHECK (max_per_week > 0)$constraint$);

ALTER TABLE notification.notification
    ADD COLUMN IF NOT EXISTS rate_limit_group varchar(64) NULL;
CREATE INDEX IF NOT EXISTS ix_notification_group_rate_limit
    ON notification.notification (member_id, rate_limit_group, created_at)
    WHERE rate_limit_group IS NOT NULL;

ALTER TABLE notification.notification_preference
    ALTER COLUMN quiet_start_local SET DEFAULT time '22:00',
    ALTER COLUMN quiet_end_local SET DEFAULT time '08:00',
    ALTER COLUMN timezone_id SET DEFAULT 'UTC';
SELECT ops.add_constraint_if_missing('notification', 'notification_preference', 'ck_notification_preference_quiet_hours',
    $constraint$CHECK (
        (quiet_start_local IS NULL AND quiet_end_local IS NULL)
        OR (quiet_start_local IS NOT NULL AND quiet_end_local IS NOT NULL AND timezone_id IS NOT NULL AND quiet_start_local <> quiet_end_local)
    )$constraint$);

-- A global suppression is a privacy control, not a match suppression. It prevents a
-- non-member identifier from being imported or invited by any owner.
CREATE TABLE IF NOT EXISTS social.contact_suppression (
    contact_suppression_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    suppression_id varchar(64) NOT NULL,
    identifier_type varchar(16) NOT NULL,
    identifier_hash char(64) NOT NULL,
    hash_key_version varchar(32) NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    deletion_completed_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_contact_suppression PRIMARY KEY (contact_suppression_pk),
    CONSTRAINT ux_contact_suppression_id UNIQUE (suppression_id),
    CONSTRAINT ux_contact_suppression_identifier UNIQUE (identifier_type, identifier_hash, hash_key_version),
    CONSTRAINT ck_contact_suppression_type CHECK (identifier_type IN ('PHONE','EMAIL'))
);

-- Phone/email discovery is fail-closed. Absence of a row also means false; this row
-- exists to support explicit member opt-in with normal ETag/audit semantics.
CREATE TABLE IF NOT EXISTS core.member_discovery_preference (
    member_discovery_preference_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    discovery_preference_id varchar(64) NOT NULL,
    member_id varchar(64) NOT NULL,
    find_by_phone boolean NOT NULL DEFAULT false,
    find_by_email boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_member_discovery_preference PRIMARY KEY (member_discovery_preference_pk),
    CONSTRAINT ux_member_discovery_preference_id UNIQUE (discovery_preference_id),
    CONSTRAINT ux_member_discovery_preference_member UNIQUE (member_id)
);

-- Founder-controlled product rules are separate from NLP calibration. The proposed
-- post-1,500 increment remains NULL until the product owner confirms it.
CREATE TABLE IF NOT EXISTS social.sci_product_config (
    sci_product_config_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    product_config_id varchar(64) NOT NULL,
    config_version int NOT NULL,
    initial_goal_value int NOT NULL DEFAULT 1500,
    next_goal_increment int NULL,
    relationship_inactivity_days smallint NOT NULL DEFAULT 180,
    outcome_validity_days smallint NOT NULL DEFAULT 365,
    reach_out_default_threshold smallint NOT NULL DEFAULT 70,
    status varchar(16) NOT NULL DEFAULT 'DRAFT',
    effective_from timestamptz NULL,
    approved_by varchar(64) NULL,
    approved_at timestamptz NULL,
    config_json jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_product_config PRIMARY KEY (sci_product_config_pk),
    CONSTRAINT ux_sci_product_config_id UNIQUE (product_config_id),
    CONSTRAINT ux_sci_product_config_version UNIQUE (config_version),
    CONSTRAINT ck_sci_product_config_values CHECK (
        config_version > 0 AND initial_goal_value >= 1500
        AND (next_goal_increment IS NULL OR next_goal_increment > 0)
        AND relationship_inactivity_days > 0 AND outcome_validity_days > 0
        AND reach_out_default_threshold BETWEEN 30 AND 100
    ),
    CONSTRAINT ck_sci_product_config_status CHECK (status IN ('DRAFT','ACTIVE','RETIRED')),
    CONSTRAINT ck_sci_product_config_approval CHECK (
        status <> 'ACTIVE' OR effective_from IS NOT NULL AND approved_by IS NOT NULL AND approved_at IS NOT NULL
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_product_config_active
    ON social.sci_product_config (status) WHERE status = 'ACTIVE';

-- Durable one-step workflow for SCI administrative changes. The initiating
-- administrator is the approving actor; authentication is handled separately.
CREATE TABLE IF NOT EXISTS ops.sci_change_approval (
    sci_change_approval_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    change_approval_id varchar(64) NOT NULL,
    change_type varchar(32) NOT NULL,
    resource_type varchar(64) NOT NULL,
    resource_id varchar(64) NOT NULL,
    payload_json jsonb NOT NULL DEFAULT '{}'::jsonb,
    payload_hash char(64) NOT NULL,
    requested_by varchar(64) NOT NULL,
    requested_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    first_approved_by varchar(64) NULL,
    first_approved_at timestamptz NULL,
    second_approved_by varchar(64) NULL,
    second_approved_at timestamptz NULL,
    status varchar(20) NOT NULL DEFAULT 'PENDING',
    applied_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_change_approval PRIMARY KEY (sci_change_approval_pk),
    CONSTRAINT ux_sci_change_approval_id UNIQUE (change_approval_id),
    CONSTRAINT ux_sci_change_approval_resource_hash UNIQUE (resource_type, resource_id, payload_hash),
    CONSTRAINT ck_sci_change_approval_type CHECK (change_type IN ('CORE_RULE','OPERATIONAL_SETTING','SCORING_CALIBRATION','FULL_RESCORE','OUTCOME_CORRECTION')),
    CONSTRAINT ck_sci_change_approval_status CHECK (status IN ('PENDING','FIRST_APPROVED','APPROVED','REJECTED','APPLIED','CANCELLED')),
    CONSTRAINT ck_sci_change_approval_separation CHECK (
        (first_approved_by IS NULL) = (first_approved_at IS NULL)
        AND (second_approved_by IS NULL) = (second_approved_at IS NULL)
        AND (status <> 'APPLIED' OR applied_at IS NOT NULL)
    )
);
ALTER TABLE ops.sci_change_approval ADD COLUMN IF NOT EXISTS payload_json jsonb NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE ops.sci_change_approval DROP CONSTRAINT IF EXISTS ck_sci_change_approval_separation;
SELECT ops.add_constraint_if_missing('ops', 'sci_change_approval', 'ck_sci_change_approval_separation',
    $constraint$CHECK (
        (first_approved_by IS NULL) = (first_approved_at IS NULL)
        AND (second_approved_by IS NULL) = (second_approved_at IS NULL)
        AND (status <> 'APPLIED' OR applied_at IS NOT NULL)
    )$constraint$);

-- One row per member anchors the single primary SCI context and the consistent
-- projection version exposed to clients.
CREATE TABLE IF NOT EXISTS social.sci_member_state (
    sci_member_state_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    state_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    primary_venture_pk bigint NULL,
    primary_intent_set_pk bigint NULL,
    primary_context_changed_at timestamptz NULL,
    projection_status varchar(20) NOT NULL DEFAULT 'EMPTY',
    current_projection_version bigint NOT NULL DEFAULT 0,
    projection_started_at timestamptz NULL,
    projection_completed_at timestamptz NULL,
    projection_error_code varchar(64) NULL,
    reach_out_threshold smallint NOT NULL DEFAULT 70,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_member_state PRIMARY KEY (sci_member_state_pk),
    CONSTRAINT ux_sci_member_state_id UNIQUE (state_id),
    CONSTRAINT ux_sci_member_state_owner UNIQUE (owner_member_id),
    CONSTRAINT ux_sci_member_state_owner_pair UNIQUE (sci_member_state_pk, owner_member_id),
    CONSTRAINT ck_sci_member_state_projection_status CHECK (projection_status IN ('EMPTY','READY','RECALCULATING','FAILED')),
    CONSTRAINT ck_sci_member_state_projection_version CHECK (current_projection_version >= 0),
    CONSTRAINT ck_sci_member_state_primary_pair CHECK ((primary_venture_pk IS NULL) = (primary_intent_set_pk IS NULL)),
    CONSTRAINT ck_sci_member_state_reach_out_threshold CHECK (reach_out_threshold BETWEEN 30 AND 100)
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_venture_intent_set_sci_scope
    ON nlp.venture_intent_set (venture_intent_set_pk, venture_pk, owner_member_id);

CREATE OR REPLACE FUNCTION social.enforce_primary_sci_intent_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, social, nlp
AS $function$
DECLARE
    old_fingerprint char(64);
    new_fingerprint char(64);
    new_previewed_at timestamptz;
BEGIN
    IF TG_OP = 'UPDATE'
       AND NEW.primary_intent_set_pk IS NOT DISTINCT FROM OLD.primary_intent_set_pk THEN
        RETURN NEW;
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.primary_intent_set_pk IS NOT NULL
       AND NEW.primary_intent_set_pk IS NULL THEN
        RAISE EXCEPTION 'A primary SCI intent is required once established.';
    END IF;

    IF NEW.primary_intent_set_pk IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT intent_set.tag_fingerprint, intent_set.previewed_at
      INTO new_fingerprint, new_previewed_at
    FROM nlp.venture_intent_set intent_set
    WHERE intent_set.venture_intent_set_pk = NEW.primary_intent_set_pk
      AND intent_set.venture_pk = NEW.primary_venture_pk
      AND intent_set.owner_member_id = NEW.owner_member_id;

    IF new_fingerprint IS NULL OR new_previewed_at IS NULL THEN
        RAISE EXCEPTION 'A previewed intent with a canonical tag fingerprint is required.';
    END IF;

    IF TG_OP = 'UPDATE' AND OLD.primary_intent_set_pk IS NOT NULL THEN
        SELECT intent_set.tag_fingerprint INTO old_fingerprint
        FROM nlp.venture_intent_set intent_set
        WHERE intent_set.venture_intent_set_pk = OLD.primary_intent_set_pk;

        IF old_fingerprint IS NOT NULL AND old_fingerprint = new_fingerprint THEN
            NEW.primary_context_changed_at := OLD.primary_context_changed_at;
            RETURN NEW;
        END IF;

        IF OLD.primary_context_changed_at IS NOT NULL
           AND OLD.primary_context_changed_at > CURRENT_TIMESTAMP - interval '24 hours' THEN
            RAISE EXCEPTION 'Primary SCI intent can change at most once every 24 hours.';
        END IF;
    END IF;

    NEW.primary_context_changed_at := CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS enforce_primary_sci_intent_change ON social.sci_member_state;
CREATE TRIGGER enforce_primary_sci_intent_change
BEFORE INSERT OR UPDATE
ON social.sci_member_state
FOR EACH ROW EXECUTE FUNCTION social.enforce_primary_sci_intent_change();

CREATE TABLE IF NOT EXISTS social.sci_goal (
    sci_goal_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    goal_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    goal_value int NOT NULL DEFAULT 1500,
    goal_sequence int NOT NULL DEFAULT 1,
    goal_source varchar(16) NOT NULL DEFAULT 'SYSTEM',
    owner_type varchar(20) NOT NULL DEFAULT 'INDIVIDUAL',
    product_config_id varchar(64) NOT NULL DEFAULT 'SCI_PRODUCT_V1',
    target_at timestamptz NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    achieved_at timestamptz NULL,
    replaced_at timestamptz NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_goal PRIMARY KEY (sci_goal_pk),
    CONSTRAINT ux_sci_goal_id UNIQUE (goal_id),
    CONSTRAINT ux_sci_goal_owner_sequence UNIQUE (owner_member_id, goal_sequence),
    CONSTRAINT ck_sci_goal_value CHECK (goal_value >= 1500),
    CONSTRAINT ck_sci_goal_sequence CHECK (goal_sequence > 0),
    CONSTRAINT ck_sci_goal_source CHECK (goal_source = 'SYSTEM'),
    CONSTRAINT ck_sci_goal_owner_type CHECK (owner_type = 'INDIVIDUAL'),
    CONSTRAINT ck_sci_goal_status CHECK (status IN ('ACTIVE','REPLACED','COMPLETED'))
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_goal_active_owner
    ON social.sci_goal (owner_member_id) WHERE status = 'ACTIVE';

CREATE TABLE IF NOT EXISTS social.sci_goal_milestone (
    sci_goal_milestone_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    milestone_id varchar(64) NOT NULL,
    sci_goal_pk bigint NOT NULL,
    milestone_percent smallint NOT NULL,
    reached_at timestamptz NOT NULL,
    notification_id varchar(64) NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_goal_milestone PRIMARY KEY (sci_goal_milestone_pk),
    CONSTRAINT ux_sci_goal_milestone_id UNIQUE (milestone_id),
    CONSTRAINT ux_sci_goal_milestone_goal_percent UNIQUE (sci_goal_pk, milestone_percent),
    CONSTRAINT ck_sci_goal_milestone_percent CHECK (milestone_percent IN (25,50,75,100))
);

CREATE TABLE IF NOT EXISTS social.sci_contact_projection (
    sci_contact_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    projection_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    primary_venture_pk bigint NOT NULL,
    lifecycle_state varchar(20) NOT NULL,
    match_score smallint NULL,
    band varchar(16) NOT NULL,
    is_estimated boolean NOT NULL DEFAULT false,
    counts_in_sci boolean NOT NULL DEFAULT false,
    counts_in_potential boolean NOT NULL DEFAULT false,
    projection_state varchar(20) NOT NULL DEFAULT 'ACTIVE',
    frozen_at timestamptz NULL,
    freeze_reason varchar(24) NULL,
    layer_code varchar(32) NULL,
    layer_ordinal smallint NULL,
    outcome_points numeric(8,2) NOT NULL DEFAULT 0,
    tie_strength numeric(6,3) NOT NULL DEFAULT 0,
    reason_code varchar(64) NULL,
    explanation_json jsonb NULL,
    scorer_version varchar(128) NULL,
    scoring_config_id varchar(64) NULL,
    score_row_version bigint NULL,
    projection_version bigint NOT NULL,
    score_calculated_at timestamptz NULL,
    last_activity_at timestamptz NULL,
    as_of timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_contact_projection PRIMARY KEY (sci_contact_projection_pk),
    CONSTRAINT ux_sci_contact_projection_id UNIQUE (projection_id),
    CONSTRAINT ux_sci_contact_projection_owner_link UNIQUE (owner_member_id, contact_link_pk),
    CONSTRAINT ck_sci_contact_projection_lifecycle CHECK (lifecycle_state IN ('ESTIMATED','INVITED','JOINED','REQUEST_PENDING','CONNECTED','REMOVED')),
    CONSTRAINT ck_sci_contact_projection_score CHECK (match_score IS NULL OR match_score BETWEEN 0 AND 100),
    CONSTRAINT ck_sci_contact_projection_band CHECK (band IN ('REPOSITORY','WAITLIST','NETWORK')),
    CONSTRAINT ck_sci_contact_projection_membership CHECK (
        NOT (counts_in_sci AND counts_in_potential)
        AND (NOT counts_in_sci OR projection_state = 'ACTIVE' AND lifecycle_state = 'CONNECTED' AND band = 'NETWORK' AND NOT is_estimated)
        AND (NOT counts_in_potential OR projection_state = 'ACTIVE' AND lifecycle_state <> 'CONNECTED' AND lifecycle_state <> 'REMOVED' AND band = 'NETWORK')
    ),
    CONSTRAINT ck_sci_contact_projection_state CHECK (
        (projection_state = 'ACTIVE' AND frozen_at IS NULL AND freeze_reason IS NULL)
        OR (projection_state IN ('FROZEN','FORMER_MEMBER') AND frozen_at IS NOT NULL AND freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER') AND NOT counts_in_sci AND NOT counts_in_potential)
    ),
    CONSTRAINT ck_sci_contact_projection_layer CHECK (
        (layer_code IS NULL AND layer_ordinal IS NULL)
        OR (counts_in_sci AND outcome_points > 0 AND layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK') AND layer_ordinal BETWEEN 1 AND 5)
    ),
    CONSTRAINT ck_sci_contact_projection_values CHECK (outcome_points >= 0 AND tie_strength BETWEEN 0 AND 100 AND projection_version > 0)
);
CREATE INDEX IF NOT EXISTS ix_sci_contact_projection_owner_band
    ON social.sci_contact_projection (owner_member_id, band, match_score DESC, sci_contact_projection_pk DESC);
CREATE INDEX IF NOT EXISTS ix_sci_contact_projection_owner_layer
    ON social.sci_contact_projection (owner_member_id, layer_ordinal, tie_strength DESC, sci_contact_projection_pk DESC)
    WHERE layer_ordinal IS NOT NULL;

CREATE TABLE IF NOT EXISTS social.sci_summary_projection (
    sci_summary_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    summary_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    sci_count int NOT NULL DEFAULT 0,
    potential_count int NOT NULL DEFAULT 0,
    waitlist_count int NOT NULL DEFAULT 0,
    repository_count int NOT NULL DEFAULT 0,
    total_contact_count int NOT NULL DEFAULT 0,
    core_count int NOT NULL DEFAULT 0,
    month_change int NOT NULL DEFAULT 0,
    intent_update_count int NOT NULL DEFAULT 0,
    projection_status varchar(20) NOT NULL DEFAULT 'EMPTY',
    projection_version bigint NOT NULL DEFAULT 0,
    scorer_version varchar(128) NULL,
    scoring_config_id varchar(64) NULL,
    as_of timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_summary_projection PRIMARY KEY (sci_summary_projection_pk),
    CONSTRAINT ux_sci_summary_projection_id UNIQUE (summary_id),
    CONSTRAINT ux_sci_summary_projection_owner UNIQUE (owner_member_id),
    CONSTRAINT ck_sci_summary_projection_counts CHECK (
        sci_count >= 0 AND potential_count >= 0 AND waitlist_count >= 0 AND repository_count >= 0
        AND total_contact_count >= 0 AND core_count >= 0 AND intent_update_count >= 0
        AND sci_count + potential_count + waitlist_count + repository_count = total_contact_count
    ),
    CONSTRAINT ck_sci_summary_projection_status CHECK (projection_status IN ('EMPTY','READY','RECALCULATING','FAILED')),
    CONSTRAINT ck_sci_summary_projection_version CHECK (projection_version >= 0)
);

CREATE TABLE IF NOT EXISTS social.sci_snapshot (
    sci_snapshot_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    snapshot_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    snapshot_kind varchar(20) NOT NULL,
    snapshot_bucket_at timestamptz NOT NULL,
    primary_intent_set_pk bigint NULL,
    sci_count int NOT NULL,
    potential_count int NOT NULL,
    waitlist_count int NOT NULL,
    repository_count int NOT NULL,
    core_count int NOT NULL,
    projection_version bigint NOT NULL,
    scoring_config_id varchar(64) NULL,
    captured_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_snapshot PRIMARY KEY (sci_snapshot_pk),
    CONSTRAINT ux_sci_snapshot_id UNIQUE (snapshot_id),
    CONSTRAINT ck_sci_snapshot_kind CHECK (snapshot_kind IN ('DAILY','INTENT_CHANGE','CONNECTION_CHANGE')),
    CONSTRAINT ck_sci_snapshot_counts CHECK (
        sci_count >= 0 AND potential_count >= 0 AND waitlist_count >= 0
        AND repository_count >= 0 AND core_count >= 0 AND projection_version > 0
    )
);
CREATE INDEX IF NOT EXISTS ix_sci_snapshot_owner_time
    ON social.sci_snapshot (owner_member_id, snapshot_bucket_at DESC, sci_snapshot_pk DESC);

CREATE TABLE IF NOT EXISTS social.sci_band_change (
    sci_band_change_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    band_change_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    cause_event_id varchar(64) NOT NULL,
    from_score smallint NULL,
    to_score smallint NULL,
    from_band varchar(16) NULL,
    to_band varchar(16) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    scoring_config_id varchar(64) NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_band_change PRIMARY KEY (sci_band_change_pk),
    CONSTRAINT ux_sci_band_change_id UNIQUE (band_change_id),
    CONSTRAINT ux_sci_band_change_event_link UNIQUE (cause_event_id, contact_link_pk),
    CONSTRAINT ck_sci_band_change_scores CHECK ((from_score IS NULL OR from_score BETWEEN 0 AND 100) AND (to_score IS NULL OR to_score BETWEEN 0 AND 100)),
    CONSTRAINT ck_sci_band_change_bands CHECK ((from_band IS NULL OR from_band IN ('REPOSITORY','WAITLIST','NETWORK')) AND to_band IN ('REPOSITORY','WAITLIST','NETWORK'))
);
CREATE INDEX IF NOT EXISTS ix_sci_band_change_owner_time
    ON social.sci_band_change (owner_member_id, occurred_at DESC, sci_band_change_pk DESC);

CREATE TABLE IF NOT EXISTS social.relationship_outcome (
    relationship_outcome_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    outcome_id varchar(64) NOT NULL,
    outcome_type varchar(20) NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'PENDING',
    initiated_by_member_id varchar(64) NOT NULL,
    occurred_at timestamptz NOT NULL,
    confirmation_due_at timestamptz NOT NULL,
    verified_at timestamptz NULL,
    withdrawal_due_at timestamptz NULL,
    valid_until timestamptz NULL,
    optional_value_ciphertext bytea NULL,
    result_type varchar(32) NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_relationship_outcome PRIMARY KEY (relationship_outcome_pk),
    CONSTRAINT ux_relationship_outcome_id UNIQUE (outcome_id),
    CONSTRAINT ck_relationship_outcome_type CHECK (outcome_type IN ('MEETING','INTRODUCTION','RESULT')),
    CONSTRAINT ck_relationship_outcome_status CHECK (status IN ('PENDING','VERIFIED','DENIED','WITHDRAWN','CORRECTED','EXPIRED')),
    CONSTRAINT ck_relationship_outcome_dates CHECK (
        confirmation_due_at = occurred_at + CASE outcome_type
            WHEN 'MEETING' THEN interval '7 days'
            WHEN 'INTRODUCTION' THEN interval '14 days'
            WHEN 'RESULT' THEN interval '30 days'
        END
        AND (
            status IN ('PENDING','DENIED','EXPIRED')
            OR verified_at IS NOT NULL
               AND withdrawal_due_at = verified_at + interval '30 days'
               AND valid_until = verified_at + interval '12 months'
        )
    ),
    CONSTRAINT ck_relationship_outcome_result CHECK ((outcome_type = 'RESULT') = (result_type IS NOT NULL))
);

CREATE TABLE IF NOT EXISTS social.relationship_outcome_party (
    relationship_outcome_party_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_outcome_pk bigint NOT NULL,
    member_id varchar(64) NOT NULL,
    party_role varchar(24) NOT NULL,
    points_awarded numeric(6,2) NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_relationship_outcome_party PRIMARY KEY (relationship_outcome_party_pk),
    CONSTRAINT ux_relationship_outcome_party UNIQUE (relationship_outcome_pk, member_id, party_role),
    CONSTRAINT ck_relationship_outcome_party_role CHECK (party_role IN ('INITIATOR','PARTICIPANT','INTRODUCER','COMPANY_APPROVER')),
    CONSTRAINT ck_relationship_outcome_party_points CHECK (points_awarded IN (0,1,2,3))
);

CREATE TABLE IF NOT EXISTS social.relationship_outcome_confirmation (
    relationship_outcome_confirmation_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    confirmation_id varchar(64) NOT NULL,
    relationship_outcome_pk bigint NOT NULL,
    actor_member_id varchar(64) NULL,
    second_actor_member_id varchar(64) NULL,
    actor_type varchar(24) NOT NULL,
    decision varchar(16) NOT NULL,
    idempotency_key varchar(128) NOT NULL,
    evidence_ciphertext bytea NULL,
    parties_notified_at timestamptz NULL,
    decided_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_relationship_outcome_confirmation PRIMARY KEY (relationship_outcome_confirmation_pk),
    CONSTRAINT ux_relationship_outcome_confirmation_id UNIQUE (confirmation_id),
    CONSTRAINT ck_relationship_outcome_confirmation_actor CHECK (actor_type IN ('MEMBER','COMPANY_APPROVER','SUPPORT')),
    CONSTRAINT ck_relationship_outcome_confirmation_decision CHECK (decision IN ('CONFIRM','DENY','WITHDRAW','CORRECT')),
    CONSTRAINT ck_relationship_outcome_confirmation_member CHECK (
        actor_type NOT IN ('MEMBER','SUPPORT') OR actor_member_id IS NOT NULL
    ),
    CONSTRAINT ck_relationship_outcome_confirmation_support CHECK (
        actor_type <> 'SUPPORT'
        OR second_actor_member_id IS NOT NULL AND second_actor_member_id <> actor_member_id AND parties_notified_at IS NOT NULL
    )
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_relationship_outcome_confirmation_idempotency
    ON social.relationship_outcome_confirmation (actor_type, actor_member_id, idempotency_key) NULLS NOT DISTINCT;

CREATE TABLE IF NOT EXISTS social.sci_relationship_projection (
    sci_relationship_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_projection_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    rolling_points numeric(8,2) NOT NULL DEFAULT 0,
    verified_outcome_count int NOT NULL DEFAULT 0,
    has_introduction boolean NOT NULL DEFAULT false,
    has_result boolean NOT NULL DEFAULT false,
    tie_strength numeric(6,3) NOT NULL DEFAULT 0,
    layer_code varchar(32) NULL,
    layer_ordinal smallint NULL,
    last_activity_at timestamptz NULL,
    quiet_since timestamptz NULL,
    projection_status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    frozen_at timestamptz NULL,
    freeze_reason varchar(24) NULL,
    calculated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_relationship_projection PRIMARY KEY (sci_relationship_projection_pk),
    CONSTRAINT ux_sci_relationship_projection_id UNIQUE (relationship_projection_id),
    CONSTRAINT ux_sci_relationship_projection_owner_link UNIQUE (owner_member_id, contact_link_pk),
    CONSTRAINT ck_sci_relationship_projection_values CHECK (rolling_points >= 0 AND verified_outcome_count >= 0 AND tie_strength BETWEEN 0 AND 100),
    CONSTRAINT ck_sci_relationship_projection_layer CHECK (
        (layer_code IS NULL AND layer_ordinal IS NULL AND verified_outcome_count = 0)
        OR (verified_outcome_count > 0 AND rolling_points > 0
            AND layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK')
            AND layer_ordinal BETWEEN 1 AND 5)
    ),
    CONSTRAINT ck_sci_relationship_projection_status CHECK (
        (projection_status = 'ACTIVE' AND frozen_at IS NULL AND freeze_reason IS NULL)
        OR (projection_status = 'FROZEN' AND frozen_at IS NOT NULL AND freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER'))
    )
);

-- Non-PII frozen history survives removal of operational contact/account rows. Core
-- writes this snapshot in the same transaction that freezes or anonymizes a link.
CREATE TABLE IF NOT EXISTS social.sci_relationship_history (
    sci_relationship_history_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    relationship_history_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    subject_reference_id varchar(64) NOT NULL,
    former_contact_link_id varchar(64) NULL,
    display_state varchar(20) NOT NULL,
    freeze_reason varchar(24) NOT NULL,
    last_match_score smallint NULL,
    last_band varchar(16) NULL,
    last_layer_code varchar(32) NULL,
    last_layer_ordinal smallint NULL,
    last_outcome_points numeric(8,2) NOT NULL DEFAULT 0,
    last_activity_at timestamptz NULL,
    frozen_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_relationship_history PRIMARY KEY (sci_relationship_history_pk),
    CONSTRAINT ux_sci_relationship_history_id UNIQUE (relationship_history_id),
    CONSTRAINT ux_sci_relationship_history_owner_subject UNIQUE (owner_member_id, subject_reference_id),
    CONSTRAINT ck_sci_relationship_history_display CHECK (display_state IN ('FROZEN','FORMER_MEMBER')),
    CONSTRAINT ck_sci_relationship_history_reason CHECK (freeze_reason IN ('REMOVED','BLOCKED','FORMER_MEMBER')),
    CONSTRAINT ck_sci_relationship_history_values CHECK (
        (last_match_score IS NULL OR last_match_score BETWEEN 0 AND 100)
        AND (last_band IS NULL OR last_band IN ('REPOSITORY','WAITLIST','NETWORK'))
        AND (
            last_layer_code IS NULL AND last_layer_ordinal IS NULL
            OR last_layer_code IN ('STRATEGIC_PARTNERS','DEAL_PARTNERS','VERIFIED_COLLABORATORS','ACTIVE_NETWORK','QUALIFIED_NETWORK')
               AND last_layer_ordinal BETWEEN 1 AND 5
        )
        AND last_outcome_points >= 0
    )
);
CREATE INDEX IF NOT EXISTS ix_sci_relationship_history_owner_time
    ON social.sci_relationship_history (owner_member_id, frozen_at DESC, sci_relationship_history_pk DESC);

CREATE TABLE IF NOT EXISTS social.sci_reach_out_projection (
    sci_reach_out_projection_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    recommendation_id varchar(64) NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    projection_version bigint NOT NULL,
    generated_at timestamptz NOT NULL,
    reason_code varchar(32) NOT NULL,
    match_score smallint NOT NULL,
    relevance_score numeric(8,7) NOT NULL,
    member_threshold smallint NOT NULL,
    rank int NOT NULL,
    status varchar(16) NOT NULL DEFAULT 'ACTIVE',
    dismissed_until timestamptz NULL,
    acted_at timestamptz NULL,
    expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_reach_out_projection PRIMARY KEY (sci_reach_out_projection_pk),
    CONSTRAINT ux_sci_reach_out_projection_id UNIQUE (recommendation_id),
    CONSTRAINT ux_sci_reach_out_projection_version_rank UNIQUE (owner_member_id, projection_version, rank),
    CONSTRAINT ux_sci_reach_out_projection_version_contact UNIQUE (owner_member_id, projection_version, contact_link_pk),
    CONSTRAINT ck_sci_reach_out_projection_reason CHECK (reason_code IN ('INTENT_UPDATED','SHARED_EVENT','QUIET_TIE')),
    CONSTRAINT ck_sci_reach_out_projection_score CHECK (
        match_score BETWEEN 30 AND 100 AND match_score >= member_threshold
        AND relevance_score BETWEEN 0 AND 1 AND member_threshold BETWEEN 30 AND 100
    ),
    CONSTRAINT ck_sci_reach_out_projection_rank CHECK (rank > 0 AND projection_version > 0),
    CONSTRAINT ck_sci_reach_out_projection_status CHECK (status IN ('ACTIVE','DISMISSED','ACTED','EXPIRED')),
    CONSTRAINT ck_sci_reach_out_projection_expiry CHECK (expires_at > generated_at)
);
CREATE INDEX IF NOT EXISTS ix_sci_reach_out_projection_owner_active
    ON social.sci_reach_out_projection (owner_member_id, projection_version DESC, rank)
    WHERE status = 'ACTIVE';

-- Blocking is a synchronous privacy/business boundary. Freeze both directional
-- relationship projections in the member-block transaction; removing the block
-- deliberately has no reverse transition and therefore never reconnects.
CREATE OR REPLACE FUNCTION social.freeze_sci_on_member_block()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, social
AS $function$
BEGIN
    INSERT INTO social.sci_relationship_history (
        relationship_history_id, owner_member_id, subject_reference_id,
        former_contact_link_id, display_state, freeze_reason, last_match_score,
        last_band, last_layer_code, last_layer_ordinal, last_outcome_points,
        last_activity_at, frozen_at)
    SELECT 'history_' || substr(md5(link.owner_member_id || ':' || link.contact_member_id),1,32),
           link.owner_member_id, link.contact_member_id, link.link_id, 'FROZEN', 'BLOCKED',
           contact.match_score, contact.band, relationship.layer_code,
           relationship.layer_ordinal, COALESCE(relationship.rolling_points,0),
           relationship.last_activity_at, CURRENT_TIMESTAMP
    FROM social.contact_link link
    LEFT JOIN social.sci_contact_projection contact
      ON contact.owner_member_id=link.owner_member_id AND contact.contact_link_pk=link.contact_link_pk
    LEFT JOIN social.sci_relationship_projection relationship
      ON relationship.owner_member_id=link.owner_member_id AND relationship.contact_link_pk=link.contact_link_pk
    WHERE (link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
       OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id)
    ON CONFLICT (owner_member_id, subject_reference_id) DO UPDATE SET
        former_contact_link_id=EXCLUDED.former_contact_link_id,
        display_state='FROZEN', freeze_reason='BLOCKED',
        last_match_score=EXCLUDED.last_match_score, last_band=EXCLUDED.last_band,
        last_layer_code=EXCLUDED.last_layer_code, last_layer_ordinal=EXCLUDED.last_layer_ordinal,
        last_outcome_points=EXCLUDED.last_outcome_points,
        last_activity_at=EXCLUDED.last_activity_at, frozen_at=EXCLUDED.frozen_at;

    UPDATE social.contact_link
    SET lifecycle_state='REMOVED', history_frozen_at=CURRENT_TIMESTAMP,
        history_freeze_reason='BLOCKED', display_state='FROZEN',
        last_transition_at=CURRENT_TIMESTAMP, updated_at=CURRENT_TIMESTAMP
    WHERE (owner_member_id=NEW.blocker_member_id AND contact_member_id=NEW.blocked_member_id)
       OR (owner_member_id=NEW.blocked_member_id AND contact_member_id=NEW.blocker_member_id);

    UPDATE social.sci_contact_projection projection
    SET lifecycle_state='REMOVED', counts_in_sci=false, counts_in_potential=false,
        projection_state='FROZEN', frozen_at=CURRENT_TIMESTAMP,
        freeze_reason='BLOCKED', as_of=CURRENT_TIMESTAMP, updated_at=CURRENT_TIMESTAMP
    FROM social.contact_link link
    WHERE link.contact_link_pk=projection.contact_link_pk
      AND link.owner_member_id=projection.owner_member_id
      AND ((link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
        OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id));

    UPDATE social.sci_relationship_projection projection
    SET projection_status='FROZEN', frozen_at=CURRENT_TIMESTAMP,
        freeze_reason='BLOCKED', updated_at=CURRENT_TIMESTAMP
    FROM social.contact_link link
    WHERE link.contact_link_pk=projection.contact_link_pk
      AND link.owner_member_id=projection.owner_member_id
      AND ((link.owner_member_id=NEW.blocker_member_id AND link.contact_member_id=NEW.blocked_member_id)
        OR (link.owner_member_id=NEW.blocked_member_id AND link.contact_member_id=NEW.blocker_member_id));

    UPDATE social.sci_summary_projection summary
    SET sci_count=totals.sci_count,
        potential_count=totals.potential_count,
        waitlist_count=totals.waitlist_count,
        repository_count=totals.repository_count,
        total_contact_count=totals.total_contact_count,
        core_count=totals.core_count,
        as_of=CURRENT_TIMESTAMP,
        updated_at=CURRENT_TIMESTAMP
    FROM (
        SELECT owner.owner_member_id,
               count(contact.contact_link_pk) FILTER (WHERE contact.counts_in_sci)::int AS sci_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='NETWORK' AND NOT contact.counts_in_sci)::int AS potential_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='WAITLIST')::int AS waitlist_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.band='REPOSITORY')::int AS repository_count,
               count(contact.contact_link_pk)::int AS total_contact_count,
               count(contact.contact_link_pk) FILTER (WHERE contact.layer_ordinal=1)::int AS core_count
        FROM (VALUES (NEW.blocker_member_id),(NEW.blocked_member_id)) owner(owner_member_id)
        LEFT JOIN social.sci_contact_projection contact
          ON contact.owner_member_id=owner.owner_member_id AND contact.projection_state='ACTIVE'
        GROUP BY owner.owner_member_id
    ) totals
    WHERE summary.owner_member_id=totals.owner_member_id;

    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS freeze_sci_on_member_block ON social.member_block;
CREATE TRIGGER freeze_sci_on_member_block
AFTER INSERT ON social.member_block
FOR EACH ROW EXECUTE FUNCTION social.freeze_sci_on_member_block();

-- Derived estimation data contains no name, phone or email. It is the only imported-
-- contact data the NLP worker can access directly.
CREATE TABLE IF NOT EXISTS nlp.sci_estimated_contact_embedding (
    sci_estimated_contact_embedding_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    estimated_embedding_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    input_hash char(64) NOT NULL,
    model_version varchar(128) NOT NULL,
    preprocessing_version varchar(128) NOT NULL,
    dimensions int NOT NULL DEFAULT 1536,
    embedding vector(1536) NOT NULL,
    structured_profile_json jsonb NOT NULL,
    status varchar(20) NOT NULL DEFAULT 'ACTIVE',
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    row_version bigint NOT NULL DEFAULT 1,
    created_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    updated_by varchar(64) NOT NULL DEFAULT ops.current_audit_actor_id(),
    CONSTRAINT pk_sci_estimated_contact_embedding PRIMARY KEY (sci_estimated_contact_embedding_pk),
    CONSTRAINT ux_sci_estimated_contact_embedding_id UNIQUE (estimated_embedding_id),
    CONSTRAINT ux_sci_estimated_contact_embedding_version UNIQUE (contact_link_pk, model_version, input_hash),
    CONSTRAINT ck_sci_estimated_contact_embedding_dimensions CHECK (dimensions = 1536),
    CONSTRAINT ck_sci_estimated_contact_embedding_status CHECK (status IN ('ACTIVE','SUPERSEDED','FAILED'))
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_sci_estimated_contact_embedding_active
    ON nlp.sci_estimated_contact_embedding (contact_link_pk, model_version)
    WHERE status = 'ACTIVE';

-- Immutable score-run evidence allows v2 to shadow v1 without overwriting the
-- production score row. Promotion to the current score is explicit.
CREATE TABLE IF NOT EXISTS nlp.sci_link_score_history (
    sci_link_score_history_pk bigint GENERATED BY DEFAULT AS IDENTITY NOT NULL,
    score_run_id varchar(64) NOT NULL,
    contact_link_pk bigint NOT NULL,
    owner_member_id varchar(64) NOT NULL,
    venture_pk bigint NOT NULL,
    owner_intent_set_pk bigint NOT NULL,
    contact_intent_set_pk bigint NULL,
    sci_scoring_config_pk bigint NOT NULL,
    semantic_component numeric(8,7) NOT NULL,
    complementarity_component numeric(8,7) NOT NULL,
    recency_component numeric(8,7) NOT NULL,
    raw_fit numeric(8,7) NOT NULL,
    match_score smallint NOT NULL,
    band varchar(16) NOT NULL,
    is_estimated boolean NOT NULL DEFAULT false,
    explanation_json jsonb NULL,
    model_version varchar(128) NOT NULL,
    preprocessing_version varchar(128) NOT NULL,
    scorer_version varchar(128) NOT NULL,
    cause_event_id varchar(64) NOT NULL,
    promoted_to_current boolean NOT NULL DEFAULT false,
    scored_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT pk_sci_link_score_history PRIMARY KEY (sci_link_score_history_pk),
    CONSTRAINT ux_sci_link_score_history_run UNIQUE (score_run_id),
    CONSTRAINT ck_sci_link_score_history_components CHECK (
        semantic_component BETWEEN 0 AND 1 AND complementarity_component BETWEEN 0 AND 1
        AND recency_component BETWEEN 0 AND 1 AND raw_fit BETWEEN 0 AND 1 AND match_score BETWEEN 0 AND 100
    ),
    CONSTRAINT ck_sci_link_score_history_band CHECK (band IN ('REPOSITORY','WAITLIST','NETWORK'))
);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_history_owner_time
    ON nlp.sci_link_score_history (owner_member_id, scored_at DESC, sci_link_score_history_pk DESC);
CREATE INDEX IF NOT EXISTS ix_sci_link_score_history_link_version
    ON nlp.sci_link_score_history (contact_link_pk, scorer_version, scored_at DESC);

-- Foreign keys are added after table creation so the body remains rerunnable.
SELECT ops.add_constraint_if_missing('core', 'member_discovery_preference', 'fk_member_discovery_preference_member',
    $constraint$FOREIGN KEY (member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_venture_owner',
    $constraint$FOREIGN KEY (primary_venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_intent_owner',
    $constraint$FOREIGN KEY (primary_intent_set_pk, owner_member_id) REFERENCES nlp.venture_intent_set (venture_intent_set_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_member_state', 'fk_sci_member_state_primary_scope',
    $constraint$FOREIGN KEY (primary_intent_set_pk, primary_venture_pk, owner_member_id) REFERENCES nlp.venture_intent_set (venture_intent_set_pk, venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal', 'fk_sci_goal_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal_milestone', 'fk_sci_goal_milestone_goal',
    $constraint$FOREIGN KEY (sci_goal_pk) REFERENCES social.sci_goal (sci_goal_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_goal_milestone', 'fk_sci_goal_milestone_notification',
    $constraint$FOREIGN KEY (notification_id) REFERENCES notification.notification (notification_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_contact_projection', 'fk_sci_contact_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_contact_projection', 'fk_sci_contact_projection_venture_owner',
    $constraint$FOREIGN KEY (primary_venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_summary_projection', 'fk_sci_summary_projection_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_snapshot', 'fk_sci_snapshot_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_snapshot', 'fk_sci_snapshot_intent',
    $constraint$FOREIGN KEY (primary_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_band_change', 'fk_sci_band_change_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome', 'fk_relationship_outcome_initiator',
    $constraint$FOREIGN KEY (initiated_by_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_party', 'fk_relationship_outcome_party_outcome',
    $constraint$FOREIGN KEY (relationship_outcome_pk) REFERENCES social.relationship_outcome (relationship_outcome_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_party', 'fk_relationship_outcome_party_member',
    $constraint$FOREIGN KEY (member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_outcome',
    $constraint$FOREIGN KEY (relationship_outcome_pk) REFERENCES social.relationship_outcome (relationship_outcome_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_member',
    $constraint$FOREIGN KEY (actor_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'relationship_outcome_confirmation', 'fk_relationship_outcome_confirmation_second_member',
    $constraint$FOREIGN KEY (second_actor_member_id) REFERENCES iam.member (member_id)$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_relationship_projection', 'fk_sci_relationship_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_relationship_history', 'fk_sci_relationship_history_owner',
    $constraint$FOREIGN KEY (owner_member_id) REFERENCES iam.member (member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('social', 'sci_reach_out_projection', 'fk_sci_reach_out_projection_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_estimated_contact_embedding', 'fk_sci_estimated_embedding_link',
    $constraint$FOREIGN KEY (contact_link_pk) REFERENCES social.contact_link (contact_link_pk) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_estimated_contact_embedding', 'fk_sci_estimated_embedding_model',
    $constraint$FOREIGN KEY (model_version) REFERENCES nlp.nlp_model_version (model_version)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_link_owner',
    $constraint$FOREIGN KEY (contact_link_pk, owner_member_id) REFERENCES social.contact_link (contact_link_pk, owner_member_id) ON DELETE CASCADE$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_venture_owner',
    $constraint$FOREIGN KEY (venture_pk, owner_member_id) REFERENCES core.venture (venture_pk, owner_member_id)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_owner_intent',
    $constraint$FOREIGN KEY (owner_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_contact_intent',
    $constraint$FOREIGN KEY (contact_intent_set_pk) REFERENCES nlp.venture_intent_set (venture_intent_set_pk)$constraint$);
SELECT ops.add_constraint_if_missing('nlp', 'sci_link_score_history', 'fk_sci_link_score_history_config',
    $constraint$FOREIGN KEY (sci_scoring_config_pk) REFERENCES nlp.sci_scoring_config (sci_scoring_config_pk)$constraint$);

-- Eligibility is bounded before exact cosine is applied. Both Connected and
-- Potential lifecycle states are returned; lifecycle determines whether a Network
-- score counts in SCI after scoring, not whether the contact may be scored.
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
               (owner.want_embedding <=> contact_offer_embedding.embedding)::double precision AS forward_distance,
               (owner.offer_embedding <=> contact_want_embedding.embedding)::double precision AS reverse_distance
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
               (owner.want_embedding <=> embedding.embedding)::double precision AS forward_distance
        FROM nlp.sci_estimated_contact_embedding embedding
        WHERE embedding.contact_link_pk = link.contact_link_pk
          AND embedding.model_version = owner.model_version
          AND embedding.preprocessing_version = owner.preprocessing_version
          AND embedding.status = 'ACTIVE'
        ORDER BY embedding.updated_at DESC, embedding.sci_estimated_contact_embedding_pk DESC
        LIMIT 1
    ) estimated ON real_contact.contact_intent_set_pk IS NULL
    ORDER BY link.contact_link_pk;
END;
$function$;

-- The database recomputes the weighted score and half-up rounding so a worker
-- cannot accidentally apply different thresholds. p_promote_to_current=false is
-- shadow mode; true updates the current score and publishes the v2 event.
CREATE OR REPLACE FUNCTION nlp.apply_sci_link_score_v2(
    p_score_run_id varchar(64),
    p_contact_link_pk bigint,
    p_venture_pk bigint,
    p_owner_intent_set_pk bigint,
    p_contact_intent_set_pk bigint,
    p_scoring_config_id varchar(64),
    p_semantic_component numeric,
    p_complementarity_component numeric,
    p_recency_component numeric,
    p_is_estimated boolean,
    p_explanation_json jsonb,
    p_model_version varchar(128),
    p_preprocessing_version varchar(128),
    p_scorer_version varchar(128),
    p_cause_event_id varchar(64),
    p_scored_at timestamptz,
    p_promote_to_current boolean DEFAULT false
)
RETURNS TABLE (match_score smallint, band varchar(16), promoted boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, core, social, nlp, ops
AS $function$
DECLARE
    v_config nlp.sci_scoring_config%ROWTYPE;
    v_owner_member_id varchar(64);
    v_raw numeric(8,7);
    v_match smallint;
    v_band varchar(16);
BEGIN
    IF p_semantic_component NOT BETWEEN 0 AND 1
       OR p_complementarity_component NOT BETWEEN 0 AND 1
       OR p_recency_component NOT BETWEEN 0 AND 1 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'SCI components must be between zero and one.';
    END IF;

    SELECT * INTO v_config
    FROM nlp.sci_scoring_config
    WHERE scoring_config_id = p_scoring_config_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = '23503', MESSAGE = 'SCI scoring configuration not found.';
    END IF;
    IF p_scorer_version <> v_config.scorer_version THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'SCI scorer version does not match its configuration.';
    END IF;
    IF p_promote_to_current AND v_config.status <> 'ACTIVE' THEN
        RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'Only an active SCI configuration can publish a current score.';
    END IF;
    IF p_is_estimated AND p_recency_component <> v_config.estimated_recency THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Estimated SCI recency must use the configured fixed value.';
    END IF;

    SELECT link.owner_member_id INTO v_owner_member_id
    FROM social.contact_link link
    JOIN core.venture venture
      ON venture.venture_pk = p_venture_pk
     AND venture.owner_member_id = link.owner_member_id
    WHERE link.contact_link_pk = p_contact_link_pk;
    IF v_owner_member_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = '23503', MESSAGE = 'SCI link and owner venture do not match.';
    END IF;

    v_raw := round((p_semantic_component * v_config.semantic_weight
                  + p_complementarity_component * v_config.taxonomy_weight
                  + p_recency_component * v_config.recency_weight)::numeric, 7);
    v_match := floor(v_raw * 100 + 0.5)::smallint;
    IF p_is_estimated THEN
        v_match := LEAST(v_match, v_config.estimated_score_cap);
    END IF;
    v_band := CASE
        WHEN v_match >= v_config.network_threshold THEN 'NETWORK'
        WHEN v_match >= v_config.waitlist_threshold THEN 'WAITLIST'
        ELSE 'REPOSITORY'
    END;

    INSERT INTO nlp.sci_link_score_history (
        score_run_id, contact_link_pk, owner_member_id, venture_pk,
        owner_intent_set_pk, contact_intent_set_pk, sci_scoring_config_pk,
        semantic_component, complementarity_component, recency_component,
        raw_fit, match_score, band, is_estimated, explanation_json,
        model_version, preprocessing_version, scorer_version, cause_event_id,
        promoted_to_current, scored_at
    ) VALUES (
        p_score_run_id, p_contact_link_pk, v_owner_member_id, p_venture_pk,
        p_owner_intent_set_pk, p_contact_intent_set_pk, v_config.sci_scoring_config_pk,
        p_semantic_component, p_complementarity_component, p_recency_component,
        v_raw, v_match, v_band, p_is_estimated, p_explanation_json,
        p_model_version, p_preprocessing_version, p_scorer_version, p_cause_event_id,
        p_promote_to_current, p_scored_at
    ) ON CONFLICT (score_run_id) DO NOTHING;

    IF p_promote_to_current THEN
        INSERT INTO nlp.sci_link_score (
            score_id, contact_link_pk, venture_pk, owner_member_id,
            contact_venture_pk, owner_intent_set_pk, contact_intent_set_pk,
            sci_scoring_config_pk, raw_fit, calibrated_score, relationship_role,
            competitor_overlay, qualification_met, placement_state, below_exit_count,
            is_stale, model_version, preprocessing_version, scorer_version, scored_at,
            match_score, band, semantic_component, complementarity_component,
            recency_component, is_estimated, explanation_json, cause_event_id
        ) VALUES (
            'score_' || substr(md5(p_score_run_id), 1, 32), p_contact_link_pk,
            p_venture_pk, v_owner_member_id, NULL, p_owner_intent_set_pk,
            p_contact_intent_set_pk, v_config.sci_scoring_config_pk, v_raw, v_match,
            CASE WHEN p_is_estimated THEN 'ESTIMATED' ELSE 'COMPLEMENTARY' END,
            false, true, CASE WHEN v_band = 'NETWORK' THEN 'IN_SCI' ELSE 'BELOW_GATE' END,
            0, false, p_model_version, p_preprocessing_version, p_scorer_version,
            p_scored_at, v_match, v_band, p_semantic_component,
            p_complementarity_component, p_recency_component, p_is_estimated,
            p_explanation_json, p_cause_event_id
        ) ON CONFLICT (contact_link_pk, venture_pk) DO UPDATE SET
            owner_intent_set_pk = EXCLUDED.owner_intent_set_pk,
            contact_intent_set_pk = EXCLUDED.contact_intent_set_pk,
            sci_scoring_config_pk = EXCLUDED.sci_scoring_config_pk,
            raw_fit = EXCLUDED.raw_fit,
            calibrated_score = EXCLUDED.calibrated_score,
            relationship_role = EXCLUDED.relationship_role,
            placement_state = EXCLUDED.placement_state,
            below_exit_count = 0,
            is_stale = false,
            model_version = EXCLUDED.model_version,
            preprocessing_version = EXCLUDED.preprocessing_version,
            scorer_version = EXCLUDED.scorer_version,
            scored_at = EXCLUDED.scored_at,
            match_score = EXCLUDED.match_score,
            band = EXCLUDED.band,
            semantic_component = EXCLUDED.semantic_component,
            complementarity_component = EXCLUDED.complementarity_component,
            recency_component = EXCLUDED.recency_component,
            is_estimated = EXCLUDED.is_estimated,
            explanation_json = EXCLUDED.explanation_json,
            cause_event_id = EXCLUDED.cause_event_id,
            updated_at = CURRENT_TIMESTAMP;

        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type,
            payload_json, occurred_at
        )
        SELECT 'sciv2_' || substr(md5(p_score_run_id), 1, 32),
               'SCI_LINK', link.link_id, 'SciLinkScoreChanged.v2',
               jsonb_build_object(
                   'link_id', link.link_id,
                   'owner_member_id', v_owner_member_id,
                   'venture_pk', p_venture_pk,
                   'score', v_match,
                   'band', v_band,
                   'is_estimated', p_is_estimated,
                   'semantic_component', p_semantic_component,
                   'complementarity_component', p_complementarity_component,
                   'recency_component', p_recency_component,
                   'scorer_version', p_scorer_version,
                   'scoring_config_id', p_scoring_config_id,
                   'cause_event_id', p_cause_event_id
               ), p_scored_at
        FROM social.contact_link link
        WHERE link.contact_link_pk = p_contact_link_pk
        ON CONFLICT (outbox_event_id) DO NOTHING;
    END IF;

    RETURN QUERY SELECT v_match, v_band, p_promote_to_current;
END;
$function$;

-- Notification policy v2 adds a shared group budget and weekly cap while retaining
-- the existing signature used by Core.
CREATE OR REPLACE FUNCTION notification.try_enqueue(
    p_notification_id varchar(64), p_member_id varchar(64), p_purpose_code varchar(64), p_channel varchar(16),
    p_resource_type varchar(32), p_resource_id varchar(64), p_template_code varchar(64), p_dedupe_key varchar(160),
    p_context_id varchar(64) DEFAULT NULL, p_source_confidence numeric(6,5) DEFAULT NULL
)
RETURNS TABLE (
    notification_id varchar(64), status varchar(20), scheduled_at timestamptz,
    expires_at timestamptz, suppression_reason varchar(64)
)
LANGUAGE plpgsql
AS $function$
DECLARE
    v_now timestamptz := CURRENT_TIMESTAMP;
    v_community_id varchar(64);
    v_policy_id bigint;
    v_opt_out boolean;
    v_quiet_behavior varchar(16);
    v_dedupe_seconds int;
    v_max_hour smallint;
    v_max_day smallint;
    v_max_week smallint;
    v_rate_group varchar(64);
    v_rate_bypass boolean;
    v_ttl int;
    v_event_policy_id bigint;
    v_alert_threshold numeric(6,5);
    v_event_max_hour smallint;
    v_event_max_total smallint;
    v_min_interval smallint;
    v_suppression varchar(64);
    v_scheduled_at timestamptz := v_now;
    v_bucket_start timestamptz;
    v_push_enabled boolean := true;
    v_email_enabled boolean := false;
    v_quiet_start time;
    v_quiet_end time;
    v_timezone_id varchar(64);
    v_local_now timestamp;
    v_local_time time;
    v_target_date date;
BEGIN
    SELECT member.community_id INTO v_community_id
    FROM iam.member member
    WHERE member.member_id = p_member_id AND member.status = 'ACTIVE';
    IF v_community_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Active member not found.';
    END IF;

    SELECT policy.notification_policy_id, policy.member_opt_out_allowed,
           policy.quiet_hours_behavior, policy.dedupe_window_seconds,
           policy.max_per_hour, policy.max_per_day, policy.max_per_week,
           policy.rate_limit_group, policy.rate_limit_bypass, policy.ttl_minutes
    INTO v_policy_id, v_opt_out, v_quiet_behavior, v_dedupe_seconds,
         v_max_hour, v_max_day, v_max_week, v_rate_group, v_rate_bypass, v_ttl
    FROM notification.notification_policy policy
    WHERE policy.status = 'ACTIVE'
      AND policy.purpose_code = p_purpose_code
      AND policy.channel = p_channel
      AND (policy.community_id = v_community_id OR policy.community_id IS NULL)
      AND policy.effective_from <= v_now
      AND (policy.effective_to IS NULL OR policy.effective_to > v_now)
    ORDER BY CASE WHEN policy.community_id = v_community_id THEN 0 ELSE 1 END,
             policy.policy_version DESC
    LIMIT 1;
    IF v_policy_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'No active notification policy.';
    END IF;

    IF p_context_id IS NOT NULL AND p_context_id <> 'GENERAL' THEN
        SELECT policy.event_matching_policy_id, policy.alert_confidence_threshold,
               policy.max_match_alerts_per_hour, policy.max_match_alerts_per_event,
               policy.minimum_alert_interval_minutes
        INTO v_event_policy_id, v_alert_threshold, v_event_max_hour,
             v_event_max_total, v_min_interval
        FROM event.event_matching_policy policy
        WHERE policy.event_id = p_context_id
          AND policy.status = 'ACTIVE'
          AND policy.effective_from <= v_now
          AND (policy.effective_to IS NULL OR policy.effective_to > v_now)
        ORDER BY policy.policy_version DESC
        LIMIT 1;
        IF p_purpose_code = 'MATCH'
           AND (v_event_policy_id IS NULL OR p_source_confidence IS NULL) THEN
            v_suppression := 'POLICY';
        END IF;
    END IF;

    SELECT preference.push_enabled, preference.email_enabled,
           preference.quiet_start_local, preference.quiet_end_local,
           preference.timezone_id
    INTO v_push_enabled, v_email_enabled, v_quiet_start, v_quiet_end, v_timezone_id
    FROM notification.notification_preference preference
    WHERE preference.member_id = p_member_id
      AND preference.purpose_code = p_purpose_code;
    IF NOT FOUND THEN
        v_push_enabled := true;
        v_email_enabled := false;
        v_quiet_start := time '22:00';
        v_quiet_end := time '08:00';
        v_timezone_id := 'UTC';
    END IF;

    v_bucket_start := to_timestamp(floor(extract(epoch FROM v_now) / v_dedupe_seconds) * v_dedupe_seconds);
    PERFORM pg_advisory_xact_lock(hashtextextended(
        p_member_id || ':' || COALESCE(v_rate_group, v_policy_id::text), 0));

    RETURN QUERY
    SELECT existing.notification_id, existing.status, existing.scheduled_at,
           existing.expires_at, existing.suppression_reason
    FROM notification.notification existing
    WHERE existing.member_id = p_member_id
      AND existing.channel = p_channel
      AND existing.dedupe_key = p_dedupe_key
      AND existing.dedupe_bucket_start = v_bucket_start;
    IF FOUND THEN RETURN; END IF;

    IF v_suppression IS NULL AND v_opt_out
       AND ((p_channel = 'PUSH' AND NOT v_push_enabled)
         OR (p_channel = 'EMAIL' AND NOT v_email_enabled)) THEN
        v_suppression := 'OPT_OUT';
    ELSIF v_suppression IS NULL AND v_event_policy_id IS NOT NULL
       AND p_source_confidence IS NOT NULL
       AND p_source_confidence < v_alert_threshold THEN
        v_suppression := 'BELOW_THRESHOLD';
    ELSIF v_suppression IS NULL AND NOT v_rate_bypass AND (
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '1 hour'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_hour
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '1 day'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_day
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND COALESCE(queued.rate_limit_group, queued.notification_policy_id::text) = COALESCE(v_rate_group, v_policy_id::text)
           AND queued.created_at > v_now - interval '7 days'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_max_week
    ) THEN
        v_suppression := 'RATE_LIMIT';
    ELSIF v_suppression IS NULL AND v_event_policy_id IS NOT NULL AND (
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND queued.event_matching_policy_id = v_event_policy_id
           AND queued.created_at > v_now - interval '1 hour'
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_event_max_hour
        OR
        (SELECT count(*) FROM notification.notification queued
         WHERE queued.member_id = p_member_id
           AND queued.event_matching_policy_id = v_event_policy_id
           AND queued.status IN ('PENDING','SENT','DELIVERED')) >= v_event_max_total
        OR EXISTS (
            SELECT 1 FROM notification.notification queued
            WHERE queued.member_id = p_member_id
              AND queued.event_matching_policy_id = v_event_policy_id
              AND queued.created_at > v_now - make_interval(mins => v_min_interval)
              AND queued.status IN ('PENDING','SENT','DELIVERED'))
    ) THEN
        v_suppression := 'RATE_LIMIT';
    END IF;

    IF v_suppression IS NULL AND NOT v_rate_bypass
       AND v_quiet_start IS NOT NULL AND v_quiet_end IS NOT NULL
       AND v_timezone_id IS NOT NULL THEN
        v_local_now := v_now AT TIME ZONE v_timezone_id;
        v_local_time := v_local_now::time;
        IF (v_quiet_start < v_quiet_end AND v_local_time >= v_quiet_start AND v_local_time < v_quiet_end)
           OR (v_quiet_start > v_quiet_end AND (v_local_time >= v_quiet_start OR v_local_time < v_quiet_end)) THEN
            IF v_quiet_behavior = 'SUPPRESS' THEN
                v_suppression := 'QUIET_HOURS';
            ELSIF v_quiet_behavior = 'DEFER' THEN
                v_target_date := CASE WHEN v_local_time < v_quiet_end
                    THEN v_local_now::date ELSE v_local_now::date + 1 END;
                v_scheduled_at := (v_target_date + v_quiet_end) AT TIME ZONE v_timezone_id;
            END IF;
        END IF;
    END IF;

    INSERT INTO notification.notification (
        notification_id, member_id, notification_policy_id,
        event_matching_policy_id, purpose_code, channel, resource_type,
        resource_id, template_code, dedupe_key, dedupe_bucket_start,
        source_confidence, context_id, rate_limit_group, status,
        scheduled_at, expires_at, suppression_reason
    ) VALUES (
        p_notification_id, p_member_id, v_policy_id, v_event_policy_id,
        p_purpose_code, p_channel, p_resource_type, p_resource_id,
        p_template_code, p_dedupe_key, v_bucket_start, p_source_confidence,
        p_context_id, v_rate_group,
        CASE WHEN v_suppression IS NULL THEN 'PENDING' ELSE 'SUPPRESSED' END,
        v_scheduled_at, v_now + make_interval(mins => v_ttl), v_suppression
    );

    IF v_suppression IS NULL THEN
        INSERT INTO ops.outbox_event (
            outbox_event_id, aggregate_type, aggregate_id, event_type, payload_json
        ) VALUES (
            gen_random_uuid()::text, 'NOTIFICATION', p_notification_id,
            'notification.queued', jsonb_build_object('notificationId', p_notification_id)
        );
    END IF;

    RETURN QUERY
    SELECT queued.notification_id, queued.status, queued.scheduled_at,
           queued.expires_at, queued.suppression_reason
    FROM notification.notification queued
    WHERE queued.notification_id = p_notification_id;
END;
$function$;

CREATE OR REPLACE VIEW social.vw_sci_contact_v2 AS
SELECT projection.owner_member_id,
       projection.projection_id,
       link.link_id,
       link.contact_member_id,
       record.contact_record_id,
       record.label_ciphertext,
       projection.lifecycle_state,
       projection.match_score,
       projection.band,
       projection.is_estimated,
       projection.counts_in_sci,
       projection.counts_in_potential,
       projection.projection_state,
       projection.frozen_at,
       projection.freeze_reason,
       projection.layer_code,
       projection.layer_ordinal,
       projection.outcome_points,
       projection.tie_strength,
       projection.reason_code,
       projection.explanation_json,
       projection.scorer_version,
       projection.scoring_config_id,
       projection.score_calculated_at,
       projection.last_activity_at,
       projection.projection_version,
       projection.as_of,
       projection.row_version
FROM social.sci_contact_projection projection
JOIN social.contact_link link
  ON link.contact_link_pk = projection.contact_link_pk
 AND link.owner_member_id = projection.owner_member_id
JOIN social.contact_record record
  ON record.contact_record_pk = link.contact_record_pk;

CREATE OR REPLACE VIEW social.vw_sci_summary_v2 AS
SELECT summary.owner_member_id,
       summary.sci_count,
       summary.potential_count,
       summary.waitlist_count,
       summary.repository_count,
       summary.total_contact_count,
       summary.core_count,
       summary.month_change,
       summary.intent_update_count,
       goal.goal_id,
       goal.goal_value,
       goal.goal_sequence,
       goal.goal_source,
       goal.owner_type AS goal_owner_type,
       goal.target_at AS goal_target_at,
       state.primary_context_changed_at,
       summary.projection_status,
       summary.projection_version,
       summary.scorer_version,
       summary.scoring_config_id,
       summary.as_of,
       summary.row_version
FROM social.sci_summary_projection summary
JOIN social.sci_member_state state ON state.owner_member_id = summary.owner_member_id
LEFT JOIN social.sci_goal goal
  ON goal.owner_member_id = summary.owner_member_id
 AND goal.status = 'ACTIVE';

-- The product owner approved the initial SCI rules on 22 November 2026. Install
-- them active so the coordinated application deployment works immediately.
UPDATE nlp.sci_scoring_config
SET status = 'RETIRED',
    effective_from = COALESCE(effective_from, created_at),
    effective_to = CURRENT_TIMESTAMP,
    updated_at = CURRENT_TIMESTAMP
WHERE region_code = 'GLOBAL' AND status = 'ACTIVE' AND scoring_config_id <> 'SCI_GLOBAL_V2';

INSERT INTO nlp.sci_scoring_config (
    scoring_config_id, region_code, scorer_version,
    semantic_weight, taxonomy_weight, recency_weight,
    geography_mismatch_multiplier, qualification_score_cap,
    entry_threshold, exit_threshold, exit_consecutive_count,
    cosine_floor, cosine_span, estimated_score_cap,
    waitlist_threshold, network_threshold, recency_full_days,
    recency_decay_days, estimated_recency, approval_required,
    approved_by_cto, approved_at, status, effective_from, config_json
) VALUES (
    'SCI_GLOBAL_V2', 'GLOBAL', 'sci-v2',
    0.55, 0.30, 0.15,
    1.00, 100,
    10, 7, 1,
    0.20, 0.60, 85,
    10, 30, 30,
    365, 0.50, true,
    'initial_cto_approval_2026_11_22', CURRENT_TIMESTAMP, 'ACTIVE', CURRENT_TIMESTAMP,
    '{"rounding":"HALF_UP","buffer_zone":false,"primary_intent_only":true}'::jsonb
) ON CONFLICT (scoring_config_id) DO UPDATE SET
    approved_by_cto = EXCLUDED.approved_by_cto,
    approved_at = COALESCE(nlp.sci_scoring_config.approved_at, EXCLUDED.approved_at),
    status = 'ACTIVE',
    effective_from = COALESCE(nlp.sci_scoring_config.effective_from, EXCLUDED.effective_from),
    effective_to = NULL,
    updated_at = CURRENT_TIMESTAMP;

INSERT INTO social.sci_product_config (
    product_config_id, config_version, initial_goal_value, next_goal_increment,
    relationship_inactivity_days, outcome_validity_days, reach_out_default_threshold,
    status, effective_from, approved_by, approved_at, config_json
) VALUES (
    'SCI_PRODUCT_V1', 1, 1500, NULL,
    180, 365, 70, 'ACTIVE', CURRENT_TIMESTAMP,
    'initial_founder_approval_2026_11_22', CURRENT_TIMESTAMP,
    '{"goal_eligible_owner_types":["INDIVIDUAL"],"goal_increment_decision":"PENDING","layer_entry":"VERIFIED_OUTCOMES_ONLY","layer_sizes":[5,15,50,150,1500],"sci_definition":"CONNECTED_PRIMARY_INTENT_MATCH_AT_LEAST_30","sci_cap":null,"peer_comparison":false,"reach_out_initial_page_size":3}'::jsonb
) ON CONFLICT (product_config_id) DO UPDATE SET
    approved_by = EXCLUDED.approved_by,
    approved_at = COALESCE(social.sci_product_config.approved_at, EXCLUDED.approved_at),
    status = 'ACTIVE',
    effective_from = COALESCE(social.sci_product_config.effective_from, EXCLUDED.effective_from),
    config_json = social.sci_product_config.config_json || EXCLUDED.config_json,
    updated_at = CURRENT_TIMESTAMP;

-- Legal review is still a launch gate, so these operational deadlines are installed
-- as DRAFT policies and must not be activated without privacy/legal approval.
INSERT INTO ops.retention_policy (
    resource_type, policy_version, status, retention_days, disposition_action,
    legal_hold_supported, effective_from, approved_by
)
SELECT seed.resource_type, 1, 'DRAFT', seed.retention_days, seed.disposition_action,
       seed.legal_hold_supported, CURRENT_TIMESTAMP, NULL
FROM (VALUES
    ('SCI_ESTIMATED_CONTACT_REMOVED', 30, 'DELETE', false),
    ('SCI_ESTIMATED_CONTACT_SOURCE_DISCONNECTED', 30, 'DELETE', false),
    ('SCI_DELETED_MEMBER_PERSONAL_DATA', 1, 'ANONYMIZE', true)
) AS seed(resource_type, retention_days, disposition_action, legal_hold_supported)
WHERE NOT EXISTS (
    SELECT 1 FROM ops.retention_policy policy
    WHERE policy.resource_type = seed.resource_type AND policy.policy_version = 1
);

-- Product-owner-approved member notification policies are active immediately.
-- Non-member invitation delivery is intentionally absent and remains legal-gated.
INSERT INTO notification.notification_policy (
    community_id, purpose_code, channel, policy_version, status,
    member_opt_out_allowed, quiet_hours_behavior, dedupe_window_seconds,
    max_per_hour, max_per_day, max_per_week, rate_limit_group,
    rate_limit_bypass, max_attempts, retry_schedule_seconds, ttl_minutes,
    effective_from
)
SELECT NULL, seed.purpose_code, seed.channel, 1, 'ACTIVE', seed.member_opt_out_allowed,
       seed.quiet_hours_behavior, seed.dedupe_window_seconds,
       seed.max_per_hour, seed.max_per_day, seed.max_per_week,
       seed.rate_limit_group, seed.rate_limit_bypass, 3, '60,300,1800',
       seed.ttl_minutes, CURRENT_TIMESTAMP
FROM (VALUES
    ('CONNECTION_REQUEST','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('CONNECTION_ACCEPTED','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('INTRODUCTION_REQUEST','PUSH',true,'BYPASS',60,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,1440),
    ('SCI_HIGH_MATCH','PUSH',true,'DEFER',86400,1::smallint,3::smallint,10::smallint,'SCI_NON_TRANSACTIONAL',false,1440),
    ('SCI_GOAL_MILESTONE','PUSH',true,'DEFER',86400,1::smallint,3::smallint,10::smallint,'SCI_NON_TRANSACTIONAL',false,10080),
    ('SCI_IN_APP','IN_APP',true,'BYPASS',300,32767::smallint,32767::smallint,32767::smallint,NULL::varchar,true,10080)
) AS seed(purpose_code,channel,member_opt_out_allowed,quiet_hours_behavior,dedupe_window_seconds,max_per_hour,max_per_day,max_per_week,rate_limit_group,rate_limit_bypass,ttl_minutes)
ON CONFLICT (community_id, purpose_code, channel, policy_version) DO UPDATE SET
    status = 'ACTIVE', member_opt_out_allowed = EXCLUDED.member_opt_out_allowed,
    quiet_hours_behavior = EXCLUDED.quiet_hours_behavior,
    dedupe_window_seconds = EXCLUDED.dedupe_window_seconds,
    max_per_hour = EXCLUDED.max_per_hour, max_per_day = EXCLUDED.max_per_day,
    max_per_week = EXCLUDED.max_per_week, rate_limit_group = EXCLUDED.rate_limit_group,
    rate_limit_bypass = EXCLUDED.rate_limit_bypass, ttl_minutes = EXCLUDED.ttl_minutes,
    effective_from = COALESCE(notification.notification_policy.effective_from, EXCLUDED.effective_from),
    effective_to = NULL, updated_at = CURRENT_TIMESTAMP;

-- Mutable resources participate in the common audit and ETag mechanism.
DO $sci_v2_triggers$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.member_discovery_preference'::regclass,
        'ops.sci_change_approval'::regclass,
        'social.contact_suppression'::regclass,
        'social.sci_product_config'::regclass,
        'social.sci_member_state'::regclass,
        'social.sci_goal'::regclass,
        'social.sci_contact_projection'::regclass,
        'social.sci_summary_projection'::regclass,
        'social.relationship_outcome'::regclass,
        'social.sci_relationship_projection'::regclass,
        'social.sci_reach_out_projection'::regclass,
        'nlp.sci_estimated_contact_embedding'::regclass
    ]
    LOOP
        EXECUTE format('DROP TRIGGER IF EXISTS set_audit_actor ON %s', target);
        EXECUTE format('CREATE TRIGGER set_audit_actor BEFORE INSERT OR UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_audit_actor()', target);
        EXECUTE format('DROP TRIGGER IF EXISTS set_row_version ON %s', target);
        EXECUTE format('CREATE TRIGGER set_row_version BEFORE UPDATE ON %s FOR EACH ROW EXECUTE FUNCTION ops.set_row_version()', target);
    END LOOP;
END;
$sci_v2_triggers$;

REVOKE EXECUTE ON FUNCTION nlp.get_sci_v2_scoring_candidates(varchar, bigint, int) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION nlp.apply_sci_link_score_v2(varchar, bigint, bigint, bigint, bigint, varchar, numeric, numeric, numeric, boolean, jsonb, varchar, varchar, varchar, varchar, timestamptz, boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION social.enforce_primary_sci_intent_change() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION nlp.get_sci_v2_scoring_candidates(varchar, bigint, int) TO olga_nlp_worker;
GRANT EXECUTE ON FUNCTION nlp.apply_sci_link_score_v2(varchar, bigint, bigint, bigint, bigint, varchar, numeric, numeric, numeric, boolean, jsonb, varchar, varchar, varchar, varchar, timestamptz, boolean) TO olga_nlp_worker;

GRANT SELECT, INSERT, UPDATE ON nlp.sci_estimated_contact_embedding TO olga_nlp_worker;
DO $estimated_embedding_sequence_grant$
DECLARE
    sequence_name text := pg_get_serial_sequence(
        'nlp.sci_estimated_contact_embedding', 'sci_estimated_contact_embedding_pk');
BEGIN
    IF sequence_name IS NULL THEN
        RAISE EXCEPTION 'SCI estimated-contact identity sequence was not found.';
    END IF;
    EXECUTE format('GRANT USAGE, SELECT ON SEQUENCE %s TO olga_nlp_worker', sequence_name);
END;
$estimated_embedding_sequence_grant$;
GRANT SELECT ON social.vw_sci_contact_v2, social.vw_sci_summary_v2 TO olga_dml_writer, olga_reader;

GRANT SELECT, INSERT, UPDATE, DELETE ON
    core.member_discovery_preference,
    ops.sci_change_approval,
    social.contact_suppression,
    social.sci_product_config,
    social.sci_member_state,
    social.sci_goal,
    social.sci_contact_projection,
    social.sci_summary_projection,
    social.relationship_outcome,
    social.sci_relationship_projection,
    social.sci_reach_out_projection
TO olga_dml_writer;

GRANT SELECT, INSERT ON
    social.sci_goal_milestone,
    social.sci_snapshot,
    social.sci_band_change,
    social.sci_relationship_history,
    social.relationship_outcome_party,
    social.relationship_outcome_confirmation
TO olga_dml_writer;

GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA core, social, ops TO olga_dml_writer;

-- The NLP worker still cannot read raw imported-contact data.
REVOKE ALL PRIVILEGES ON social.contact_record, social.contact_identifier, social.contact_suppression FROM olga_nlp_worker;

DO $sci_v2_verify$
DECLARE
    target regclass;
BEGIN
    FOREACH target IN ARRAY ARRAY[
        'core.member_discovery_preference'::regclass,
        'ops.sci_change_approval'::regclass,
        'social.sci_product_config'::regclass,
        'social.sci_member_state'::regclass,
        'social.sci_goal'::regclass,
        'social.sci_contact_projection'::regclass,
        'social.sci_summary_projection'::regclass,
        'social.relationship_outcome'::regclass,
        'nlp.sci_estimated_contact_embedding'::regclass
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_trigger
            WHERE tgrelid = target AND tgname = 'set_row_version' AND tgenabled <> 'D'
        ) THEN
            RAISE EXCEPTION 'SCI v2 row-version trigger is missing for %.', target;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1 FROM nlp.sci_scoring_config
        WHERE scoring_config_id = 'SCI_GLOBAL_V2'
          AND status = 'ACTIVE'
          AND scorer_version = 'sci-v2'
          AND semantic_weight = 0.55
          AND taxonomy_weight = 0.30
          AND recency_weight = 0.15
          AND waitlist_threshold = 10
          AND network_threshold = 30
          AND estimated_score_cap = 85
          AND approval_required
    ) THEN
        RAISE EXCEPTION 'Approved SCI v2 configuration is missing or inconsistent.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM social.sci_product_config
        WHERE product_config_id = 'SCI_PRODUCT_V1' AND status = 'ACTIVE'
          AND approved_by = 'initial_founder_approval_2026_11_22'
    ) THEN
        RAISE EXCEPTION 'Approved SCI product configuration is not active.';
    END IF;

    IF NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.get_sci_v2_scoring_candidates(varchar,bigint,integer)'::regprocedure)
       OR NOT (SELECT prosecdef FROM pg_proc WHERE oid = 'nlp.apply_sci_link_score_v2(varchar,bigint,bigint,bigint,bigint,varchar,numeric,numeric,numeric,boolean,jsonb,varchar,varchar,varchar,varchar,timestamp with time zone,boolean)'::regprocedure) THEN
        RAISE EXCEPTION 'SCI v2 controlled functions must remain SECURITY DEFINER.';
    END IF;

    IF NOT has_function_privilege('olga_nlp_worker', 'nlp.get_sci_v2_scoring_candidates(varchar,bigint,integer)', 'EXECUTE')
       OR NOT has_function_privilege('olga_nlp_worker', 'nlp.apply_sci_link_score_v2(varchar,bigint,bigint,bigint,bigint,varchar,numeric,numeric,numeric,boolean,jsonb,varchar,varchar,varchar,varchar,timestamp with time zone,boolean)', 'EXECUTE')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_record', 'SELECT')
       OR has_table_privilege('olga_nlp_worker', 'social.contact_suppression', 'SELECT') THEN
        RAISE EXCEPTION 'SCI v2 NLP-worker privileges are missing or exceed the approved boundary.';
    END IF;
END;
$sci_v2_verify$;
COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=3.0';
RESET ROLE;
COMMIT;
