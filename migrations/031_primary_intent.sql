BEGIN;
SET LOCAL lock_timeout='5s';
SET LOCAL ROLE olga_ddl_admin;
-- BEGIN FULL SETUP BODY
-- Primary goals are independent of GENERAL and event visibility. Only the newest
-- submitted revision can block an older published goal while it is processing.
CREATE INDEX IF NOT EXISTS ix_venture_intent_owner_created
    ON nlp.venture_intent_set(owner_member_id,created_at DESC,venture_intent_set_pk DESC)
    WHERE status IN ('PROCESSING','ACTIVE','FAILED');

CREATE OR REPLACE VIEW social.vw_primary_intent AS
SELECT m.member_id, v.venture_id, r.intent_set_id, r.created_at AS submitted_at,
       o.intent_id AS offer_id, w.intent_id AS want_id,
       CASE
         WHEN r.intent_set_id IS NULL OR r.previewed_at IS NULL OR r.tag_fingerprint IS NULL THEN 'MISSING'
         WHEN r.status='FAILED' OR r.valid_until<=CURRENT_TIMESTAMP THEN 'FAILED'
         WHEN r.status='PROCESSING' THEN CASE WHEN EXISTS (
             SELECT 1 FROM nlp.nlp_processing_job j
             WHERE j.intent_id IN (o.intent_id,w.intent_id) AND j.job_type='EMBED'
               AND j.status='DEAD' AND j.created_at>=r.created_at
               AND NOT EXISTS (SELECT 1 FROM nlp.nlp_processing_job newer
                  WHERE newer.intent_id=j.intent_id AND newer.created_at>j.created_at)
         ) OR r.created_at<CURRENT_TIMESTAMP-interval '30 minutes' THEN 'FAILED' ELSE 'PROCESSING' END
         WHEN s.primary_intent_set_pk=r.venture_intent_set_pk AND s.primary_venture_pk=v.venture_pk
           AND o.status='MATCH_READY' AND w.status='MATCH_READY'
           AND o.expires_at>CURRENT_TIMESTAMP AND w.expires_at>CURRENT_TIMESTAMP
           AND NOT o.contains_pii AND NOT w.contains_pii THEN 'READY'
         ELSE 'FAILED' END AS intent_status
FROM iam.member m
LEFT JOIN social.sci_member_state s ON s.owner_member_id=m.member_id
LEFT JOIN LATERAL (
    SELECT i.* FROM nlp.venture_intent_set i
    JOIN core.venture a ON a.venture_pk=i.venture_pk AND a.owner_member_id=i.owner_member_id AND a.status='ACTIVE'
    WHERE i.owner_member_id=m.member_id AND i.status IN ('PROCESSING','ACTIVE','FAILED')
      AND NOT EXISTS (SELECT 1 FROM nlp.venture_intent_set removed
          WHERE removed.owner_member_id=m.member_id AND removed.status='EXPIRED' AND removed.raw_text='[deleted]'
            AND removed.venture_intent_set_pk>i.venture_intent_set_pk)
      AND (i.status<>'ACTIVE' OR i.venture_intent_set_pk=s.primary_intent_set_pk OR coalesce(s.current_projection_version,0)=0)
    ORDER BY i.created_at DESC,i.venture_intent_set_pk DESC LIMIT 1
) r ON true
LEFT JOIN core.venture v ON v.venture_pk=r.venture_pk
LEFT JOIN nlp.nlp_intent o ON o.venture_intent_set_pk=r.venture_intent_set_pk AND o.member_id=m.member_id AND o.intent_type='OFFER'
LEFT JOIN nlp.nlp_intent w ON w.venture_intent_set_pk=r.venture_intent_set_pk AND w.member_id=m.member_id AND w.intent_type='WANT'
WHERE m.status='ACTIVE' AND m.deleted_at IS NULL;

-- One deterministic notification per outstanding setup or review, per channel.
CREATE OR REPLACE VIEW notification.vw_intent_reminder AS
SELECT a.member_id, a.purpose_code, c.channel,
       'not_' || md5(a.member_id || ':' || a.purpose_code || ':' || c.channel || ':' || coalesce(a.intent_set_id,'initial')) AS notification_id
FROM (
    SELECT i.member_id,i.intent_set_id,
           CASE WHEN i.intent_status='READY' THEN 'INTENT_REVIEW' ELSE 'INTENT_MISSING' END AS purpose_code
    FROM social.vw_primary_intent i
    JOIN core.member_profile p ON p.member_id=i.member_id AND p.profile_status='ACTIVE'
    WHERE (i.intent_status IN ('MISSING','FAILED') AND p.created_at<=CURRENT_TIMESTAMP-interval '5 minutes')
       OR (i.intent_status='READY' AND i.submitted_at<=CURRENT_TIMESTAMP-interval '90 days'
           AND EXISTS (SELECT 1 FROM notification.notification_preference pref
                       WHERE pref.member_id=i.member_id AND pref.purpose_code='INTENT_REVIEW' AND pref.push_enabled))
) a CROSS JOIN (VALUES ('IN_APP'),('PUSH')) c(channel);

GRANT SELECT ON social.vw_primary_intent,notification.vw_intent_reminder TO olga_dml_writer;

INSERT INTO notification.notification_policy
    (community_id,purpose_code,channel,policy_version,status,member_opt_out_allowed,quiet_hours_behavior,
     dedupe_window_seconds,max_per_hour,max_per_day,max_per_week,rate_limit_bypass,max_attempts,
     retry_schedule_seconds,ttl_minutes,effective_from)
SELECT NULL,purpose,channel,1,'ACTIVE',true,CASE WHEN channel='PUSH' THEN 'DEFER' ELSE 'BYPASS' END,
       300,1,1,2,false,3,'60,300,1800',CASE WHEN channel='IN_APP' THEN 129600 ELSE 1440 END,CURRENT_TIMESTAMP
FROM (VALUES ('INTENT_MISSING'),('INTENT_REVIEW')) p(purpose)
CROSS JOIN (VALUES ('IN_APP'),('PUSH')) c(channel)
ON CONFLICT (community_id,purpose_code,channel,policy_version) DO NOTHING;

-- Never duplicate a live lease, a scheduled retry or an unpublished completion.
-- Exhausted retries require an explicit member action. Missing jobs recover automatically.
CREATE OR REPLACE FUNCTION social.retry_initial_scoring(p_member varchar,p_automatic boolean)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    s social.sci_member_state%ROWTYPE;
    previous bigint;
    key_text text;
    venture varchar(64);
BEGIN
    SELECT * INTO s FROM social.sci_member_state
    WHERE owner_member_id=p_member AND projection_status IN ('RECALCULATING','FAILED')
      AND current_projection_version>0 AND primary_intent_set_pk IS NOT NULL
    FOR UPDATE;
    IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM social.vw_primary_intent
        WHERE member_id=p_member AND intent_status='READY') THEN RETURN false; END IF;
    SELECT max(j.sci_scoring_job_pk) INTO previous FROM nlp.sci_scoring_job j
    WHERE j.owner_member_id=p_member AND j.projection_version=s.current_projection_version;
    IF EXISTS (SELECT 1 FROM nlp.sci_scoring_job j WHERE j.owner_member_id=p_member
        AND j.projection_version=s.current_projection_version AND j.status IN ('PENDING','FAILED','RUNNING','SUCCEEDED'))
        THEN RETURN false; END IF;
    IF previous IS NOT NULL AND p_automatic THEN
        UPDATE social.sci_member_state SET projection_status='FAILED', projection_error_code='SCORING_EXHAUSTED',
            updated_at=CURRENT_TIMESTAMP WHERE owner_member_id=p_member AND projection_status='RECALCULATING';
        RETURN false;
    END IF;
    SELECT venture_id INTO STRICT venture FROM core.venture WHERE venture_pk=s.primary_venture_pk
        AND owner_member_id=p_member AND status='ACTIVE';
    key_text := 'sci-retry:' || p_member || ':' || s.current_projection_version || ':' || coalesce(previous,0);
    PERFORM nlp.enqueue_sci_scoring_job(('sci_' || md5(key_text))::varchar,p_member,venture,p_member,
        'PROJECTION_VERSION_REPAIR',key_text::varchar,CURRENT_TIMESTAMP);
    UPDATE social.sci_member_state SET projection_status='RECALCULATING',projection_started_at=CURRENT_TIMESTAMP,
        projection_error_code=NULL, updated_at=CURRENT_TIMESTAMP WHERE owner_member_id=p_member;
    RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION social.retry_initial_scoring(varchar,boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.retry_initial_scoring(varchar,boolean) TO olga_dml_writer;

-- Draft saves must never publish a member. Explicit Core sharing verifies the
-- primary pair, the live WANT, consent and visibility before setting general_until.
-- 029 may have been installed by a different migration identity. Rebind the
-- table trigger without altering that identity's function or ownership.
CREATE OR REPLACE FUNCTION core.stop_inactive_general_sharing()
RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $legacy$
BEGIN
    IF NEW.context_id='GENERAL' AND NEW.intent_type='WANT' AND NEW.status='INACTIVE' THEN
        UPDATE core.live_preference SET general_until=NULL,general_share_id=NULL,updated_at=CURRENT_TIMESTAMP
        WHERE member_id=NEW.member_id AND general_until IS NOT NULL;
    END IF;
    RETURN NEW;
END;
$legacy$;
CREATE OR REPLACE TRIGGER sync_legacy_general_sharing
AFTER INSERT OR UPDATE OF status,expires_at ON nlp.nlp_intent
FOR EACH ROW EXECUTE FUNCTION core.stop_inactive_general_sharing();
REVOKE ALL ON FUNCTION core.stop_inactive_general_sharing() FROM PUBLIC;

-- A refresh must not move the original deadline. Ending visibility is always allowed.
CREATE OR REPLACE FUNCTION core.bound_general_visibility() RETURNS trigger
LANGUAGE plpgsql SET search_path=pg_catalog AS $$
BEGIN
    IF NEW.general_until IS NOT NULL THEN
        NEW.general_until := least(NEW.general_until,clock_timestamp()+interval '2 hours');
        IF TG_OP='UPDATE' AND OLD.general_until>CURRENT_TIMESTAMP THEN
            NEW.general_until := least(NEW.general_until,OLD.general_until);
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
-- 028 created live_preference under the installing login on incremental upgrades.
-- Use that login's existing trigger privilege only when the DDL role lacks it.
DO $install_bound_trigger$
DECLARE
    use_login boolean := NOT has_table_privilege(current_user, 'core.live_preference', 'TRIGGER');
BEGIN
    IF use_login THEN SET LOCAL ROLE NONE; END IF;
    CREATE OR REPLACE TRIGGER bound_general_visibility BEFORE INSERT OR UPDATE OF general_until
    ON core.live_preference FOR EACH ROW EXECUTE FUNCTION core.bound_general_visibility();
    IF use_login THEN SET LOCAL ROLE olga_ddl_admin; END IF;
END;
$install_bound_trigger$;
REVOKE ALL ON FUNCTION core.bound_general_visibility() FROM PUBLIC;

DO $limit$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='event.live_mode_session'::regclass
                   AND conname='ck_live_mode_two_hours') THEN
        ALTER TABLE event.live_mode_session ADD CONSTRAINT ck_live_mode_two_hours
            CHECK (status<>'ACTIVE' OR active_until<=activated_at+interval '2 hours') NOT VALID;
    END IF;
END;
$limit$;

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
        -- Only a confirmed removal of both goals may clear the primary pair.
        IF NEW.primary_venture_pk IS NULL AND NEW.published_job_pk IS NULL
           AND NEW.current_projection_version>OLD.current_projection_version
           AND EXISTS (SELECT 1 FROM nlp.venture_intent_set i
                       WHERE i.venture_intent_set_pk=OLD.primary_intent_set_pk AND i.owner_member_id=OLD.owner_member_id
                         AND i.status='EXPIRED' AND i.raw_text='[deleted]') THEN
            NEW.primary_context_changed_at := NULL;
            RETURN NEW;
        END IF;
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

-- Remove only the member's current confirmed pair. Other businesses, connections,
-- relationship history and historical snapshots are not part of this action.
CREATE OR REPLACE FUNCTION social.remove_primary_intent(p_member varchar,p_version text)
RETURNS boolean LANGUAGE plpgsql SET search_path=pg_catalog AS $$
DECLARE
    current_set bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended(p_member,0));
    SELECT s.primary_intent_set_pk INTO current_set
    FROM social.sci_member_state s
    JOIN nlp.venture_intent_set r ON r.venture_intent_set_pk=s.primary_intent_set_pk AND r.owner_member_id=p_member
    JOIN social.vw_primary_intent i ON i.member_id=s.owner_member_id AND i.intent_set_id=r.intent_set_id
    WHERE s.owner_member_id=p_member AND r.status='ACTIVE'
      AND p_version='"'||md5(r.intent_set_id)||'-'||r.row_version||'"'
    FOR UPDATE OF s,r;
    IF NOT FOUND THEN RETURN false; END IF;
    IF EXISTS (SELECT 1 FROM core.live_preference WHERE member_id=p_member AND general_until>now())
       OR EXISTS (SELECT 1 FROM event.live_mode_session WHERE member_id=p_member AND status='ACTIVE' AND active_until>now())
       THEN RETURN false; END IF;
    DELETE FROM nlp.nlp_processing_job j USING nlp.nlp_intent n
        WHERE n.member_id=p_member AND n.venture_intent_set_pk=current_set AND j.intent_id=n.intent_id;
    DELETE FROM nlp.nlp_embedding e USING nlp.nlp_intent n
        WHERE n.member_id=p_member AND n.venture_intent_set_pk=current_set AND e.intent_id=n.intent_id;
    UPDATE nlp.nlp_intent SET original_text='[deleted]',normalized_text='[deleted]',normalized_hash=repeat('0',64),
        category=NULL,industry=NULL,geography=NULL,buyer_industries=NULL,status='INACTIVE',expires_at=now(),updated_at=now()
    WHERE member_id=p_member AND venture_intent_set_pk=current_set;
    UPDATE nlp.venture_intent_set SET raw_text='[deleted]',structured_intent_json='{}'::jsonb,status='EXPIRED',
        valid_until=clock_timestamp(),updated_at=now()
    WHERE venture_intent_set_pk=current_set AND owner_member_id=p_member;
    UPDATE social.sci_member_state SET primary_venture_pk=NULL,primary_intent_set_pk=NULL,
        projection_status='READY',current_projection_version=current_projection_version+1,published_job_pk=NULL,
        projection_started_at=NULL,projection_completed_at=NULL,projection_error_code=NULL,updated_at=now()
    WHERE owner_member_id=p_member;
    DELETE FROM social.sci_reach_out_projection WHERE owner_member_id=p_member;
    DELETE FROM social.sci_contact_projection WHERE owner_member_id=p_member;
    DELETE FROM social.sci_summary_projection WHERE owner_member_id=p_member;
    DELETE FROM nlp.sci_link_score WHERE owner_member_id=p_member;
    RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION social.remove_primary_intent(varchar,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION social.remove_primary_intent(varchar,text) TO olga_dml_writer;
-- END FULL SETUP BODY
COMMIT;
