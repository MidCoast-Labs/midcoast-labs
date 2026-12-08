#Requires -Version 7.2
<#
.SYNOPSIS
    The scheduled template build: on the third Thursday of every month (or the
    first run after it), builds every template family whose current version is
    older than that date. Run daily by the MidCoastLab-TemplateBuild task.

.DESCRIPTION
    Registered once on the template owner's MGMT by a host admin, with
    setup/mgmt/Register-LabTemplateSchedule.ps1; it runs every day and decides
    for itself whether to build:
    1. Refuses on a site that borrows its templates (templates.shared_from),
       like Build-LabTemplate.ps1.
    2. For each key under templates: in lab.yaml, builds only if today is on or
       after this month's third Thursday and the family's current version in the
       ledger is older than that date (Test-LabTemplateBuildDue). So a day MGMT was
       off is caught up at the next run, and a version built by hand on or after
       the date counts as this month's. Nothing due: it ends here.
    3. Unlocks the vault with the master password Register-LabTemplateSchedule.ps1
       saved for this account, so nothing asks for it.
    4. Runs Build-LabTemplate.ps1 for each family that is due, one after the
       other (they share the Packer build slot); a family that fails doesn't stop
       the next.
    5. Commits instances.yaml in the site repo, and pushes it if the repo has a
       remote.
    6. Appends one line to C:\ProgramData\MidCoastLab\Logs\Orchestration\template-schedule.log,
       and exits 1 if anything failed, so Task Scheduler's "Last Run Result"
       shows it. Each build also writes its own transcript there
       (template-<key>-<time>.txt).

    Builds by hand (Build-LabTemplate.ps1) after critical security updates go
    on as before. Don't run a pipeline script by hand while a scheduled build is
    running: both write the ledger.

.EXAMPLE
    Start-ScheduledTask -TaskName MidCoastLab-TemplateBuild   # run the task now (it builds only what is due)
.EXAMPLE
    Get-ScheduledTaskInfo -TaskName MidCoastLab-TemplateBuild | Format-List LastRunTime, LastTaskResult, NextRunTime
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Lab.Orchestration.psm1') -Force -DisableNameChecking

$logDir  = 'C:\ProgramData\MidCoastLab\Logs\Orchestration'
$summary = Join-Path $logDir 'template-schedule.log'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$started = Get-Date
function Write-Summary([string] $Text) {
    $line = "$($started.ToString('yyyy-MM-dd HH:mm')) $Text"
    Add-Content -Path $summary -Value $line -Encoding utf8NoBOM
    Write-Host $line
}

$built  = [System.Collections.Generic.List[string]]::new()
$failed = [System.Collections.Generic.List[string]]::new()
try {
    $inv = Get-LabResolvedInventory -NoExport
    if ($null -ne $inv.proxmox.templates_from) {
        throw "This site takes its templates from the lab at vmid_base $($inv.proxmox.templates_from) (site.yaml templates.shared_from); build them there, with that lab's Build-LabTemplate.ps1. Remove this task: ./setup/mgmt/Register-LabTemplateSchedule.ps1 -Unregister"
    }

    # What is due today, from the ledger.
    $ledger = @(Get-LabTemplateVersions -Path (Get-LabLedgerPath))
    $due = foreach ($t in $inv.templates.PSObject.Properties) {
        $cur = Get-LabCurrentTemplate -Family $t.Value.template_name -Templates $ledger
        $d = Test-LabTemplateBuildDue -Today $started -CurrentBuildDate ([string] $cur.build_date)
        Write-Host "$($t.Name) ($($t.Value.template_name)): $(if ($d.Build) { 'build' } else { 'not due' }); $($d.Reason)"
        if ($d.Build) { $t.Name }
    }
    $due = @($due)
    if ($due.Count -eq 0) {
        Write-Summary "nothing due (third Thursday this month: $((Get-LabThirdThursday -Date $started).ToString('yyyy-MM-dd')))"
        exit 0
    }

    # The vault, unlocked with the saved master password: nothing may ask.
    $pwFile = Get-LabSavedVaultPasswordPath
    if (-not (Test-Path $pwFile)) {
        throw "No saved vault master password at $pwFile. Run ./setup/mgmt/Register-LabTemplateSchedule.ps1 again, as this account ($env:USERDOMAIN\$env:USERNAME)."
    }
    try { $vaultPassword = Import-Clixml -Path $pwFile }
    catch { throw "Couldn't read the saved vault master password ($pwFile); it can only be read by the account that saved it. Run ./setup/mgmt/Register-LabTemplateSchedule.ps1 again, as the account the task runs as. $($_.Exception.Message)" }
    if ($vaultPassword -isnot [securestring]) { throw "$pwFile doesn't hold a saved password. Run ./setup/mgmt/Register-LabTemplateSchedule.ps1 again." }
    try { Unlock-LabVault -Inventory $inv -Password $vaultPassword }
    catch { throw "The saved master password doesn't unlock vault $($inv.secrets.vault) (changed since the task was registered?). Run ./setup/mgmt/Register-LabTemplateSchedule.ps1 again. $($_.Exception.Message)" }
} catch {
    Write-Summary "FAILED before building: $($_.Exception.Message)"
    exit 1
}

# One family at a time: they share the Packer build slot.
foreach ($key in $due) {
    Write-Host "==> Building $key"
    try {
        # Unlock again before each build: an hour-long build may outlast an unlock.
        Unlock-LabVault -Inventory $inv -Password $vaultPassword
        & (Join-Path $PSScriptRoot 'Build-LabTemplate.ps1') -Template $key
        $built.Add($key)
    } catch {
        Write-Warning "$key failed: $($_.Exception.Message)"
        $failed.Add("$key ($($_.Exception.Message -replace '\s+', ' '))")
    }
}

# The ledger: commit it, as every pipeline run's last line asks a person to.
$commit = ''
if ($built.Count -gt 0) {
    $ledgerPath = Get-LabLedgerPath
    $dir  = Split-Path $ledgerPath -Parent
    $file = Split-Path $ledgerPath -Leaf
    $env:GIT_TERMINAL_PROMPT = '0'   # no one is there to type a password
    try {
        $changed = & git -C $dir status --porcelain -- $file
        if ($LASTEXITCODE -ne 0) { throw "git status failed in $dir." }
        if ($changed) {
            & git -C $dir add -- $file
            if ($LASTEXITCODE -ne 0) { throw "git add failed in $dir." }
            & git -C $dir commit -m "Scheduled template build: $($built -join ', ')" -- $file
            if ($LASTEXITCODE -ne 0) { throw "git commit failed in $dir." }
            $commit = 'ledger committed'
            if (& git -C $dir remote) {
                & git -C $dir push
                if ($LASTEXITCODE -ne 0) { throw "git push failed in $dir (the commit is made; push it by hand)." }
                $commit += ' and pushed'
            }
        } else { $commit = 'ledger unchanged' }
    } catch {
        $failed.Add("ledger commit ($($_.Exception.Message))")
    }
}

$text = @()
if ($built.Count -gt 0)  { $text += "built: $($built -join ', ')" }
if ($commit)             { $text += $commit }
if ($failed.Count -gt 0) { $text += "FAILED: $($failed -join '; ')" }
Write-Summary ($text -join '; ')
if ($failed.Count -gt 0) { exit 1 }
exit 0
