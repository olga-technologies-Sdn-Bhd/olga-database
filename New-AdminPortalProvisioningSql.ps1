[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path (Get-Location) 'provision_admin_portal_access.generated.sql')
)

$ErrorActionPreference = 'Stop'

function Read-Required([string]$Prompt) {
    $value = (Read-Host $Prompt).Trim()
    if ([string]::IsNullOrWhiteSpace($value)) { throw "$Prompt is required." }
    return $value
}

function Sql-Literal([string]$Value) {
    return "'" + $Value.Replace("'", "''") + "'"
}

$communityId = Read-Host 'Community ID [olga]'
if ([string]::IsNullOrWhiteSpace($communityId)) { $communityId = 'olga' }
$communityId = $communityId.Trim()
if ($communityId -notmatch '^[a-z0-9][a-z0-9_-]{0,63}$') { throw 'Community ID must be 1-64 lowercase letters, digits, underscores, or hyphens.' }

$communityName = Read-Required 'Community display name'
if ($communityName.Length -gt 200) { throw 'Community display name must be at most 200 characters.' }

$defaultLocale = Read-Host 'Default locale [en]'
if ([string]::IsNullOrWhiteSpace($defaultLocale)) { $defaultLocale = 'en' }
$defaultLocale = $defaultLocale.Trim()
if ($defaultLocale.Length -gt 16 -or $defaultLocale -notmatch '^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$') { throw 'Default locale must be a BCP-47-style value of at most 16 characters.' }

$adminPrincipalId = Read-Required 'Stable admin principal ID (for example adm_arun)'
if ($adminPrincipalId -notmatch '^[a-z0-9][a-z0-9_-]{0,63}$') { throw 'Admin principal ID must be 1-64 lowercase letters, digits, underscores, or hyphens.' }

$tenantText = Read-Required 'Microsoft Entra tenant ID / tid claim (UUID)'
$tenantId = [Guid]::Empty
if (-not [Guid]::TryParse($tenantText, [ref]$tenantId)) { throw 'Microsoft Entra tenant ID must be a UUID.' }

$objectText = Read-Required 'Microsoft Entra user object ID / oid claim (UUID)'
$objectId = [Guid]::Empty
if (-not [Guid]::TryParse($objectText, [ref]$objectId)) { throw 'Microsoft Entra object ID must be a UUID.' }

$displayName = Read-Required 'Administrator display name'
if ($displayName.Length -gt 200) { throw 'Administrator display name must be at most 200 characters.' }

$roleChoice = Read-Host 'Admin role: CommunityAdmin or PlatformAdmin [CommunityAdmin]'
if ([string]::IsNullOrWhiteSpace($roleChoice)) { $roleChoice = 'CommunityAdmin' }
$roleCode = switch ($roleChoice.Trim().ToLowerInvariant()) {
    'communityadmin' { 'Olga.CommunityAdmin' }
    'olga.communityadmin' { 'Olga.CommunityAdmin' }
    'platformadmin' { 'Olga.PlatformAdmin' }
    'olga.platformadmin' { 'Olga.PlatformAdmin' }
    default { throw 'Role must be CommunityAdmin or PlatformAdmin.' }
}

$expiresText = Read-Host 'Community assignment expiry in ISO-8601 UTC, or blank for none'
$expiresAt = $null
if (-not [string]::IsNullOrWhiteSpace($expiresText)) {
    $parsedExpiry = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($expiresText, [ref]$parsedExpiry)) { throw 'Assignment expiry must be a valid ISO-8601 timestamp.' }
    $expiresAt = $parsedExpiry.ToUniversalTime()
    if ($expiresAt -le [DateTimeOffset]::UtcNow) { throw 'Assignment expiry must be in the future.' }
}

$grantedBy = Read-Host 'Granted-by operator ID [technical-team]'
if ([string]::IsNullOrWhiteSpace($grantedBy)) { $grantedBy = 'technical-team' }
$grantedBy = $grantedBy.Trim()
if ($grantedBy.Length -gt 64) { throw 'Granted-by operator ID must be at most 64 characters.' }

$sha = [System.Security.Cryptography.SHA256]::Create()
try {
    $subjectHash = [Convert]::ToHexString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($objectText))).ToLowerInvariant()
}
finally { $sha.Dispose() }

$assignmentSql = if ($roleCode -eq 'Olga.CommunityAdmin') {
@'
INSERT INTO iam.admin_community_access (
    admin_principal_id, community_id, role_code, status, granted_by, granted_at, expires_at, revoked_at
)
VALUES (
    {{admin_principal_id}}, {{community_id}}, 'Olga.CommunityAdmin', 'ACTIVE', {{granted_by}}, CURRENT_TIMESTAMP, {{expires_at}}, NULL
)
ON CONFLICT (admin_principal_id, community_id, role_code)
    WHERE status = 'ACTIVE' AND revoked_at IS NULL
DO UPDATE SET
    granted_by = EXCLUDED.granted_by,
    expires_at = EXCLUDED.expires_at,
    updated_at = CURRENT_TIMESTAMP;
'@
}
else {
@'
-- Platform administrators receive every active community through their Entra
-- application role. No community assignment row is required.
'@
}

$template = @'
-- Generated administrator/community provisioning script.
-- Review before execution. The raw Entra object ID is intentionally not included.
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_admin_portal_provisioning', 0));
SET ROLE olga_ddl_admin;

DO $preflight$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=3.1', 'OLGA.SchemaVersion=3.2') THEN
        RAISE EXCEPTION 'admin provisioning requires schema version 3.1 or 3.2; found %', COALESCE(current_version, '<unset>');
    END IF;
    IF to_regclass('iam.admin_principal') IS NULL OR to_regclass('iam.admin_community_access') IS NULL THEN
        RAISE EXCEPTION 'administrator tables are missing; run migration 010 first';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM iam.role WHERE role_code = {{role_code}} AND status = 'ACTIVE') THEN
        RAISE EXCEPTION 'required active role % is missing', {{role_code}};
    END IF;
    IF EXISTS (
        SELECT 1 FROM iam.admin_principal
        WHERE identity_provider = 'ENTRA'
          AND provider_tenant_id = {{tenant_id}}
          AND provider_subject_hash = {{subject_hash}}
          AND admin_principal_id <> {{admin_principal_id}}
    ) THEN
        RAISE EXCEPTION 'this Entra identity is already bound to a different admin_principal_id';
    END IF;
    IF EXISTS (
        SELECT 1 FROM iam.admin_principal
        WHERE admin_principal_id = {{admin_principal_id}}
          AND (identity_provider <> 'ENTRA' OR provider_tenant_id <> {{tenant_id}} OR provider_subject_hash <> {{subject_hash}})
    ) THEN
        RAISE EXCEPTION 'admin_principal_id is already bound to a different identity';
    END IF;
    IF EXISTS (
        SELECT 1 FROM iam.admin_principal
        WHERE admin_principal_id = {{admin_principal_id}} AND status <> 'ACTIVE'
    ) THEN
        RAISE EXCEPTION 'existing administrator is not active; use a separately reviewed reactivation operation';
    END IF;
END;
$preflight$;

INSERT INTO core.community (community_id, name, status, default_locale)
VALUES ({{community_id}}, {{community_name}}, 'ACTIVE', {{default_locale}})
ON CONFLICT (community_id) DO UPDATE SET
    name = EXCLUDED.name,
    default_locale = EXCLUDED.default_locale,
    updated_at = CURRENT_TIMESTAMP;

DO $community_status$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM core.community WHERE community_id = {{community_id}} AND status = 'ACTIVE') THEN
        RAISE EXCEPTION 'community % exists but is not ACTIVE; use a separately reviewed reactivation operation', {{community_id}};
    END IF;
END;
$community_status$;

INSERT INTO iam.admin_principal (
    admin_principal_id, identity_provider, provider_tenant_id,
    provider_subject_hash, provider_subject_ciphertext, display_name, status
)
VALUES (
    {{admin_principal_id}}, 'ENTRA', {{tenant_id}},
    {{subject_hash}}, NULL, {{display_name}}, 'ACTIVE'
)
ON CONFLICT (admin_principal_id) DO UPDATE SET
    display_name = EXCLUDED.display_name,
    updated_at = CURRENT_TIMESTAMP;

{{assignment_sql}}

RESET ROLE;
COMMIT;

-- Verification: this must return one ACTIVE administrator. CommunityAdmin must
-- also return one ACTIVE, unexpired access row for the selected community.
SET ROLE olga_ddl_admin;
SELECT
    principal.admin_principal_id,
    principal.display_name,
    principal.provider_tenant_id,
    principal.status AS principal_status,
    access.community_id,
    community.name AS community_name,
    access.role_code,
    access.status AS access_status,
    access.expires_at
FROM iam.admin_principal principal
LEFT JOIN iam.admin_community_access access
    ON access.admin_principal_id = principal.admin_principal_id
   AND access.status = 'ACTIVE'
   AND access.revoked_at IS NULL
LEFT JOIN core.community community ON community.community_id = access.community_id
WHERE principal.admin_principal_id = {{admin_principal_id}};
RESET ROLE;
'@

$replacements = @{
    '{{community_id}}'       = Sql-Literal $communityId
    '{{community_name}}'     = Sql-Literal $communityName
    '{{default_locale}}'     = Sql-Literal $defaultLocale
    '{{admin_principal_id}}' = Sql-Literal $adminPrincipalId
    '{{tenant_id}}'          = Sql-Literal $tenantText
    '{{subject_hash}}'       = Sql-Literal $subjectHash
    '{{display_name}}'       = Sql-Literal $displayName
    '{{role_code}}'          = Sql-Literal $roleCode
    '{{granted_by}}'         = Sql-Literal $grantedBy
    '{{expires_at}}'         = if ($null -eq $expiresAt) { 'NULL' } else { Sql-Literal $expiresAt.ToString('o') }
    '{{assignment_sql}}'     = $assignmentSql
}

$sql = $template
foreach ($entry in $replacements.GetEnumerator()) { $sql = $sql.Replace($entry.Key, [string]$entry.Value) }
if ($sql -match '\{\{[^}]+\}\}') { throw 'An internal template value was not replaced.' }

Write-Output ''
Write-Output 'Provisioning summary:'
Write-Output "  Community: $communityId ($communityName)"
Write-Output "  Administrator: $adminPrincipalId ($displayName)"
Write-Output "  Tenant: $tenantText"
Write-Output "  Role: $roleCode"
Write-Output "  Assignment expiry: $(if ($null -eq $expiresAt) { 'none' } else { $expiresAt.ToString('o') })"
$confirmation = Read-Host 'Write the reviewed SQL file? [y/N]'
if ($confirmation -notin @('y', 'Y', 'yes', 'YES', 'Yes')) { Write-Output 'Cancelled. No file was written.'; exit 0 }

$resolvedOutput = [IO.Path]::GetFullPath($OutputPath)
[IO.File]::WriteAllText($resolvedOutput, $sql + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
Write-Output "Created $resolvedOutput"
Write-Output 'Review the SQL, execute it manually as the migration administrator, then verify GET /v1/admin/context.'
