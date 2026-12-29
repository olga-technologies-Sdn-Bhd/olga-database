from __future__ import annotations

import re
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
BASELINE_FILES = [
    "001_schemas_sequences.sql", "010_tables.sql", "015_audit_history.sql", "020_constraints_indexes.sql", "025_invariants.sql",
    "030_views.sql", "040_procedures.sql", "050_seed.sql", "055_industry_questionnaire_seed.sql", "060_security.sql",
    "065_social_capital_index.sql", "066_sci_product_v2.sql", "067_admin_community.sql", "068_sci_projection_version.sql", "090_verify.sql",
]
UPGRADE_FILES = [
    "migrations/003_v2_4_to_v2_5_profile_image.sql",
    "migrations/004_v2_5_to_v2_6_core_outbox_leasing.sql",
    "migrations/005_v2_6_to_v2_7_chat_outbox_contract.sql",
    "migrations/006_v2_7_to_v2_8_industry_questionnaire.sql",
    "migrations/007_v2_8_to_v2_9_social_capital_index.sql",
    "migrations/008_v2_9_to_v3_0_sci_product.sql",
    "migrations/009_v3_0_sci_one_step_approval.sql",
    "migrations/010_v3_0_to_v3_1_member_event_hosting.sql",
    "migrations/011_event_change_notifications.sql",
    "migrations/012_venue_images.sql",
    "migrations/013_moderation_case_ownership.sql",
    "migrations/014_sci_projection_version.sql",
    "migrations/016_venue_details.sql",
    "migrations/022_chat_push_delivery.sql",
]
EXPECTED_TABLES = {
    "core.community", "core.organization", "core.organization_member", "core.member_profile", "core.sector",
    "core.member_sector", "core.sector_questionnaire", "core.profile_question", "core.sector_questionnaire_question", "core.member_questionnaire_response",
    "core.member_question_answer", "core.member_geography", "core.profile_field_visibility", "core.member_discovery_preference", "core.member_verification",
    "core.venture", "core.venture_geography", "core.venture_qualification",
    "iam.member", "iam.member_identity", "iam.role", "iam.permission", "iam.role_permission", "iam.member_role",
    "iam.member_device", "iam.auth_session", "iam.admin_principal", "iam.admin_community_access", "iam.admin_event_access", "consent.consent_policy", "consent.member_consent",
    "consent.privacy_request", "consent.privacy_request_task", "event.venue", "event.venue_image", "event.venue_package", "event.event",
    "event.event_matching_policy", "event.event_registration", "event.live_mode_session", "event.event_presence",
    "social.connection_request", "social.connection", "social.member_block", "social.member_report",
    "social.contact_record", "social.contact_identifier", "social.contact_link", "social.invite_batch",
    "social.invitation", "social.meeting_confirmation", "social.contact_link_event", "social.sci_rollup",
    "social.contact_suppression", "social.sci_product_config", "social.sci_member_state", "social.sci_goal", "social.sci_goal_milestone",
    "social.sci_contact_projection", "social.sci_summary_projection", "social.sci_snapshot", "social.sci_band_change",
    "social.relationship_outcome", "social.relationship_outcome_party", "social.relationship_outcome_confirmation",
    "social.sci_relationship_projection", "social.sci_relationship_history", "social.sci_reach_out_projection",
    "chat.conversation", "chat.conversation_participant", "chat.message", "chat.message_receipt",
    "storage.file_asset", "storage.file_asset_link", "notification.notification_policy",
    "notification.notification_preference", "notification.push_token", "notification.notification",
    "notification.notification_delivery_attempt", "notification.chat_push_delivery", "nlp.nlp_intent", "nlp.nlp_embedding", "nlp.nlp_model_version",
    "nlp.nlp_ranking_config", "nlp.nlp_processing_job", "nlp.match_request", "nlp.nlp_match_result",
    "nlp.nlp_feedback", "nlp.match_suppression", "nlp.evaluation_dataset", "nlp.evaluation_pair",
    "nlp.evaluation_run", "nlp.venture_intent_set", "nlp.sci_scoring_config", "nlp.sci_calibration",
    "nlp.sci_scoring_job", "nlp.sci_link_score", "nlp.sci_estimated_contact_embedding", "nlp.sci_link_score_history",
    "moderation.moderation_case", "moderation.moderation_action",
    "moderation.content_rule", "moderation.content_scan", "ops.outbox_event", "ops.idempotency_record",
    "ops.background_job", "ops.sync_change", "ops.retention_policy", "ops.retention_execution", "ops.sci_change_approval",
    "ops.audit_event", "analytics.product_event",
}


def fail(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(1)


def parse_tables(text: str) -> dict[str, set[str]]:
    result: dict[str, set[str]] = {}
    pattern = re.compile(r"CREATE TABLE IF NOT EXISTS ([a-z_]+\.[a-z_]+)\s*\((.*?)\n\s*\);", re.S)
    for match in pattern.finditer(text):
        columns = {
            column.group(1)
            for line in match.group(2).splitlines()
            if (column := re.match(r"\s*([a-z_][a-z0-9_]*)\s+[a-z]", line))
            and column.group(1).lower() != "constraint"
        }
        result[match.group(1)] = columns
    return result


def validate_delimiters(name: str, text: str) -> None:
    code = re.sub(r"--[^\n]*", "", text)
    code = re.sub(r"'(?:''|[^'])*'", "''", code)
    depth = 0
    for character in code:
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
            if depth < 0:
                fail(f"unbalanced closing parenthesis in {name}")
    if depth:
        fail(f"unbalanced parentheses in {name}: depth={depth}")
    for delimiter in set(re.findall(r"\$[a-z_]*\$", text, re.I)):
        if text.count(delimiter) % 2:
            fail(f"unbalanced dollar quote {delimiter} in {name}")


def main() -> None:
    texts = {name: (ROOT / name).read_text(encoding="utf-8") for name in BASELINE_FILES}
    for name, text in texts.items():
        validate_delimiters(name, text)
    push_delivery = (ROOT / "migrations/022_chat_push_delivery.sql").read_text(encoding="utf-8")
    combined = "\n".join([*texts.values(), push_delivery, (ROOT / "070_bind_identities.template.sql").read_text(encoding="utf-8")])
    table_source = "\n".join(texts[name] for name in (
        "010_tables.sql", "065_social_capital_index.sql", "066_sci_product_v2.sql", "067_admin_community.sql",
    )) + "\n" + push_delivery
    tables = parse_tables(table_source)
    if set(tables) != EXPECTED_TABLES:
        fail(f"table inventory mismatch; missing={sorted(EXPECTED_TABLES-set(tables))}, extra={sorted(set(tables)-EXPECTED_TABLES)}")

    forbidden = re.compile(
        r"(?im)^\s*GO\s*$|\[[A-Za-z_][^]]*\]|\b(?:nvarchar|datetimeoffset|rowversion|varbinary|SYSUTCDATETIME|OBJECT_ID|SCHEMA_ID|CREATE OR ALTER|MERGE)\b|DECLARE\s+@|@@"
    )
    match = forbidden.search(combined)
    if match:
        fail(f"SQL Server syntax remains: {match.group(0)!r}")
    mixed_identifier = re.search(
        r"\b(?:core|iam|consent|event|social|chat|storage|notification|nlp|moderation|ops|analytics|admin)\.[A-Za-z0-9_]*[A-Z][A-Za-z0-9_]*",
        combined,
    )
    if mixed_identifier:
        fail(f"mixed-case PostgreSQL identifier remains: {mixed_identifier.group(0)!r}")

    foreign_keys = re.findall(
        r"add_constraint_if_missing\('([a-z_]+)', '([a-z_]+)', '[a-z0-9_]+', \$constraint\$FOREIGN KEY \(([a-z0-9_]+)\) REFERENCES ([a-z_]+\.[a-z_]+) \(([a-z0-9_]+)\)\$constraint\$\)",
        texts["020_constraints_indexes.sql"], re.I,
    )
    if len(foreign_keys) != 109:
        fail(f"unexpected foreign-key inventory: {len(foreign_keys)}")
    for source_schema, source_name, source_column, target_table, target_column in foreign_keys:
        source_table = f"{source_schema}.{source_name}"
        if source_column not in tables.get(source_table, set()):
            fail(f"foreign-key source does not exist: {source_table}.{source_column}")
        if target_column not in tables.get(target_table, set()):
            fail(f"foreign-key target does not exist: {target_table}.{target_column}")

    for index_name, table_name, expression in re.findall(
        r"CREATE (?:UNIQUE )?INDEX IF NOT EXISTS ([a-z0-9_]+) ON ([a-z_]+\.[a-z_]+) \(([^)]+)\)",
        texts["020_constraints_indexes.sql"], re.I,
    ):
        if table_name not in tables:
            fail(f"index {index_name} references missing table {table_name}")
        for column in re.findall(r"\b[a-z_][a-z0-9_]*\b", expression):
            if column.lower() not in {"asc", "desc"} and column not in tables[table_name]:
                fail(f"index {index_name} references missing column {table_name}.{column}")

    constraint_count = len(re.findall(r"^SELECT ops\.add_constraint_if_missing", texts["020_constraints_indexes.sql"], re.M))
    index_count = len(re.findall(r"^CREATE (?:UNIQUE )?INDEX IF NOT EXISTS", texts["020_constraints_indexes.sql"], re.M))
    if constraint_count != 188 or index_count != 185:
        fail(f"constraint/index inventory mismatch: constraints={constraint_count}, indexes={index_count}")

    if not re.search(r"embedding\s+vector\(1536\)\s+NOT NULL", texts["010_tables.sql"], re.I):
        fail("nlp_embedding.embedding is not vector(1536)")
    if "<=>" not in texts["040_procedures.sql"] or "AS MATERIALIZED" not in texts["040_procedures.sql"]:
        fail("candidate retrieval does not eligibility-bound exact cosine ranking")
    if re.search(r"USING\s+(?:hnsw|ivfflat)", combined, re.I):
        fail("approximate vector indexes are prohibited before load-test approval")
    if "p_max_rows NOT BETWEEN 50 AND 200" not in texts["040_procedures.sql"]:
        fail("candidate retrieval is not capped to the approved 50-200 range")
    if "SELECT m.member_id, CAST('GENERAL' AS varchar(64)) AS context_id" not in texts["030_views.sql"] or "m.community_id" not in texts["030_views.sql"]:
        fail("general matching eligibility does not carry the member community boundary")
    if "JOIN requester_scope requester ON requester.community_id = m.community_id" not in texts["040_procedures.sql"]:
        fail("candidate retrieval does not enforce requester/candidate community equality")
    if "AND eligibility.is_live" not in texts["040_procedures.sql"] or "AND eligibility.has_consent" not in texts["040_procedures.sql"]:
        fail("candidate retrieval does not fail closed when the requester is ineligible")
    if "s.intent_id IN (requester.intent_id, i.intent_id)" not in texts["040_procedures.sql"]:
        fail("intent-targeted requester/candidate suppressions are not enforced")
    if "ck_match_suppression_target" not in texts["020_constraints_indexes.sql"]:
        fail("match suppressions can be created without a bounded target")
    if texts["040_procedures.sql"].count("e.normalized_hash = i.normalized_hash") < 3:
        fail("matching reads can use embeddings for stale normalized intent text")
    if texts["040_procedures.sql"].count("mv.preprocessing_version = i.preprocessing_version") < 3:
        fail("matching reads can mix incompatible preprocessing versions")
    if "CREATE TRIGGER enforce_live_mode_session_consent" not in texts["025_invariants.sql"]:
        fail("Live Mode sessions are not protected by consent/event integrity enforcement")
    if "mc.member_id = NEW.member_id" not in texts["025_invariants.sql"] or "cp.purpose_code = 'LIVE_MODE'" not in texts["025_invariants.sql"]:
        fail("Live Mode consent is not bound to the same member and purpose")
    if "NEW.active_until > v_event_ends_at" not in texts["025_invariants.sql"]:
        fail("Live Mode session expiry is not bounded by the event")
    if re.search(r"\brow_version\s+(?!bigint NOT NULL DEFAULT 1)", table_source, re.I):
        fail("row_version is not trigger-managed bigint with default 1")
    for table_name, columns in tables.items():
        if "row_version" in columns and "updated_at" not in columns:
            fail(f"row_version resource lacks updated_at: {table_name}")
    for table_name in ("iam.member_identity", "iam.role", "event.venue"):
        if "status" not in tables[table_name]:
            fail(f"reusable resource lacks lifecycle status: {table_name}")
    if "CREATE SCHEMA IF NOT EXISTS history" not in texts["001_schemas_sequences.sql"]:
        fail("history schema is not created")
    if "CREATE TRIGGER set_audit_actor" not in texts["015_audit_history.sql"]:
        fail("database-sourced audit actor trigger is missing")
    if "CREATE TRIGGER versioning_history" not in texts["015_audit_history.sql"]:
        fail("system-period history trigger is missing")
    if "CREATE OR REPLACE FUNCTION ops.archive_row_version()" not in texts["015_audit_history.sql"] or "SECURITY DEFINER\nSET search_path = pg_catalog, ops" not in texts["015_audit_history.sql"]:
        fail("audit actor trigger is not secured")
    if "EXECUTE FUNCTION ops.archive_row_version" not in texts["015_audit_history.sql"]:
        fail("owned temporal history trigger is missing")
    if "ALTER FUNCTION versioning()" in texts["015_audit_history.sql"]:
        fail("Azure-owned extension functions must not be altered")
    if "v_old_row := to_jsonb(OLD)" not in texts["025_invariants.sql"] or "OLD.accepted_request_id" in texts["025_invariants.sql"]:
        fail("accepted-request deferred validation must use relation-safe trigger record extraction")
    if "NULLS NOT DISTINCT WHERE status = 'ACTIVE'" not in texts["020_constraints_indexes.sql"]:
        fail("global active notification policies are not null-safe unique")
    if "ux_push_token_fingerprint" not in texts["020_constraints_indexes.sql"] or re.search(
        r"CREATE .*INDEX.*\([^)]*ciphertext", texts["020_constraints_indexes.sql"], re.I
    ):
        fail("sensitive ciphertext indexing guard is missing")
    if len(re.findall(r"CREATE OR REPLACE VIEW ", texts["030_views.sql"], re.I)) != 4:
        fail("controlled-view count differs from the design")
    if len(re.findall(r"CREATE OR REPLACE FUNCTION (?:nlp|social|chat|event|notification)\.", texts["040_procedures.sql"], re.I)) != 9:
        fail("controlled-function count differs from the design")
    procedures = texts["040_procedures.sql"]
    invariants = texts["025_invariants.sql"]
    security = texts["060_security.sql"]
    role_setup = texts["001_schemas_sequences.sql"]
    if "PRIMARY KEY (scope, actor_id, idempotency_key)" not in texts["010_tables.sql"]:
        fail("idempotency keys are not scoped by authenticated actor")
    for operation in ("social.accept_connection_request", "chat.save_message", "chat.save_message_receipt"):
        if f"VALUES ('{operation}'" not in procedures:
            fail(f"atomic workflow does not claim idempotency for {operation}")
    if procedures.count("INSERT INTO ops.sync_change") < 3 or procedures.count("INSERT INTO ops.outbox_event") < 4:
        fail("connection/message/receipt workflows do not atomically write outbox and sync ledgers")
    if "CREATE CONSTRAINT TRIGGER validate_conversation_participant_set_on_conversation" not in invariants or "CREATE CONSTRAINT TRIGGER validate_conversation_participant_set_on_participant" not in invariants:
        fail("exact two-member conversation integrity is not deferred to transaction commit")
    if "CREATE TRIGGER enforce_message_receipt" not in invariants or "Last-read message cursor cannot move backwards" not in invariants:
        fail("receipt or read-cursor monotonicity enforcement is missing")
    expected_database_roles = {"olga_ddl_admin", "olga_dml_writer", "olga_reader", "olga_nlp_worker"}
    created_database_roles = set(re.findall(r"CREATE ROLE (olga_[a-z_]+)", role_setup, re.I))
    if created_database_roles != expected_database_roles:
        fail(f"database-role inventory mismatch: {sorted(created_database_roles)}")
    for required_grant in (
        "TO olga_dml_writer", "TO olga_reader", "FOR ROLE olga_ddl_admin"
    ):
        if required_grant not in security:
            fail(f"coarse-grained role grant is missing: {required_grant}")
    seed = texts["050_seed.sql"]
    for model_value in (
        "azure-text-embedding-3-small-1536-v1", "AZURE_OPENAI",
        "text-embedding-3-small", "normalizer-v1",
    ):
        if model_value not in seed:
            fail(f"active NLP model seed is missing: {model_value}")
    for worker_grant in (
        "GRANT SELECT ON nlp.nlp_intent, nlp.nlp_processing_job, nlp.nlp_embedding TO olga_nlp_worker",
        "ON nlp.nlp_intent TO olga_nlp_worker",
        "ON nlp.nlp_processing_job TO olga_nlp_worker",
        "GRANT INSERT, UPDATE ON nlp.nlp_embedding TO olga_nlp_worker",
        "GRANT INSERT ON ops.outbox_event TO olga_nlp_worker",
    ):
        if worker_grant not in security:
            fail(f"least-privilege NLP worker grant is missing: {worker_grant}")
    if re.search(r"GRANT\s+(?:ALL|SELECT, INSERT, UPDATE, DELETE).*SCHEMA nlp.*olga_nlp_worker", security, re.I):
        fail("NLP worker has unrestricted NLP schema access")

    sci = texts["065_social_capital_index.sql"]
    for required_sci_contract in (
        "p_max_rows NOT BETWEEN 50 AND 200",
        "AS MATERIALIZED",
        "batch_position BETWEEN 1 AND 20",
        "CREATE OR REPLACE FUNCTION nlp.enqueue_sci_scoring_job",
        "CREATE OR REPLACE FUNCTION nlp.apply_sci_link_score",
        "CREATE OR REPLACE FUNCTION nlp.mark_sci_scores_stale",
        "FROM olga_nlp_worker",
    ):
        if required_sci_contract not in sci:
            fail(f"SCI database contract is missing: {required_sci_contract}")

    sci_v2 = texts["066_sci_product_v2.sql"]
    for required_sci_v2_contract in (
        "CREATE OR REPLACE FUNCTION nlp.get_sci_v2_scoring_candidates",
        "p_max_rows NOT BETWEEN 50 AND 200",
        "AS MATERIALIZED",
        "CREATE OR REPLACE FUNCTION nlp.apply_sci_link_score_v2",
        "floor(v_raw * 100 + 0.5)",
        "SciLinkScoreChanged.v2",
        "estimated_score_cap",
        "network_threshold",
        "rate_limit_group",
        "max_per_week",
        "reach_out_default_threshold",
        "goal_increment_decision",
        "CREATE OR REPLACE FUNCTION social.enforce_primary_sci_intent_change",
        "interval '24 hours'",
        "tag_fingerprint",
        "CREATE TABLE IF NOT EXISTS social.sci_relationship_history",
        "find_by_phone boolean NOT NULL DEFAULT true",
        "find_by_email boolean NOT NULL DEFAULT true",
        "FROM olga_nlp_worker",
    ):
        if required_sci_v2_contract not in sci_v2:
            fail(f"SCI v2 database contract is missing: {required_sci_v2_contract}")

    full_setup = (ROOT / "OLGA_Connect_PostgreSQL_Full_Setup.sql").read_text(encoding="utf-8")
    for name, text in texts.items():
        if text.strip() not in full_setup:
            fail(f"standalone setup is stale relative to {name}")
    discovery = (ROOT / "migrations/035_contact_discovery.sql").read_text(encoding="utf-8")
    validate_delimiters("035_contact_discovery.sql", discovery)
    body = discovery.split("-- BEGIN FULL SETUP BODY", 1)[1].split("-- END FULL SETUP BODY", 1)[0].strip()
    if body not in full_setup or "provider_email_hash character(64)" not in texts["010_tables.sql"]:
        fail("Contact discovery setup and migration must agree")
    if re.search(r"UPDATE\s+core\.member_discovery_preference", discovery, re.I):
        fail("Discovery defaults must preserve saved preferences")
    reminders = (ROOT / "migrations/036_connection_source_and_reminders.sql").read_text(encoding="utf-8")
    validate_delimiters("036_connection_source_and_reminders.sql", reminders)
    body = reminders.split("-- BEGIN FULL SETUP BODY", 1)[1].split("-- END FULL SETUP BODY", 1)[0].strip()
    if body not in full_setup or "AND NOT pref.push_enabled" not in body or "from_phone_contact" not in body:
        fail("Connection source and reminder defaults must be included in full setup")
    for name in UPGRADE_FILES:
        text = (ROOT / name).read_text(encoding="utf-8")
        validate_delimiters(name, text)
    venue_migration = (ROOT / "migrations/016_venue_details.sql").read_text(encoding="utf-8")
    venue_body = re.search(r"(?ms)^-- BEGIN FULL SETUP BODY\n(.*?)^-- END FULL SETUP BODY$", venue_migration)
    if not venue_body or venue_body.group(1).strip() not in full_setup:
        fail("standalone setup is stale relative to the venue details migration")
    push_body = re.search(r"(?ms)^-- BEGIN FULL SETUP BODY\n(.*?)^-- END FULL SETUP BODY$", push_delivery)
    if not push_body or push_body.group(1).strip() not in full_setup:
        fail("standalone setup is stale relative to the chat push delivery migration")
    if not full_setup.rstrip().endswith("COMMIT;") or "COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=3.1'" not in full_setup:
        fail("standalone setup does not finish at schema v3.1")
    print(f"Static validation passed: {len(tables)} PostgreSQL tables; foreign keys, indexes, functions, and generated setup resolve.")


if __name__ == "__main__":
    main()
