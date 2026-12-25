-- Apply after 023 and before deploying Core, NLP and mobile.
BEGIN;
-- BEGIN FULL SETUP BODY
ALTER TABLE iam.auth_session ADD COLUMN IF NOT EXISTS token_hash char(64);
CREATE UNIQUE INDEX IF NOT EXISTS ux_auth_session_token_hash ON iam.auth_session(token_hash) WHERE token_hash IS NOT NULL;
-- Existing metadata-only sessions cannot authenticate; no raw credentials are stored.
CREATE OR REPLACE FUNCTION iam.resolve_member_session(p_token_hash text)
RETURNS TABLE(session_id varchar(64), member_id varchar(64))
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, iam
AS $function$
    SELECT s.session_id, s.member_id
    FROM iam.auth_session s JOIN iam.member m ON m.member_id = s.member_id
    WHERE s.token_hash = p_token_hash::char(64) AND s.revoked_at IS NULL
      AND s.expires_at > CURRENT_TIMESTAMP AND m.status = 'ACTIVE' AND m.deleted_at IS NULL
$function$;
REVOKE ALL ON FUNCTION iam.resolve_member_session(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION iam.resolve_member_session(text) TO olga_dml_writer;
-- END FULL SETUP BODY
COMMIT;
