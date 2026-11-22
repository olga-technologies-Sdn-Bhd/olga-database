[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$bodyPath = Join-Path $root '066_sci_product_v2.sql'
$body = [System.IO.File]::ReadAllText($bodyPath).Trim()

$migrationDirectory = Join-Path $root 'migrations'
$developmentDirectory = Join-Path $root 'deploy\development'
$productionDirectory = Join-Path $root 'deploy\production'
[System.IO.Directory]::CreateDirectory($developmentDirectory) | Out-Null
[System.IO.Directory]::CreateDirectory($productionDirectory) | Out-Null

function New-DeploymentContent {
    param(
        [Parameter(Mandatory)] [ValidateSet('DEVELOPMENT','PRODUCTION','ORDERED_MIGRATION')] [string] $Environment,
        [Parameter(Mandatory)] [bool] $ProductionGuard,
        [string] $ExpectedDatabaseName
    )

    $databaseGuard = if ([string]::IsNullOrWhiteSpace($ExpectedDatabaseName)) { '' } else { @"

DO `$target_database_guard`$
BEGIN
    IF current_database() <> '$ExpectedDatabaseName' THEN
        RAISE EXCEPTION 'This deployment artifact targets $ExpectedDatabaseName; connected to %.', current_database();
    END IF;
END;
`$target_database_guard`$;
"@ }

    $header = @"
/*
OLGA Connect schema v2.9 -> v3.0: approved SCI product model.
Deployment profile: $Environment

Run as the migration identity against one environment at a time. The script is
transactional, takes the shared migration lock, is rerunnable at v3.0, and
activates the product-owner-approved initial SCI configuration. Legal-gated
retention policies remain DRAFT.
*/
BEGIN;

SELECT pg_advisory_xact_lock(hashtextextended('olga_schema_migration', 0));
SELECT set_config('app.deployment_environment', '$Environment', true);
$databaseGuard

DO `$version_guard`$
DECLARE
    current_version text := obj_description('ops'::regnamespace, 'pg_namespace');
BEGIN
    IF current_version NOT IN ('OLGA.SchemaVersion=2.9', 'OLGA.SchemaVersion=3.0') THEN
        RAISE EXCEPTION 'SCI product migration requires schema version 2.9 or 3.0; found %.',
            COALESCE(current_version, '<unset>');
    END IF;
END;
`$version_guard`$;

SET ROLE olga_ddl_admin;
"@

    $productionCheck = ''

    $footer = @'

COMMENT ON SCHEMA ops IS 'OLGA.SchemaVersion=3.0';
RESET ROLE;
COMMIT;
'@

    return $header.TrimEnd() + "`r`n`r`n" + $body + $productionCheck + "`r`n" + $footer.TrimStart()
}

$development = New-DeploymentContent -Environment DEVELOPMENT -ProductionGuard $false -ExpectedDatabaseName 'olga_connect_dev'
$production = New-DeploymentContent -Environment PRODUCTION -ProductionGuard $true -ExpectedDatabaseName 'olga_connect_prod'
$orderedMigration = New-DeploymentContent -Environment ORDERED_MIGRATION -ProductionGuard $true

$developmentPath = Join-Path $developmentDirectory 'OLGA_SCI_Product_v3_0.sql'
$developmentRuntimeAlignmentPath = Join-Path $developmentDirectory 'OLGA_SCI_Runtime_Alignment_v3_0.sql'
$productionPath = Join-Path $productionDirectory 'OLGA_SCI_Product_v3_0.sql'
$orderedMigrationPath = Join-Path $migrationDirectory '008_v2_9_to_v3_0_sci_product.sql'

$utf8 = [System.Text.UTF8Encoding]::new($false)
[System.IO.File]::WriteAllText($developmentPath, $development, $utf8)
[System.IO.File]::WriteAllText($developmentRuntimeAlignmentPath, $development, $utf8)
[System.IO.File]::WriteAllText($productionPath, $production, $utf8)
[System.IO.File]::WriteAllText($orderedMigrationPath, $orderedMigration, $utf8)

Write-Output $developmentPath
Write-Output $developmentRuntimeAlignmentPath
Write-Output $productionPath
Write-Output $orderedMigrationPath
