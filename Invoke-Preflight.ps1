[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$ConfigFile,
    [string]$ReportPath = '.\Preflight-Report.json',
    [switch]$SkipExchange,
    [switch]$SkipDataChecks
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:PassCount = 0
$script:WarningCount = 0
$script:FailCount = 0
$script:Results = [System.Collections.Generic.List[object]]::new()

function Add-Check {
    param(
        [Parameter(Mandatory)][ValidateSet('PASS','WARNING','FAIL')][string]$Status,
        [Parameter(Mandatory)][string]$Category,
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][string]$Message,
        [string]$Remediation = ''
    )
    $color = 'White'
    switch ($Status) {
        'PASS'    { $script:PassCount++; $color = 'Green' }
        'WARNING' { $script:WarningCount++; $color = 'Yellow' }
        'FAIL'    { $script:FailCount++; $color = 'Red' }
    }
    $script:Results.Add([pscustomobject]@{
        Timestamp   = (Get-Date).ToString('s')
        Status      = $Status
        Category    = $Category
        Check       = $Check
        Message     = $Message
        Remediation = $Remediation
    })
    Write-Host ('[{0,-7}] [{1}] {2}: {3}' -f $Status,$Category,$Check,$Message) -ForegroundColor $color
    if ($Remediation) { Write-Host ('           Remediation: {0}' -f $Remediation) -ForegroundColor DarkGray }
}

function Write-Info { param([string]$Message) Write-Host ('[INFO   ] {0}' -f $Message) -ForegroundColor Cyan }

function Get-ArrayFromCliResult {
    param($Result)
    if ($null -eq $Result) { return @() }
    $valueProperty = $Result.PSObject.Properties['value']
    if ($null -ne $valueProperty) { return @($valueProperty.Value) }
    return @($Result)
}

function Get-ConfigProperty {
    param([object]$Config,[string]$Name,[object]$DefaultValue=$null)
    $p = $Config.PSObject.Properties[$Name]
    if ($null -eq $p) { return $DefaultValue }
    return $p.Value
}

Write-Host ''
Write-Host 'Azure Backup Daily Report - Customer Preflight v2.1.0' -ForegroundColor Cyan
Write-Host ''

$config = $null
try {
    if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "Configuration file not found: $ConfigFile" }
    $config = Get-Content -LiteralPath $ConfigFile -Raw | ConvertFrom-Json
    Add-Check PASS LOCAL 'Config file' "Loaded $ConfigFile"
}
catch {
    Add-Check FAIL LOCAL 'Config file' $_.Exception.Message 'Check the file path and JSON syntax.'
}

if ($config) {
    $required = @(
        'customerPrefix','tenantId','subscriptionId','location','logicAppResourceGroup',
        'logAnalyticsResourceGroup','logAnalyticsWorkspaceName',
        'recoveryServicesVaultResourceGroup','recoveryServicesVaultName',
        'senderAddress','recipientAddress','negativeScopeTestMailbox'
    )
    foreach ($name in $required) {
        $value = Get-ConfigProperty $config $name
        if ($null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value))) {
            Add-Check FAIL CONFIG $name 'Required value is missing.' "Set '$name' in customer.config.json."
        }
        else { Add-Check PASS CONFIG $name 'Value is present.' }
    }

    $reportPeriodHours = [int](Get-ConfigProperty $config 'reportPeriodHours' 24)
    $reportHour = [int](Get-ConfigProperty $config 'reportHour' 7)
    $reportMinute = [int](Get-ConfigProperty $config 'reportMinute' 30)
    $timeZone = [string](Get-ConfigProperty $config 'timeZone' 'W. Europe Standard Time')
    $inventoryLookbackDays = [int](Get-ConfigProperty $config 'inventoryLookbackDays' 14)
    $inventoryStatesToExclude = @(Get-ConfigProperty $config 'inventoryStatesToExclude' @('Deleted','ProtectionStopped','StoppedProtectionWithRetainData'))

    $diagnosticSettingName = $null
    $prefix = ($config.customerPrefix -replace '[^A-Za-z0-9_-]','')
    if ([string]::IsNullOrWhiteSpace($prefix) -or $prefix -ne $config.customerPrefix) {
        Add-Check FAIL CONFIG customerPrefix 'Prefix contains unsupported characters.' 'Use letters, digits, hyphen, or underscore only.'
    }
    else {
        $logicAppName = "$prefix-la-azurebackup-dailyreport"
        $diagnosticSettingName = "$prefix-rsv-backup-report-diag"
        $exchangeScopeName = "$prefix-AzureBackup-Mailbox-Only"
        $exchangeRoleName = "$prefix-AzureBackup-Mail.Send"
        Add-Check PASS CONFIG 'Generated names' "LogicApp=$logicAppName; DiagnosticSetting=$diagnosticSettingName; ExchangeScope=$exchangeScopeName; ExchangeRole=$exchangeRoleName"
    }

    if ($config.senderAddress -eq $config.negativeScopeTestMailbox) {
        Add-Check FAIL CONFIG 'Negative mailbox' 'negativeScopeTestMailbox equals senderAddress.' 'Use another internal mailbox.'
    }
    else { Add-Check PASS CONFIG 'Negative mailbox' 'Differs from sender.' }

    Add-Check PASS CONFIG 'Schedule' ('{0:D2}:{1:D2} - {2}' -f $reportHour,$reportMinute,$timeZone)
    Add-Check PASS CONFIG 'Report period' "$reportPeriodHours hours"
    Add-Check PASS CONFIG 'Inventory lookback' "$inventoryLookbackDays days"
}

if ($PSVersionTable.PSVersion.Major -ge 7) { Add-Check PASS TOOLS PowerShell "PowerShell $($PSVersionTable.PSVersion)" }
else { Add-Check WARNING TOOLS PowerShell "PowerShell $($PSVersionTable.PSVersion)" 'PowerShell 7.x is recommended.' }

if (Get-Command az -ErrorAction SilentlyContinue) {
    try {
        $azVersion = (az version -o json | ConvertFrom-Json).'azure-cli'
        if ($LASTEXITCODE -ne 0) { throw 'az version failed.' }
        Add-Check PASS TOOLS 'Azure CLI' "Azure CLI $azVersion"
    }
    catch { Add-Check FAIL TOOLS 'Azure CLI' $_.Exception.Message }
}
else { Add-Check FAIL TOOLS 'Azure CLI' 'az command not found.' 'Install Microsoft Azure CLI.' }

try {
    $bicepVersion = (az bicep version | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw 'Bicep unavailable.' }
    Add-Check PASS TOOLS Bicep $bicepVersion
}
catch { Add-Check FAIL TOOLS Bicep $_.Exception.Message 'Run: az bicep install' }

Write-Info 'Checking Azure CLI log-analytics extension...'
try {
    $extension = az extension show --name log-analytics -o json 2>$null | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0 -or -not $extension) { throw 'log-analytics extension is missing.' }
    Add-Check PASS TOOLS 'log-analytics extension' "Version $($extension.version)"
}
catch { Add-Check FAIL TOOLS 'log-analytics extension' $_.Exception.Message 'Run: az extension add --name log-analytics' }

$exchangeModule = Get-Module ExchangeOnlineManagement -ListAvailable | Sort-Object Version -Descending | Select-Object -First 1
if ($exchangeModule) { Add-Check PASS TOOLS ExchangeOnlineManagement "Version $($exchangeModule.Version)" }
elseif ($SkipExchange) { Add-Check WARNING TOOLS ExchangeOnlineManagement 'Module missing, but Exchange checks were skipped.' }
else { Add-Check FAIL TOOLS ExchangeOnlineManagement 'Module is not installed.' 'Install-Module ExchangeOnlineManagement -Scope CurrentUser' }

$workspace = $null
$vault = $null

if ($config -and (Get-Command az -ErrorAction SilentlyContinue)) {
    Write-Info 'Checking Azure login and subscription...'
    try {
        $account = az account show -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw 'Azure CLI is not logged in.' }
        Add-Check PASS AZURE 'Azure login' "Signed in as $($account.user.name)"

        if ($account.tenantId -eq $config.tenantId) { Add-Check PASS AZURE Tenant $account.tenantId }
        else { Add-Check FAIL AZURE Tenant "Current tenant=$($account.tenantId); configured tenant=$($config.tenantId)." "Run: az login --tenant $($config.tenantId)" }

        az account set --subscription $config.subscriptionId
        if ($LASTEXITCODE -ne 0) { throw 'Unable to select subscription.' }
        $account = az account show -o json | ConvertFrom-Json
        if ($account.id -eq $config.subscriptionId) { Add-Check PASS AZURE 'Subscription context' "$($account.name) [$($account.id)]" }
        else { Add-Check FAIL AZURE 'Subscription context' 'Wrong subscription selected.' }
    }
    catch { Add-Check FAIL AZURE 'Azure login/subscription' $_.Exception.Message "Run az login --tenant $($config.tenantId)." }

    Write-Info 'Checking Azure resources...'
    try {
        $rg = az group show -n $config.logicAppResourceGroup -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw 'Resource group not found.' }
        Add-Check PASS AZURE 'Logic App resource group' "$($rg.name), $($rg.location)"
    }
    catch { Add-Check FAIL AZURE 'Logic App resource group' $_.Exception.Message }

    try {
        $workspace = az monitor log-analytics workspace show -g $config.logAnalyticsResourceGroup --workspace-name $config.logAnalyticsWorkspaceName -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw 'Workspace not found.' }
        Add-Check PASS AZURE 'Log Analytics workspace' "$($workspace.name), customerId $($workspace.customerId)"
    }
    catch { Add-Check FAIL AZURE 'Log Analytics workspace' $_.Exception.Message }

    try {
        $vault = az resource show -g $config.recoveryServicesVaultResourceGroup --resource-type Microsoft.RecoveryServices/vaults -n $config.recoveryServicesVaultName -o json | ConvertFrom-Json
        if ($LASTEXITCODE -ne 0) { throw 'Recovery Services Vault not found.' }
        Add-Check PASS AZURE 'Recovery Services Vault' "$($vault.name), $($vault.location)"
    }
    catch { Add-Check FAIL AZURE 'Recovery Services Vault' $_.Exception.Message }

    if ($vault) {
        Write-Info 'Checking diagnostic categories and settings...'
        try {
            $raw = az monitor diagnostic-settings categories list --resource $vault.id -o json | ConvertFrom-Json
            $categories = Get-ArrayFromCliResult $raw
            $names = @($categories | ForEach-Object { $_.name })
            $jobCategory = $names | Where-Object { $_ -match 'AddonAzureBackupJob' } | Select-Object -First 1
            $inventoryCategory = $names | Where-Object { $_ -match 'AddonAzureBackupProtectedInstance' } | Select-Object -First 1
            if ($jobCategory) { Add-Check PASS AZURE 'Job diagnostic category' $jobCategory } else { Add-Check FAIL AZURE 'Job diagnostic category' 'Required category not found.' }
            if ($inventoryCategory) { Add-Check PASS AZURE 'Inventory diagnostic category' $inventoryCategory } else { Add-Check FAIL AZURE 'Inventory diagnostic category' 'Required category not found.' }
        }
        catch { Add-Check FAIL AZURE 'Diagnostic categories' $_.Exception.Message }

        try {
            if (-not $workspace -or -not ($workspace.PSObject.Properties['id'] -and $workspace.id)) {
                Add-Check WARNING AZURE 'Diagnostic setting' 'Log Analytics workspace is unavailable, so existing settings cannot be compared with deployment.' 'Correct the workspace and rerun preflight.'
            }
            else {
                $raw = az monitor diagnostic-settings list --resource $vault.id -o json | ConvertFrom-Json
                if ($LASTEXITCODE -ne 0) { throw 'Unable to list diagnostic settings.' }
                $settings = Get-ArrayFromCliResult $raw
                $normalizedWorkspaceId = ([string]$workspace.id).TrimEnd('/').ToLowerInvariant()
                $compatibleSetting = $null
                $partialSetting = $null

                foreach ($candidate in $settings) {
                    $candidateWorkspaceId = ''
                    $workspaceProperty = $candidate.PSObject.Properties['workspaceId']
                    if ($null -ne $workspaceProperty -and $candidate.workspaceId) {
                        $candidateWorkspaceId = ([string]$candidate.workspaceId).TrimEnd('/').ToLowerInvariant()
                    }
                    if ($candidateWorkspaceId -ne $normalizedWorkspaceId) { continue }

                    $enabled = @()
                    if ($candidate.PSObject.Properties['logs'] -and $candidate.logs) {
                        $enabled = @(
                            $candidate.logs |
                            Where-Object { $_.enabled -eq $true } |
                            ForEach-Object { $_.category }
                        )
                    }

                    $jobsEnabled = @($enabled | Where-Object { $_ -eq 'AddonAzureBackupJobs' }).Count -gt 0
                    $inventoryEnabled = @($enabled | Where-Object { $_ -eq 'AddonAzureBackupProtectedInstance' }).Count -gt 0

                    if ($jobsEnabled -and $inventoryEnabled) {
                        $compatibleSetting = $candidate
                        break
                    }
                    if ($jobsEnabled -or $inventoryEnabled) {
                        $partialSetting = $candidate
                    }
                }

                if ($compatibleSetting) {
                    Add-Check PASS AZURE 'Diagnostic setting' "Compatible setting '$($compatibleSetting.name)' already targets workspace '$($workspace.name)'. Deployment will reuse it."
                }
                elseif ($partialSetting) {
                    $partialEnabled = @()
                    if ($partialSetting.PSObject.Properties['logs'] -and $partialSetting.logs) {
                        $partialEnabled = @(
                            $partialSetting.logs |
                            Where-Object { $_.enabled -eq $true } |
                            ForEach-Object { $_.category }
                        )
                    }
                    Add-Check FAIL AZURE 'Diagnostic setting' (
                        "Existing setting '$($partialSetting.name)' targets workspace '$($workspace.name)', but does not enable both AddonAzureBackupJobs and AddonAzureBackupProtectedInstance. " +
                        "Enabled categories: $($partialEnabled -join ', ')."
                    ) 'Update the existing setting manually and rerun. Deployment stops rather than changing it.'
                }
                else {
                    $createName = if ($diagnosticSettingName) { $diagnosticSettingName } else { '<prefix>-rsv-backup-report-diag' }
                    Add-Check WARNING AZURE 'Diagnostic setting' "No compatible setting targets workspace '$($workspace.name)'. Deployment will create '$createName'."
                }
            }
        }
        catch { Add-Check WARNING AZURE 'Diagnostic setting' $_.Exception.Message }
    }

    if (-not $SkipDataChecks -and $workspace) {
        Write-Info 'Querying Azure Backup jobs...'
        try {
            $q = "AddonAzureBackupJobs | where TimeGenerated >= ago($($reportPeriodHours)h) | summarize Rows=count(), Jobs=dcount(JobUniqueId) by BackupManagementType | order by BackupManagementType asc"
            $raw = az monitor log-analytics query --workspace $workspace.customerId --analytics-query $q -o json | ConvertFrom-Json
            $rows = Get-ArrayFromCliResult $raw
            $total = ($rows | Measure-Object Jobs -Sum).Sum
            if ($total -gt 0) { Add-Check PASS DATA 'Backup jobs' ((@($rows | ForEach-Object { "$($_.BackupManagementType)=$($_.Jobs)" })) -join '; ') }
            else { Add-Check FAIL DATA 'Backup jobs' 'No Azure Backup jobs found.' }
        }
        catch { Add-Check FAIL DATA 'Backup jobs' $_.Exception.Message }

        Write-Info 'Querying protected inventory...'
        try {
            $q = "AddonAzureBackupProtectedInstance | where TimeGenerated >= ago($($inventoryLookbackDays)d) | summarize Items=dcount(BackupItemUniqueId), Latest=max(TimeGenerated)"
            $raw = az monitor log-analytics query --workspace $workspace.customerId --analytics-query $q -o json | ConvertFrom-Json
            $r = (Get-ArrayFromCliResult $raw | Select-Object -First 1)
            if ($r -and [int64]$r.Items -gt 0) { Add-Check PASS DATA 'Protected inventory' "$($r.Items) items; latest $($r.Latest)" }
            else { Add-Check FAIL DATA 'Protected inventory' 'No protected inventory data found.' 'Enable protected-instance diagnostics and wait for ingestion.' }
        }
        catch { Add-Check FAIL DATA 'Protected inventory' $_.Exception.Message }

        Write-Info 'Querying inventory states...'
        try {
            $q = "AddonAzureBackupProtectedInstance | where TimeGenerated >= ago($($inventoryLookbackDays)d) | summarize arg_max(TimeGenerated, *) by BackupItemUniqueId | summarize Count=count() by State | order by Count desc"
            $raw = az monitor log-analytics query --workspace $workspace.customerId --analytics-query $q -o json | ConvertFrom-Json
            $rows = Get-ArrayFromCliResult $raw
            if (@($rows).Count -gt 0) { Add-Check PASS DATA 'Inventory states' ((@($rows | ForEach-Object { "$($_.State)=$($_.Count)" })) -join '; ') }
            else { Add-Check WARNING DATA 'Inventory states' 'No states returned.' }
        }
        catch { Add-Check WARNING DATA 'Inventory states' $_.Exception.Message }

        Write-Info 'Checking SQL BackupItemUniqueId schema...'
        try {
            $q = "AddonAzureBackupJobs | where TimeGenerated >= ago($($reportPeriodHours)h) | where BackupManagementType == 'AzureWorkload' | extend Parts=split(BackupItemUniqueId,';') | summarize Rows=count(), MinParts=min(array_length(Parts)), MaxParts=max(array_length(Parts))"
            $raw = az monitor log-analytics query --workspace $workspace.customerId --analytics-query $q -o json | ConvertFrom-Json
            $r = (Get-ArrayFromCliResult $raw | Select-Object -First 1)
            if (-not $r -or [int64]$r.Rows -eq 0) { Add-Check WARNING DATA 'SQL schema' 'No AzureWorkload jobs found. Report will currently be VM-only.' }
            elseif ([int64]$r.MinParts -ge 7) { Add-Check PASS DATA 'SQL schema' "Rows=$($r.Rows), MinParts=$($r.MinParts), MaxParts=$($r.MaxParts)" }
            else { Add-Check FAIL DATA 'SQL schema' "MinParts=$($r.MinParts), expected >=7." 'Adapt kql.template.txt before deployment.' }
        }
        catch { Add-Check WARNING DATA 'SQL schema' $_.Exception.Message }
    }
}

if ($config -and -not $SkipExchange -and $exchangeModule) {
    Write-Info 'Connecting to Exchange Online...'
    try {
        Import-Module ExchangeOnlineManagement -ErrorAction Stop
        Connect-ExchangeOnline -ShowBanner:$false
        Add-Check PASS EXCHANGE Connection 'Connected.'

        try {
            $sender = Get-Recipient -Identity $config.senderAddress -ErrorAction Stop
            Add-Check PASS EXCHANGE 'Sender mailbox' "$($sender.DisplayName) | $($sender.PrimarySmtpAddress) | $($sender.RecipientTypeDetails)"
        }
        catch { Add-Check FAIL EXCHANGE 'Sender mailbox' "Could not resolve $($config.senderAddress)." }

        try {
            $negative = Get-Recipient -Identity $config.negativeScopeTestMailbox -ErrorAction Stop
            Add-Check PASS EXCHANGE 'Negative-test mailbox' "$($negative.DisplayName) | $($negative.PrimarySmtpAddress) | $($negative.RecipientTypeDetails)"
        }
        catch { Add-Check FAIL EXCHANGE 'Negative-test mailbox' "Could not resolve $($config.negativeScopeTestMailbox) in this Exchange tenant." 'Use an existing INTERNAL mailbox.' }

        try {
            $recipient = Get-Recipient -Identity $config.recipientAddress -ErrorAction Stop
            Add-Check PASS EXCHANGE Recipient "$($recipient.DisplayName) | $($recipient.PrimarySmtpAddress) | $($recipient.RecipientTypeDetails)"
        }
        catch {
            Add-Check WARNING EXCHANGE Recipient "$($config.recipientAddress) is not an Exchange recipient in this tenant; treating it as an external SMTP destination." 'Confirm the address and verify final delivery with Message Trace.'
        }
    }
    catch { Add-Check FAIL EXCHANGE Connection $_.Exception.Message }
    finally { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue }
}
elseif ($SkipExchange) {
    Add-Check WARNING EXCHANGE 'Checks skipped' 'Exchange checks were skipped.'
}

$overall = if ($script:FailCount -gt 0) { 'FAIL' } elseif ($script:WarningCount -gt 0) { 'WARNING' } else { 'PASS' }
$report = [pscustomobject]@{
    GeneratedAt = (Get-Date).ToString('o')
    OverallStatus = $overall
    Summary = [pscustomobject]@{ Pass=$script:PassCount; Warning=$script:WarningCount; Fail=$script:FailCount }
    Results = $script:Results
}
$report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding utf8

Write-Host ''
Write-Host '---------------- PRECHECK SUMMARY ----------------' -ForegroundColor Cyan
Write-Host "PASS    : $script:PassCount" -ForegroundColor Green
Write-Host "WARNING : $script:WarningCount" -ForegroundColor Yellow
Write-Host "FAIL    : $script:FailCount" -ForegroundColor Red
Write-Host "OVERALL : $overall" -ForegroundColor $(if($overall -eq 'PASS'){'Green'}elseif($overall -eq 'WARNING'){'Yellow'}else{'Red'})
Write-Host "REPORT  : $((Resolve-Path $ReportPath).Path)" -ForegroundColor DarkGray
Write-Host '--------------------------------------------------' -ForegroundColor Cyan

if ($overall -eq 'FAIL') { exit 2 }
if ($overall -eq 'WARNING') { exit 1 }
exit 0
