# Azure Backup Daily Report v2.1.0

Generic, reusable deployment kit for Azure VM and SQL in Azure VM backup reporting.

The step-by-step customer deployment guide is in [GUIDE.md](GUIDE.md). A printable copy is [Azure_Backup_Daily_Report_v2.1.0_Customer_Deployment_Guide.pdf](Azure_Backup_Daily_Report_v2.1.0_Customer_Deployment_Guide.pdf).

## Existing customer resources required
- Azure subscription and target resource group
- Recovery Services Vault with configured backup workloads
- Log Analytics workspace
- Exchange Online sender mailbox
- Internal mailbox for negative Exchange RBAC scope testing

## Created by the kit
- `<prefix>-la-azurebackup-dailyreport`
- System-assigned Managed Identity
- Log Analytics Reader assignment on the selected workspace
- Diagnostic Setting only when no compatible existing setting exists
- `<prefix>-AzureBackup-Mailbox-Only`
- `<prefix>-AzureBackup-Mail.Send`
- Complete Logic App workflow and HTML mail

## Important safety behavior
- A compatible existing Recovery Services Vault Diagnostic Setting is reused.
- Remove never deletes vaults, workspaces, resource groups, mailboxes, backup data, backup policies or Diagnostic Settings.
- Per-item MISSING requires a non-empty `BackupItemUniqueId`; aggregate inventory rows cannot create false failures.

## Local prerequisites
- PowerShell 7
- Azure CLI
- `az extension add --name log-analytics`
- Bicep (`az bicep install`)
- `ExchangeOnlineManagement`

## Deployment
```powershell
Copy-Item .\customer.config.example.json .\customer.config.json
Unblock-File .\*.ps1
.\Validate-Package.ps1
az login --tenant '<tenant-id>' --scope 'https://management.core.windows.net//.default'
az account set --subscription '<subscription-id>'
.\Invoke-Preflight.ps1 -ConfigFile .\customer.config.json
.\Deploy-AzureBackupDailyReport.ps1 -ConfigFile .\customer.config.json -AllowWarnings
```

## Removal preview
```powershell
.\Remove-AzureBackupDailyReport.ps1 -ConfigFile .\customer.config.json -RemoveLogicApp -RemoveExchangeRBAC -WhatIf
```

## Removal
```powershell
.\Remove-AzureBackupDailyReport.ps1 -ConfigFile .\customer.config.json -RemoveLogicApp -RemoveExchangeRBAC
```

## Acceptance test
Run the Logic App manually. Verify `Query_Backup_Data` HTTP 200, `Send_Graph_Mail` HTTP 202, received HTML mail, correct counts, and Exchange Message Trace delivery.
