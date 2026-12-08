#Requires -Version 7.2
<#
.SYNOPSIS
    Builds a new version of a golden template (WIN2022-TEMPLATE or
    WIN11-TEMPLATE) with Packer.

.DESCRIPTION
    Templates are versioned, because VMs are linked clones of the version they
    were built from and Proxmox can't delete a template that has linked clones.
    1. Validates inventory and the site; deletes superseded versions that no VM
       uses any more.
    2. Removes any leftover staging VM, then runs Packer at the template's
       staging VMID (templates.<key>.build.staging_vmid_offset in lab.yaml).
    3. On success: full-clones staging into the next free VMID of the template's
       range as <family>-<YYMMDD>-<NN>, converts it to a template, records it in
       the ledger as current (the previous version becomes superseded), and
       deletes staging.
    New VMs clone the current version; existing VMs keep theirs until they are
    replaced. A failed build changes nothing.

    Runs on the third Thursday of every month, automatically, once a host admin
    has registered the schedule (setup/mgmt/Register-LabTemplateSchedule.ps1,
    which runs Invoke-LabScheduledTemplateBuild.ps1); run it by hand for a new
    site and after critical security updates. Build one template at a time:
    every template family shares the Packer build slot on MGMT.

.PARAMETER Template
    The template to build: a key under templates: in lab.yaml
    (windows_server_2022, windows_11, or any template added later).
    Default: windows_server_2022.

.EXAMPLE
    ./orchestration/Build-LabTemplate.ps1 -Template windows_server_2022   # WIN2022-TEMPLATE
.EXAMPLE
    ./orchestration/Build-LabTemplate.ps1 -Template windows_11            # WIN11-TEMPLATE
#>
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()] [string] $Template = 'windows_server_2022'
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Lab.Orchestration.psm1') -Force -DisableNameChecking

# A transcript, like the other orchestration scripts: a build takes an hour or two, and
# if MGMT restarts meanwhile (Windows Update), this is where to see how far it got.
$runLog = Join-Path 'C:\ProgramData\MidCoastLab\Logs\Orchestration' ("template-$Template-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path (Split-Path $runLog) -Force | Out-Null
Start-Transcript -Path $runLog | Out-Null
trap { try { Stop-Transcript | Out-Null } catch { }; break }
$repo = Get-LabRepoRoot

# A site that borrows its templates doesn't build any: say so before the pre-flight,
# which would fail on the missing borrowed templates instead.
$from = (Get-LabResolvedInventory -NoExport).proxmox.templates_from
if ($null -ne $from) {
    throw "This site takes its templates from the lab at vmid_base $from (site.yaml templates.shared_from); build them there, with that lab's Build-LabTemplate.ps1."
}

# ── Pre-flight: inventory, then the live site ─────────────────────────────
$findings = & (Join-Path $PSScriptRoot 'Test-LabInventory.ps1') -PassThru
if (@($findings | Where-Object Level -eq 'Error').Count -gt 0) { throw 'Inventory validation failed.' }
$site = & (Join-Path $PSScriptRoot 'Test-LabSite.ps1') -PassThru
if (@($site | Where-Object Level -eq 'Error').Count -gt 0) { throw 'Site pre-flight failed; see above.' }

$inv = Get-LabResolvedInventory
Assert-LabNotHandedOver -Inventory $inv
# -Template is checked against the inventory, not a fixed list, so a template
# added to lab.yaml (another Windows edition, Server Core) needs no script change.
$known = @($inv.templates.PSObject.Properties | ForEach-Object Name)
if ($known -notcontains $Template) { throw "Unknown template '$Template'. lab.yaml defines: $($known -join ', ')." }
$tpl = $inv.templates.$Template
if (-not $tpl.build) { throw "templates.$Template has no build section in lab.yaml." }
$node  = $inv.proxmox.node
$stage = [int] $tpl.build.staging_vmid

# The PowerShell 7 installer the build will download (Install-LabSoftware.ps1 makes the
# same choice): check it exists now, not half an hour in, after the update passes.
$pwshWant = [string] $tpl.build.software_versions.powershell
$pwshRel  = Get-LabPwshMsiRelease -Version $pwshWant
if ($pwshRel.Unreachable) {
    Write-Warning "Couldn't ask GitHub which PowerShell release to install ($($pwshRel.Unreachable)); the build will try again."
} else {
    $pwshRel.Skipped | ForEach-Object { Write-Host "PowerShell $_ has no win-x64 MSI; skipping it." }
    Write-Host "PowerShell for the template: $($pwshRel.Version)$(if ($pwshWant -in '', 'latest') { ' (latest with an MSI)' })"
}
$token = Get-LabPveToken -Inventory $inv -Purpose packer
# The pre-flight checked only the provisioning token. Check this one now, in
# seconds, before the cleanup and the Packer run (issue #36).
try { $null = Invoke-LabPveApi -Inventory $inv -Token $token -Method GET -Path '/version' }
catch {
    $sa    = $inv.proxmox.service_account
    $id    = "$($sa.user)!$($sa.packer_token_name)"
    $entry = $inv.secrets.entries.proxmox_packer_token
    $why = if ($_.Exception -is [System.UnauthorizedAccessException]) {
        "Proxmox rejected it (401): its secret in the vault doesn't match the node (mistyped, or the token was re-created by proxmox-setup.sh after a teardown, or deleted)."
    } else { $_.Exception.Message }
    throw ("The Packer token '$id' doesn't work. $why`n" +
        "Its secret is in vault $($inv.secrets.vault), entry '$entry'. Replace it with the secret from the Packer line ($id) in the node's $(Get-LabNodeSecretsFile -Inventory $inv) (only the part after ' : '):`n" +
        "  $(Get-LabVaultReplaceCommand -Inventory $inv -Entry $entry)`n" +
        "If that file was shredded, delete the token '$($sa.packer_token_name)' of $($sa.user) on the node (web UI: Datacenter > Permissions > API Tokens), run proxmox-setup.sh again (it creates the token and prints its new secret), and paste that secret the same way.")
}

# Free the range first: delete versions no VM uses any more.
Remove-LabUnusedTemplates -Inventory $inv -Token $token
$templates = @(Get-LabTemplateVersions -Path (Get-LabLedgerPath))
$previous  = Get-LabCurrentTemplate -Family $tpl.template_name -Templates $templates
$version   = New-LabTemplateVersion -Inventory $inv -Key $Template -Templates $templates -Token $token
$final     = [int] $version.vmid
Write-Host "Building $($version.name) (VMID $final)$(if ($previous) { "; current is $($previous.name)" })"

# Packer's cd_content needs an ISO tool; on Windows that's oscdimg (ADK Deployment Tools).
if (-not (Get-Command oscdimg.exe -ErrorAction SilentlyContinue)) {
    $adk = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe' -ErrorAction SilentlyContinue
    if (-not $adk) { throw 'oscdimg.exe not found. Install the Windows ADK Deployment Tools (setup/mgmt/Install-MgmtTools.ps1 does; runbook step 5).' }
    $env:PATH = "$($adk.DirectoryName);$env:PATH"
}

# ── Clean up a staging VM from an earlier failed run ──────────────────────
$left = Test-LabPveVm -Inventory $inv -Token $token -VmId $stage
if ($left) {
    # Only ever delete a VM that is provably this lab's leftover build.
    $isBuild = $left.name -like '*-BUILD-*' -or $left.name -eq "$($tpl.template_name)-STAGING"   # Packer renames it on success
    if (@(([string] $left.tags) -split '[;,\s]+') -notcontains $inv.proxmox.tag -or -not $isBuild) {
        throw "VMID $stage holds '$($left.name)', which isn't a MidCoast Lab build VM; refusing to delete it. Check proxmox.vmid_base in site.yaml."
    }
    Write-Host "Removing leftover staging VM $stage"
    $vm = Invoke-LabPveApi -Inventory $inv -Token $token -Method GET -Path "/nodes/$node/qemu/$stage/status/current"
    if ($vm.status -eq 'running') {
        Wait-LabPveTask -Inventory $inv -Token $token -Upid (Invoke-LabPveApi -Inventory $inv -Token $token -Method POST -Path "/nodes/$node/qemu/$stage/status/stop")
    }
    Wait-LabPveTask -Inventory $inv -Token $token -Upid (Invoke-LabPveApi -Inventory $inv -Token $token -Method DELETE -Path "/nodes/$node/qemu/${stage}?purge=1&destroy-unreferenced-disks=1")
}

# ── Packer ────────────────────────────────────────────────────────────────
# Secrets reach Packer as PKR_VAR_* environment variables for this process
# only, and are removed again whatever happens.
$env:PKR_VAR_proxmox_token_secret = ($token -split '=', 2)[1]
$env:PKR_VAR_local_admin_password = Get-LabSecretText -Inventory $inv -Name $inv.secrets.entries.local_administrator
$env:PKR_VAR_template_key         = $Template
$env:PKR_VAR_inventory_path       = Get-LabResolvedPath   # resolved lab.yaml + site.yaml
$packerDir = Join-Path $repo 'packer/windows'
$log = Join-Path $inv.logging.path ("Orchestration/packer-{0}.log" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Path (Split-Path $log) -Force | Out-Null
try {
    Push-Location $packerDir
    & packer init .
    if ($LASTEXITCODE -ne 0) { throw 'packer init failed.' }
    & packer validate .
    if ($LASTEXITCODE -ne 0) { throw 'packer validate failed.' }
    $env:PACKER_LOG = '1'; $env:PACKER_LOG_PATH = $log
    # Packer can't say why it never reaches WinRM, and deletes the VM when it gives up (issue #36).
    Write-Host ("If Packer waits at ""Waiting for WinRM"" for more than ~30 min: open VM $stage's console in Proxmox (node $node), " +
        "run ipconfig, and read C:\Windows\Temp\build-bootstrap.log. Do it before the 2 h timeout, because Packer deletes the VM on failure.")
    & packer build -on-error=cleanup .
    if ($LASTEXITCODE -ne 0) { throw "packer build failed; nothing changed$(if ($previous) { " ($($previous.name) is still current)" }). Log: $log" }
} finally {
    Pop-Location
    Remove-Item Env:\PKR_VAR_proxmox_token_secret, Env:\PKR_VAR_local_admin_password, Env:\PKR_VAR_template_key, Env:\PKR_VAR_inventory_path, Env:\PACKER_LOG, Env:\PACKER_LOG_PATH -ErrorAction SilentlyContinue
}

# ── Staging -> new template version ───────────────────────────────────────
# Clone, convert, tag, then record in the ledger. If anything fails before the
# ledger is written, the half-made version is removed again so the range never
# holds a template the ledger doesn't know.
$recorded = $false
try {
    Write-Host "Cloning staging $stage -> $final ($($version.name))"
    $upid = Invoke-LabPveApi -Inventory $inv -Token $token -Method POST -Path "/nodes/$node/qemu/$stage/clone" -Body @{
        newid   = $final
        name    = $version.name
        full    = 1
        storage = $inv.proxmox.storage.templates
        pool    = $inv.proxmox.pool
    }
    Wait-LabPveTask -Inventory $inv -Token $token -Upid $upid
    Wait-LabPveTask -Inventory $inv -Token $token -Upid (Invoke-LabPveApi -Inventory $inv -Token $token -Method POST -Path "/nodes/$node/qemu/$final/template")

    # No NIC on the template: Proxmox checks SDN.Use on the SOURCE's bridges when cloning,
    # so a NIC on this lab's bridge would stop other labs from cloning it (and granting
    # them this bridge would let them onto this lab's network). Terraform gives every
    # clone its NIC on its own lab's bridge (network_device), as it always has.
    $desc = "$($tpl.operating_system) golden image $($version.name). Built $(Get-Date -Format 'yyyy-MM-dd HH:mm') from platform $(Get-LabPlatformVersion). Managed by Build-LabTemplate.ps1 of the lab at vmid_base $($inv.proxmox.vmid_base); deleted automatically once superseded and unused. Site-neutral: other labs on this node may borrow it (templates.shared_from)."
    $null = Invoke-LabPveApi -Inventory $inv -Token $token -Method PUT -Path "/nodes/$node/qemu/$final/config" -Body @{ description = $desc; tags = "$($inv.proxmox.tag);template;$($tpl.build.tag);$(Get-LabNeutralTag)"; delete = 'net0' }

    # Record it: the new version is current, the previous one superseded.
    # Re-read first: the build took an hour, and the ledger may have changed.
    $templates = @(Get-LabTemplateVersions -Path (Get-LabLedgerPath))
    $now = (Get-Date).ToUniversalTime().ToString('o')
    foreach ($t in $templates) {
        if ($t.family -eq $tpl.template_name -and $t.state -eq 'current') {
            $t.state = 'superseded'
            $t | Add-Member -NotePropertyName updated_utc -NotePropertyValue $now -Force
        }
    }
    $templates += $version
    Save-LabLedger -Instances @(Get-LabInstances -Path (Get-LabLedgerPath)) -Templates $templates
    $recorded = $true
} finally {
    if (-not $recorded) {
        $half = Test-LabPveVm -Inventory $inv -Token $token -VmId $final
        if ($half -and $half.name -eq $version.name) {
            Write-Warning "Build failed after cloning; removing the unrecorded $($version.name) (VMID $final)."
            try { Wait-LabPveTask -Inventory $inv -Token $token -Upid (Invoke-LabPveApi -Inventory $inv -Token $token -Method DELETE -Path "/nodes/$node/qemu/${final}?purge=1&destroy-unreferenced-disks=1") }
            catch { Write-Warning "Couldn't remove VMID ${final}: $($_.Exception.Message). Delete it by hand." }
        }
    }
}

Write-Host "Removing staging VM $stage"
Wait-LabPveTask -Inventory $inv -Token $token -Upid (Invoke-LabPveApi -Inventory $inv -Token $token -Method DELETE -Path "/nodes/$node/qemu/${stage}?purge=1&destroy-unreferenced-disks=1")

# The previous version goes as soon as nothing is cloned from it.
Remove-LabUnusedTemplates -Inventory $inv -Token $token

Write-Host "$($version.name) is ready at VMID $final and is now the current $($tpl.template_name)." -ForegroundColor Green
Write-LabCommitHint -Message "Template $($version.name)"
Stop-Transcript | Out-Null
