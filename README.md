# OLGA Connect PostgreSQL database

PostgreSQL 17 baseline for OLGA Connect Release 1 on Azure Database for PostgreSQL Flexible
Server. Physical identifiers use lower_snake_case and the database is organized by bounded domain
schemas inside one database.

## Repository contents

- `001_schemas_sequences.sql` through `090_verify.sql`: ordered, maintainable schema source.
- `build_full_setup.ps1`: rebuilds the standalone setup from the ordered source modules.
- `build_sci_migration.ps1`: embeds the SCI source module in the standalone v2.8-to-v2.9 upgrade.
- `build_sci_product_migrations.ps1`: generates the v2.9-to-v3.0 ordered migration and separate
  development and production deployment artifacts from `066_sci_product_v2.sql`.
- `build_existing_database_upgrade.ps1`: builds the data-preserving v2.4-to-v3.0 bundle for a
  database that previously ran only the older full setup.
- `OLGA_Connect_PostgreSQL_Full_Setup.sql`: generated, transactional setup for a new database.
- `New-AdminPortalProvisioningSql.ps1`: interactive generator for a reviewed, transactional
  community and administrator provisioning script. See `docs/admin-portal-provisioning.md`.
- `migrations/003_v2_4_to_v2_5_profile_image.sql` through
  `migrations/010_v3_0_to_v3_1_member_event_hosting.sql`: ordered, rerunnable upgrades for databases
  created from an older schema baseline. The current generated full setup already creates v3.1.
- `deploy_dbeaver.sql` and `deploy_dbeaver_prd.sql`: optional DBeaver database-name guards for
  `olga_connect_dev` and `olga_connect_prod`.
- `migrate_dev_roles.sql`: one-time, data-preserving migration from the former service roles to
  `olga_ddl_admin`, `olga_dml_writer`, `olga_reader`, and `olga_nlp_worker` in an existing
  development database.
- `deploy_dev_matching_consent.sql`: guarded, rerunnable publication of the development `MATCHING`
  consent policy and enforcement of `check_in_required = false` for its explicitly listed dev events.
- `070_bind_identities.template.sql`: non-executable reference for pre-provisioned Azure identities.
- `bind_nlp_identities.sql`: guarded one-time identity-membership script for the environment's NLP
  API and worker managed identities. It aborts before granting if an expected role is absent.
- `deploy_nlp_runtime.sql`: guarded, rerunnable manual upgrade for the active embedding model and
  least-privilege NLP worker role in either approved database.
- `tests/validate_static.py`: static consistency and architecture validation.
- `tests/seed_test_data.sql`: rerunnable development/test fixture with at least one coherent row in
  every application table; never run it in production.
- `tests/verify_chat_atomicity.sql` and `tests/verify_temporal_history.sql`: rollback-only
  integration tests for a development/test database.
- `docs/dbeaver-deployment.md`: concise deployment and recovery runbook.
- `docs/database-requirements-and-table-guide.md`: team guide to product requirements, table purposes,
  relationships and protected workflows.
- `docs/architecture-decisions-v2.4.md`: security, lifecycle, history and matching decisions that
  are not self-evident from the DDL.

## Prerequisites

- PostgreSQL 17.
- The `vector` and `pg_stat_statements` extensions allowlisted on the Azure server.
- A migration identity permitted to create schemas, extensions, `NOLOGIN` roles, tables, functions
  and grants. The setup grants this identity membership in `olga_ddl_admin` and creates all OLGA
  objects under that owner role.
- TLS certificate verification configured in the database client.

## Deploy

Follow [the DBeaver runbook](docs/dbeaver-deployment.md). The normal deployment artifact is
`OLGA_Connect_PostgreSQL_Full_Setup.sql`; execute it as a script, not as individual statements.
It creates the current v3.1 schema. Do not run historical migrations after a successful current
full setup.

For an existing v3.0 database, execute `migrations/010_v3_0_to_v3_1_member_event_hosting.sql`.
Apply the migration before deploying the matching Core API and worker. It adds Phase 1 member
hosting, venue packages, invitation notifications, and durable responses for retried event writes.
Minimum-attendance auto-cancellation requires a separate product decision.

For an existing v3.1 database, execute `migrations/011_event_change_notifications.sql` before
deploying the Core API and worker that handle admin cancellations. It adds the cancellation reason
and the in-app policies for cancellation and schedule or venue changes. A new database initialized
with the current full setup already includes both changes.

Apply `migrations/012_venue_images.sql` after `011` and before enabling the venue photo endpoints.
The upgrade backfills ownership for legacy venues and cases. If it reports ambiguous ownership,
assign the affected records to their actual companies before retrying.
The Core API and worker must have their existing event-schema privileges and access to the private
profile-image quarantine and derivative containers. The worker uses the existing content-scan queue.
After `012`, apply `migrations/013_moderation_case_ownership.sql` before deploying Core with the
Safety & moderation assignment and escalation workflow.

Apply `migrations/014_sci_projection_version.sql` before enabling the updated Core and NLP workers.
The migration widens the venture intent text column and queues a fresh pass for unfinished legacy SCI projections.

Apply `migrations/015_push_notification_policies.sql` after `014` to enable the seven PUSH policies
for event reminders, starts, cancellations, details changes, hosted invitations, meeting time and
meeting confirmations. The migration is rerunnable and the current full setup includes these same
policies for new databases. Verify that all seven policies are ACTIVE and effective, and confirm
that the existing MATCH PUSH policy is active before enabling Go Live notifications. The baseline
MATCH policy is seeded only when the existing MVP notification-policy opt-in is enabled.

Apply `migrations/016_venue_details.sql` after `015` and before deploying the updated Core API or worker. It adds venue profile fields to the live and history tables while retaining existing venue data. The full setup includes the same migration DDL body within its existing transaction.

Apply `migrations/017_meeting_interactions.sql` after `016` and then `migrations/018_repeat_commits.sql` before deploying meeting confirmations and repeat Commits.

For development after migration 016, execute `deploy/development/OLGA_SCI_Meetings_And_Waitlist.sql` once instead of running 017, 018 and 019 separately. The full setup includes all three migration bodies.

If DEV is already at migration 018, `deploy/development/OLGA_SCI_Waitlist_Notifications.sql` remains available for applying only migration 019.

For an existing development database at v2.8, execute
`migrations/007_v2_8_to_v2_9_social_capital_index.sql` as the migration identity. The migration is
transactional and rerunnable at v2.9. It installs `SCI_GLOBAL_V1` as `DRAFT`; activate it only after
the scorer and calibration are reviewed.

For an existing v2.9 database, execute the environment-specific v3.0 artifact:

- Development: `deploy/development/OLGA_SCI_Product_v3_0.sql`
- Production: `deploy/production/OLGA_SCI_Product_v3_0.sql`

Each artifact has an exact database-name guard. The production artifact also rejects an active
SCI v2 scorer without reviewed, non-empty calibration evidence. Automated ordered upgrades may
use `migrations/008_v2_9_to_v3_0_sci_product.sql`, which has no database-name assumption.

The v3.0 SCI product schema reflects the final product-owner decisions dated 22 November 2026:
system-managed individual goals starting at 1,500, uncapped SCI, dynamic cursor-pageable Reach Out
rankings, opt-in phone/email discovery, and frozen non-PII relationship history. Peer comparison is
not provisioned in Phase 1. The post-1,500 goal increment remains NULL in the DRAFT product config
until the business confirms that rule; do not activate goal progression with an unresolved value.
Initial scoring and product-rule configurations carry the explicit initial approval recorded on that
date. This approval does not cover future configuration/calibration changes or any legal launch gate.

If the existing development database reports v2.4 because it ran the older full setup without the
subsequent migrations, execute `migrations/upgrade_v2_4_to_v3_0.sql` instead. Do not run that bundle
against a database reporting any other version.

`070_bind_identities.template.sql` is a non-executable reference and is intentionally excluded from
the baseline. After the Azure managed identities have been mapped into PostgreSQL, execute the
`bind_nlp_identities.sql` script. It only adds NLP API/worker memberships and does not modify other
roles.

For a database that already has the baseline, execute `deploy_nlp_runtime.sql` manually. It checks
the database name, takes the migration advisory lock, applies the model/worker delta
transactionally, and verifies the resulting privilege boundary.

For a development database deployed with the former 13 service roles, run
`migrate_dev_roles.sql` once as its existing migration owner. It preserves data and removes those
obsolete roles after transferring ownership and privileges.

For an existing development database that does not yet have matching consent, execute
`deploy_dev_matching_consent.sql` as a script. Members must still accept the published policy through
the application; the deployment does not create consent evidence for real members.

The development DBeaver full-setup entry point also executes `deploy_dev_sci_calibration.sql` after
the shared schema setup. This activates the provisional development SCI calibration; the script has
no database-name guard, so it must not be added to a production deployment entry point.

## Maintain

Edit the numbered source modules, not the generated full-setup file. Rebuild it afterward:

```powershell
.\build_full_setup.ps1
```

When `065_social_capital_index.sql` changes, also rebuild its standalone migration:

```powershell
.\build_sci_migration.ps1
.\build_sci_product_migrations.ps1
.\build_existing_database_upgrade.ps1
```

Then run:

```powershell
& '<approved-python>' .\tests\validate_static.py
```

The validator confirms the product-table inventory, PostgreSQL-native types, constraints, indexes,
controlled functions and that the generated setup contains every current source module.

## Database verification

`090_verify.sql` is included at the end of the full setup. A failed check aborts the deployment
transaction.

On development/test only, execute these with a migration-owner connection:

1. `tests/seed_test_data.sql` to populate persistent development/test fixture data (optional).
2. `tests/verify_temporal_history.sql`
3. `tests/verify_chat_atomicity.sql`
4. `tests/verify_core_outbox_leasing.sql`

The verification tests are self-contained and finish with `ROLLBACK`; the seed script commits its
fixture rows and is safe to rerun.

## Guardrails

- Domain schemas are namespaces and permission boundaries within one transactional database.
- Mutable API resources use trigger-managed `bigint row_version` values for ETags.
- Internal numeric keys use identity columns; external IDs remain opaque `varchar(64)`.
- Sensitive ciphertext uses `bytea`; business timestamps use `timestamptz`.
- NLP embeddings use `vector(1536)`; matching applies eligibility first and exact cosine distance
  to a bounded candidate set. ANN indexes are intentionally absent.
- SCI imports persist only owner-scoped keyed identifier hashes and encrypted labels. Invitation
  approval is capped at 20 positions per batch by database constraints.
- Connection, chat and receipt mutations use actor-scoped idempotency, transactional outbox and
  member-scoped synchronization records.
- Profile-image bytes remain in object storage; PostgreSQL stores versioned image metadata and
  processing state in `core.member_profile_image`.
- Core outbox publishers claim bounded batches with expiring leases, renew ownership before slow
  publishes, schedule bounded retries, and mark permanently failed or exhausted events explicitly.
- The owned system-period trigger writes selected reference/configuration history without granting
  application roles direct access to history tables.

## Automatic account deletion

Apply `migrations/023_resumable_privacy_deletion.sql` after `022` and before deploying the matching Core API/worker and mobile/admin clients. It reuses the privacy task ledger, adds durable reference manifests, and tracks analytics attribution per member. The generated full setup includes the same body.

Every attributed analytics producer must register the actual `(member_id, community_id, member_pseudonym, source_code)` in `analytics.member_pseudonym` before inserting events. Register every historical/key-version alias. The database rejects new unattributed pseudonyms and writes for deleted accounts. It does not invent a new hash scheme.

For pre-existing members, `analytics.member_privacy_state.legacy_verified_at` is unset when legacy attributed events exist. The analytics owner must backfill aliases and stamp this field only after verifying complete attribution or verified absence for that member. Deletion still removes other domains while this member-specific task waits; another member's analytics cannot block it. Members registered after migration are automatically covered. Mapping backfill remains possible during an incomplete analytics deletion; new event ingestion for the inactive member stays blocked.

The worker handles existing `PROCESSING` and `VERIFIED` deletion requests automatically. Legacy `OPEN` requests still require identity verification. Completed task evidence survives retries. Repeated failures create one durable attention event and appear in the admin attention queue. The SQL changes only schema/attribution coverage; it does not run deletion or mark legacy requests completed.

## Chat push deduplication

Apply `migrations/022_chat_push_delivery.sql` as the migration identity before deploying
the Core chat push worker. The full setup includes the same table and grants.
Claims are durable per message, recipient and device. Keep them while their messages
or outbox events can be replayed. Claims are recorded before provider submission:
an interrupted or uncertain send may miss a push rather than send a duplicate.
The message remains available through chat REST/sync.

### Member authentication

Apply `migrations/024_member_sessions.sql` after `023` and before the matching Core/NLP deployment. It adds hashed, revocable opaque bearer credentials to `iam.auth_session`; existing sessions do not become credentials. Deploy mobile in the same release: legacy `X-Member-Id` calls are rejected. Full setup includes this migration. Raw bearer tokens are never stored.

### Interactive authentication (032)

Apply `migrations/032_auth_confirmation.sql` after 031 and before the new Core release on both databases. This is additive. Keep existing members, sessions and provider mappings. Confirmation rows contain the member ID, hashes, encrypted verification state and expiry. Core rejects expired rows and prunes them on subsequent requests. Account erasure also removes confirmations for that member. Check `SELECT to_regclass('iam.auth_confirmation');` and the unique indexes before enabling mobile. Rolling back the client does not require dropping the table.

### Contact discovery (035)

Apply `migrations/035_contact_discovery.sql` after 034, then deploy Core before mobile. The migration preserves saved preferences. Members without saved choices default to discovery by verified phone and email. Google and Apple contact lookup uses a keyed email hash on the existing identity. Existing accounts receive it on their next sign-in with a verified email claim.

### Connection source and reminders (036)

Apply migrations/036_connection_source_and_reminders.sql after 035 and before Core. Contact requests can record their origin. The 90-day review reminder is on unless the member has switched it off. Existing notification choices are preserved.
