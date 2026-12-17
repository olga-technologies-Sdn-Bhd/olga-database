# Admin Portal provisioning

Community creation and administrator onboarding are technical-team operations. The Admin Portal does not create communities or administrator identities.

## Required values

- Stable lowercase community ID, currently `olga`.
- Community display name and default locale.
- Stable database administrator ID such as `adm_arun`.
- Microsoft Entra tenant ID (`tid` claim).
- Administrator's Microsoft Entra user object ID (`oid` claim), not an email address.
- Administrator display name.
- `Olga.CommunityAdmin` or `Olga.PlatformAdmin`.
- Optional community-assignment expiry. Platform administrators do not require an assignment row.

## Generate and execute the SQL

Run the generator locally from this repository:

```powershell
./New-AdminPortalProvisioningSql.ps1
```

Copy `tid` and `oid` from the administrator's token claims because the API matches their exact values. The generator validates them as UUIDs, hashes `oid` locally, and creates `provision_admin_portal_access.generated.sql`. The generated SQL does not contain the raw object ID. Review it and execute it manually as the database migration administrator. It is transactional, advisory-locked and rerunnable.

For an existing v3.0 database, run migration 010 before provisioning. Run migration 011 only after the community-aware Core API and worker are deployed.

## External prerequisites

Database provisioning alone is insufficient. Confirm all of the following:

1. The API app registration exposes the configured delegated scope, normally `access_as_user`.
2. The selected `Olga.CommunityAdmin` or `Olga.PlatformAdmin` application role is assigned to the user for the API enterprise application.
3. Terraform `admin_identity` issuer, audience, scope, SPA client ID and redirect origin match the same Entra registrations.
4. The Admin Portal runtime configuration uses that authority, SPA client ID and API scope.
5. Core CORS contains the actual portal origin.

After sign-in, call `GET /v1/admin/context`. A community administrator should receive the active assigned community; a platform administrator should receive every active community. A 403 means the token role or database principal is missing/inactive. An empty community list means the community assignment is missing, revoked or expired.

## External event staff

Assign the Entra API app role `Olga.EventStaff` to each named staff account. Provision its active
`iam.admin_principal` from the tenant ID and hashed object ID, then have the database operator
grant only the event and permissions the person needs in `iam.admin_event_access`. Use one row per
principal, event and permission. Set `granted_at` and `expires_at` to the approved access window.
Set `revoked_at` to withdraw access early. Keep the internal Entra roles and community grants
reserved for internal administrators.

- `EVENT_REPORT_READ` permits `GET /v1/admin/event-staff/events/{eventId}/summary` and returns counts.
- `EVENT_CHECK_IN` permits `POST /v1/admin/event-staff/events/{eventId}/attendees/{memberId}/check-in` for a known attendee ID. The request requires an `Idempotency-Key`; success returns 204.

Provision event grants after migration 011 or a fresh v3.2 setup. These endpoints can be used by a
separately scoped staff client. The existing Admin Portal continues to use its internal admin login.
