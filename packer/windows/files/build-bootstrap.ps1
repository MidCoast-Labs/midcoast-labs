<#
.SYNOPSIS
    First-logon script of the Packer BUILD VM (from the generated answer CD).

.DESCRIPTION
    Runs once, inside the build VM, before Packer connects: installs the VirtIO
    guest tools (with the QEMU guest agent Packer uses to find the VM's address
    and the balloon service), keeps a Windows client image sysprep-safe and
    unencrypted, and opens a build-only WinRM/HTTPS listener for Packer.
    Initialize-LabRemoting.ps1 replaces that listener on each clone's first boot.

    Packer finds the VM's address through the QEMU guest agent, so a build that
    hangs at "Waiting for WinRM" with no IP is one of: no network adapter
    (NetKVM driver), no DHCP lease on the lab bridge, or no guest agent. This
    script checks each and says which in its log, C:\Windows\Temp\build-bootstrap.log,
    which always ends with the reason if it stopped (issue #36).
#>
$ErrorActionPreference = 'Stop'
Start-Transcript -Path C:\Windows\Temp\build-bootstrap.log -Append
try {

$isClient = (Get-CimInstance -ClassName Win32_OperatingSystem).ProductType -eq 1
$driverOs = if ($isClient) { 'w11' } else { '2k22' }   # the VirtIO CD's folder names (driver_os in lab.yaml)

# ── Network: adapter, then a DHCP lease ───────────────────────────────────
# NetKVM comes from the answer file's WinPE DriverPaths (driver_os), so the
# adapter should be there already; wait for it as proxmox-setup.sh does for MGMT.
$deadline = (Get-Date).AddMinutes(3)
do { $nic = Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | Select-Object -First 1; if (-not $nic) { Start-Sleep 5 } }
until ($nic -or (Get-Date) -gt $deadline)
if (-not $nic) {
    ipconfig /all | Out-String | Write-Host
    throw "No network adapter: the NetKVM driver wasn't installed (VirtIO ISO / driver_os '$driverOs'). Check that the VirtIO ISO (isos in site.yaml) has NetKVM\$driverOs\amd64."
}
Write-Host "Network adapter: $($nic.Name) ($($nic.InterfaceDescription))"
# The build VM is the only lab VM that relies on the router's DHCP (MGMT-00 is
# static), so it may be the first to find DHCP missing. Warn and carry on: a
# late lease still lets Packer connect.
$deadline = (Get-Date).AddMinutes(5)
do {
    $lease = Get-NetIPAddress -InterfaceIndex $nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.PrefixOrigin -eq 'Dhcp' -and $_.IPAddress -notlike '169.254.*' } | Select-Object -First 1
    if (-not $lease) { Start-Sleep 5 }
} until ($lease -or (Get-Date) -gt $deadline)
if ($lease) { Write-Host "DHCP address: $($lease.IPAddress)/$($lease.PrefixLength)" }
else { Write-Warning "No DHCP address on the lab bridge after 5 minutes. Check the router's DHCP (runbook step 1, Router on the lab bridge). Packer can't connect until the VM gets an address." }
ipconfig /all | Out-String | Write-Host

Get-NetConnectionProfile | Set-NetConnectionProfile -NetworkCategory Private

# Windows client only: keep the image sysprep-safe and unencrypted.
#  - Store app auto-updates install per-user packages that make sysprep fail.
#  - Automatic device encryption would BitLocker every clone (TPM present).
# Registry keys: create only when missing. New-Item -Force on an existing key
# deletes and recreates it, which fails on protected keys such as
# Control\BitLocker ("Cannot delete a subkey tree") and would wipe its values.
# These tweaks must never stop the build: the guest tools and WinRM below are
# what Packer waits for, and Finalize-Template refuses an encrypted image anyway.
if ($isClient) { try {
    if (-not (Test-Path 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore')) { New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' | Out-Null }
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore' -Name AutoDownload -Value 2 -Type DWord
    if (-not (Test-Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent')) { New-Item -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' | Out-Null }
    Set-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\CloudContent' -Name DisableWindowsConsumerFeatures -Value 1 -Type DWord
    if (-not (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker')) { New-Item -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker' | Out-Null }
    Set-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker' -Name PreventDeviceEncryption -Value 1 -Type DWord
} catch { Write-Warning "Client image tweaks incomplete: $($_.Exception.Message)" } }

$guestTools = Get-PSDrive -PSProvider FileSystem |
    ForEach-Object { Join-Path $_.Root 'virtio-win-guest-tools.exe' } |
    Where-Object { Test-Path $_ } |
    Select-Object -First 1
if (-not $guestTools) { throw 'virtio-win-guest-tools.exe not found on any drive.' }
$p = Start-Process -FilePath $guestTools -ArgumentList '/install', '/quiet', '/norestart' -Wait -PassThru
if ($p.ExitCode -notin 0, 3010) { throw "virtio-win-guest-tools.exe /install failed with exit code $($p.ExitCode)." }
Write-Host "VirtIO guest tools: exit $($p.ExitCode)"

# Packer asks the guest agent for this VM's address; without it, it never connects.
$qga = Get-Service -Name QEMU-GA -ErrorAction SilentlyContinue
if (-not $qga) { throw "QEMU guest agent not installed: Packer can't find this VM's address. Check the VirtIO ISO (isos in site.yaml)." }
Set-Service -Name QEMU-GA -StartupType Automatic
Start-Service -Name QEMU-GA
Write-Host "QEMU guest agent: $((Get-Service -Name QEMU-GA).Status)"

# Memory ballooning needs the balloon driver (installed above) and its service,
# which reports guest memory to Proxmox. Make sure the service is there, and
# install it from the VirtIO CD if the guest tools didn't.
$balloon = Get-Service -Name BalloonService -ErrorAction SilentlyContinue
if (-not $balloon) {
    $blnsvr = Get-PSDrive -PSProvider FileSystem |
        ForEach-Object { Join-Path $_.Root "Balloon\$driverOs\amd64\blnsvr.exe" } |
        Where-Object { Test-Path $_ } |
        Select-Object -First 1
    if (-not $blnsvr) { throw "Balloon service missing and Balloon\$driverOs\amd64\blnsvr.exe not found on the VirtIO CD." }
    $dest = Join-Path $env:ProgramFiles 'Balloon'
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item $blnsvr $dest -Force
    & (Join-Path $dest 'blnsvr.exe') -i
    $balloon = Get-Service -Name BalloonService -ErrorAction Stop
}
Set-Service -Name BalloonService -StartupType Automatic

# Build-only WinRM/HTTPS. Initialize-LabRemoting.ps1 removes all of this on
# each clone's first boot and replaces it with a locked-down listener.
Enable-PSRemoting -SkipNetworkProfileCheck -Force
Set-Service -Name WinRM -StartupType Automatic
$cert = New-SelfSignedCertificate -DnsName $env:COMPUTERNAME -CertStoreLocation Cert:\LocalMachine\My -FriendlyName 'Packer build WinRM'
Get-ChildItem WSMan:\localhost\Listener | Where-Object { $_.Keys -contains 'Transport=HTTPS' } | Remove-Item -Recurse -Force
New-Item -Path WSMan:\localhost\Listener -Transport HTTPS -Address * -CertificateThumbPrint $cert.Thumbprint -Force | Out-Null
Set-Item WSMan:\localhost\Service\Auth\Basic -Value $true
Set-Item WSMan:\localhost\MaxTimeoutms -Value 1800000
New-NetFirewallRule -Name 'WinRM-HTTPS-Build' -DisplayName 'WinRM HTTPS (Packer build)' `
    -Direction Inbound -Protocol TCP -LocalPort 5986 -Action Allow -Profile Any | Out-Null
Write-Host 'Build bootstrap complete: WinRM/HTTPS listening on 5986.'

} catch {
    Write-Host "BUILD BOOTSTRAP FAILED: $_"
    throw
} finally {
    Stop-Transcript
}
