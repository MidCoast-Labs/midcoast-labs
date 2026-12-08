#Requires -Version 7.2
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Schedules the monthly template rebuild (third Thursday of every month) on the
    template owner's MGMT: saves the vault's master password for this account and
    registers the MidCoastLab-TemplateBuild task. Run once, by a host admin.

.DESCRIPTION
    Run it on the MGMT of the lab that owns the node's templates (a template
    site, or until there is one the lab other labs borrow from), in an elevated
    PowerShell 7, signed in as the account the task should run as. After an MGMT
    rotation, run it again on the new MGMT.
    1. Refuses on a site that borrows its templates (templates.shared_from).
    2. Asks for the vault's KeePass master password and checks that it unlocks
       the vault.
    3. Saves it DPAPI-protected for this account (Export-Clixml) in
       C:\ProgramData\MidCoastLab\TemplateSchedule, a folder only this account
       and SYSTEM can read. Anyone who can run as this account, or as an
       administrator on this MGMT, can read the whole vault with it: that is the
       price of a build with no one there to type the password.
    4. Asks for this account's Windows password (Task Scheduler needs it to run
       the task when no one is signed in) and registers MidCoastLab-TemplateBuild:
       daily at -At, catching up a missed start (StartWhenAvailable), never two at
       once, stopped after 8 hours, running
       orchestration/Invoke-LabScheduledTemplateBuild.ps1 in PowerShell 7 as this
       account, not elevated. That script builds only what is due.

    Run it again after changing the vault's master password or this account's
    Windows password. -Unregister removes the task and the saved password.

    Check the last result:
      Get-ScheduledTaskInfo -TaskName MidCoastLab-TemplateBuild   (LastTaskResult 0 = OK)
      C:\ProgramData\MidCoastLab\Logs\Orchestration\template-schedule.log (one line per run)

.PARAMETER At
    Time of day (local, HH:mm) the task runs every day. Default 02:00.

.PARAMETER Unregister
    Remove the task and the saved master password instead.

.EXAMPLE
    ./setup/mgmt/Register-LabTemplateSchedule.ps1                # elevated PowerShell 7; daily check at 02:00
.EXAMPLE
    ./setup/mgmt/Register-LabTemplateSchedule.ps1 -At 23:30
.EXAMPLE
    ./setup/mgmt/Register-LabTemplateSchedule.ps1 -Unregister
#>
[CmdletBinding()]
param(
    [ValidatePattern('^([01]?\d|2[0-3]):[0-5]\d$')] [string] $At = '02:00',
    [switch] $Unregister
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw 'Run this on the MGMT (Windows).' }
$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Import-Module (Join-Path $repo 'orchestration/Lab.Orchestration.psm1') -Force -DisableNameChecking
$taskName = 'MidCoastLab-TemplateBuild'
$pwFile   = Get-LabSavedVaultPasswordPath
$pwDir    = Split-Path $pwFile -Parent

if ($Unregister) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "Removed task $taskName."
    } else { Write-Host "No task $taskName." }
    if (Test-Path $pwFile) { Remove-Item -Path $pwFile -Force; Write-Host "Removed the saved vault master password ($pwFile)." }
    return
}

$inv = Get-LabResolvedInventory -NoExport
if ($null -ne $inv.proxmox.templates_from) {
    throw "This site takes its templates from the lab at vmid_base $($inv.proxmox.templates_from) (site.yaml templates.shared_from); schedule the build there, on that lab's MGMT."
}
$vault = $inv.secrets.vault
Import-Module Microsoft.PowerShell.SecretManagement
if (-not (Get-SecretVault -Name $vault -ErrorAction SilentlyContinue)) {
    throw "Vault $vault isn't registered for this account ($env:USERDOMAIN\$env:USERNAME). Sign in as the account that runs the pipeline here, or run ./setup/mgmt/Initialize-LabVault.ps1 first."
}

# ── The vault's master password: check it, then save it for this account ──
$vaultPassword = Read-Host "KeePass master password for vault $vault" -AsSecureString
try { Unlock-LabVault -Inventory $inv -Password $vaultPassword }
catch { throw "That password doesn't unlock vault ${vault}: $($_.Exception.Message)" }
try { $null = Get-LabSecretText -Inventory $inv -Name $inv.secrets.entries.local_administrator }
catch { throw "Vault $vault unlocked, but reading '$($inv.secrets.entries.local_administrator)' failed; nothing was saved. $($_.Exception.Message)" }
Write-Host "  the password unlocks vault $vault"

# Only this account and SYSTEM (inheritance off, nothing inherited kept).
New-Item -ItemType Directory -Path $pwDir -Force | Out-Null
$me  = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
$sys = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
$acl = [System.Security.AccessControl.DirectorySecurity]::new()
$acl.SetAccessRuleProtection($true, $false)
foreach ($sid in $me, $sys) {
    $acl.AddAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'))
}
Set-Acl -Path $pwDir -AclObject $acl
Remove-Item -Path $pwFile -Force -ErrorAction SilentlyContinue   # a new file inherits the folder's rules
$vaultPassword | Export-Clixml -Path $pwFile
Write-Host "  saved, DPAPI-protected for $env:USERDOMAIN\$env:USERNAME, in $pwFile (readable by this account and SYSTEM only)"

# ── The task ──────────────────────────────────────────────────────────────
$pwsh   = (Get-Command pwsh -ErrorAction Stop).Source
$script = Join-Path $repo 'orchestration/Invoke-LabScheduledTemplateBuild.ps1'
$user   = "$env:USERDOMAIN\$env:USERNAME"
$cred   = Get-Credential -UserName $user -Message "Windows password of $user, so Task Scheduler can run $taskName when no one is signed in"
$action   = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`"" -WorkingDirectory $repo
$trigger  = New-ScheduledTaskTrigger -Daily -At ([datetime]::ParseExact($At, 'H:mm', [cultureinfo]::InvariantCulture))
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Hours 8)
$null = Register-ScheduledTask -TaskName $taskName -Description 'MidCoast Lab: builds the templates on the third Thursday of every month (Invoke-LabScheduledTemplateBuild.ps1 decides daily). Registered by setup/mgmt/Register-LabTemplateSchedule.ps1.' `
    -Action $action -Trigger $trigger -Settings $settings -RunLevel Limited `
    -User $user -Password $cred.GetNetworkCredential().Password -Force
$info = Get-ScheduledTaskInfo -TaskName $taskName
Write-Host "Registered $taskName as $user, daily at $At (next run $($info.NextRunTime)); it builds on or after the third Thursday ($((Get-LabThirdThursday -Date (Get-Date)).ToString('yyyy-MM-dd')) this month)." -ForegroundColor Green
Write-Host "Last result: Get-ScheduledTaskInfo -TaskName $taskName (LastTaskResult 0 = OK); one line per run in C:\ProgramData\MidCoastLab\Logs\Orchestration\template-schedule.log"
