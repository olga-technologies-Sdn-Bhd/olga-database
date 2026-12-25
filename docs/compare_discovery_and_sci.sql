-- Read only. Returns one overview row even if no matches exist, followed by
-- details for the last 7 days of 30%+ discovery results for owners at SCI zero.
WITH recent AS (
    SELECT requester_id AS owner_id, candidate_id AS contact_id,
           round(final_score * 100)::int AS relevance_pct, created_at
    FROM nlp.nlp_match_result
    WHERE created_at >= CURRENT_TIMESTAMP - interval '7 days'
      AND policy_status='ELIGIBLE' AND round(final_score * 100)>=30
), pairs AS (
    SELECT owner_id, contact_id, relevance_pct, max(created_at) AS last_seen
    FROM recent GROUP BY owner_id, contact_id, relevance_pct
), details AS (
    SELECT m.*, s.sci_count IS NULL AS summary_missing, s.sci_count,
           coalesce(c.status,'NONE') AS connection_status, c.connected_at,
           l.lifecycle_state AS link_state, p.lifecycle_state AS projected_state,
           p.match_score AS sci_match_pct, p.is_estimated, p.band, p.counts_in_sci,
           p.projection_state, p.freeze_reason, st.projection_status,
           CASE
               WHEN p.counts_in_sci AND p.projection_state='ACTIVE' THEN 'CHECK_ZERO_OR_MISSING_SUMMARY'
               WHEN EXISTS (SELECT 1 FROM social.member_block b WHERE b.removed_at IS NULL AND
                   ((b.blocker_member_id=m.owner_id AND b.blocked_member_id=m.contact_id)
                   OR (b.blocker_member_id=m.contact_id AND b.blocked_member_id=m.owner_id))) THEN 'BLOCKED'
               WHEN c.status IS DISTINCT FROM 'ACTIVE' THEN 'NO_ACTIVE_CONNECTION'
               WHEN l.contact_link_pk IS NULL THEN 'ACTIVE_CONNECTION_MISSING_LINK'
               WHEN l.lifecycle_state<>'CONNECTED' OR l.connection_id IS DISTINCT FROM c.connection_id THEN 'CHECK_LINK'
               WHEN st.primary_intent_set_pk IS NULL THEN 'OWNER_HAS_NO_PRIMARY_INTENT'
               WHEN p.contact_link_pk IS NULL THEN 'NO_SCI_PROJECTION'
               WHEN p.projection_state<>'ACTIVE' THEN 'INACTIVE_PROJECTION'
               WHEN p.lifecycle_state<>'CONNECTED' THEN 'CHECK_PROJECTED_CONNECTION'
               WHEN p.match_score IS NULL THEN 'NO_SCI_SCORE'
               WHEN p.band<>'NETWORK' THEN 'SCI_SCORE_OUTSIDE_NETWORK_BAND'
               WHEN p.is_estimated AND p.match_score<30 THEN 'ESTIMATE_BELOW_30'
               WHEN p.is_estimated THEN 'CHECK_ESTIMATED_MEMBERSHIP'
               ELSE 'CHECK_ELIGIBLE_BUT_NOT_COUNTED'
           END AS finding
    FROM pairs m
    LEFT JOIN social.vw_sci_summary_v2 s ON s.owner_member_id=m.owner_id
    LEFT JOIN social.sci_member_state st ON st.owner_member_id=m.owner_id
    LEFT JOIN social.connection c ON c.member_low_id=least(m.owner_id,m.contact_id)
        AND c.member_high_id=greatest(m.owner_id,m.contact_id)
    LEFT JOIN social.contact_link l ON l.owner_member_id=m.owner_id AND l.contact_member_id=m.contact_id
    LEFT JOIN social.sci_contact_projection p ON p.owner_member_id=m.owner_id AND p.contact_link_pk=l.contact_link_pk
    WHERE coalesce(s.sci_count,0)=0
), overview AS (
    SELECT current_database() AS database_name, CURRENT_TIMESTAMP AS checked_at,
           (SELECT count(*) FROM recent) AS discovery_30_plus_7d,
           (SELECT count(*) FROM recent WHERE relevance_pct=53) AS discovery_53_7d,
           (SELECT count(*) FROM social.sci_contact_projection WHERE match_score>=30) AS sci_30_plus_now,
           (SELECT count(*) FROM social.sci_contact_projection WHERE match_score=53) AS sci_53_now,
           (SELECT count(*) FROM social.vw_sci_summary_v2 WHERE sci_count=0) AS zero_summaries
)
SELECT CASE WHEN d.owner_id IS NULL THEN 'OVERVIEW' ELSE 'DETAIL' END AS row_type,
       o.*, d.*
FROM overview o CROSS JOIN (VALUES (true),(false)) AS mode(show_details)
LEFT JOIN details d ON mode.show_details
WHERE NOT mode.show_details OR d.owner_id IS NOT NULL
ORDER BY (d.owner_id IS NULL) DESC, (d.relevance_pct=53) DESC, d.last_seen DESC;
