[CmdletBinding(SupportsShouldProcess=$true)]
param(
    [Parameter(Mandatory)]
    [string]$ConfigFile,

    [switch]$AllowWarnings
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path

function Invoke-Az {
    param(
        [Parameter(Mandatory)]
        [string[]]$Arguments,

        [switch]$Json
    )

    # Keep stderr separate from stdout. Azure CLI warnings on stderr must never be
    # passed to ConvertFrom-Json.
    $ErrorFile = Join-Path ([IO.Path]::GetTempPath()) ("az-stderr-" + [guid]::NewGuid().ToString() + '.txt')

    try {
        $Output = & az @Arguments 2>$ErrorFile
        $ExitCode = $LASTEXITCODE

        # Out-String normally returns a string, but normalize through [string] so a
        # command with no stdout is always safe to Trim().
        $OutputText = [string]($Output | Out-String)
        $OutputText = $OutputText.Trim()
        $ErrorText = ''

        if (Test-Path -LiteralPath $ErrorFile) {
            # Get-Content -Raw returns $null for a zero-byte stderr file. Do not call
            # .Trim() until the value has been normalized to a string.
            $RawError = Get-Content -LiteralPath $ErrorFile -Raw -ErrorAction SilentlyContinue
            if ($null -ne $RawError) {
                $ErrorText = [string]$RawError
                $ErrorText = $ErrorText.Trim()
            }
        }

        if ($ExitCode -ne 0) {
            $Messages = @($ErrorText,$OutputText) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
            throw ($Messages -join [Environment]::NewLine)
        }

        if (-not $Json) {
            if (-not [string]::IsNullOrWhiteSpace($ErrorText)) {
                Write-Verbose $ErrorText
            }
            return $OutputText
        }

        if ([string]::IsNullOrWhiteSpace($OutputText)) {
            return $null
        }

        try {
            return ($OutputText | ConvertFrom-Json)
        }
        catch {
            throw (
                "Azure CLI returned invalid JSON.`n" +
                "Command: az $($Arguments -join ' ')`n" +
                "STDOUT:`n$OutputText`n" +
                "STDERR:`n$ErrorText`n" +
                "JSON error: $($_.Exception.Message)"
            )
        }
    }
    finally {
        Remove-Item -LiteralPath $ErrorFile -Force -ErrorAction SilentlyContinue
    }
}

function Get-CliArray {
    param($Value)

    if ($null -eq $Value) {
        return @()
    }

    if ($Value.PSObject.Properties['value']) {
        return @($Value.value)
    }

    return @($Value)
}

function Require-File {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Required file missing: $Path"
    }
}

$ConfigPath = (Resolve-Path -LiteralPath $ConfigFile).Path
$Config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

$Prefix = ($Config.customerPrefix -replace '[^A-Za-z0-9_-]','')
if ([string]::IsNullOrWhiteSpace($Prefix) -or $Prefix -ne $Config.customerPrefix) {
    throw 'Invalid customerPrefix.'
}

$LogicAppName = "$Prefix-la-azurebackup-dailyreport"
$DiagnosticSettingName = "$Prefix-rsv-backup-report-diag"
$ExchangeScopeName = "$Prefix-AzureBackup-Mailbox-Only"
$ExchangeRoleName = "$Prefix-AzureBackup-Mail.Send"

$MainBicep = Join-Path $Root 'main.bicep'
$KqlTemplate = Join-Path $Root 'kql.template.txt'
$WorkflowTemplate = Join-Path $Root 'workflow.template.json'
$EmailTemplate = Join-Path $Root 'templates\email-template.html'
$Preflight = Join-Path $Root 'Invoke-Preflight.ps1'

foreach ($File in @($MainBicep,$KqlTemplate,$WorkflowTemplate,$EmailTemplate,$Preflight)) {
    Require-File -Path $File
}

Write-Host '0/8 Running preflight...' -ForegroundColor Cyan
& $Preflight -ConfigFile $ConfigPath
$PreflightExitCode = $LASTEXITCODE

if ($PreflightExitCode -eq 2) {
    throw 'Preflight FAIL. Deployment stopped.'
}

if ($PreflightExitCode -eq 1 -and -not $AllowWarnings) {
    throw 'Preflight WARNING. Review warnings, then rerun with -AllowWarnings.'
}

if ($PreflightExitCode -eq 1) {
    Write-Warning 'Preflight completed with approved warnings.'
}

Invoke-Az -Arguments @('account','set','--subscription',$Config.subscriptionId) | Out-Null

Write-Host 'Checking Azure Resource Manager authentication...' -ForegroundColor Cyan
try {
    Invoke-Az -Arguments @(
        'account','get-access-token',
        '--resource','https://management.azure.com/',
        '--output','none'
    ) | Out-Null
}
catch {
    throw (
        "Azure ARM authentication failed. Run: az logout; " +
        "az login --tenant $($Config.tenantId) --scope https://management.core.windows.net//.default"
    )
}

Write-Host '1/8 Deploying Logic App and system-assigned identity...' -ForegroundColor Cyan
Invoke-Az -Arguments @(
    'deployment','group','create',
    '--resource-group',$Config.logicAppResourceGroup,
    '--template-file',$MainBicep,
    '--parameters',"logicAppName=$LogicAppName","location=$($Config.location)",
    '--output','none'
) | Out-Null

$WorkflowResource = Invoke-Az -Arguments @(
    'resource','show',
    '--resource-group',$Config.logicAppResourceGroup,
    '--resource-type','Microsoft.Logic/workflows',
    '--name',$LogicAppName,
    '--output','json'
) -Json

$PrincipalId = $WorkflowResource.identity.principalId
if (-not $PrincipalId) {
    throw 'Logic App Managed Identity principalId was not returned.'
}

$Workspace = Invoke-Az -Arguments @(
    'monitor','log-analytics','workspace','show',
    '--resource-group',$Config.logAnalyticsResourceGroup,
    '--workspace-name',$Config.logAnalyticsWorkspaceName,
    '--output','json'
) -Json

$Vault = Invoke-Az -Arguments @(
    'resource','show',
    '--resource-group',$Config.recoveryServicesVaultResourceGroup,
    '--resource-type','Microsoft.RecoveryServices/vaults',
    '--name',$Config.recoveryServicesVaultName,
    '--output','json'
) -Json

Write-Host '2/8 Granting Log Analytics Reader...' -ForegroundColor Cyan
$Assignments = Invoke-Az -Arguments @(
    'role','assignment','list',
    '--assignee-object-id',$PrincipalId,
    '--scope',$Workspace.id,
    '--role','Log Analytics Reader',
    '--output','json'
) -Json

if (@($Assignments).Count -eq 0) {
    Invoke-Az -Arguments @(
        'role','assignment','create',
        '--assignee-object-id',$PrincipalId,
        '--assignee-principal-type','ServicePrincipal',
        '--role','Log Analytics Reader',
        '--scope',$Workspace.id,
        '--output','none'
    ) | Out-Null
}

Write-Host '3/8 Configuring Recovery Services Vault diagnostics...' -ForegroundColor Cyan
$Settings = Get-CliArray (Invoke-Az -Arguments @(
    'monitor','diagnostic-settings','list',
    '--resource',$Vault.id,
    '--output','json'
) -Json)

$NormalizedWorkspaceId = $Workspace.id.TrimEnd('/').ToLowerInvariant()
$CompatibleSetting = $null
$SameWorkspaceSettingMissingCategories = $null

foreach ($Candidate in $Settings) {
    $CandidateWorkspaceId = ''

    if ($Candidate.PSObject.Properties['workspaceId'] -and $Candidate.workspaceId) {
        $CandidateWorkspaceId = ([string]$Candidate.workspaceId).TrimEnd('/').ToLowerInvariant()
    }

    if ($CandidateWorkspaceId -ne $NormalizedWorkspaceId) {
        continue
    }

    $EnabledCategories = @(
        $Candidate.logs |
        Where-Object { $_.enabled -eq $true } |
        ForEach-Object { $_.category }
    )

    $HasJobCategory = @(
        $EnabledCategories | Where-Object { $_ -eq 'AddonAzureBackupJobs' }
    ).Count -gt 0

    $HasInventoryCategory = @(
        $EnabledCategories | Where-Object { $_ -eq 'AddonAzureBackupProtectedInstance' }
    ).Count -gt 0

    if ($HasJobCategory -and $HasInventoryCategory) {
        $CompatibleSetting = $Candidate
        break
    }

    if ($HasJobCategory -or $HasInventoryCategory) {
        $SameWorkspaceSettingMissingCategories = $Candidate
    }
}

if ($CompatibleSetting) {
    Write-Host (
        "Reusing existing diagnostic setting '{0}'. Both required categories already target workspace '{1}'." -f
        $CompatibleSetting.name,
        $Workspace.name
    ) -ForegroundColor Green
}
elseif ($SameWorkspaceSettingMissingCategories) {
    $ExistingEnabledCategories = @(
        $SameWorkspaceSettingMissingCategories.logs |
        Where-Object { $_.enabled -eq $true } |
        ForEach-Object { $_.category }
    )

    throw (
        "Existing diagnostic setting '$($SameWorkspaceSettingMissingCategories.name)' already uses workspace " +
        "'$($Workspace.name)', but does not enable both AddonAzureBackupJobs and " +
        "AddonAzureBackupProtectedInstance. Update the existing setting manually and rerun. " +
        "Enabled categories: $($ExistingEnabledCategories -join ', ')"
    )
}
else {
    $Categories = Get-CliArray (Invoke-Az -Arguments @(
        'monitor','diagnostic-settings','categories','list',
        '--resource',$Vault.id,
        '--output','json'
    ) -Json)

    $JobCategory = $Categories |
        Where-Object { $_.name -eq 'AddonAzureBackupJobs' } |
        Select-Object -First 1

    $InventoryCategory = $Categories |
        Where-Object { $_.name -eq 'AddonAzureBackupProtectedInstance' } |
        Select-Object -First 1

    if (-not $JobCategory -or -not $InventoryCategory) {
        throw 'Required Azure Backup diagnostic categories were not found.'
    }

    $LogsJson = @(
        @{ category=$JobCategory.name; enabled=$true },
        @{ category=$InventoryCategory.name; enabled=$true }
    ) | ConvertTo-Json -Compress

    Invoke-Az -Arguments @(
        'monitor','diagnostic-settings','create',
        '--name',$DiagnosticSettingName,
        '--resource',$Vault.id,
        '--workspace',$Workspace.id,
        '--export-to-resource-specific','true',
        '--logs',$LogsJson,
        '--output','none'
    ) | Out-Null

    Write-Host "Created diagnostic setting '$DiagnosticSettingName'." -ForegroundColor Green
}

Write-Host '4/8 Configuring Exchange Online Application RBAC...' -ForegroundColor Cyan
Import-Module ExchangeOnlineManagement -ErrorAction Stop
Connect-ExchangeOnline -ShowBanner:$false

try {
    $ManagedIdentityAppId = (
        Invoke-Az -Arguments @(
            'ad','sp','show',
            '--id',$PrincipalId,
            '--query','appId',
            '--output','tsv'
        )
    ).Trim()

    $ExchangeServicePrincipal = Get-ServicePrincipal |
        Where-Object { $_.ObjectId -eq $PrincipalId }

    if (-not $ExchangeServicePrincipal) {
        New-ServicePrincipal `
            -AppId $ManagedIdentityAppId `
            -ObjectId $PrincipalId `
            -DisplayName $LogicAppName |
            Out-Null
    }

    $Scope = Get-ManagementScope -Identity $ExchangeScopeName -ErrorAction SilentlyContinue

    if (-not $Scope) {
        $Scope = New-ManagementScope `
            -Name $ExchangeScopeName `
            -RecipientRestrictionFilter "PrimarySmtpAddress -eq '$($Config.senderAddress)'"
    }

    $ScopeMembers = @(Get-Recipient -RecipientPreviewFilter $Scope.RecipientFilter)

    if (
        $ScopeMembers.Count -ne 1 -or
        $ScopeMembers[0].PrimarySmtpAddress.ToString() -ne $Config.senderAddress
    ) {
        throw 'Exchange scope does not resolve to exactly the sender mailbox.'
    }

    $RoleAssignment = Get-ManagementRoleAssignment `
        -Identity $ExchangeRoleName `
        -ErrorAction SilentlyContinue

    if (-not $RoleAssignment) {
        New-ManagementRoleAssignment `
            -Name $ExchangeRoleName `
            -Role 'Application Mail.Send' `
            -App $PrincipalId `
            -CustomResourceScope $ExchangeScopeName |
            Out-Null
    }

    $PositiveInScope = $null
    $NegativeInScope = $null
    $ValidationAttempts = 6

    for ($Attempt = 1; $Attempt -le $ValidationAttempts; $Attempt++) {
        $Positive = Test-ServicePrincipalAuthorization `
            -Identity $PrincipalId `
            -Resource $Config.senderAddress |
            Where-Object { $_.RoleName -eq 'Application Mail.Send' } |
            Select-Object -First 1

        $Negative = Test-ServicePrincipalAuthorization `
            -Identity $PrincipalId `
            -Resource $Config.negativeScopeTestMailbox |
            Where-Object { $_.RoleName -eq 'Application Mail.Send' } |
            Select-Object -First 1

        if ($null -ne $Positive -and $null -ne $Positive.InScope) {
            $PositiveInScope = [System.Convert]::ToBoolean($Positive.InScope.ToString())
        }
        else {
            $PositiveInScope = $null
        }

        if ($null -ne $Negative -and $null -ne $Negative.InScope) {
            $NegativeInScope = [System.Convert]::ToBoolean($Negative.InScope.ToString())
        }
        else {
            $NegativeInScope = $null
        }

        $PositiveDisplay = if ($null -eq $PositiveInScope) { 'NoResult' } else { $PositiveInScope }
        $NegativeDisplay = if ($null -eq $NegativeInScope) { 'NoResult' } else { $NegativeInScope }

        Write-Host (
            'Exchange RBAC validation attempt {0}/{1}: sender={2}; negative={3}' -f
            $Attempt,
            $ValidationAttempts,
            $PositiveDisplay,
            $NegativeDisplay
        )

        if ($PositiveInScope -eq $true -and $NegativeInScope -eq $false) {
            break
        }

        if ($Attempt -lt $ValidationAttempts) {
            Write-Host 'Waiting 10 seconds for Exchange RBAC propagation...'
            Start-Sleep -Seconds 10
        }
    }

    if ($PositiveInScope -ne $true) {
        throw "Exchange RBAC validation failed: sender mailbox '$($Config.senderAddress)' is not in scope."
    }

    if ($NegativeInScope -ne $false) {
        throw "Exchange RBAC validation failed: negative test mailbox '$($Config.negativeScopeTestMailbox)' is unexpectedly in scope."
    }

    Write-Host 'Exchange Application RBAC validation passed.' -ForegroundColor Green
}
finally {
    Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue
}

Write-Host '5/8 Building complete workflow...' -ForegroundColor Cyan

$ReportPeriodHours = if ($Config.PSObject.Properties['reportPeriodHours']) {
    [int]$Config.reportPeriodHours
}
else {
    24
}

$InventoryLookbackDays = if ($Config.PSObject.Properties['inventoryLookbackDays']) {
    [int]$Config.inventoryLookbackDays
}
else {
    14
}

$ReportHour = if ($Config.PSObject.Properties['reportHour']) {
    [int]$Config.reportHour
}
else {
    7
}

$ReportMinute = if ($Config.PSObject.Properties['reportMinute']) {
    [int]$Config.reportMinute
}
else {
    30
}

$TimeZone = if ($Config.PSObject.Properties['timeZone']) {
    [string]$Config.timeZone
}
else {
    'W. Europe Standard Time'
}

$ExcludedStates = if ($Config.PSObject.Properties['inventoryStatesToExclude']) {
    @($Config.inventoryStatesToExclude)
}
else {
    @('Deleted','ProtectionStopped','StoppedProtectionWithRetainData')
}

$ExcludedStatesKql = (
    $ExcludedStates |
    ForEach-Object { '"' + ($_ -replace '"','\\"') + '"' }
) -join ','

$Kql = (Get-Content -LiteralPath $KqlTemplate -Raw).
    Replace('__REPORT_HOURS__',[string]$ReportPeriodHours).
    Replace('__INVENTORY_DAYS__',[string]$InventoryLookbackDays).
    Replace('__EXCLUDED_STATES__',$ExcludedStatesKql)

if ($Kql -match '__[A-Z_]+__') {
    throw 'One or more KQL template tokens were not replaced.'
}

$EmailHtml = Get-Content -LiteralPath $EmailTemplate -Raw
$EmailExpression = $EmailHtml.Replace("'","''")
$EmailExpression = $EmailExpression.Replace('{{OVERALLSTATUS}}',"',string(outputs('OverallStatus')),'")
$EmailExpression = $EmailExpression.Replace('{{OKCOUNT}}',"',string(variables('OkCount')),'")
$EmailExpression = $EmailExpression.Replace('{{WARNINGCOUNT}}',"',string(variables('WarningCount')),'")
$EmailExpression = $EmailExpression.Replace('{{FAILEDCOUNT}}',"',string(variables('FailedCount')),'")
$EmailExpression = $EmailExpression.Replace('{{TOTALCOUNT}}',"',string(variables('TotalCount')),'")
$EmailExpression = $EmailExpression.Replace('{{VMROWS}}',"',variables('VMHtmlRows'),'")
$EmailExpression = $EmailExpression.Replace('{{SQLROWS}}',"',variables('SQLHtmlRows'),'")
$EmailExpression = "@concat('$EmailExpression')"

$Definition = Get-Content -LiteralPath $WorkflowTemplate -Raw |
    ConvertFrom-Json -AsHashtable

$Definition.triggers.Recurrence.recurrence.timeZone = $TimeZone
$Definition.triggers.Recurrence.recurrence.schedule.hours = @($ReportHour)
$Definition.triggers.Recurrence.recurrence.schedule.minutes = @($ReportMinute)
$Definition.actions.Query_Backup_Data.inputs.uri = "https://api.loganalytics.io/v1/workspaces/$($Workspace.customerId)/query"
$Definition.actions.Query_Backup_Data.inputs.body.query = $Kql
$Definition.actions.EmailBody.inputs = $EmailExpression
$Definition.actions.Send_Graph_Mail.inputs.uri = "https://graph.microsoft.com/v1.0/users/$($Config.senderAddress)/sendMail"
$Definition.actions.Send_Graph_Mail.inputs.body.message.toRecipients[0].emailAddress.address = $Config.recipientAddress

$Payload = @{
    location = $Config.location
    identity = @{ type='SystemAssigned' }
    properties = @{
        state = 'Enabled'
        definition = $Definition
    }
}

$TempFile = Join-Path ([IO.Path]::GetTempPath()) ("logicapp-" + [guid]::NewGuid().ToString() + '.json')

try {
    [IO.File]::WriteAllText(
        $TempFile,
        ($Payload | ConvertTo-Json -Depth 100 -Compress),
        [Text.UTF8Encoding]::new($false)
    )

    Write-Host '6/8 Deploying complete Logic App workflow...' -ForegroundColor Cyan

    $Uri = (
        "https://management.azure.com/subscriptions/$($Config.subscriptionId)/" +
        "resourceGroups/$($Config.logicAppResourceGroup)/providers/" +
        "Microsoft.Logic/workflows/$LogicAppName`?api-version=2019-05-01"
    )

    Invoke-Az -Arguments @(
        'rest',
        '--method','put',
        '--uri',$Uri,
        '--body',"@$TempFile",
        '--output','none'
    ) | Out-Null
}
finally {
    Remove-Item -LiteralPath $TempFile -Force -ErrorAction SilentlyContinue
}

Write-Host '7/8 Validating deployment...' -ForegroundColor Cyan

$FinalWorkflow = Invoke-Az -Arguments @(
    'resource','show',
    '--resource-group',$Config.logicAppResourceGroup,
    '--resource-type','Microsoft.Logic/workflows',
    '--name',$LogicAppName,
    '--output','json'
) -Json

if ($FinalWorkflow.properties.state -ne 'Enabled') {
    throw 'Logic App is not enabled after deployment.'
}

if (-not $FinalWorkflow.identity.principalId) {
    throw 'Logic App Managed Identity is missing after deployment.'
}

$ActionNames = @($FinalWorkflow.properties.definition.actions.PSObject.Properties.Name)
$RequiredActions = @(
    'Query_Backup_Data',
    'Backup_Objects',
    'Initialize_VMHtmlRows',
    'Initialize_SQLHtmlRows',
    'Initialize_FailedCount',
    'Initialize_WarningCount',
    'Initialize_OkCount',
    'Initialize_TotalCount',
    'For_each',
    'OverallStatus',
    'EmailBody',
    'Send_Graph_Mail'
)

$MissingActions = @($RequiredActions | Where-Object { $_ -notin $ActionNames })
if ($MissingActions.Count -gt 0) {
    throw "Workflow validation failed. Missing actions: $($MissingActions -join ', ')"
}

Write-Host 'Deployment validation passed.' -ForegroundColor Green
Write-Host '8/8 COMPLETE' -ForegroundColor Green
Write-Host "Logic App : $LogicAppName"
Write-Host "Sender    : $($Config.senderAddress)"
Write-Host "Recipient : $($Config.recipientAddress)"
Write-Host ('Schedule  : {0:D2}:{1:D2} {2}' -f $ReportHour,$ReportMinute,$TimeZone)
Write-Warning 'Run one manual Logic App test and verify Send_Graph_Mail HTTP 202 plus Exchange Message Trace Delivered.'
