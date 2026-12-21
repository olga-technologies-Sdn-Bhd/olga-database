-- Apply after migration 019.
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

-- BEGIN FULL SETUP BODY
-- These fields extend the existing member-owned profile aggregate. Existing clients may omit them.
ALTER TABLE core.member_profile ADD COLUMN IF NOT EXISTS professional_details jsonb NULL;
ALTER TABLE core.member_profile ADD COLUMN IF NOT EXISTS offerings jsonb NULL;
SELECT ops.add_constraint_if_missing('core', 'member_profile', 'ck_member_profile_professional_details',
    $constraint$CHECK (professional_details IS NULL OR jsonb_typeof(professional_details) = 'object')$constraint$);
SELECT ops.add_constraint_if_missing('core', 'member_profile', 'ck_member_profile_offerings',
    $constraint$CHECK (offerings IS NULL OR jsonb_typeof(offerings) = 'array')$constraint$);
ALTER TABLE nlp.nlp_intent ADD COLUMN IF NOT EXISTS offering_id varchar(64) NULL;
ALTER TABLE nlp.nlp_intent ADD COLUMN IF NOT EXISTS buyer_industries varchar(250) NULL;

-- Reuse one eligibility projection for candidate discovery and reciprocal matching.
CREATE OR REPLACE VIEW nlp.vw_profile_offer_eligibility AS
SELECT i.intent_id
FROM nlp.nlp_intent i
JOIN core.member_profile p ON p.member_id = i.member_id
WHERE i.intent_type = 'OFFER'
  AND (
      (i.offering_id IS NULL AND (p.offerings IS NULL OR p.offerings <> '[]'::jsonb)
       AND NOT EXISTS (
           SELECT 1 FROM nlp.nlp_intent structured
           WHERE structured.member_id = i.member_id AND structured.context_id = i.context_id
             AND structured.offering_id IS NOT NULL
       ))
      OR (i.offering_id IS NOT NULL AND NOT i.contains_pii AND EXISTS (
          SELECT 1 FROM jsonb_array_elements(COALESCE(p.offerings, '[]'::jsonb)) confirmed
          WHERE confirmed->>'offering_id' = i.offering_id
            AND confirmed->>'description' = i.original_text
            AND COALESCE(confirmed->>'industry','') = COALESCE(i.industry,'')
            AND COALESCE(confirmed->>'buyer_industries','') = COALESCE(i.buyer_industries,'')
            AND COALESCE(confirmed->'markets'->>0,confirmed->'target_markets'->>0,'') = COALESCE(i.geography,'')
            AND (confirmed->>'venture_id' IS NULL OR EXISTS (
                SELECT 1 FROM core.venture v WHERE v.venture_id = confirmed->>'venture_id'
                  AND v.owner_member_id = p.member_id AND v.status = 'ACTIVE'
            ))
      ))
  );

REVOKE ALL ON nlp.vw_profile_offer_eligibility FROM PUBLIC;
REVOKE INSERT, UPDATE, DELETE ON nlp.vw_profile_offer_eligibility FROM olga_dml_writer;
GRANT SELECT ON nlp.vw_profile_offer_eligibility TO olga_dml_writer;

CREATE OR REPLACE FUNCTION nlp.get_eligible_candidates(
    p_requester_id varchar(64), p_context_id varchar(64), p_max_rows int DEFAULT 200
)
RETURNS TABLE (
    intent_id varchar(64), member_id varchar(64), context_id varchar(64), intent_type varchar(16),
    normalized_text varchar(4000), category varchar(128), industry varchar(128), geography varchar(128),
    updated_at timestamptz, model_version varchar(128), dimensions int, embedding_hash char(64),
    embedding vector(1536), cosine_distance double precision
)
LANGUAGE plpgsql
STABLE
AS $$
BEGIN
    IF p_max_rows NOT BETWEEN 50 AND 200 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'max_rows must be between 50 and 200.';
    END IF;
    RETURN QUERY
    WITH requester_scope AS MATERIALIZED (
        SELECT eligibility.community_id
        FROM nlp.vw_member_context_eligibility eligibility
        WHERE eligibility.member_id = p_requester_id
          AND eligibility.context_id = p_context_id
          AND eligibility.is_live
          AND eligibility.is_visible
          AND eligibility.has_consent
          AND NOT eligibility.is_suspended
          AND NOT eligibility.is_deleted
        LIMIT 1
    ), requester_embedding AS MATERIALIZED (
        SELECT i.intent_id, e.embedding, e.model_version
        FROM nlp.nlp_intent i
        CROSS JOIN requester_scope
        JOIN nlp.nlp_embedding e
          ON e.intent_id = i.intent_id
         AND e.status = 'ACTIVE'
         AND e.normalized_hash = i.normalized_hash
        JOIN nlp.nlp_model_version mv
          ON mv.model_version = e.model_version
         AND mv.status = 'ACTIVE'
         AND mv.dimensions = e.dimensions
         AND mv.preprocessing_version = i.preprocessing_version
        WHERE i.member_id = p_requester_id AND i.context_id = p_context_id
          AND i.intent_type = 'WANT' AND i.status = 'MATCH_READY' AND i.expires_at > CURRENT_TIMESTAMP
        ORDER BY i.updated_at DESC, i.intent_id
        LIMIT 1
    ), matching_policy AS MATERIALIZED (
        SELECT p.proximity_mode, p.max_presence_age_minutes
        FROM event.event_matching_policy p
        WHERE p.event_id = p_context_id AND p.status = 'ACTIVE'
          AND p.effective_from <= CURRENT_TIMESTAMP
          AND (p.effective_to IS NULL OR p.effective_to > CURRENT_TIMESTAMP)
        ORDER BY p.policy_version DESC
        LIMIT 1
    ), eligible_members AS MATERIALIZED (
        SELECT m.member_id
        FROM nlp.vw_member_context_eligibility m
        JOIN requester_scope requester ON requester.community_id = m.community_id
        WHERE m.context_id = p_context_id AND m.member_id <> p_requester_id
          AND m.is_live AND m.is_visible AND m.has_consent AND NOT m.is_suspended AND NOT m.is_deleted
          AND NOT EXISTS (
              SELECT 1 FROM nlp.vw_member_relationship r
              WHERE r.context_id = 'GLOBAL' AND r.member_id = p_requester_id AND r.other_member_id = m.member_id
                AND (r.is_blocked OR r.is_connected)
          )
          AND (
              NOT EXISTS (SELECT 1 FROM matching_policy p WHERE p.proximity_mode = 'COARSE_CELL')
              OR EXISTS (
                  SELECT 1
                  FROM matching_policy p
                  JOIN event.live_mode_session requester_session
                    ON requester_session.event_id = p_context_id AND requester_session.member_id = p_requester_id
                   AND requester_session.status = 'ACTIVE' AND requester_session.active_until > CURRENT_TIMESTAMP
                  JOIN event.event_presence requester_presence
                    ON requester_presence.live_session_id = requester_session.live_session_id
                   AND requester_presence.observed_at >= CURRENT_TIMESTAMP - make_interval(mins => p.max_presence_age_minutes)
                   AND requester_presence.expires_at > CURRENT_TIMESTAMP
                  JOIN event.live_mode_session candidate_session
                    ON candidate_session.event_id = p_context_id AND candidate_session.member_id = m.member_id
                   AND candidate_session.status = 'ACTIVE' AND candidate_session.active_until > CURRENT_TIMESTAMP
                  JOIN event.event_presence candidate_presence
                    ON candidate_presence.live_session_id = candidate_session.live_session_id
                   AND candidate_presence.coarse_cell = requester_presence.coarse_cell
                   AND candidate_presence.observed_at >= CURRENT_TIMESTAMP - make_interval(mins => p.max_presence_age_minutes)
                   AND candidate_presence.expires_at > CURRENT_TIMESTAMP
                  WHERE p.proximity_mode = 'COARSE_CELL'
              )
          )
    ), eligible_candidates AS MATERIALIZED (
        SELECT i.intent_id, i.member_id, i.context_id, i.intent_type, i.normalized_text,
               i.category, i.industry, i.geography, i.updated_at,
               e.model_version, e.dimensions, e.normalized_hash AS embedding_hash, e.embedding
        FROM eligible_members m
        JOIN nlp.nlp_intent i ON i.member_id = m.member_id AND i.context_id = p_context_id
        JOIN nlp.nlp_embedding e
          ON e.intent_id = i.intent_id
         AND e.status = 'ACTIVE'
         AND e.normalized_hash = i.normalized_hash
        JOIN nlp.nlp_model_version mv
          ON mv.model_version = e.model_version
         AND mv.status = 'ACTIVE'
         AND mv.dimensions = e.dimensions
         AND mv.preprocessing_version = i.preprocessing_version
        CROSS JOIN requester_embedding requester
        WHERE i.intent_type = 'OFFER' AND i.status = 'MATCH_READY' AND i.expires_at > CURRENT_TIMESTAMP
          AND e.model_version = requester.model_version
          AND EXISTS (SELECT 1 FROM nlp.vw_profile_offer_eligibility allowed WHERE allowed.intent_id = i.intent_id)
          AND (i.offering_id IS NULL OR i.context_id <> 'GENERAL' OR EXISTS (
              SELECT 1 FROM nlp.nlp_intent active_want
              WHERE active_want.member_id = i.member_id AND active_want.context_id = i.context_id
                AND active_want.intent_type = 'WANT' AND active_want.expires_at > CURRENT_TIMESTAMP
                AND active_want.status IN ('MATCH_READY','PROCESSING')
          ))
          AND NOT EXISTS (
              SELECT 1
              FROM nlp.match_suppression s
              WHERE s.starts_at <= CURRENT_TIMESTAMP
                AND (s.ends_at IS NULL OR s.ends_at > CURRENT_TIMESTAMP)
                AND (s.member_id IS NULL OR s.member_id IN (p_requester_id, m.member_id))
                AND (s.context_id IS NULL OR s.context_id = p_context_id)
                AND (s.intent_id IS NULL OR s.intent_id IN (requester.intent_id, i.intent_id))
          )
        ORDER BY i.updated_at DESC, i.intent_id
        LIMIT p_max_rows
    )
    -- MATERIALIZED eligibility bounds the exact vector scan before cosine ranking.
    SELECT c.intent_id, c.member_id, c.context_id, c.intent_type, c.normalized_text,
           c.category, c.industry, c.geography, c.updated_at,
           c.model_version, c.dimensions, c.embedding_hash, c.embedding,
           (c.embedding <=> r.embedding)::double precision
    FROM eligible_candidates c
    CROSS JOIN requester_embedding r
    ORDER BY c.embedding <=> r.embedding, c.updated_at DESC, c.intent_id;
END;
$$;
-- END FULL SETUP BODY

COMMIT;
