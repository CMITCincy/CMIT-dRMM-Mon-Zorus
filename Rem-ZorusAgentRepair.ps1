<#
Script:        Rem-ZorusAgentRepair.ps1
Author:        pellis@cmitsolutions.com
Version:       2026.11.12.001
Description:   Zorus Archon Agent tiered repair. Datto RMM remediation component, pairs with Mon-ZorusAgent.ps1.

Tiers (stops at the first one that works):
  0. Not installed        -> install with deployment token (same behavior as the stock Zorus component).
  1. Restart service      -> restart ZorusDeploymentService, wait for LastSeen to advance.
  2. Connectivity checks  -> DNS + TCP 443, WinHTTP proxy, Windows Time. Diagnostic only. If the network
                             is the problem, we STOP here (a reinstall cannot fix it and the installer
                             requires platform check-in anyway).
  3. Uninstall/reinstall  -> ONLY if AllowReinstall=true, a token is available, and the cooldown has passed.

Datto RMM component variables (names are case-sensitive, they arrive as environment variables):
  Password                 Password  Zorus uninstall password (blank if none)
  ZorusDeploymentToken     Password  Deployment token. Falls back to site variable SiteZorusDeploymentToken.
  AllowReinstall           Boolean   Default false. Enables Tier 3.
  VerifyZorusDownloads     Boolean   Default true.
  RestartWaitSeconds       String    Default 300 (clamped 60-900).
  ZorusTestHosts           String    Optional, comma-separated extra hostnames to test on 443.
                                     Use the endpoints from Zorus's firewall documentation.
  ZorusInstallUrl          String    Optional override.
  ZorusRemovalUrl          String    Optional override.

Exit codes: 0 = agent recovered/installed and checked in. 1 = not recovered, needs a tech (read the output).

Change Log:
  2026.11.12.001 - First version.
#>

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# ----------------------------------------------------------------------------
# Config
# ----------------------------------------------------------------------------
$ServiceName  = 'ZorusDeploymentService'
$AgentRegPath = 'HKLM:\SOFTWARE\Zorus Inc.\Archon Agent'
$InfoRegPath  = "$AgentRegPath\AgentInfo"
$StateRegPath = 'HKLM:\SOFTWARE\CMIT\ZorusRepair'
$ServiceExe   = Join-Path $env:ProgramFiles 'Zorus Inc\Archon Agent\Zorus Deployment Agent\ZorusDeploymentService.exe'

$Token = $null
if (-not [string]::IsNullOrWhiteSpace($env:ZorusDeploymentToken))         { $Token = $env:ZorusDeploymentToken }
elseif (-not [string]::IsNullOrWhiteSpace($env:SiteZorusDeploymentToken)) { $Token = $env:SiteZorusDeploymentToken }

$UninstallPassword = $env:Password
$AllowReinstall    = ($env:AllowReinstall -eq 'true')
$VerifyDownload    = ($env:VerifyZorusDownloads -ne 'false')

$RestartWait = 300
if ($env:RestartWaitSeconds -match '^\d+$') { $RestartWait = [math]::Min(900, [math]::Max(60, [int]$env:RestartWaitSeconds)) }

$InstallUrl = 'https://static.zorustech.com/downloads/ZorusInstaller.exe'
$RemovalUrl = 'http://static.zorustech.com.s3.amazonaws.com/downloads/ZorusAgentRemovalTool.exe'
if (-not [string]::IsNullOrWhiteSpace($env:ZorusInstallUrl)) { $InstallUrl = $env:ZorusInstallUrl }
if (-not [string]::IsNullOrWhiteSpace($env:ZorusRemovalUrl)) { $RemovalUrl = $env:ZorusRemovalUrl }

$InstallerPath = Join-Path $env:TEMP 'ZorusInstaller.exe'
$RemovalPath   = Join-Path $env:TEMP 'ZorusAgentRemovalTool.exe'
$InstallLog    = Join-Path $env:TEMP 'ZorusInstallLog.log'
$ReinstallCooldownHours = 24

# ----------------------------------------------------------------------------
# Logging (secrets are always masked)
# ----------------------------------------------------------------------------
function Hide-Secrets([string]$Text) {
    foreach ($s in @($Token, $UninstallPassword)) {
        if (-not [string]::IsNullOrEmpty($s)) { $Text = $Text.Replace($s, '********') }
    }
    return $Text
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    Write-Host ("[{0}] [{1}] {2}" -f (Get-Date -Format 'HH:mm:ss'), $Level, (Hide-Secrets $Message))
}

# ----------------------------------------------------------------------------
# State helpers
# ----------------------------------------------------------------------------
function ConvertTo-ZorusDate($Raw) {
    # Culture-safe parse. Registry values look like "11/09/2026 14:31:57" (MM/dd/yyyy).
    if ($null -eq $Raw -or "$Raw".Trim().Length -eq 0) { return $null }
    $dt = [datetime]::MinValue
    $cultures = @(
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.CultureInfo]::GetCultureInfo('en-US'),
        [Globalization.CultureInfo]::CurrentCulture
    )
    foreach ($c in $cultures) {
        if ([datetime]::TryParse("$Raw", $c, [Globalization.DateTimeStyles]::None, [ref]$dt)) { return $dt }
    }
    return $null
}

function Get-ZorusState {
    $svc   = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    $agent = Get-ItemProperty -Path $AgentRegPath -ErrorAction SilentlyContinue
    $info  = Get-ItemProperty -Path $InfoRegPath  -ErrorAction SilentlyContinue
    $ver   = $null
    if (Test-Path $ServiceExe) {
        try { $ver = (Get-Item $ServiceExe).VersionInfo.ProductVersion } catch { }
    }
    $svcStatus = 'Missing'
    if ($svc) { $svcStatus = "$($svc.Status)" }

    [pscustomobject]@{
        ServicePresent    = [bool]$svc
        ServiceStatus     = $svcStatus
        ExePresent        = (Test-Path $ServiceExe)
        RegKeyPresent     = (Test-Path $AgentRegPath)
        ValidCredentials  = $agent.ValidCredentials
        AgentEnabled      = $agent.AgentEnabled
        HealthState       = $info.AgentHealthState
        ErrorDetails      = $info.ErrorDetails
        LastSeen          = ConvertTo-ZorusDate $info.LastSeen
        LastUpdateAttempt = ConvertTo-ZorusDate $info.LastUpdateAttempt
        Version           = $ver
    }
}

function Write-State($S, [string]$Title) {
    Write-Log "--- $Title ---"
    Write-Log "Service: $($S.ServiceStatus) | Version: $($S.Version) | RegKey: $($S.RegKeyPresent)"
    Write-Log "ValidCredentials: $($S.ValidCredentials) | AgentEnabled: $($S.AgentEnabled) | HealthState: $($S.HealthState) $($S.ErrorDetails)"
    Write-Log "LastSeen: $($S.LastSeen) | LastUpdateAttempt: $($S.LastUpdateAttempt) | Now: $(Get-Date)"
}

function Wait-ZorusCheckin {
    # Returns the state object once LastSeen advances past $Baseline (or is fresh when no baseline), else $null.
    param($Baseline, [int]$TimeoutSec)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        Start-Sleep -Seconds 15
        $s = Get-ZorusState
        if ($s.LastSeen) {
            if ($null -ne $Baseline) {
                if ($s.LastSeen -gt $Baseline) { return $s }
            }
            elseif ([math]::Abs(((Get-Date) - $s.LastSeen).TotalMinutes) -lt 15) {
                return $s
            }
        }
    } while ((Get-Date) -lt $deadline)
    return $null
}

# ----------------------------------------------------------------------------
# Download / verify (adapted from the stock Zorus component)
# ----------------------------------------------------------------------------
function Get-ZorusFile([string]$Url, [string]$Path) {
    try {
        if (([Net.ServicePointManager]::SecurityProtocol -band 3072) -ne 3072) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
        }
        [Net.WebRequest]::DefaultWebProxy = [Net.WebRequest]::GetSystemWebProxy()
        [Net.WebRequest]::DefaultWebProxy.Credentials = [Net.CredentialCache]::DefaultNetworkCredentials
        if (Test-Path $Path) { Remove-Item $Path -Force -ErrorAction SilentlyContinue }
        Write-Log "Downloading $Url"
        (New-Object Net.WebClient).DownloadFile($Url, $Path)
    } catch {
        throw "Failed to download $Url : $($_.Exception.Message)"
    }

    if ($VerifyDownload) {
        $sig = Get-AuthenticodeSignature -FilePath $Path
        if ($sig.Status -ne 'Valid') { throw "Signature check failed on $Path : $($sig.Status)" }
        if (-not $sig.SignerCertificate.Subject.Contains('Zorus')) { throw "Signer of $Path is not Zorus: $($sig.SignerCertificate.Subject)" }

        $chain = New-Object Security.Cryptography.X509Certificates.X509Chain
        $chain.ChainPolicy.RevocationFlag      = [Security.Cryptography.X509Certificates.X509RevocationFlag]::EntireChain
        $chain.ChainPolicy.RevocationMode      = [Security.Cryptography.X509Certificates.X509RevocationMode]::Online
        $chain.ChainPolicy.VerificationFlags   = [Security.Cryptography.X509Certificates.X509VerificationFlags]::IgnoreNotTimeValid
        $chain.ChainPolicy.UrlRetrievalTimeout = New-Object TimeSpan(0, 1, 0)
        if (-not $chain.Build($sig.SignerCertificate)) {
            throw "Certificate chain for $Path is invalid or revoked."
        }
        Write-Log "Verified signature and chain for $Path"
    } else {
        Write-Log "Download verification is OFF." 'WARN'
    }
}

function Install-Zorus {
    if ([string]::IsNullOrWhiteSpace($Token)) { throw 'Deployment token not provided.' }
    Get-ZorusFile -Url $InstallUrl -Path $InstallerPath

    $args = @('/qn', "ARCHON_TOKEN=$Token", '/norestart', 'ALLUSERS=1')
    if (-not [string]::IsNullOrWhiteSpace($UninstallPassword)) { $args += "UNINSTALL_PASSWORD=$UninstallPassword" }
    $args += "/L*V `"$InstallLog`""
    $args += 'HIDE_ADD_REMOVE=0'

    Write-Log "Installing: $InstallerPath $($args -join ' ')"
    $p = Start-Process -FilePath $InstallerPath -ArgumentList $args -Wait -NoNewWindow -PassThru

    # Scrub secrets from the verbose MSI log so it is safe to leave behind for troubleshooting.
    if (Test-Path $InstallLog) {
        try {
            $txt = Get-Content $InstallLog -Raw -ErrorAction Stop
            Set-Content -Path $InstallLog -Value (Hide-Secrets $txt) -Force
        } catch { Write-Log "Could not scrub install log: $($_.Exception.Message)" 'WARN' }
    }
    Remove-Item $InstallerPath -Force -ErrorAction SilentlyContinue

    switch ($p.ExitCode) {
        0       { Write-Log 'Install succeeded.' }
        3010    { Write-Log 'Install succeeded. A restart is required.' }
        default { throw "Install failed with exit code $($p.ExitCode). Log: $InstallLog" }
    }
}

function Uninstall-Zorus {
    Get-ZorusFile -Url $RemovalUrl -Path $RemovalPath

    $args = @('-s')
    if (-not [string]::IsNullOrWhiteSpace($UninstallPassword)) { $args += "-p $UninstallPassword" }

    Write-Log "Removing: $RemovalPath $($args -join ' ')"
    $p = Start-Process -FilePath $RemovalPath -ArgumentList $args -Wait -NoNewWindow -PassThru
    Remove-Item $RemovalPath -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0) { throw "Removal tool failed with exit code $($p.ExitCode)." }

    # Wait for the service to disappear.
    for ($i = 0; $i -lt 12; $i++) {
        if (-not (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Seconds 5
    }
    Write-Log 'Uninstall finished.'
}

# ----------------------------------------------------------------------------
# Tier 1: restart
# ----------------------------------------------------------------------------
function Invoke-ServiceRestart {
    $wmi = Get-CimInstance Win32_Service -Filter "Name='$ServiceName'" -ErrorAction SilentlyContinue
    if ($wmi -and $wmi.StartMode -eq 'Disabled') {
        Write-Log 'Service startup type is Disabled. Setting to Automatic.' 'WARN'
        Set-Service -Name $ServiceName -StartupType Automatic
    }
    try {
        Restart-Service -Name $ServiceName -Force -ErrorAction Stop
    } catch {
        Write-Log "Restart-Service failed ($($_.Exception.Message)). Trying to end the process and start it again." 'WARN'
        if ($wmi -and $wmi.ProcessId -gt 0) { Stop-Process -Id $wmi.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Seconds 5
        Start-Service -Name $ServiceName -ErrorAction Stop
    }
    Write-Log 'Service restarted.'
}

# ----------------------------------------------------------------------------
# Tier 2: connectivity diagnostics
# ----------------------------------------------------------------------------
function Test-ZorusConnectivity {
    $hosts = @('static.zorustech.com')
    if (-not [string]::IsNullOrWhiteSpace($env:ZorusTestHosts)) {
        $hosts += ($env:ZorusTestHosts -split '[,;\s]+' | Where-Object { $_ })
    }
    $hosts = $hosts | Select-Object -Unique
    $allOk = $true

    foreach ($h in $hosts) {
        $dnsOk = $false; $tcpOk = $false
        try { $dnsOk = ([Net.Dns]::GetHostAddresses($h)).Count -gt 0 } catch { }
        if ($dnsOk) {
            $client = New-Object Net.Sockets.TcpClient
            try {
                $iar = $client.BeginConnect($h, 443, $null, $null)
                if ($iar.AsyncWaitHandle.WaitOne(5000)) {
                    try { $client.EndConnect($iar) } catch { }
                    $tcpOk = $client.Connected
                }
            } catch { } finally { $client.Close() }
        }
        $lvl = 'INFO'; if (-not ($dnsOk -and $tcpOk)) { $lvl = 'WARN'; $allOk = $false }
        Write-Log "  $h  DNS=$dnsOk  TCP443=$tcpOk" $lvl
    }

    try {
        $proxy = (& netsh winhttp show proxy 2>&1) -join ' '
        Write-Log "  WinHTTP proxy: $proxy"
    } catch { }

    $w32 = Get-Service -Name w32time -ErrorAction SilentlyContinue
    if ($w32) { Write-Log "  Windows Time service: $($w32.Status)" }
    else      { Write-Log '  Windows Time service not found.' 'WARN' }

    $dns = (Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.ServerAddresses } | ForEach-Object { $_.ServerAddresses } | Select-Object -Unique) -join ', '
    Write-Log "  DNS servers in use: $dns"

    return $allOk
}

# ----------------------------------------------------------------------------
# Tier 3: reinstall guard + flow
# ----------------------------------------------------------------------------
function Test-ReinstallCooldown {
    $last = (Get-ItemProperty -Path $StateRegPath -Name LastReinstallUtc -ErrorAction SilentlyContinue).LastReinstallUtc
    if ($last) {
        $dt = [datetime]::MinValue
        if ([datetime]::TryParse($last, [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::RoundtripKind, [ref]$dt)) {
            $hrs = ((Get-Date).ToUniversalTime() - $dt.ToUniversalTime()).TotalHours
            if ($hrs -lt $ReinstallCooldownHours) {
                Write-Log ("Last automatic reinstall was {0:N1} hours ago (cooldown {1}h)." -f $hrs, $ReinstallCooldownHours) 'WARN'
                return $false
            }
        }
    }
    return $true
}

function Set-ReinstallMarker {
    if (-not (Test-Path $StateRegPath)) { New-Item -Path $StateRegPath -Force | Out-Null }
    Set-ItemProperty -Path $StateRegPath -Name LastReinstallUtc -Value (Get-Date).ToUniversalTime().ToString('o')
}

function Invoke-Reinstall([string]$Reason) {
    Write-Log "TIER 3: uninstall/reinstall. Reason: $Reason"
    if (-not $AllowReinstall)               { Write-Log 'AllowReinstall is not enabled. Not reinstalling.' 'WARN'; return $false }
    if ([string]::IsNullOrWhiteSpace($Token)) { Write-Log 'No deployment token available. Not reinstalling.' 'WARN'; return $false }
    if (-not (Test-ReinstallCooldown))      { return $false }

    Write-Log 'NOTE: if this endpoint still exists in the Zorus portal, delete it there first or a duplicate/extra license may be consumed.' 'WARN'
    Set-ReinstallMarker

    if ((Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) -or (Test-Path $ServiceExe)) { Uninstall-Zorus }
    Install-Zorus

    Write-Log "Waiting up to 300s for the new agent to check in..."
    $s = Wait-ZorusCheckin -Baseline $null -TimeoutSec 300
    if ($s) { Write-State $s 'After reinstall'; return $true }
    Write-Log 'Reinstalled, but no platform check-in was observed.' 'ERROR'
    return $false
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
Write-Host 'Zorus Archon Agent Repair [WIN]'
Write-Log "Computer: $env:COMPUTERNAME | Reinstall allowed: $AllowReinstall | Token present: $(-not [string]::IsNullOrWhiteSpace($Token))"

$state = Get-ZorusState
Write-State $state 'Starting state'

# --- Tier 0: not installed -------------------------------------------------
if (-not $state.ServicePresent -and -not $state.ExePresent) {
    Write-Log 'TIER 0: Zorus is not installed. Installing.'
    try {
        Install-Zorus
        $s = Wait-ZorusCheckin -Baseline $null -TimeoutSec 300
        if ($s) { Write-State $s 'After install'; Write-Log 'RESULT: Installed and checked in.'; exit 0 }
        Write-Log 'RESULT: Installed, but no platform check-in observed.' 'ERROR'; exit 1
    } catch { Write-Log "RESULT: Install failed: $($_.Exception.Message)" 'ERROR'; exit 1 }
}

# --- Conditions a restart will not fix --------------------------------------
if ($state.RegKeyPresent -and $state.AgentEnabled -eq 0) {
    Write-Log 'RESULT: Agent is disabled in the Zorus platform (license/enable issue). Needs a tech in the portal; nothing to repair on the endpoint.' 'ERROR'
    exit 1
}

$hardReason = $null
if (-not $state.RegKeyPresent)                              { $hardReason = 'Agent registry key missing (legacy/invalid install)' }
elseif ($state.ValidCredentials -ne 1)                      { $hardReason = 'Agent does not have valid platform credentials' }
elseif ($state.LastSeen -and $state.LastUpdateAttempt -and
        ($state.LastUpdateAttempt - $state.LastSeen).TotalDays -gt 10) { $hardReason = 'Agent appears removed from the portal (LastUpdateAttempt > 10 days after LastSeen)' }

try {
    # --- Tier 1: restart ----------------------------------------------------
    if (-not $hardReason) {
        Write-Log "TIER 1: restart service and wait up to ${RestartWait}s for a check-in."
        $baseline = $state.LastSeen
        Invoke-ServiceRestart
        $s = Wait-ZorusCheckin -Baseline $baseline -TimeoutSec $RestartWait
        if ($s) {
            Write-State $s 'After restart'
            Write-Log 'RESULT: Recovered after service restart.'
            exit 0
        }
        Write-Log 'LastSeen did not advance after restart.' 'WARN'
    } else {
        Write-Log "Skipping restart. A restart will not fix: $hardReason" 'WARN'
    }

    # --- Tier 2: connectivity ----------------------------------------------
    Write-Log 'TIER 2: connectivity diagnostics.'
    $netOk = Test-ZorusConnectivity
    if (-not $netOk) {
        Write-Log 'RESULT: Network path to Zorus is failing (DNS/TCP/proxy). Reinstalling would not help. Check DNS, firewall, proxy, VPN, or other filtering on this endpoint/site.' 'ERROR'
        exit 1
    }
    Write-Log 'Connectivity looks fine.'

    # --- Tier 3: reinstall --------------------------------------------------
    $reason = $hardReason
    if (-not $reason) { $reason = 'Service restarted, network is reachable, but the agent still is not checking in' }
    if (Invoke-Reinstall -Reason $reason) {
        Write-Log 'RESULT: Recovered after reinstall.'
        exit 0
    }
    Write-Log 'RESULT: Not recovered. Needs a tech. Review the output above.' 'ERROR'
    exit 1
}
catch {
    Write-Log "RESULT: Unexpected error: $($_.Exception.Message)" 'ERROR'
    exit 1
}
