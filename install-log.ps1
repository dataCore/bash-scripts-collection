<#
.SYNOPSIS
    install-log.ps1 - dataCore Fluent Bit log agent setup for Windows Server.

.DESCRIPTION
    Windows counterpart of install-log.sh. If Fluent Bit is missing, the
    script installs the MSI from packages.fluentbit.io (latest release, or
    -FluentBitVersion). Updates are left to the package (installer, winget,
    UniGetUI); this script wires Fluent Bit up so that an update can never
    break the configuration:

    0. Install Fluent Bit if it is not there yet
    1. Detect host IP and VLAN
    2. Prompt for / accept OpenObserve credentials and verify them
    3. Restrict C:\ProgramData\fluent-bit\ (outside the install directory,
       which every package update rewrites) to SYSTEM + Administrators
    4. Write the new config to a staging directory and validate it with
       --dry-run; on failure the current config and the running service
       stay untouched
    5. Stop the service, take over a legacy setup, deploy our config and the
       source configs from logconfs\ (windows always, the rest on demand;
       a channel the host does not have or has disabled is left out)
    6. Point the Windows service at our config via the Service Control
       Manager, restart on failure
    7. Start and check that the agent delivers

    The installer's C:\Program Files\fluent-bit\conf\fluent-bit.conf is NEVER
    used: each update replaces it with the vendor default. A running service
    keeps its config in memory, so an overwritten file only shows at the next
    restart - that silenced dataCoreDC04a twice and dataCoreMail02 once.

    Files owned by this script (C:\ProgramData\fluent-bit\, SYSTEM +
    Administrators only):
      datacore.conf            main config (no secrets)
      datacore-secrets.conf    credentials, ACL SYSTEM + Administrators only
      conf.d\*.conf            inputs/outputs per source
      db\                      event log bookmarks and tail offsets
      storage\                 on-disk buffer (storage.path)
      log\fluent-bit.log       agent log (Log_File)

    Re-running is safe and idempotent: datacore.conf is regenerated from
    scratch. Configs from an older hand-made setup in the install directory
    are moved to C:\ProgramData\fluent-bit\legacy-<timestamp>\, their DB files
    are taken over so no events are shipped twice or skipped. The event log
    inputs (winevtlog) use their own DB files: the bookmarks of the former
    winlog input do not carry over, a new DB starts at the current end.

.PARAMETER O2Host
    OpenObserve endpoint, always the Traefik FQDN (e.g. log.geek.ch).

.PARAMETER User
    OpenObserve ingest user. Prompted when omitted.

.PARAMETER Pass
    OpenObserve ingest password. Prompted (hidden) when omitted.

.PARAMETER Org
    OpenObserve organization (default: default).

.PARAMETER Vlan
    Override the VLAN derived from the third octet of the host IP.

.PARAMETER FluentBitVersion
    Fluent Bit version to install when it is missing (e.g. 5.1.5). Default:
    the latest release on GitHub. Ignored when Fluent Bit is already installed.

.PARAMETER Dc
    Include the Active Directory event logs (logconfs\dc.conf).

.PARAMETER Hmail
    Include the hMailServer logs (logconfs\hmail.conf).

.PARAMETER Ntlm
    Include the NTLM audit log Microsoft-Windows-NTLM/Operational
    (logconfs\ntlm.conf), shipped to the windows_events stream. Independent of
    -Dc: domain controllers and member servers (file servers) both log NTLM.
    Skipped with a warning when the channel is missing or disabled. Re-run
    without -Ntlm to stop shipping it.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install-log.ps1 -O2Host log.geek.ch -Hmail

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install-log.ps1 -O2Host log.geek.ch -Dc

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install-log.ps1 -O2Host log.geek.ch -Dc -Ntlm

.LINK
    https://github.com/dataCore/bash-scripts-collection
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$O2Host,
    [string]$User,
    [string]$Pass,
    [string]$Org = 'default',
    [string]$Vlan,
    [string]$FluentBitVersion,
    [switch]$Dc,
    [switch]$Hmail,
    [switch]$Ntlm
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Accept a pasted URL too: the scripts add https:// themselves, so
# 'https://log.geek.ch/' would otherwise become 'https://https://log.geek.ch/'.
$O2Host = ($O2Host.Trim() -replace '^[a-zA-Z]+://', '').TrimEnd('/')

# --------------- Paths --------------------------------------------------------
$ServiceName = 'fluent-bit'
$FbDir       = Join-Path $env:ProgramFiles 'fluent-bit'
$FbBin       = Join-Path $FbDir 'bin\fluent-bit.exe'
$PkgConfDir  = Join-Path $FbDir 'conf'                 # installer-owned, never written
$DataDir     = Join-Path $env:ProgramData 'fluent-bit'
$DcConf      = Join-Path $DataDir 'datacore.conf'
$SecretsConf = Join-Path $DataDir 'datacore-secrets.conf'
$ConfD       = Join-Path $DataDir 'conf.d'
$DbDir       = Join-Path $DataDir 'db'
$StorageDir  = Join-Path $DataDir 'storage'
$LogDir      = Join-Path $DataDir 'log'
$AgentLog    = Join-Path $LogDir 'fluent-bit.log'
$StageDir    = Join-Path $DataDir 'staging'                # new config until it validated
$SourceDir   = Join-Path $PSScriptRoot 'logconfs'

# Hand-made setups before 2026-10 kept their configs in the install directory
$LegacyConfs = @('datacore.conf', 'datacore.conf.vendor-bak', 'windows.conf', 'dc.conf', 'hmail.conf')

# Source configs selected by the switches. An optional one is skipped when
# none of its channels can be read on this host; a required one stops the run.
$Selected = @('windows.conf')
if ($Dc)    { $Selected += 'dc.conf' }
if ($Hmail) { $Selected += 'hmail.conf' }
if ($Ntlm)  { $Selected += 'ntlm.conf' }
$OptionalConfs = @('ntlm.conf')

# --------------- Helpers ------------------------------------------------------
function Write-Section([string]$Text) {
    Write-Host ''
    Write-Host "> $Text" -ForegroundColor Cyan
    Write-Host ('-' * 60) -ForegroundColor Cyan
}
function Write-Ok([string]$Text)   { Write-Host "  [OK]   $Text" -ForegroundColor Green }
function Write-Info([string]$Text) { Write-Host "  [INFO] $Text" }
function Write-Warn([string]$Text) { Write-Host "  [WARN] $Text" -ForegroundColor Yellow }
function Stop-Script([string]$Text) {
    Write-Host "  [ERR]  $Text" -ForegroundColor Red
    exit 1
}

# UTF-8 without BOM: Windows PowerShell 5.1 would write UTF-16 (>) or a BOM
function Write-TextFile([string]$Path, [string]$Content) {
    [IO.File]::WriteAllText($Path, $Content, (New-Object Text.UTF8Encoding $false))
}

# Restrict a file or directory to SYSTEM and Administrators (plus an optional
# service account), owner Administrators, no inherited entries. A directory
# passes its entries on to everything below it.
function Set-PrivateAcl([string]$Path, [string]$ExtraAccount, [string]$ExtraRights = 'Read') {
    if (Test-Path -LiteralPath $Path -PathType Container) {
        $acl     = New-Object Security.AccessControl.DirectorySecurity
        $inherit = 'ContainerInherit,ObjectInherit'
    } else {
        $acl     = New-Object Security.AccessControl.FileSecurity
        $inherit = 'None'
    }
    $acl.SetAccessRuleProtection($true, $false)
    $acl.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
    foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {   # SYSTEM, Administrators
        $id = (New-Object Security.Principal.SecurityIdentifier $sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $id, 'FullControl', $inherit, 'None', 'Allow'))
    }
    if ($ExtraAccount) {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule $ExtraAccount, $ExtraRights, $inherit, 'None', 'Allow'))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl
}

# Account the service runs as, $null for LocalSystem (covered by SYSTEM)
function Get-ServiceAccount {
    $service = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if (-not $service) { return $null }
    $startName = $service.StartName
    if ($startName -and $startName -notin @('LocalSystem', 'NT AUTHORITY\SYSTEM')) { return $startName }
    return $null
}

# C:\ProgramData\fluent-bit inherits "Users: read" from ProgramData, and
# moved legacy files keep the ACL of the install directory. Protect the
# directory itself, reset everything below to inherit from it, then lock
# the secrets file down again (the service account only reads it there,
# but needs Modify on db\, storage\ and log\).
function Set-DataDirAcl {
    $account = Get-ServiceAccount
    Set-PrivateAcl $DataDir $account 'Modify'
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out  = & icacls.exe "$DataDir\*" /reset /T /C /Q 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($code -ne 0) { Stop-Script "Resetting the ACLs below $DataDir failed (icacls exit $code): $($out -join ' ')" }
    if (Test-Path $SecretsConf) { Set-PrivateAcl $SecretsConf $account }
    Write-Ok "$DataDir restricted to SYSTEM + Administrators$(if ($account) { " + $account" })"
}

function Get-ServiceCommandLine {
    $proc = Get-CimInstance Win32_Process -Filter "Name='fluent-bit.exe'" | Select-Object -First 1
    if ($proc) { return $proc.CommandLine }
    return ''
}

# =============================================================================
# Step 0 - Install Fluent Bit (only when missing)
# =============================================================================
# The Windows MSI is not signed and packages.fluentbit.io publishes no
# checksum for it, so integrity rests on HTTPS; the SHA256 is printed for the
# record. An installed Fluent Bit is never upgraded here (same as on Linux).
function Install-FluentBit {
    Write-Section 'Installing Fluent Bit'
    # Windows PowerShell 5.1 may still default to TLS 1.0/1.1
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $version = $FluentBitVersion
    if (-not $version) {
        try {
            $rel = Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/repos/fluent/fluent-bit/releases/latest' -Headers @{ 'User-Agent' = 'install-log.ps1' }
            $version = $rel.tag_name
        } catch {
            Stop-Script "Could not determine the latest Fluent Bit release ($($_.Exception.Message)). Re-run with -FluentBitVersion <x.y.z>."
        }
    }
    $version = $version.TrimStart('v')
    if ($version -notmatch '^\d+\.\d+\.\d+$') { Stop-Script "Invalid Fluent Bit version '$version'." }

    $url = "https://packages.fluentbit.io/windows/fluent-bit-$version-win64.msi"
    $msi = Join-Path $env:TEMP "fluent-bit-$version-win64.msi"
    Write-Info "Downloading $url"
    try {
        $prevProgress = $ProgressPreference
        $ProgressPreference = 'SilentlyContinue'   # the progress bar slows Invoke-WebRequest down a lot
        Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $msi
    } catch {
        Stop-Script "Download failed: $($_.Exception.Message)"
    } finally {
        $ProgressPreference = $prevProgress
    }
    Write-Info "SHA256: $((Get-FileHash -Algorithm SHA256 $msi).Hash)"

    $msiLog = Join-Path $env:TEMP "fluent-bit-$version-install.log"
    $proc = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart /l*v `"$msiLog`"" -Wait -PassThru
    Remove-Item $msi -Force -ErrorAction SilentlyContinue
    if ($proc.ExitCode -notin 0, 3010) { Stop-Script "msiexec failed with exit code $($proc.ExitCode), see $msiLog." }
    if (-not (Test-Path $FbBin)) { Stop-Script "Fluent Bit installed, but $FbBin is missing (see $msiLog)." }
    Write-Ok "Fluent Bit $version installed"
}

# =============================================================================
# Step 0 - Preconditions
# =============================================================================
function Test-Preconditions {
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Stop-Script 'Run this script as Administrator.'
    }
    if (-not (Test-Path $FbBin)) {
        Install-FluentBit
    }
    if (-not (Test-Path $SourceDir)) {
        Stop-Script "logconfs directory not found at $SourceDir."
    }
    foreach ($f in $Selected) {
        if (-not (Test-Path (Join-Path $SourceDir $f))) { Stop-Script "logconfs\$f is missing." }
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try     { $version = (& $FbBin --version 2>&1 | ForEach-Object { "$_" } | Select-Object -First 1) }
    finally { $ErrorActionPreference = $prev }
    Write-Ok "Fluent Bit found: $version"
}

# =============================================================================
# Step 1 - Detect Network
# =============================================================================
function Get-Network {
    Write-Section 'Network Detection'

    $cfg = Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -and $_.NetAdapter.Status -eq 'Up' } |
           Select-Object -First 1
    if (-not $cfg) { Stop-Script 'Could not detect the primary IPv4 address (no interface with a default gateway).' }
    $script:HostIp = ($cfg.IPv4Address | Select-Object -First 1).IPAddress

    if ($Vlan) {
        $script:VlanId = $Vlan
        Write-Ok "Primary IP:    $HostIp"
        Write-Ok "VLAN (manual): $VlanId"
    } else {
        $script:VlanId = $HostIp.Split('.')[2]
        Write-Ok "Primary IP:    $HostIp"
        Write-Ok "VLAN (auto):   $VlanId"
        Write-Warn 'If the VLAN is wrong, re-run with -Vlan <id>.'
    }
    Write-Ok "Target:        https://$O2Host (org: $Org)"
}

# =============================================================================
# Step 2 - Credentials
# =============================================================================
function Get-Credentials {
    Write-Section 'OpenObserve Credentials'

    # A re-run offers the credentials of the current setup, so nobody has to
    # look up (or mistype) the password again.
    $fromSecrets = $false
    if (-not $User -and -not $Pass -and (Test-Path $SecretsConf)) {
        $lines     = Get-Content -LiteralPath $SecretsConf -Encoding UTF8
        $oldUser   = ($lines | Where-Object { $_ -like '@SET o2_user=*' }   | Select-Object -First 1)
        $oldPass   = ($lines | Where-Object { $_ -like '@SET o2_passwd=*' } | Select-Object -First 1)
        if ($oldUser -and $oldPass) {
            $oldUser = $oldUser.Substring('@SET o2_user='.Length)
            $oldPass = $oldPass.Substring('@SET o2_passwd='.Length)
            Write-Host "  Use the existing credentials of $oldUser from $($SecretsConf)? [Y/n] " -NoNewline
            if ((Read-Host) -notmatch '^[nN]') {
                $script:User = $oldUser
                $script:Pass = $oldPass
                $fromSecrets = $true
                Write-Ok "User: $User (from $SecretsConf)"
            }
        }
    }

    # Prompt with Write-Host: the Read-Host prompt text is not shown in every host
    if (-not $User) {
        Write-Host '  OpenObserve user: ' -NoNewline
        $script:User = Read-Host
    }
    if (-not $User) { Stop-Script 'User cannot be empty.' }

    if (-not $Pass) {
        Write-Host '  OpenObserve password (hidden): ' -NoNewline
        $secure = Read-Host -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        try     { $script:Pass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } elseif (-not $fromSecrets) {
        Write-Ok 'Password: (from -Pass)'
    }
    if (-not $Pass) { Stop-Script 'Password cannot be empty.' }
    if ("$User$Pass" -match '[\r\n]') { Stop-Script 'User or password contains a line break.' }

    # Same check as install-log.sh: an empty batch against the ingest endpoint,
    # the only part of the API reachable from every network. Writes nothing,
    # bad credentials -> 401. Catches a typo before the service is restarted.
    Write-Info "Verifying credentials against https://$O2Host ..."
    # Add TLS 1.2 to what .NET offers (PowerShell 5.1 may default to TLS 1.0),
    # without taking TLS 1.3 away where the OS supports it
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $auth = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${User}:${Pass}"))
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Method Post -TimeoutSec 30 `
             -Uri "https://$O2Host/api/$Org/windows_events/_json" `
             -Headers @{ Authorization = "Basic $auth" } -ContentType 'application/json' -Body '[]'
        $status = [int]$r.StatusCode
    } catch {
        $status = 0
        if ($_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
    }
    if ($status -ne 200) { Stop-Script "Credential check failed (HTTP $status). Check -O2Host / user / password." }
    Write-Ok 'Credentials verified successfully'
}

# =============================================================================
# Step 3 - Prepare the Data Directory
# =============================================================================
function Initialize-DataDir {
    Write-Section 'Preparing'

    foreach ($d in @($DataDir, $ConfD, $DbDir, $StorageDir, $LogDir)) {
        New-Item -ItemType Directory -Force -Path $d | Out-Null
    }
    Set-DataDirAcl
}

# =============================================================================
# Step 4 - Write and Validate the New Config (Staging)
# =============================================================================
# winevtlog refuses to start when one of its channels does not exist
# (error 15007), and --dry-run does not open channels, so the config validates
# and the service dies on start. That silenced both DCs: File Replication
# Service is gone where SYSVOL replicates with DFS-R. Copy a source config
# with only the channels this host has enabled; a missing or disabled one is
# a warning. The script never enables a channel itself. Returns $false when
# an optional config was skipped because none of its channels is usable.
$script:SkippedChannels = @{}
function Copy-SourceConf([string]$Source, [string]$Target, [bool]$Optional) {
    $name    = Split-Path $Source -Leaf
    $skipped = $false
    $out = foreach ($line in (Get-Content -LiteralPath $Source -Encoding UTF8)) {
        if ($line -notmatch '^(\s*Channels\s+)(.+)$') { $line; continue }
        $prefix  = $Matches[1]
        $wanted  = @($Matches[2].Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        $present = @()
        foreach ($ch in $wanted) {
            $log = Get-WinEvent -ListLog $ch -ErrorAction SilentlyContinue
            if ($log -and $log.IsEnabled) { $present += $ch; continue }
            if (-not $script:SkippedChannels.ContainsKey($ch)) {
                $script:SkippedChannels[$ch] = $true
                if ($log) {
                    Write-Warn "Event log channel '$ch' is disabled on this host - left out of $name (enable: wevtutil sl `"$ch`" /e:true, then re-run)"
                } else {
                    Write-Warn "Event log channel '$ch' does not exist on this host - left out of $name"
                }
            }
        }
        if ($present.Count -eq 0) {
            if (-not $Optional) {
                Stop-Script "None of the channels in $name can be read on this host ($($wanted -join ', '))."
            }
            $skipped = $true
        }
        $prefix + ($present -join ',')
    }
    if ($skipped) {
        if (Test-Path -LiteralPath $Target) { Remove-Item -LiteralPath $Target }
        return $false
    }
    Write-TextFile $Target (($out -join "`r`n") + "`r`n")
    return $true
}

# Writes datacore.conf, datacore-secrets.conf and conf.d\ below $Root. Called
# for the staging directory first and, once that validated, for $DataDir.
function Write-Configs([string]$Root) {
    $confDir = Join-Path $Root 'conf.d'
    $secrets = Join-Path $Root 'datacore-secrets.conf'
    $main    = Join-Path $Root 'datacore.conf'
    New-Item -ItemType Directory -Force -Path $confDir | Out-Null

    # Remove source configs that are no longer selected
    Get-ChildItem -Path $confDir -Filter '*.conf' -File | Where-Object { $Selected -notcontains $_.Name } | ForEach-Object {
        Remove-Item $_.FullName
        Write-Info "Removed conf.d\$($_.Name) (not selected)"
    }
    $includes = @()
    foreach ($f in $Selected) {
        if (Copy-SourceConf (Join-Path $SourceDir $f) (Join-Path $confDir $f) ($OptionalConfs -contains $f)) {
            $includes += $f
        } elseif (-not $script:SkippedChannels.ContainsKey("conf:$f")) {
            $script:SkippedChannels["conf:$f"] = $true
            Write-Warn "$f skipped: none of its channels can be read on this host"
        }
    }

    # The service account must be able to read the secrets; LocalSystem is
    # covered by the SYSTEM entry.
    if (-not (Test-Path $secrets)) { Write-TextFile $secrets '' }
    Set-PrivateAcl $secrets (Get-ServiceAccount)
    Write-TextFile $secrets (@"
# OpenObserve ingest credentials for Fluent Bit
# Generated by install-log.ps1 on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
# ACL: SYSTEM + Administrators only. Included by datacore.conf.
@SET o2_user=$User
@SET o2_passwd=$Pass
"@)

    $includeLines = ($includes | ForEach-Object { "@INCLUDE $confDir\$_" }) -join "`r`n"
    Write-TextFile $main (@"
# =============================================================================
# Fluent Bit - dataCore Main Config
# Generated by install-log.ps1 on $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
# Host: $env:COMPUTERNAME ($HostIp)
# Target: https://$O2Host (org: $Org)
#
# Do not edit - re-run install-log.ps1 instead. The installer's
# $PkgConfDir\fluent-bit.conf is overwritten by every package update and
# deliberately not used; the service is pointed here with -c.
# Credentials come from $secrets.
# =============================================================================

[SERVICE]
    Flush           5
    Daemon          Off
    Log_Level       warn
    Log_File        $AgentLog
    Parsers_File    $PkgConfDir\parsers.conf
    # Buffer chunks on disk so a log server outage does not lose records.
    # Inputs opt in via "storage.type filesystem", outputs cap their backlog
    # with "storage.total_limit_size" (oldest chunks are dropped first).
    storage.path              $StorageDir
    storage.sync              normal
    storage.max_chunks_up     128
    storage.backlog.mem_limit 16M
    # A chunk cut off by a hard stop fails the format check at every start
    # and is never sent; drop it instead of logging the same error forever.
    storage.delete_irrecoverable_chunks on

# =============================================================================
# Host-specific settings
# =============================================================================
@SET o2_host=$O2Host
@SET o2_org=$Org
@SET host_ip=$HostIp
@SET vlan=$VlanId
@SET fb_data=$DataDir
@INCLUDE $secrets

# =============================================================================
# Load configs
# =============================================================================
$includeLines
"@)
    return $includes
}

# The running service and the current config stay untouched until the new
# config has passed --dry-run.
function Test-NewConfig {
    Write-Section 'Validating the New Config'

    # The staging copy holds the password too: always remove it again
    if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
    try {
        New-Item -ItemType Directory -Force -Path $StageDir | Out-Null
        [void](Write-Configs $StageDir)

        # Fluent Bit prints its banner on stderr. Windows PowerShell 5.1 turns
        # redirected stderr of a native command into an error record, which
        # $ErrorActionPreference = 'Stop' would make fatal - so judge by exit code.
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out  = & $FbBin -c (Join-Path $StageDir 'datacore.conf') --dry-run 2>&1 | ForEach-Object { "$_" }
            $code = $LASTEXITCODE
        } finally { $ErrorActionPreference = $prev }
    } finally {
        if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
    }
    if ($code -ne 0) {
        $out | Select-Object -Last 10 | ForEach-Object { Write-Host "         $_" -ForegroundColor Red }
        Stop-Script "Configuration validation failed (exit $code). Current config and running service left untouched."
    }
    Write-Ok 'Configuration validated successfully'
}

# =============================================================================
# Step 5 - Stop Service, Take Over Legacy Setup, Deploy
# =============================================================================
function Install-Config {
    Write-Section 'Deploying dataCore Config'

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($svc -and $svc.Status -ne 'Stopped') {
        Stop-Service -Name $ServiceName -Force
        Write-Ok "Service $ServiceName stopped"
    }

    # Keep the bookmarks/offsets of the old setup so nothing is shipped twice
    # or skipped. Only taken over once - an existing DB here is newer.
    foreach ($db in Get-ChildItem -Path $FbDir -Filter 'fluent-bit-*.db' -File -ErrorAction SilentlyContinue) {
        $target = Join-Path $DbDir $db.Name
        if (-not (Test-Path $target)) {
            Copy-Item $db.FullName $target
            Write-Ok "Taken over DB: $($db.Name)"
        }
    }

    $legacy = @($LegacyConfs | ForEach-Object { Join-Path $PkgConfDir $_ } | Where-Object { Test-Path $_ })
    if ($legacy.Count -gt 0) {
        $dest = Join-Path $DataDir ("legacy-" + (Get-Date -Format 'yyyyMMddHHmmss'))
        New-Item -ItemType Directory -Force -Path $dest | Out-Null
        foreach ($f in $legacy) {
            Move-Item $f $dest
            # The moved file keeps the install directory's ACL (Users: read)
            # and may hold the old password: lock it down right away
            Set-PrivateAcl (Join-Path $dest (Split-Path $f -Leaf)) $null
            Write-Ok "Moved legacy config: $(Split-Path $f -Leaf)"
        }
        Write-Info "Legacy configs in $dest (SYSTEM + Administrators only - may contain the old password)"
    }

    $script:Deployed = @(Write-Configs $DataDir)
    foreach ($f in $Deployed) { Write-Ok "Deployed: conf.d\$f" }
    Write-Ok "Credentials written to $SecretsConf (SYSTEM + Administrators only)"
    Write-Ok "Main config written to $DcConf"
    Write-Ok "Installer config $PkgConfDir\fluent-bit.conf left untouched"

    # Let everything below the data directory inherit its ACL again
    Set-DataDirAcl
}

# =============================================================================
# Step 6 - Service
# =============================================================================
function Set-ServicePath {
    Write-Section 'Pointing the Service at Our Config'

    $pathName = "`"$FbBin`" -c `"$DcConf`""
    $svc = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if (-not $svc) {
        New-Service -Name $ServiceName -BinaryPathName $pathName -DisplayName 'Fluent Bit' -StartupType Automatic | Out-Null
        Write-Ok "Service $ServiceName created"
    } elseif ($svc.PathName -ne $pathName) {
        # Through the SCM, not the registry: ImagePath edits only apply after a reboot
        $res = $svc | Invoke-CimMethod -MethodName Change -Arguments @{ PathName = $pathName }
        if ($res.ReturnValue -ne 0) { Stop-Script "Changing the service path failed (Win32_Service.Change returned $($res.ReturnValue))." }
        Write-Ok "Service path changed (was: $($svc.PathName))"
    } else {
        Write-Ok 'Service path already correct'
    }
    Set-Service -Name $ServiceName -StartupType Automatic

    # Restart a crashed agent (after 1 min, 1 min, then 5 min); the failure
    # counter resets after a day without crash
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out  = & sc.exe failure $ServiceName reset= 86400 actions= restart/60000/restart/60000/restart/300000 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    if ($code -eq 0) {
        Write-Ok 'Service recovery: restart on failure'
    } else {
        Write-Warn "Setting the service recovery failed (sc.exe exit $code): $($out -join ' ')"
    }
}

# =============================================================================
# Step 7 - Start and Verify
# =============================================================================
function Start-Agent {
    Write-Section 'Starting Fluent Bit'

    $logOffset = 0
    if (Test-Path $AgentLog) { $logOffset = (Get-Item $AgentLog).Length }

    Start-Service -Name $ServiceName
    Write-Info 'Waiting 20 s for the first flushes ...'
    Start-Sleep -Seconds 20

    if ((Get-Service -Name $ServiceName).Status -ne 'Running') {
        Stop-Script "Service $ServiceName is not running. Check $AgentLog"
    }
    Write-Ok "Service $ServiceName is running"

    $cmdLine = Get-ServiceCommandLine
    if ($cmdLine -like "*$DcConf*") {
        Write-Ok "Process runs with $DcConf"
    } else {
        Stop-Script "Process does not use $DcConf - command line: $cmdLine"
    }

    # Only what was logged since this start; at Log_Level warn a healthy agent writes nothing
    $new = ''
    if (Test-Path $AgentLog) {
        $fs = [IO.File]::Open($AgentLog, 'Open', 'Read', 'ReadWrite')
        try {
            [void]$fs.Seek($logOffset, 'Begin')
            $new = (New-Object IO.StreamReader $fs).ReadToEnd()
        } finally { $fs.Dispose() }
    }
    $lines    = @($new -split "`r?`n")
    $warnings = @($lines | Where-Object { $_ -match '\[ ?warn\]' })
    $errors   = @($lines | Where-Object { $_ -match '\[error\]' })
    if ($warnings.Count -gt 0) {
        Write-Warn "Fluent Bit logged $($warnings.Count) warning(s) since the start, last ones:"
        $warnings | Select-Object -Last 5 | ForEach-Object { Write-Host "         $_" -ForegroundColor Yellow }
    }
    if ($errors.Count -gt 0) {
        Write-Host "  [ERR]  Fluent Bit logged $($errors.Count) error(s) since the start, last ones:" -ForegroundColor Red
        $errors | Select-Object -Last 5 | ForEach-Object { Write-Host "         $_" -ForegroundColor Red }
        Stop-Script "Agent is running but not delivering cleanly - fix the cause and re-run. Log: $AgentLog"
    }
    Write-Ok 'No errors in the agent log since the start'
}

# =============================================================================
# Summary
# =============================================================================
function Write-Summary {
    Write-Section 'Summary'
    $active = @($Deployed | ForEach-Object { $_ -replace '\.conf$', '' })

    Write-Host ''
    Write-Host '  Fluent Bit setup complete.' -ForegroundColor Green
    Write-Host ''
    '{0,-18} {1}' -f '  Host IP:', $HostIp
    '{0,-18} {1}' -f '  VLAN:', $VlanId
    '{0,-18} {1}' -f '  OpenObserve:', "https://$O2Host (org: $Org)"
    '{0,-18} {1}' -f '  Active configs:', ($active -join ', ')
    '{0,-18} {1}' -f '  Main config:', $DcConf
    '{0,-18} {1}' -f '  Credentials:', $SecretsConf
    '{0,-18} {1}' -f '  Agent log:', $AgentLog
    Write-Host ''
    Write-Info 'Fluent Bit can be updated freely (installer, winget, UniGetUI): the update'
    Write-Info 'only replaces files in the install directory, the service keeps using'
    Write-Info "$DcConf. Re-run this script after an update to be sure."
    Write-Host ''
    Write-Info 'Verify in OpenObserve (from an admin host with UI access):'
    Write-Host "    https://$O2Host -> Logs -> windows_events -> host = '$env:COMPUTERNAME'"
    if ($Deployed -contains 'ntlm.conf') {
        Write-Host "    NTLM audit: windows_events -> channel = 'Microsoft-Windows-NTLM/Operational'"
    }
    Write-Host ''
}

# =============================================================================
# Main
# =============================================================================
Write-Host ''
Write-Host '  dataCore - Fluent Bit Log Agent Setup (Windows)' -ForegroundColor Cyan

Test-Preconditions
Get-Network
Get-Credentials
Initialize-DataDir
Test-NewConfig
Install-Config
Set-ServicePath
Start-Agent
Write-Summary
