[CmdletBinding()]param([string]$Root=$PSScriptRoot)
$ErrorActionPreference='Stop'
$required=@('Deploy-AzureBackupDailyReport.ps1','Invoke-Preflight.ps1','Remove-AzureBackupDailyReport.ps1','Validate-Package.ps1','customer.config.example.json','customer.config.reference.jsonc','main.bicep','workflow.template.json','kql.template.txt','templates\email-template.html','templates\vm-row-expression.txt','templates\sql-row-expression.txt','README.md')
foreach($f in $required){if(!(Test-Path(Join-Path $Root $f))){throw "Missing: $f"}}
Get-Content(Join-Path $Root 'customer.config.example.json')-Raw|ConvertFrom-Json|Out-Null
Get-Content(Join-Path $Root 'workflow.template.json')-Raw|ConvertFrom-Json|Out-Null
foreach($f in 'Deploy-AzureBackupDailyReport.ps1','Invoke-Preflight.ps1','Remove-AzureBackupDailyReport.ps1','Validate-Package.ps1'){$tok=$null;$err=$null;[Management.Automation.Language.Parser]::ParseFile((Join-Path $Root $f),[ref]$tok,[ref]$err)|Out-Null;if($err.Count){$err|%{Write-Host "$f :: $($_.Message) at line $($_.Extent.StartLineNumber)" -ForegroundColor Red};throw "Parser errors: $f"}}
$k=Get-Content(Join-Path $Root 'kql.template.txt')-Raw;foreach($t in '__REPORT_HOURS__','__INVENTORY_DAYS__','__EXCLUDED_STATES__','AddonAzureBackupProtectedInstance','where isnotempty(BackupItemUniqueId)','MissingBackupJob'){if(!$k.Contains($t)){throw "Missing KQL element: $t"}}
$e=Get-Content(Join-Path $Root 'templates\email-template.html')-Raw;foreach($t in '{{OVERALLSTATUS}}','{{OKCOUNT}}','{{WARNINGCOUNT}}','{{FAILEDCOUNT}}','{{TOTALCOUNT}}','{{VMROWS}}','{{SQLROWS}}'){if(!$e.Contains($t)){throw "Missing email token: $t"}}
$forbidden=('beir'+'holm'),('al'+'pi.dk'),('it'+'f.dk'),('743e'+'7ad5'),('38d9'+'02e4'),('e203'+'fd5a'),('bv-'+'iaas'),('law'+'backup');foreach($file in Get-ChildItem $Root -File -Recurse){$text=Get-Content $file.FullName -Raw -ea SilentlyContinue;foreach($x in $forbidden){if($text -match [regex]::Escape($x)){throw "Customer-specific value '$x' found in $($file.Name)"}}}
Write-Host 'PASS - Package structure, JSON, PowerShell syntax, KQL tokens, HTML tokens and genericity checks passed.' -ForegroundColor Green
