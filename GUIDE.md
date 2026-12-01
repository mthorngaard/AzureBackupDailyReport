# Customer deployment guide

Step-by-step deployment of Azure Backup Daily Report v2.1.0 with PowerShell 7 and Azure CLI.

This guide installs a generic, credential-free daily backup report for Azure VM and SQL in Azure VM. It uses a Logic App, a managed identity, Azure Monitor Logs, and Microsoft Graph.

Names written as `<EXISTING-...>` are the customer's real resources. They do not have to follow a naming convention, and they do not have to contain the customer name or `customerPrefix`.

A printable copy of this guide is [Azure_Backup_Daily_Report_v2.1.0_Customer_Deployment_Guide.pdf](Azure_Backup_Daily_Report_v2.1.0_Customer_Deployment_Guide.pdf).

## Contents

1. [Overview and responsibility](#1-overview-and-responsibility)
2. [Local prerequisites](#2-local-prerequisites)
3. [Unpack and validate the package](#3-unpack-and-validate-the-package)
4. [Find the customer's existing Azure resources](#4-find-the-customers-existing-azure-resources)
5. [Find or create the Exchange Online resources](#5-find-or-create-the-exchange-online-resources)
6. [Create and fill in customer.config.json](#6-create-and-fill-in-customerconfigjson)
7. [Azure CLI sign-in and ARM token](#7-azure-cli-sign-in-and-arm-token)
8. [Run preflight](#8-run-preflight)
9. [Run deployment](#9-run-deployment)
10. [What deployment does](#10-what-deployment-does)
11. [Manual acceptance test](#11-manual-acceptance-test)
12. [Safe removal preview](#12-safe-removal-preview)
13. [Handover checklist](#13-handover-checklist)
14. [Cheat sheet](#14-short-powershell-7-and-azure-cli-cheat-sheet)

## Created and existing resources

| Created by the package | Already at the customer |
| --- | --- |
| Logic App and managed identity | Azure subscription and an existing resource group |
| Log Analytics Reader role assignment | Recovery Services vault and backup workloads |
| Exchange application RBAC | Log Analytics workspace |
| A new diagnostic setting only when required | A shared mailbox may be created; an internal negative-test mailbox must already exist |

## 1. Overview and responsibility

Deployment uses PowerShell 7 for orchestration, Azure CLI for Azure resources, Bicep for the base Logic App, and ExchangeOnlineManagement for Exchange application RBAC. The Logic App does not store credentials or a personal Outlook connection.

### What customerPrefix is used for

`customerPrefix` is used only for the new objects this package creates. It is not the customer's Azure naming standard.

```text
customerPrefix = contoso

Created:
contoso-la-azurebackup-dailyreport
contoso-rsv-backup-report-diag       (only when required)
contoso-AzureBackup-Mailbox-Only
contoso-AzureBackup-Mail.Send
```

| Resource | Action |
| --- | --- |
| Tenant and subscription | Use the existing ones |
| Logic App resource group | Select an existing group |
| Log Analytics workspace and resource group | Use the existing ones |
| Recovery Services vault and resource group | Use the existing ones |
| Sender and negative-test mailbox | Use existing mailboxes |
| Logic App and managed identity | Created |
| Diagnostic setting | Reuse a compatible setting, or create one |
| Exchange RBAC | Created |

## 2. Local prerequisites

Open PowerShell 7, not Windows PowerShell 5.1. Run these checks from the deployment folder.

```powershell
$PSVersionTable.PSVersion
az version
az bicep version
az extension show --name log-analytics --output table
Get-Module ExchangeOnlineManagement -ListAvailable |
    Sort-Object Version -Descending |
    Select-Object -First 1 Name,Version
```

If something is missing:

```powershell
az bicep install
az extension add --name log-analytics
Install-Module ExchangeOnlineManagement -Scope CurrentUser
```

Not required: Az.Accounts, Az.Resources, Az.Monitor, or Microsoft.Graph PowerShell.

## 3. Unpack and validate the package

```powershell
Set-Location "C:\AzureBackupDailyReport-v2.1.0"
Get-ChildItem .\*.ps1 | Unblock-File
.\Validate-Package.ps1
```

Continue only on PASS. The validator checks file structure, PowerShell syntax, JSON, KQL tokens, HTML tokens, and customer-specific references.

## 4. Find the customer's existing Azure resources

Do this before filling in `customer.config.json`. Use the real names from the customer environment, even when those names do not contain the customer name or `customerPrefix`.

### 4.1 Find the Recovery Services vault

```powershell
az backup vault list `
    --query "[].{Vault:name,ResourceGroup:resourceGroup,Location:location}" `
    --output table
```

Select the vault that actually protects the VM and SQL workloads this report should cover. Record the vault name and resource group.

### 4.2 Find the Log Analytics workspace used by the vault

```powershell
$VaultId = az resource show `
    --resource-group "<VAULT-RG>" `
    --resource-type "Microsoft.RecoveryServices/vaults" `
    --name "<VAULT-NAME>" `
    --query id `
    --output tsv
az monitor diagnostic-settings list `
    --resource $VaultId `
    --query "[].{Name:name,Workspace:workspaceId}" `
    --output table
```

If an existing diagnostic setting already points at a workspace, start with that workspace. Deployment reuses an existing setting when both `AddonAzureBackupJobs` and `AddonAzureBackupProtectedInstance` are enabled to the same workspace, regardless of the setting name.

If a setting already targets that workspace but enables only one of those two categories, deployment stops. Update that setting manually and run preflight again. Deployment does not change an existing diagnostic setting.

### 4.3 Find the workspace name and resource group

A workspace resource ID contains both the resource group and the workspace name:

```text
/subscriptions/.../resourceGroups/platform-monitoring/providers/Microsoft.OperationalInsights/workspaces/prod-central-law
```

In this example the resource group is `platform-monitoring` and the workspace is `prod-central-law`.

### 4.4 Validate backup data in the workspace

```powershell
$WorkspaceId = az monitor log-analytics workspace show `
    --resource-group "<WORKSPACE-RG>" `
    --workspace-name "<WORKSPACE-NAME>" `
    --query customerId `
    --output tsv
az monitor log-analytics query `
    --workspace $WorkspaceId `
    --analytics-query "AddonAzureBackupJobs | where TimeGenerated >= ago(24h) | summarize Jobs=dcount(JobUniqueId) by BackupManagementType" `
    --output table
```

Expect real job counts, for example IaaSVM and/or AzureWorkload. An empty table means the vault diagnostic settings, the workspace, or ingestion still needs attention.

### 4.5 Choose an existing resource group for the Logic App

```powershell
az group list `
    --query "[].{Name:name,Location:location}" `
    --output table
```

Choose an existing resource group for the new Logic App. Deployment creates the Logic App. It does not create the resource group.

## 5. Find or create the Exchange Online resources

The sender can be an existing mailbox. The simplest recommended model is a dedicated shared mailbox for the report. The mailbox must exist before preflight and deployment.

### 5.1 Connect to Exchange Online

```powershell
Connect-ExchangeOnline
```

### 5.2 Find an existing shared mailbox

```powershell
Get-Mailbox -RecipientTypeDetails SharedMailbox |
    Select-Object DisplayName,PrimarySmtpAddress |
    Format-Table -AutoSize
```

### 5.3 Create a dedicated shared mailbox when none exists

```powershell
New-Mailbox -Shared `
    -Name "Azure Backup Report" `
    -DisplayName "Azure Backup Report" `
    -PrimarySmtpAddress "azurevmbackup@<CUSTOMER-DOMAIN>"
Get-Mailbox "azurevmbackup@<CUSTOMER-DOMAIN>" |
    Select-Object DisplayName,PrimarySmtpAddress,RecipientTypeDetails
```

Use the created SMTP address as `senderAddress`. Deployment does not grant ordinary users Send As. The Logic App managed identity receives Application Mail.Send through Exchange application RBAC, limited to this mailbox.

### 5.4 Find an internal mailbox for the negative scope test

```powershell
Get-Mailbox -ResultSize 50 |
    Select-Object DisplayName,PrimarySmtpAddress,RecipientTypeDetails |
    Format-Table -AutoSize
```

`negativeScopeTestMailbox` must be a different existing internal mailbox in the same tenant. Do not create a special mailbox for the test. `recipientAddress` is the report recipient and may be internal or external. Also confirm that the SMTP domain used for `senderAddress` is an accepted domain in Exchange Online.

### 5.5 Add or change the report recipient

Version 2.1.0 has one `recipientAddress` field. Put a single recipient directly in `customer.config.json`. When the address changes, run the deployment script again so the Logic App workflow is updated.

```json
"recipientAddress": "operations@<CUSTOMER-DOMAIN>"
```

```powershell
.\Deploy-AzureBackupDailyReport.ps1 `
    -ConfigFile .\customer.config.json `
    -AllowWarnings
```

Do not permanently edit the recipient in Logic App Designer. A later deployment from this package overwrites that manual change.

### 5.6 Several recipients: use a distribution group

The recommended model for several recipients is one Exchange Online distribution group as `recipientAddress`. Membership can then change in Exchange Online without changing the Logic App or this package.

```powershell
New-DistributionGroup `
    -Name "Azure Backup Report Recipients" `
    -DisplayName "Azure Backup Report Recipients" `
    -PrimarySmtpAddress "azurebackup-report@<CUSTOMER-DOMAIN>"
Add-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>" `
    -Member "operator1@<CUSTOMER-DOMAIN>"
Add-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>" `
    -Member "operator2@<CUSTOMER-DOMAIN>"
```

Then set the config value to the group SMTP address:

```json
"recipientAddress": "azurebackup-report@<CUSTOMER-DOMAIN>"
```

### 5.7 Change the member list later

```powershell
Get-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>"
Add-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>" `
    -Member "new-recipient@<CUSTOMER-DOMAIN>"
Remove-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>" `
    -Member "former-recipient@<CUSTOMER-DOMAIN>" `
    -Confirm:$false
```

Membership changes do not require redeployment. If `recipientAddress` itself changes in config, run the deployment script again.

### 5.8 External group members

To include an external address, create a mail contact first and then add that contact. Use a unique alias without spaces.

```powershell
New-MailContact `
    -Name "External Backup Recipient" `
    -Alias "external-backup-recipient" `
    -ExternalEmailAddress "external@example.com"
Add-DistributionGroupMember `
    -Identity "azurebackup-report@<CUSTOMER-DOMAIN>" `
    -Member "External Backup Recipient"
```

After the change, run the Logic App manually and verify both receipt and Message Trace.

### 5.9 Edit the recipient directly in the Logic App after deployment

An existing Logic App can also be changed in the Azure portal. Use this for a quick operational change. A later run of the deployment script writes the recipient from `customer.config.json` again and can overwrite the manual change.

Portal path: Azure portal, Logic Apps, the created `<prefix>-la-azurebackup-dailyreport`, Logic app designer. Open the `Send_Graph_Mail` action and its request body.

A single recipient is under `message.toRecipients`. Edit `emailAddress.address`, save the Logic App, and run a manual test.

```json
"toRecipients": [
  {
    "emailAddress": {
      "address": "operations@<CUSTOMER-DOMAIN>"
    }
  }
]
```

Several direct recipients: add more objects to the `toRecipients` array. Each recipient needs its own `emailAddress` object.

```json
"toRecipients": [
  {
    "emailAddress": {
      "address": "operator1@<CUSTOMER-DOMAIN>"
    }
  },
  {
    "emailAddress": {
      "address": "operator2@<CUSTOMER-DOMAIN>"
    }
  },
  {
    "emailAddress": {
      "address": "external@example.com"
    }
  }
]
```

Select Save. Then start Run Trigger, Recurrence, and confirm that `Send_Graph_Mail` returns HTTP 202. Also confirm actual receipt and Message Trace.

Operational recommendation: for several recipients, an Exchange Online distribution group remains easier to maintain. Direct recipients in the Logic App have to be maintained in the workflow and documented separately.

### 5.10 Keep a manual Logic App change in the deployment package

If a manual change must survive future redeployments, update the package as well. Version 2.1.0 supports one `recipientAddress` field, so the safe permanent model is either to point `recipientAddress` at a distribution group, or to extend the config, the deployment script, and the workflow template to an array. Do not edit only `workflow.template.json`. Also update the deployment script's recipient injection and the package validator.

## 6. Create and fill in customer.config.json

```powershell
Copy-Item .\customer.config.example.json .\customer.config.json
```

Use the real resource names from steps 4 and 5. The placeholders below are descriptions, not naming requirements.

```json
{
  "customerPrefix": "contoso",
  "tenantId": "<TENANT-ID>",
  "subscriptionId": "<SUBSCRIPTION-ID>",
  "location": "westeurope",
  "logicAppResourceGroup": "<EXISTING-RG-FOR-LOGIC-APP>",
  "logAnalyticsResourceGroup": "<EXISTING-WORKSPACE-RG>",
  "logAnalyticsWorkspaceName": "<EXISTING-WORKSPACE>",
  "recoveryServicesVaultResourceGroup": "<EXISTING-VAULT-RG>",
  "recoveryServicesVaultName": "<EXISTING-VAULT>",
  "senderAddress": "<EXISTING-SENDER-MAILBOX>",
  "recipientAddress": "<REPORT-RECIPIENT>",
  "negativeScopeTestMailbox": "<OTHER-INTERNAL-MAILBOX>",
  "reportPeriodHours": 24,
  "reportHour": 7,
  "reportMinute": 30,
  "timeZone": "W. Europe Standard Time",
  "inventoryLookbackDays": 14,
  "inventoryStatesToExclude": [
    "Deleted",
    "ProtectionStopped",
    "StoppedProtectionWithRetainData"
  ]
}
```

The tenant ID is not the subscription ID. Check both values separately.

Several recipients: put the distribution group's SMTP address in `recipientAddress`. Do not use a JSON array in version 2.1.0.

## 7. Azure CLI sign-in and ARM token

```powershell
az logout
az login `
    --tenant "<TENANT-ID>" `
    --scope "https://management.core.windows.net//.default"
az account set --subscription "<SUBSCRIPTION-ID>"
az account show `
    --query "{Name:name,Tenant:tenantId,Subscription:id}" `
    --output table
az account get-access-token `
    --resource "https://management.azure.com/" `
    --query expiresOn `
    --output tsv
```

Continue only when the tenant, subscription, and ARM token are correct. AADSTS50076 means MFA or Conditional Access must be completed again.

## 8. Run preflight

```powershell
.\Invoke-Preflight.ps1 `
    -ConfigFile .\customer.config.json
```

The requirement is FAIL = 0. Review warnings. An external recipient can be an acceptable warning. No compatible diagnostic setting can also be acceptable, because deployment can create one.

These results are blockers: the wrong tenant, a missing workspace, vault, or sender, no backup jobs, or an existing diagnostic setting that targets the workspace but does not enable both required categories.

## 9. Run deployment

```powershell
.\Deploy-AzureBackupDailyReport.ps1 `
    -ConfigFile .\customer.config.json `
    -AllowWarnings
```

Expect these steps:

1. Logic App identity
2. Log Analytics Reader
3. Diagnostics
4. Exchange RBAC
5. Build workflow
6. Deploy workflow
7. Validate
8. COMPLETE

Stop at the first error. Deployment is idempotent and may reuse components that already exist.

## 10. What deployment does

| Step | Result |
| --- | --- |
| Logic App | Consumption workflow with a system-assigned managed identity |
| Log Analytics | The managed identity receives Log Analytics Reader on the selected workspace |
| Diagnostics | A compatible existing setting is reused; otherwise a new one is created |
| Exchange RBAC | Application Mail.Send is limited to the sender mailbox |
| Workflow | 07:30 by default, 24 hours, VM and SQL, counts, HTML, and Graph mail |
| Validation | Enabled state, managed identity, and all 12 actions are checked |

Exchange scope must validate as `senderAddress` InScope=True and `negativeScopeTestMailbox` InScope=False.

## 11. Manual acceptance test

In the Azure portal: Logic Apps, the created Logic App, Run Trigger, Recurrence. Open the run under Runs history.

| Action | Expected |
| --- | --- |
| Query_Backup_Data | Succeeded, HTTP 200 |
| Backup_Objects | VM and SQL objects with status |
| For_each | Succeeded; concurrency 1, and it can take several minutes |
| OverallStatus | FAILED, WARNING, SUCCESS, or NO DATA |
| EmailBody | HTML with no unreplaced `{{TOKENS}}` |
| Send_Graph_Mail | Succeeded, HTTP 202 |

### The MISSING rule

MISSING counts as a failure, but only for protected-instance records with a non-empty unique `BackupItemUniqueId`. Aggregate inventory records without an ID must not create a false FAILED report.

### Mail and delivery

Check the subject, summary counts, VM table, SQL table, and any failure columns. HTTP 202 only means Microsoft Graph accepted the request. The first acceptance test must also confirm that the mail arrived and that Exchange Message Trace shows Delivered.

## 12. Safe removal preview

```powershell
.\Remove-AzureBackupDailyReport.ps1 `
    -ConfigFile .\customer.config.json `
    -RemoveLogicApp `
    -RemoveExchangeRBAC `
    -WhatIf
```

The preview may list only this solution's Logic App, Exchange role assignment, scope, and matching Exchange service principal as removable. It must keep the vault, workspace, resource groups, mailboxes, backup policies, backup data, and every diagnostic setting.

### Actual removal, only when approved

```powershell
.\Remove-AzureBackupDailyReport.ps1 `
    -ConfigFile .\customer.config.json `
    -RemoveLogicApp `
    -RemoveExchangeRBAC
```

## 13. Handover checklist

- [ ] Validate-Package PASS
- [ ] Correct tenant and subscription
- [ ] ARM token test PASS
- [ ] Preflight FAIL = 0
- [ ] Logic App and managed identity created
- [ ] Log Analytics Reader validated
- [ ] Diagnostic setting reused or created correctly
- [ ] Sender InScope=True and negative mailbox InScope=False
- [ ] Query HTTP 200
- [ ] For_each succeeded
- [ ] Graph HTTP 202
- [ ] Mail received and checked visually
- [ ] Message Trace Delivered
- [ ] No false MISSING rows
- [ ] Remove -WhatIf validated

## 14. Short PowerShell 7 and Azure CLI cheat sheet

```powershell
Set-Location "C:\AzureBackupDailyReport-v2.1.0"
Get-ChildItem .\*.ps1 | Unblock-File
.\Validate-Package.ps1
Copy-Item .\customer.config.example.json .\customer.config.json
az logout
az login --tenant "<TENANT-ID>" --scope "https://management.core.windows.net//.default"
az account set --subscription "<SUBSCRIPTION-ID>"
az account get-access-token --resource "https://management.azure.com/" --query expiresOn -o tsv
.\Invoke-Preflight.ps1 -ConfigFile .\customer.config.json
.\Deploy-AzureBackupDailyReport.ps1 -ConfigFile .\customer.config.json -AllowWarnings
```

This guide is generic. Always put the customer's real existing resource names in `customer.config.json`.
