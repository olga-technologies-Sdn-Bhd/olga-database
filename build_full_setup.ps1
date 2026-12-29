[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$output = Join-Path $root 'OLGA_Connect_PostgreSQL_Full_Setup.sql'
$sections = @(
    @{ Label = 'SCHEMAS AND SEQUENCES'; File = '001_schemas_sequences.sql' },
    @{ Label = 'TABLES'; File = '010_tables.sql' },
    @{ Label = 'AUDIT ATTRIBUTION AND TEMPORAL HISTORY'; File = '015_audit_history.sql' },
    @{ Label = 'CONSTRAINTS AND INDEXES'; File = '020_constraints_indexes.sql' },
    @{ Label = 'CROSS-ROW INVARIANTS'; File = '025_invariants.sql' },
    @{ Label = 'CONTROLLED VIEWS'; File = '030_views.sql' },
    @{ Label = 'CONTROLLED FUNCTIONS'; File = '040_procedures.sql' },
    @{ Label = 'REFERENCE DATA'; File = '050_seed.sql' },
    @{ Label = 'INDUSTRY QUESTIONNAIRE REFERENCE DATA'; File = '055_industry_questionnaire_seed.sql' },
    @{ Label = 'ADMIN BOOTSTRAP (OPT-IN)'; File = '057_admin_bootstrap.sql' },
    @{ Label = 'DATABASE ROLES AND GRANTS'; File = '060_security.sql' },
    @{ Label = 'SOCIAL CAPITAL INDEX'; File = '065_social_capital_index.sql' },
    @{ Label = 'SCI PRODUCT V2'; File = '066_sci_product_v2.sql' },
    @{ Label = 'COMMUNITY-SCOPED ADMINISTRATION'; File = '067_admin_community.sql' },
    @{ Label = 'SCI PROJECTION VERSION'; File = '068_sci_projection_version.sql' },
    @{ Label = 'PUSH NOTIFICATION POLICIES'; File = '069_push_notification_policies.sql' },
    @{ Label = 'VENUE DETAILS'; File = 'migrations/016_venue_details.sql'; BodyOnly = $true },
    @{ Label = 'MEETING INTERACTIONS'; File = 'migrations/017_meeting_interactions.sql'; BodyOnly = $true },
    @{ Label = 'REPEAT COMMITS'; File = 'migrations/018_repeat_commits.sql'; BodyOnly = $true },
    @{ Label = 'SCI WAITLIST NOTIFICATIONS'; File = 'migrations/019_waitlist_notifications.sql'; BodyOnly = $true },
    @{ Label = 'MEMBER UNDERSTANDING'; File = 'migrations/020_member_understanding.sql'; BodyOnly = $true },
    @{ Label = 'VENUE AVAILABILITY'; File = 'migrations/021_venue_availability.sql'; BodyOnly = $true },
    @{ Label = 'CHAT PUSH DELIVERY'; File = 'migrations/022_chat_push_delivery.sql'; BodyOnly = $true },
    @{ Label = 'RESUMABLE PRIVACY DELETION'; File = 'migrations/023_resumable_privacy_deletion.sql'; BodyOnly = $true },
    @{ Label = 'MEMBER SESSIONS'; File = 'migrations/024_member_sessions.sql'; BodyOnly = $true },
    @{ Label = 'ENTRA ACCOUNT DELETION'; File = 'migrations/025_entra_account_deletion.sql'; BodyOnly = $true },
    @{ Label = 'SCI ATOMIC PUBLICATION'; File = 'migrations/027_sci_atomic_publication.sql'; BodyOnly = $true },
    @{ Label = 'GO LIVE'; File = 'migrations/028_go_live.sql'; BodyOnly = $true },
    @{ Label = 'LIVE RELIABILITY'; File = 'migrations/029_live_reliability.sql'; BodyOnly = $true },
    @{ Label = 'SCI AND NEARBY RELIABILITY'; File = 'migrations/030_sci_nearby_reliability.sql'; BodyOnly = $true },
    @{ Label = 'PRIMARY INTENT'; File = 'migrations/031_primary_intent.sql'; BodyOnly = $true },
    @{ Label = 'AUTH CONFIRMATION'; File = 'migrations/032_auth_confirmation.sql'; BodyOnly = $true },
    @{ Label = 'GO LIVE MEETING PROMPTS'; File = 'migrations/033_go_live_meeting_prompts.sql'; BodyOnly = $true },
    @{ Label = 'INTENT REMINDERS AFTER SUBMISSION'; File = 'migrations/034_intent_reminders_after_submission.sql'; BodyOnly = $true },
    @{ Label = 'CONTACT DISCOVERY'; File = 'migrations/035_contact_discovery.sql'; BodyOnly = $true },
    @{ Label = 'CONNECTION SOURCE AND REMINDERS'; File = 'migrations/036_connection_source_and_reminders.sql'; BodyOnly = $true },
    @{ Label = 'VERIFICATION'; File = '090_verify.sql' }
)
$parts = [System.Collections.Generic.List[string]]::new()
$parts.Add(@'
/*
OLGA Connect Release 1 - PostgreSQL full database setup
Architecture baseline: Database Architecture and Table-Level Design v2.3 + auditability hardening v2.4
Implementation baseline: MVP Architecture Implementation Guide v1.0
Current schema: OLGA.SchemaVersion=3.1
Target: a new, empty PostgreSQL 17 database

This transactional script never drops product tables. Provisional QA notification-policy
seeding remains fail-closed until product and security approve it.
*/
'@)
foreach ($section in $sections) {
    $parts.Add("`r`n-- ======================== $($section.Label) ========================`r`n")
    $text = [System.IO.File]::ReadAllText((Join-Path $root $section.File))
    if ($section['BodyOnly']) {
        $body = [regex]::Match($text, '(?ms)^-- BEGIN FULL SETUP BODY\r?\n(?<sql>.*?)^-- END FULL SETUP BODY\r?$')
        if (!$body.Success) { throw "Missing full setup body in $($section.File)" }
        $text = $body.Groups['sql'].Value
    }
    $parts.Add($text.TrimEnd() + "`r`n")
}
[System.IO.File]::WriteAllText($output, ($parts -join ''), [System.Text.UTF8Encoding]::new($false))
Write-Output $output
