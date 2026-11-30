#Requires -Version 7.2
<#
.SYNOPSIS
    Writes a diagnostics report that is safe to paste into a public issue:
    versions, inventory findings, the ledger's shape and a run log's tail,
    with the site's own values replaced by placeholders.

.DESCRIPTION
    Runs on the active MGMT (from C:\MidCoastLab\repo), or on a workstation
    with $env:MIDCOAST_LAB_SITE set. Read-only: it changes nothing, writes no
    transcript, and without -Live never touches the vault, so it never asks
    for the master password.

    It collects:
      Versions   release and compatibility version (lab.yaml), git describe of
                 the checkout, PowerShell, terraform, packer, git, the Terraform
                 providers in terraform/.terraform.lock.hcl, powershell-yaml, and
                 CERT's version (read as text from its module; CERT isn't loaded)
      Inventory  Test-LabInventory.ps1's findings: level, rule, message
      Site       Test-LabSite.ps1's findings, only with -Live
      Ledger     each instance's role, slot, sequence, state, origin, dc_mode,
                 clone_mode, build date and VMID offset; each template version's
                 family, sequence and state. No names, addresses or owners.
      Run log    with -LastRun or -Log: the last -Tail lines of a transcript in
                 Logs\Orchestration, without its Username, RunAs User, Machine,
                 Host Application and Process ID lines

    Then, on every line:
      1. The site's own values (site.yaml: site name and slug, AD domain and
         its DN, NetBIOS name, tenant, administrators and their names, Proxmox
         cluster, node, endpoint, bridge, storage, pool, role, tag and user, ISO
         names, gateway, DNS forwarders, NTP, remote_desktop_from) and this
         account's user name, domain and profile path become placeholders such
         as <site>, <domain>, <admin-1>, <pve-node>. Product and Proxmox
         defaults (local, local-lvm, vmbr0, vmbr1, pool.ntp.org, lab.yaml's
         pool, role, tag and user) and product accounts (svc-labdeploy,
         svc-domainjoin) stay as they are: they identify nobody.
      2. Addresses in the lab subnet become <subnet>.<host> (.10 is still DC
         slot A); the subnet itself <subnet>/<prefix>; any other IPv4 address
         <ip>.
      3. VMIDs, after vmid, VMID, "VM ", /qemu/ or /lxc/, become <vmid+N>.
         Other numbers are left alone.
      4. A line that matches a secret pattern (before or after redaction) or a
         pattern in the site's deny.txt is dropped and counted. Neither the
         line nor the pattern is printed. These are the same patterns, matched
         the same way, as Test-LabPublicTree.ps1.

    The report starts with a header saying it is redacted and how many lines
    were dropped. Redaction only knows the values in site.yaml: read the
    report before posting it. A value it misses is what deny.txt is for.

.PARAMETER OutFile
    Write the report here (UTF-8) instead of to the console.

.PARAMETER LastRun
    Include the tail of the newest run log in Logs\Orchestration.

.PARAMETER Log
    Include the tail of this run log: a file name in Logs\Orchestration
    (e.g. phase1-20261130-101500.txt), not a path.

.PARAMETER Tail
    How many lines of the run log to include.

.PARAMETER Live
    Also run Test-LabSite.ps1 and include its findings. It reads the Proxmox
    token from the vault, so it may ask for the vault's master password; the
    token is never part of the report.

.PARAMETER SitePath
    site.yaml. Default: the site folder's (site/site.yaml, the folder in
    $env:MIDCOAST_LAB_SITE, or the old inventory/site.yaml).

.PARAMETER LedgerPath
    The ledger. Default: instances.yaml in the same site folder.

.PARAMETER DenyPath
    The deny list. Default: deny.txt in the same site folder, if there is one.

.PARAMETER LogRoot
    The folder of run logs. Default: Orchestration under lab.yaml's
    handover.logs_path (C:\ProgramData\MidCoastLab\Logs\Orchestration).

.PARAMETER CertPath
    Where CERT is installed. Default: lab.yaml's handover.cert_path.

.EXAMPLE
    ./tools/Get-LabDiagnostics.ps1 -LastRun -OutFile diag.txt
.EXAMPLE
    ./tools/Get-LabDiagnostics.ps1 -Log phase1-20261130-101500.txt -Tail 400 -Live -OutFile diag.txt
#>
[CmdletBinding()]
param(
    [string] $OutFile,
    [switch] $LastRun,
    [string] $Log,
    [ValidateRange(1, 100000)] [int] $Tail = 200,
    [switch] $Live,
    [string] $SitePath,
    [string] $LedgerPath,
    [string] $DenyPath,
    [string] $LogRoot,
    [string] $CertPath
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $repo 'platform/modules/Lab.Inventory/Lab.Inventory.psm1') -Force -DisableNameChecking
Import-Module powershell-yaml -ErrorAction Stop

if ($LastRun -and $Log) { throw 'Use -LastRun or -Log, not both.' }
if ($Log -and ($Log -ne [IO.Path]::GetFileName($Log) -or $Log -match '[\\/:]' -or $Log -in '.', '..')) {
    throw "-Log takes a run log's file name in Logs\Orchestration (e.g. phase1-20261130-101500.txt), not a path."
}

# ── Inputs ────────────────────────────────────────────────────────────────
$labPath = Join-Path $repo 'inventory/lab.yaml'
$product = Get-LabInventory -Path $labPath
if (-not $SitePath)   { $SitePath   = Get-LabSiteFile -RepoRoot $repo -Name site 3>$null }
if (-not $LedgerPath) { $LedgerPath = Join-Path (Split-Path $SitePath -Parent) 'instances.yaml' }
$denyFromSite = $false
if (-not $DenyPath) { $DenyPath = Join-Path (Split-Path $SitePath -Parent) 'deny.txt'; $denyFromSite = $true }
if (-not (Test-Path $SitePath)) { throw "site.yaml not found ($SitePath). Without it there is nothing to redact with, so no report is written." }
# The site's values come straight from site.yaml, with the same defaults and
# {site} substitution as Resolve-LabInventory, so a site.yaml that doesn't
# resolve (a bad subnet, a missing value) can still be reported on.
$site = Get-LabInventory -Path $SitePath

$handover = @($product.servers | Where-Object role -eq 'MGMT')[0].handover
# [IO.Path]::Combine, not Join-Path: Join-Path refuses a drive (C:) that this machine doesn't have.
if (-not $LogRoot)  { $LogRoot  = [IO.Path]::Combine([string] $handover.logs_path, 'Orchestration') }
if (-not $CertPath) { $CertPath = [string] $handover.cert_path }

$denyFiles = @()
if (Test-Path $DenyPath) { $denyFiles += $DenyPath }
elseif (-not $denyFromSite) { throw "Deny list not found: $DenyPath" }
$secretPatterns = @(Get-LabSecretPattern)
$denyPatterns   = @(Get-LabDenyPattern -Path $denyFiles)

# ── Redaction table: the site's own values -> placeholders ─────────────────
$keep = @('local', 'local-lvm', 'vmbr0', 'vmbr1', 'pool.ntp.org',
          'proxmox',     # a cluster named after the product identifies nobody, and "Proxmox" is in many messages
          [string] $product.proxmox.pool, [string] $product.proxmox.role, [string] $product.proxmox.tag,
          [string] $product.proxmox.service_account.user) +
        @($product.identity.service_accounts | ForEach-Object { [string] $_.name })
$values = [System.Collections.Generic.List[object]]::new()
function Add-Value([string] $Value, [string] $Placeholder) {
    if (-not $Value -or -not $Value.Trim()) { return }
    $Value = $Value.Trim()
    if ($keep -contains $Value) { return }   # -contains is case-insensitive
    if (@($values | Where-Object { $_.Value -eq $Value }).Count) { return }   # the first placeholder wins
    $values.Add([pscustomobject]@{ Value = $Value; Placeholder = $Placeholder })
}
$slug = ConvertTo-LabSiteSlug ([string] $site.site.name)
Add-Value $site.site.name '<site>'
Add-Value $slug '<site-slug>'
$ad = $site.identity.active_directory
Add-Value $ad.domain '<domain>'
if ($ad.domain) { Add-Value ((([string] $ad.domain) -split '\.' | ForEach-Object { "DC=$_" }) -join ',') '<domain-dn>' }
Add-Value $ad.netbios '<netbios>'
Add-Value $site.identity.entra.tenant_domain '<tenant>'
$suffix = [string] $product.identity.administrative_model.account_suffix
$n = 0
foreach ($a in @($site.identity.administrators)) {
    if (-not $a) { continue }
    $n++
    if ($a.username) { Add-Value "$($a.username)$suffix" "<admin-$n>$suffix" }
    Add-Value $a.username "<admin-$n>"
    Add-Value $a.given_name "<admin-$n-given>"
    Add-Value $a.surname "<admin-$n-surname>"
}
$pve = $site.proxmox
Add-Value $pve.cluster '<pve-cluster>'
Add-Value $pve.node '<pve-node>'
if ($pve.endpoint) {
    Add-Value ([string] $pve.endpoint).TrimEnd('/') '<pve-endpoint>'
    try { $h = ([uri] [string] $pve.endpoint).Host; if ($h -notmatch '^[\d.]+$') { Add-Value $h '<pve-host>' } } catch { }
}
Add-Value $pve.bridge '<bridge>'
if ($pve.storage) {
    Add-Value $pve.storage.templates '<storage-templates>'
    Add-Value $pve.storage.virtual_machines '<storage-vms>'
    Add-Value $pve.storage.iso_repository '<storage-isos>'
}
foreach ($k in 'pool', 'role', 'tag') {
    $v = if ($pve.$k) { [string] $pve.$k } else { [string] $product.proxmox.$k }
    Add-Value $v.Replace('{site}', $slug) "<pve-$k>"
}
$u = if ($pve.service_account -and $pve.service_account.user) { [string] $pve.service_account.user } else { [string] $product.proxmox.service_account.user }
Add-Value $u.Replace('{site}', $slug) '<pve-user>'
if ($site.isos) {
    foreach ($p in $site.isos.PSObject.Properties) {
        Add-Value $p.Value "<iso-$($p.Name)>"
        Add-Value (([string] $p.Value) -split '[/:]')[-1] "<iso-$($p.Name)>"
    }
}
$net = $site.network
Add-Value $net.gateway '<gateway>'
$i = 0; foreach ($v in @($net.dns_forwarders)) { $i++; Add-Value $v "<dns-$i>" }
$i = 0; foreach ($v in @($net.ntp)) { $i++; Add-Value $v "<ntp-$i>" }
$i = 0; foreach ($v in @($net.remote_desktop_from)) { $i++; Add-Value $v "<rdp-from-$i>" }
# This account: on MGMT usually an administrator (already above), on a workstation not.
Add-Value $env:USERPROFILE '<user-profile>'
Add-Value $env:HOME '<user-profile>'
Add-Value $env:USERDOMAIN '<user-domain>'
Add-Value $env:USERNAME '<user>'
Add-Value $env:USER '<user>'

# One pass, longest value first, so a value is never matched inside another
# value's placeholder. Bounded so a value matches only as a whole word: not
# inside a longer name (pve01 in pve010, jdoe in jdoe2), but still as the end
# of a name (DC-261023-00.ad.example.com).
$sorted = @($values | Sort-Object { $_.Value.Length } -Descending)
$lookup = @{}
foreach ($v in $sorted) { $lookup[$v.Value.ToLowerInvariant()] = $v.Placeholder }
$siteRegex = if ($sorted.Count) {
    [regex]::new('(?<![\w-])(?:' + (($sorted | ForEach-Object { [regex]::Escape($_.Value) }) -join '|') + ')(?![\w-])',
        [Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

# ── Addresses ─────────────────────────────────────────────────────────────
function ConvertTo-UInt32([string] $Ip) {
    $b = ([System.Net.IPAddress]::Parse($Ip)).GetAddressBytes()
    [Array]::Reverse($b)
    [BitConverter]::ToUInt32($b, 0)
}
$subnetNet = $null; $subnetMask = $null; $subnetBits = $null
if ("$($net.subnet)" -match '^(\d{1,3}(?:\.\d{1,3}){3})/(\d{1,2})$') {
    try {
        $subnetBits = [int] $Matches[2]
        $subnetMask = [uint32] (([uint64] 4294967295 -shl (32 - $subnetBits)) -band [uint64] 4294967295)
        $subnetNet  = (ConvertTo-UInt32 $Matches[1]) -band $subnetMask
    } catch { $subnetNet = $null }
}
$ipRegex = [regex] '(?<![\d.])(\d{1,3}(?:\.\d{1,3}){3})(?:/(\d{1,2}))?(?![\d]|\.\d)'

# ── VMIDs ─────────────────────────────────────────────────────────────────
$vmidBase = if ("$($pve.vmid_base)" -match '^\d+$') { [int] $pve.vmid_base } else { $null }
# The lab's block: the highest offset lab.yaml uses, plus one.
$offsets = @(foreach ($s in @($product.servers)) { $s.vmid_offset; foreach ($sl in @($s.slots)) { if ($sl) { $sl.vmid_offset } } }) +
           @(foreach ($t in $product.templates.PSObject.Properties.Value) { $t.vmid_offsets.last; if ($t.build) { $t.build.staging_vmid_offset } })
$vmidSpan = 1 + [int] (@($offsets | Where-Object { "$_" -match '^\d+$' } | ForEach-Object { [int] $_ }) | Measure-Object -Maximum).Maximum
$vmidRegex = [regex] '(?<ctx>(?i:(?<![\w-])vmid)["'']?\s*[:=]?\s*["'']?|(?<![\w-])VM\s+|/(?i:qemu|lxc)/)(?<id>\d+)(?!\d)'
function ConvertTo-VmidText([int] $Id) {
    if ($null -ne $vmidBase -and $Id -ge $vmidBase -and $Id -lt $vmidBase + $vmidSpan) { "<vmid+$($Id - $vmidBase)>" } else { "$Id" }
}

function Get-RedactedLine([string] $Line) {
    # 1. site values
    if ($siteRegex) { $Line = $siteRegex.Replace($Line, { param($m) $lookup[$m.Value.ToLowerInvariant()] }) }
    # 2. addresses
    $Line = $ipRegex.Replace($Line, {
        param($m)
        $ip = $m.Groups[1].Value; $prefix = $m.Groups[2].Value
        $octets = $ip.Split('.') | ForEach-Object { [int] $_ }
        if (@($octets | Where-Object { $_ -gt 255 }).Count) { return $m.Value }   # a version number, not an address
        $tail = if ($prefix) { "/$prefix" } else { '' }
        if ($null -ne $subnetNet) {
            $v = ConvertTo-UInt32 $ip
            if (($v -band $subnetMask) -eq $subnetNet) {
                if ($v -eq $subnetNet -and $prefix) { return "<subnet>$tail" }
                return "<subnet>.$($v - $subnetNet)$tail"
            }
        }
        "<ip>$tail"
    })
    # 3. VMIDs
    $Line = $vmidRegex.Replace($Line, { param($m) $m.Groups['ctx'].Value + (ConvertTo-VmidText ([int] $m.Groups['id'].Value)) })
    $Line
}

# ── Collect ───────────────────────────────────────────────────────────────
$report = [System.Collections.Generic.List[string]]::new()
function Add-Line([string] $Text) { foreach ($l in ($Text -split "`r?`n")) { $report.Add($l) } }
function Add-Section([string] $Title) { if ($report.Count) { $report.Add('') }; $report.Add("== $Title ==") }
function Get-ToolVersion([string] $Name, [string[]] $VersionArgs) {
    if (-not (Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue)) { return 'not found' }
    try { $o = @(& $Name @VersionArgs 2>$null) | Where-Object { "$_".Trim() } | Select-Object -First 1; if ($o) { "$o".Trim() } else { 'unknown' } }
    catch { 'unknown' }
}

Add-Section 'Versions'
$labText = Get-Content -Path $labPath -Raw
$release = if ($labText -match '(?m)^release:\s*"?([A-Za-z0-9-]+)') { $Matches[1] } else { 'unknown' }
$compat  = if ($labText -match '(?m)^version:\s*"?([0-9.]+)') { $Matches[1] } else { 'unknown' }
Add-Line "Release:        $release (compatibility $compat)"
$describe = if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) { @(& git -C $repo describe --tags --always --dirty 2>$null)[0] } else { $null }
Add-Line "Checkout:       $(if ($describe) { $describe } else { 'not a git checkout' })"
Add-Line "PowerShell:     $($PSVersionTable.PSVersion) ($($PSVersionTable.OS))"
Add-Line "terraform:      $(Get-ToolVersion terraform @('-version'))"
Add-Line "packer:         $(Get-ToolVersion packer @('version'))"
Add-Line "git:            $(Get-ToolVersion git @('--version'))"
$lock = Join-Path $repo 'terraform/.terraform.lock.hcl'
if (Test-Path $lock) {
    $providers = [regex]::Matches((Get-Content -Path $lock -Raw), '(?s)provider\s+"([^"]+)"\s*\{.*?\bversion\s*=\s*"([^"]+)"')
    if ($providers.Count) { foreach ($p in $providers) { Add-Line "provider:       $($p.Groups[1].Value) $($p.Groups[2].Value)" } }
    else { Add-Line 'providers:      none in terraform/.terraform.lock.hcl' }
} else { Add-Line 'providers:      no terraform/.terraform.lock.hcl (terraform init has not run in this checkout)' }
$yamlMod = @(Get-Module -ListAvailable powershell-yaml | Sort-Object Version -Descending)[0]
Add-Line "powershell-yaml: $(if ($yamlMod) { $yamlMod.Version } else { 'not installed' })"
$certModule = if ($CertPath) { [IO.Path]::Combine($CertPath, 'src', 'Cert', 'Cert.psm1') } else { $null }
$certVersion = 'not installed'
if ($certModule -and (Test-Path $certModule)) {
    $line = Select-String -Path $certModule -Pattern '^\s*\$script:CertVersion\s*=\s*[''"]([^''"]+)[''"]' -List
    $certVersion = if ($line) { $line.Matches[0].Groups[1].Value } else { 'installed, version unknown' }
}
Add-Line "CERT:           $certVersion"

Add-Section 'Inventory findings (Test-LabInventory.ps1)'
try {
    $found = @(& (Join-Path $repo 'orchestration/Test-LabInventory.ps1') -SitePath $SitePath -LedgerPath $LedgerPath -PassThru 6>$null 3>$null)
    if ($found.Count -eq 0) { Add-Line 'No findings.' }
    foreach ($f in $found) { Add-Line "$($f.Level): $($f.Rule): $($f.Message)" }
} catch { Add-Line "Test-LabInventory.ps1 failed: $($_.Exception.Message)" }

Add-Section 'Site findings (Test-LabSite.ps1)'
if ($Live) {
    [Console]::Error.WriteLine('Get-LabDiagnostics: -Live runs Test-LabSite.ps1, which may ask for the vault''s master password; the token is not included in the report.')
    try {
        $found = @(& (Join-Path $repo 'orchestration/Test-LabSite.ps1') -PassThru 6>$null 3>$null)
        if ($found.Count -eq 0) { Add-Line 'No findings.' }
        foreach ($f in $found) { Add-Line "$($f.Level): $($f.Area): $($f.Message)" }
    } catch { Add-Line "Test-LabSite.ps1 failed: $($_.Exception.Message)" }
} else {
    Add-Line 'Not collected (use -Live). The run log tail shows the findings from the last phase.'
}

Add-Section 'Ledger (roles, slots, states; no names or addresses)'
if (Test-Path $LedgerPath) {
    try {
        $ledger = Get-LabInventory -Path $LedgerPath
        $inst = @($ledger.instances | Where-Object { $_ })
        $tmpl = @($ledger.templates | Where-Object { $_ })
        Add-Line "Instances: $($inst.Count)"
        foreach ($x in $inst) {
            $parts = foreach ($k in 'role', 'slot', 'sequence', 'state', 'origin', 'dc_mode', 'clone_mode', 'build_date') {
                if ($null -ne $x.$k -and "$($x.$k)" -ne '') { "${k}=$($x.$k)" }
            }
            if ("$($x.vmid)" -match '^\d+$') { $parts = @($parts) + "vmid=$(ConvertTo-VmidText ([int] $x.vmid))" }
            Add-Line "  $($parts -join ' ')"
        }
        Add-Line "Template versions: $($tmpl.Count)"
        foreach ($x in $tmpl) {
            $parts = foreach ($k in 'family', 'sequence', 'state') { if ($null -ne $x.$k -and "$($x.$k)" -ne '') { "${k}=$($x.$k)" } }
            Add-Line "  $($parts -join ' ')"
        }
    } catch { Add-Line "The ledger can't be read: $($_.Exception.Message)" }
} else { Add-Line 'No ledger (instances.yaml) in the site folder.' }

Add-Section 'Run log'
if ($LastRun -or $Log) {
    $file = $null
    if ($Log) {
        $file = [IO.Path]::Combine($LogRoot, $Log)
        if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { Add-Line "Run log $Log not found in Logs\Orchestration."; $file = $null }
    } else {
        $file = if (Test-Path $LogRoot) { @(Get-ChildItem -Path $LogRoot -Filter '*.txt' -File | Sort-Object LastWriteTimeUtc -Descending)[0] } else { $null }
        if (-not $file) { Add-Line 'No run logs in Logs\Orchestration.' } else { $file = $file.FullName }
    }
    if ($file) {
        Add-Line "$([IO.Path]::GetFileName($file)), last $Tail line(s) (transcript identity lines left out):"
        foreach ($l in @(Get-Content -LiteralPath $file -Tail $Tail)) {
            if ($l -match '^\s*(Username|RunAs User|Machine|Host Application|Process ID):') { continue }
            $report.Add($l)
        }
    }
} else {
    Add-Line 'Not collected (use -LastRun, or -Log <file name>).'
}

# ── Redact and filter ─────────────────────────────────────────────────────
$out = [System.Collections.Generic.List[string]]::new()
$dropped = 0
foreach ($l in $report) {
    $r = Get-RedactedLine $l
    $hit = $false
    foreach ($p in $secretPatterns) { if ($l -match $p -or $r -match $p) { $hit = $true; break } }
    if (-not $hit) { foreach ($p in $denyPatterns) { if ($r -match $p) { $hit = $true; break } } }
    if ($hit) { $dropped++ } else { $out.Add($r) }
}

$header = @(
    "Redacted by Get-LabDiagnostics (release $release). $dropped line(s) dropped by the deny list / secret patterns. Review before posting."
    $(if ($denyFiles.Count -eq 0) { 'No deny.txt in the site folder: only site.yaml''s values and the secret patterns were applied.' })
    "Placeholders: <site>, <domain>, <admin-1>, <pve-node>, ... stand for this site's values; <subnet>.N is host N of the lab subnet; <vmid+N> is VMID offset N."
) | Where-Object { $_ }
$text = (@($header) + '' + @($out)) -join [Environment]::NewLine

if ($OutFile) {
    Set-Content -Path $OutFile -Value $text -Encoding utf8NoBOM
    [Console]::Error.WriteLine("Get-LabDiagnostics: wrote $OutFile ($dropped line(s) dropped). Read it before posting.")
} else {
    $text
}
