-- Read-only, single statement for DBeaver. No Phase 2 columns required.
-- One row per directional owner/contact link. No names, email addresses or phone numbers.
-- Match the API's zero fallback when no summary is visible. Include current primary
-- venture NLP scores >= 30 even if they have not reached the app yet.
WITH matches AS (
    SELECT l.owner_member_id, l.contact_member_id, l.link_id,
           coalesce(s.sci_count, 0) AS sci_count,
           s.owner_member_id IS NULL AS summary_missing,
           p.match_score AS app_score, n.match_score AS nlp_score,
           p.band AS app_band, n.band AS nlp_band,
           p.is_estimated, n.is_estimated AS nlp_estimated, n.is_stale AS nlp_stale,
           p.counts_in_sci, p.projection_state, p.freeze_reason, p.reason_code,
           p.lifecycle_state AS projected_state, l.lifecycle_state AS link_state,
           coalesce(c.status, 'NONE') AS connection_status,
           coalesce(c.status = 'ACTIVE', false) AS is_connected,
           c.status = 'ACTIVE' AND l.connection_id IS DISTINCT FROM c.connection_id AS link_id_mismatch,
           c.connected_at, c.disconnected_at,
           EXISTS (
               SELECT 1 FROM social.member_block b
               WHERE b.removed_at IS NULL AND
                 ((b.blocker_member_id=l.owner_member_id AND b.blocked_member_id=l.contact_member_id)
                  OR (b.blocker_member_id=l.contact_member_id AND b.blocked_member_id=l.owner_member_id))
           ) AS is_blocked,
           r.status AS record_status, r.expires_at AS record_expires_at,
           st.primary_intent_set_pk IS NOT NULL AS owner_has_intent,
           peer.primary_intent_set_pk IS NOT NULL AS contact_has_intent,
           st.projection_status, st.projection_error_code,
           st.current_projection_version AS target_version,
           s.projection_version AS summary_version, p.projection_version AS contact_version,
           p.primary_venture_pk IS DISTINCT FROM st.primary_venture_pk AS venture_mismatch,
           p.score_calculated_at, n.scored_at AS nlp_scored_at, s.as_of AS summary_as_of,
           j.status AS score_job_status, j.error_code AS score_job_error
    FROM social.contact_link l
    JOIN social.contact_record r ON r.contact_record_pk=l.contact_record_pk
    LEFT JOIN social.vw_sci_summary_v2 s ON s.owner_member_id=l.owner_member_id
    LEFT JOIN social.sci_member_state st ON st.owner_member_id=l.owner_member_id
    LEFT JOIN social.sci_member_state peer ON peer.owner_member_id=l.contact_member_id
    LEFT JOIN social.sci_contact_projection p ON p.contact_link_pk=l.contact_link_pk
        AND p.owner_member_id=l.owner_member_id
    LEFT JOIN nlp.sci_link_score n ON n.contact_link_pk=l.contact_link_pk
        AND n.owner_member_id=l.owner_member_id AND n.venture_pk=st.primary_venture_pk
    LEFT JOIN nlp.sci_scoring_job j ON j.job_id=n.cause_event_id AND j.owner_member_id=l.owner_member_id
    -- Use the member pair independently of the link's connection_id to expose stale links.
    LEFT JOIN social.connection c ON l.contact_member_id IS NOT NULL
        AND c.member_low_id=least(l.owner_member_id,l.contact_member_id)
        AND c.member_high_id=greatest(l.owner_member_id,l.contact_member_id)
    WHERE coalesce(s.sci_count,0)=0 AND (p.match_score>=30 OR n.match_score>=30)
), diagnosed AS (
    SELECT CASE
        WHEN projection_state='ACTIVE' AND counts_in_sci THEN
            CASE WHEN summary_missing THEN 'COUNTED_BUT_SUMMARY_MISSING' ELSE 'COUNTED_BUT_SUMMARY_ZERO' END
        WHEN is_blocked THEN 'BLOCKED'
        WHEN link_state='REMOVED' OR record_status<>'ACTIVE'
             OR (link_state<>'CONNECTED' AND record_expires_at<=CURRENT_TIMESTAMP) THEN 'REMOVED_OR_INACTIVE'
        WHEN contact_member_id IS NULL THEN 'NO_LINKED_MEMBER'
        WHEN NOT is_connected AND link_state='CONNECTED' THEN 'LINK_SAYS_CONNECTED_BUT_NO_ACTIVE_CONNECTION'
        WHEN NOT is_connected THEN 'NOT_CONNECTED'
        WHEN link_id_mismatch OR link_state<>'CONNECTED' THEN 'ACTIVE_CONNECTION_LINK_MISMATCH'
        WHEN NOT owner_has_intent THEN 'NO_OWNER_PRIMARY_INTENT'
        WHEN projection_state IS NULL THEN 'NLP_SCORE_ONLY_NO_PROJECTION'
        WHEN projection_state<>'ACTIVE' THEN 'INACTIVE_PROJECTION'
        WHEN projected_state<>'CONNECTED' THEN 'PROJECTION_NOT_YET_CONNECTED'
        WHEN venture_mismatch THEN 'DIFFERENT_PRIMARY_VENTURE'
        WHEN app_score IS NULL OR app_score<30 THEN 'ONLY_NLP_SCORE_REACHES_30'
        WHEN app_band<>'NETWORK' THEN 'NOT_NETWORK_BAND'
        WHEN contact_version IS DISTINCT FROM target_version THEN 'PROJECTION_VERSION_MISMATCH'
        WHEN is_estimated THEN 'CHECK_ESTIMATED_MEMBERSHIP'
        ELSE 'ELIGIBLE_BUT_NOT_COUNTED'
    END AS diagnosis, matches.*
    FROM matches
)
SELECT diagnosis, owner_member_id, contact_member_id, link_id, app_score, nlp_score, sci_count,
       is_connected, connection_status, link_state, projected_state, is_estimated, counts_in_sci,
       app_band, projection_state, freeze_reason, reason_code, is_blocked, link_id_mismatch,
       owner_has_intent, contact_has_intent, summary_missing, projection_status, projection_error_code,
       target_version, summary_version, contact_version, nlp_band, nlp_estimated, nlp_stale,
       score_job_status, score_job_error, connected_at, disconnected_at,
       score_calculated_at, nlp_scored_at, summary_as_of
FROM diagnosed
ORDER BY CASE WHEN diagnosis IN ('COUNTED_BUT_SUMMARY_MISSING','COUNTED_BUT_SUMMARY_ZERO',
                                'ELIGIBLE_BUT_NOT_COUNTED') THEN 0
              WHEN is_connected THEN 1 ELSE 2 END,
         owner_member_id, app_score DESC NULLS LAST, link_id;
