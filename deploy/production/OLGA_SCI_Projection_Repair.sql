-- Repair SCI scoring and Core projection receipts on an existing production database.
-- Run as the OLGA migration identity. No member jobs are queued by this script.
BEGIN;

SET LOCAL lock_timeout = '5s';

DO $target_database_guard$
BEGIN
    IF current_database() <> 'olga_connect_prod' THEN
        RAISE EXCEPTION 'This repair targets olga_connect_prod; connected to %.', current_database();
    END IF;
END;
$target_database_guard$;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SET LOCAL ROLE olga_ddl_admin;

DO $repair_sci_candidate_operator$
DECLARE
    function_ddl text;
    vector_schema name;
    qualified_operator text;
    bare_operator_count integer;
BEGIN
    SELECT namespace.nspname INTO STRICT vector_schema
    FROM pg_extension extension
    JOIN pg_namespace namespace ON namespace.oid = extension.extnamespace
    WHERE extension.extname = 'vector';

    IF to_regoperator(format('%I.<=>(%I.vector,%I.vector)', vector_schema, vector_schema, vector_schema)) IS NULL THEN
        RAISE EXCEPTION 'The pgvector cosine-distance operator is missing in schema %.', vector_schema;
    END IF;

    function_ddl := pg_get_functiondef(
        'nlp.get_sci_v2_scoring_candidates(character varying,bigint,integer)'::regprocedure
    );
    qualified_operator := format('OPERATOR(%I.<=>)', vector_schema);
    bare_operator_count := regexp_count(function_ddl, ' <=> ');

    IF bare_operator_count = 3 THEN
        EXECUTE replace(function_ddl, ' <=> ', ' ' || qualified_operator || ' ');
    ELSIF bare_operator_count <> 0
       OR cardinality(string_to_array(function_ddl, qualified_operator)) <> 4 THEN
        RAISE EXCEPTION 'Unexpected SCI candidate function definition; inspect it before repairing.';
    END IF;
END;
$repair_sci_candidate_operator$;

ALTER TABLE ops.sync_change
    DROP CONSTRAINT ck_sync_change_values,
    ADD CONSTRAINT ck_sync_change_values CHECK (
        change_type IN ('UPSERT', 'DELETE')
        AND (
            resource_type IN (
                'PROFILE', 'MATCH', 'REQUEST', 'CONVERSATION', 'MESSAGE',
                'NOTIFICATION', 'EVENT', 'EVENT_REGISTRATION', 'CONSENT',
                'LIVE_MODE', 'CONNECTION', 'PRIVACY_REQUEST'
            )
            OR (resource_type = 'SCI_EVENT' AND member_scope_id IS NOT NULL)
        )
        AND expires_at > occurred_at
    ) NOT VALID;

COMMIT;

-- Validate under a weaker lock after releasing the lock taken to replace the constraint.
BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL ROLE olga_ddl_admin;
ALTER TABLE ops.sync_change VALIDATE CONSTRAINT ck_sync_change_values;

COMMIT;
