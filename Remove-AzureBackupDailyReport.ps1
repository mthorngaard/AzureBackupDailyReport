[CmdletBinding(SupportsShouldProcess=$true, ConfirmImpact='High')]
param(
    [Parameter(Mandatory)][string]$ConfigFile,
    [switch]$RemoveLogicApp,
    [switch]$RemoveExchangeRBAC,
    [switch]$SkipPostValidation
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Write-Step { param([string]$Message) Write-Host "`n$Message" -ForegroundColor Cyan }
function Assert-ConfigProperty {
    param([object]$Config,[string]$Name)
    $P = $Config.PSObject.Properties[$Name]
    if ($null -eq $P -or [string]::IsNullOrWhiteSpace([string]$P.Value)) { throw "Required config value is missing: $Name" }
}
function Invoke-AzText {
    param([Parameter(Mandatory)][string[]]$Arguments,[switch]$AllowNotFound)
    $Output = & az @Arguments 2>&1
    $ExitCode = $LASTEXITCODE
    $Text = [string]($Output | Out-String)
    $Text = $Text.Trim()
    if ($ExitCode -ne 0) {
        if ($AllowNotFound -and $Text -match 'ResourceNotFound|could not be found|was not found') { return $null }
        throw $Text
    }
    return $Text
}

if (-not (Test-Path -LiteralPath $ConfigFile)) { throw "Config file not found: $ConfigFile" }
$ConfigPath = (Resolve-Path -LiteralPath $ConfigFile).Path
$Config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
foreach ($Name in @('customerPrefix','subscriptionId','logicAppResourceGroup','logAnalyticsResourceGroup','logAnalyticsWorkspaceName','recoveryServicesVaultResourceGroup','recoveryServicesVaultName','senderAddress')) {
    Assert-ConfigProperty -Config $Config -Name $Name
}

$Prefix = ($Config.customerPrefix -replace '[^A-Za-z0-9_-]','')
if ([string]::IsNullOrWhiteSpace($Prefix) -or $Prefix -ne $Config.customerPrefix) { throw 'Invalid customerPrefix.' }
$LogicAppName = "$Prefix-la-azurebackup-dailyreport"
$ExchangeScopeName = "$Prefix-AzureBackup-Mailbox-Only"
$ExchangeRoleName = "$Prefix-AzureBackup-Mail.Send"
$GeneratedDiagnosticSettingName = "$Prefix-rsv-backup-report-diag"

if (-not $RemoveLogicApp -and -not $RemoveExchangeRBAC) { throw 'Nothing selected. Specify -RemoveLogicApp, -RemoveExchangeRBAC, or both.' }
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI command az was not found.' }

Invoke-AzText -Arguments @('account','set','--subscription',$Config.subscriptionId) | Out-Null

# Inspect everything BEFORE ShouldProcess so -WhatIf reports actual FOUND/NOT FOUND state.
$LogicAppResourceId = Invoke-AzText -Arguments @('resource','show','--resource-group',$Config.logicAppResourceGroup,'--resource-type','Microsoft.Logic/workflows','--name',$LogicAppName,'--query','id','--output','tsv') -AllowNotFound
$LogicAppExists = -not [string]::IsNullOrWhiteSpace($LogicAppResourceId)
$PrincipalId = $null
if ($LogicAppExists) {
    $PrincipalId = Invoke-AzText -Arguments @('resource','show','--resource-group',$Config.logicAppResourceGroup,'--resource-type','Microsoft.Logic/workflows','--name',$LogicAppName,'--query','identity.principalId','--output','tsv')
}

$ExoConnected = $false
$RoleFound = $false
$ScopeFound = $false
$ServicePrincipalFound = $false
$ExchangeServicePrincipal = $null

if ($RemoveExchangeRBAC) {
    if (-not (Get-Module ExchangeOnlineManagement -ListAvailable)) { throw 'ExchangeOnlineManagement is not installed.' }
    Import-Module ExchangeOnlineManagement -ErrorAction Stop
    Connect-ExchangeOnline -ShowBanner:$false
    $ExoConnected = $true

    $RoleFound = $null -ne (Get-ManagementRoleAssignment -Identity $ExchangeRoleName -ErrorAction SilentlyContinue)
    $ScopeFound = $null -ne (Get-ManagementScope -Identity $ExchangeScopeName -ErrorAction SilentlyContinue)

    if (-not [string]::IsNullOrWhiteSpace($PrincipalId)) {
        $ExchangeServicePrincipal = Get-ServicePrincipal | Where-Object { $_.ObjectId -eq $PrincipalId } | Select-Object -First 1
        $ServicePrincipalFound = $null -ne $ExchangeServicePrincipal
    }
}

Write-Host ''
Write-Host 'Azure Backup Daily Report - Removal' -ForegroundColor Cyan
Write-Host '===================================' -ForegroundColor Cyan
Write-Host "Config                  : $ConfigPath"
Write-Host "Subscription            : $($Config.subscriptionId)"
Write-Host "Logic App               : $LogicAppName"
Write-Host "Exchange role assignment: $ExchangeRoleName"
Write-Host "Exchange resource scope : $ExchangeScopeName"
Write-Host ''

Write-Host 'Inspection:' -ForegroundColor Cyan
Write-Host ("  Logic App               : {0}" -f $(if ($LogicAppExists) { 'FOUND' } else { 'NOT FOUND' }))
if ($RemoveExchangeRBAC) {
    Write-Host ("  Exchange role assignment: {0}" -f $(if ($RoleFound) { 'FOUND' } else { 'NOT FOUND' }))
    Write-Host ("  Exchange management scope: {0}" -f $(if ($ScopeFound) { 'FOUND' } else { 'NOT FOUND' }))
    Write-Host ("  Exchange service principal: {0}" -f $(if ($ServicePrincipalFound) { "FOUND [$PrincipalId]" } elseif ($PrincipalId) { "NOT FOUND [$PrincipalId]" } else { 'NOT CHECKED - Logic App identity unavailable' }))
}

Write-Host ''
Write-Host 'Removal plan:' -ForegroundColor Yellow
if ($RemoveExchangeRBAC) {
    Write-Host ("  {0}: Exchange role assignment $ExchangeRoleName" -f $(if ($RoleFound) { 'WOULD REMOVE' } else { 'NOT FOUND' }))
    Write-Host ("  {0}: Exchange management scope $ExchangeScopeName" -f $(if ($ScopeFound) { 'WOULD REMOVE' } else { 'NOT FOUND' }))
    Write-Host ("  {0}: Exchange service principal" -f $(if ($ServicePrincipalFound) { "WOULD REMOVE [$PrincipalId]" } else { 'NOT FOUND / NOT REMOVABLE' }))
}
if ($RemoveLogicApp) {
    Write-Host ("  {0}: Logic App $LogicAppName" -f $(if ($LogicAppExists) { 'WOULD REMOVE' } else { 'NOT FOUND' }))
}

Write-Host ''
Write-Host 'Always KEEP:' -ForegroundColor Green
Write-Host "  Recovery Services Vault : $($Config.recoveryServicesVaultName)"
Write-Host "  Log Analytics Workspace : $($Config.logAnalyticsWorkspaceName)"
Write-Host "  Resource Groups         : $($Config.logicAppResourceGroup), $($Config.recoveryServicesVaultResourceGroup), $($Config.logAnalyticsResourceGroup)"
Write-Host "  Sender mailbox          : $($Config.senderAddress)"
Write-Host '  Azure Backup policies and data'
Write-Host '  ALL Recovery Services Vault diagnostic settings'
Write-Host "    Generated-name candidate also kept: $GeneratedDiagnosticSettingName"

if ($WhatIfPreference) {
    Write-Host ''
    Write-Host 'WHATIF MODE: Inspection complete. No resources will be changed.' -ForegroundColor Yellow
    if ($ExoConnected) { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue }
    return
}

try {
    if ($RemoveExchangeRBAC) {
        Write-Step '1/3 Removing Exchange Application RBAC...'

        if ($RoleFound -and $PSCmdlet.ShouldProcess("Exchange role assignment '$ExchangeRoleName'",'Remove Management Role Assignment')) {
            Remove-ManagementRoleAssignment -Identity $ExchangeRoleName -Confirm:$false
            Write-Host "Removed Exchange role assignment: $ExchangeRoleName" -ForegroundColor Green
        }

        if ($ScopeFound -and $PSCmdlet.ShouldProcess("Exchange management scope '$ExchangeScopeName'",'Remove Management Scope')) {
            Remove-ManagementScope -Identity $ExchangeScopeName -Confirm:$false
            Write-Host "Removed Exchange management scope: $ExchangeScopeName" -ForegroundColor Green
        }

        if ($ServicePrincipalFound -and $PSCmdlet.ShouldProcess("Exchange service principal '$($ExchangeServicePrincipal.DisplayName)' [$PrincipalId]",'Remove Exchange Service Principal')) {
            Remove-ServicePrincipal -Identity $PrincipalId -Confirm:$false
            Write-Host "Removed Exchange service principal: $PrincipalId" -ForegroundColor Green
        }
    }
    else {
        Write-Step '1/3 Keeping Exchange Application RBAC...'
    }
}
finally {
    if ($ExoConnected) {
        Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue
        $ExoConnected = $false
    }
}

if ($RemoveLogicApp) {
    Write-Step '2/3 Removing Logic App...'
    if ($LogicAppExists -and $PSCmdlet.ShouldProcess("Logic App '$LogicAppName' in '$($Config.logicAppResourceGroup)'",'Delete Logic App')) {
        Invoke-AzText -Arguments @('resource','delete','--resource-group',$Config.logicAppResourceGroup,'--resource-type','Microsoft.Logic/workflows','--name',$LogicAppName) | Out-Null
        Write-Host "Removed Logic App: $LogicAppName" -ForegroundColor Green
    }
}
else {
    Write-Step '2/3 Keeping Logic App...'
}

Write-Step '3/3 Post-removal validation...'
if (-not $SkipPostValidation) {
    if ($RemoveLogicApp -and $LogicAppExists) {
        $RemainingLogicApp = Invoke-AzText -Arguments @('resource','show','--resource-group',$Config.logicAppResourceGroup,'--resource-type','Microsoft.Logic/workflows','--name',$LogicAppName,'--query','id','--output','tsv') -AllowNotFound
        if (-not [string]::IsNullOrWhiteSpace($RemainingLogicApp)) { throw "Post-validation failed: Logic App '$LogicAppName' still exists." }
        Write-Host "PASS - Logic App removed: $LogicAppName" -ForegroundColor Green
    }

    if ($RemoveExchangeRBAC) {
        Connect-ExchangeOnline -ShowBanner:$false
        try {
            $RemainingRole = Get-ManagementRoleAssignment -Identity $ExchangeRoleName -ErrorAction SilentlyContinue
            $RemainingScope = Get-ManagementScope -Identity $ExchangeScopeName -ErrorAction SilentlyContinue
            if ($RemainingRole) { throw "Post-validation failed: Exchange role assignment '$ExchangeRoleName' still exists." }
            if ($RemainingScope) { throw "Post-validation failed: Exchange management scope '$ExchangeScopeName' still exists." }
            Write-Host 'PASS - Exchange role assignment and scope removed.' -ForegroundColor Green
        }
        finally { Disconnect-ExchangeOnline -Confirm:$false -ErrorAction SilentlyContinue }
    }
}

Write-Host ''
Write-Host 'Removal completed safely.' -ForegroundColor Green
Write-Host 'No diagnostic setting, vault, workspace, mailbox, backup policy, backup data, or resource group was removed or modified.' -ForegroundColor Green
