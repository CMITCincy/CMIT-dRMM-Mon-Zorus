<#
Script:        Mon-ZorusAgent-v2.ps1
Author:        pellis@cmitsolutions.com
Version:       2026.11.12.001
Description:   Zorus Archon Agent Endpoint Monitor (Datto RMM). Test version, runs alongside Mon-ZorusAgent.ps1.
Last Modified: 2026.11.12

Optional component variables (all have safe defaults if unset):
  AlertOnUserDisable   Boolean  default true
  AlertOnServiceMissing Boolean default true
  StaleHours           String   default 48   Hours without a LastSeen update before "Not connected" can fire
  GraceHours           String   default 1    Hours after boot / wake / service start before staleness can alert

Change Log:
  2026.11.12.001 - Env var defaults no longer overwritten with $null when a variable is unset.
                 - Culture-safe date parsing (MM/dd/yyyy) instead of Get-Date on registry strings.
                 - Wake time now uses Power-Troubleshooter event 1 (real resume events), not any Kernel-Power event.
                 - Added service start time to the grace window (a restarted agent gets time to check in).
                 - "Not connected" threshold is now explicit (StaleHours) and the log message states real age and threshold.
                 - Missing LastSeen no longer throws; handled as Not connected.
                 - Version check is guarded against a missing EXE or unparseable version.
                 - Warns if LastSeen is in the future (registry may be stored in UTC).
                 - Removed unused $skipchecks.
  2026.06.26.001 - Removed 'no internet' as a triggered failure
  2026.02.10.002 - Fixed things, typo and status field. Adapted to dRMM better.
  2026.02.10.001 - First version
#>

# ----------------------------------------------------------------------------
# Options (env vars from Datto RMM, with defaults when unset)
# ----------------------------------------------------------------------------
function Get-EnvBool([string]$Name, [bool]$Default) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($v)) { return $Default }
    return ($v.Trim() -eq 'true')
}
function Get-EnvInt([string]$Name, [int]$Default, [int]$Min, [int]$Max) {
    $v = [Environment]::GetEnvironmentVariable($Name)
    if ($v -match '^\d+$') { return [math]::Min($Max, [math]::Max($Min, [int]$v)) }
    return $Default
}

$AlertOnUserDisable    = Get-EnvBool 'AlertOnUserDisable' $true
$AlertOnServiceMissing = Get-EnvBool 'AlertOnServiceMissing' $true
$StaleHours            = Get-EnvInt  'StaleHours' 48 1 720
$GraceHours            = Get-EnvInt  'GraceHours' 1 0 24

# ----------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------
function ConvertTo-ZorusDate($Raw) {
    # Culture-safe. Registry values look like "11/09/2026 14:31:57" (MM/dd/yyyy).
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

# Set default states
$alert  = $false
$status = "OK"

# Zorus Registry Key Paths
$AgentRegKeyPath     = "HKLM:\SOFTWARE\Zorus Inc.\Archon Agent"
$AgentInfoRegKeyPath = "HKLM:\SOFTWARE\Zorus Inc.\Archon Agent\AgentInfo"
$AgentReg     = (Get-ItemProperty -Path $AgentRegKeyPath     -ErrorAction SilentlyContinue)
$AgentInfoReg = (Get-ItemProperty -Path $AgentInfoRegKeyPath -ErrorAction SilentlyContinue)

# Required formatting for Datto RMM monitor component
Write-Host "<-Start Diagnostic->"

# ----------------------------------------------------------------------------
# Service check
# ----------------------------------------------------------------------------
$ZorusService = Get-Service -Name ZorusDeploymentService -ErrorAction SilentlyContinue
if ($null -eq $ZorusService) {
    Write-Host "- Zorus service is not present. Software does not appear to be installed."
    $status = "Not installed"
    if ($AlertOnServiceMissing) { $alert = $true }
}
else {
    if ($ZorusService.Status -ne "Running") {
        Write-Host "! Zorus service is present, but not running."
        $status = "Service not running"
        $alert  = $true
    }
    else {
        Write-Host "- Zorus service is present and running."
    }

    # Legacy agent check: key missing means the agent never connected to the platform.
    if (!($alert)) {
        if (!(Test-Path $AgentRegKeyPath)) {
            Write-Host "! Zorus registry key, $AgentRegKeyPath, does not exist."
            Write-Host "  This occurs on older agent installs deployed with an invalid token. Current agents fail the install"
            Write-Host "  if the token is invalid or the platform cannot be reached."
            $status = "Not connected"
            $alert  = $true
        }
    }

    # Credentials
    if (!($alert)) {
        if ($AgentReg.ValidCredentials -ne 1) {
            Write-Host "! Zorus agent does not have valid credentials to communicate with the platform. Please verify installation."
            Write-Host "  This can occur if the endpoint is deleted from the platform without uninstalling the agent, or there is a mismatch. Remove software and agent in platform and retry."
            $status = 'Invalid Credentials'
            $alert  = $true
        }
        else {
            Write-Host "- Credentials for communicating with the Zorus platform are valid."
        }
    }

    # Enabled in portal
    if (!($alert)) {
        if ($AgentReg.AgentEnabled -ne 1) {
            Write-Host "! Zorus agent is not enabled in the platform. Check that a license is available and the endpoint is enabled."
            $status = "Not Enabled"
            $alert  = $true
        }
    }

    # Version 4.5.0.0 or greater
    if (!($alert)) {
        $ServiceEXEPath = Join-Path $env:ProgramFiles "Zorus Inc\Archon Agent\Zorus Deployment Agent\ZorusDeploymentService.exe"
        $ProductVersion = $null
        if (Test-Path $ServiceEXEPath) {
            $ProductVersion = (Get-Item $ServiceEXEPath -ErrorAction SilentlyContinue).VersionInfo.ProductVersion
        }
        $ParsedVersion = $null
        if (-not [version]::TryParse("$ProductVersion", [ref]$ParsedVersion)) {
            Write-Host "- Could not read the Zorus agent version (value: '$ProductVersion'). Skipping version check."
        }
        elseif ($ParsedVersion -lt [version]'4.5.0.0') {
            Write-Host "! Zorus version is less than 4.5.0.0 and must be updated. Current version is $ProductVersion."
            $status = "Update Required"
            $alert  = $true
        }
        else {
            Write-Host "- Zorus version is 4.5.0.0 or greater. Current version is $ProductVersion."
        }
    }

    # Health states to ignore. Only alert (trigger remediation) on states where a repair makes sense.
    $NonAlertStates = @(
        'Agent disabled locally',
        'No internet connection.'
    )

    if (!($alert)) {
        if ($AgentInfoReg.AgentHealthState -ne 0) {
            $ErrorDetails = $AgentInfoReg.ErrorDetails
            if ($ErrorDetails -notin $NonAlertStates) {
                Write-Host "! Zorus agent health state indicates error. Error message: $ErrorDetails."
                $status = $ErrorDetails
                $alert  = $true
            }
            else {
                Write-Host "- Zorus agent health state (non-alert): $ErrorDetails"
            }
        }
        else {
            Write-Host "- Zorus agent health state shows good."
        }
    }

    # ------------------------------------------------------------------------
    # Timestamps: removed-from-portal check, then staleness check
    # ------------------------------------------------------------------------
    $Now               = Get-Date
    $LastSeen          = ConvertTo-ZorusDate $AgentInfoReg.LastSeen
    $LastUpdateAttempt = ConvertTo-ZorusDate $AgentInfoReg.LastUpdateAttempt

    if (!($alert)) {
        Write-Host "- Now: $Now"
        if ($LastSeen)          { Write-Host "- LastSeen: $LastSeen" }          else { Write-Host "! LastSeen registry value is missing or unparseable: '$($AgentInfoReg.LastSeen)'" }
        if ($LastUpdateAttempt) { Write-Host "- LastUpdateAttempt: $LastUpdateAttempt" } else { Write-Host "! LastUpdateAttempt registry value is missing or unparseable: '$($AgentInfoReg.LastUpdateAttempt)'" }

        if ($LastSeen -and $LastSeen -gt $Now.AddMinutes(5)) {
            Write-Host "! LastSeen is in the future. The registry value may be stored in UTC; staleness results may be skewed."
        }
    }

    # Agent removed from portal: LastUpdateAttempt is more than 10 days after LastSeen
    if (!($alert)) {
        if ($LastSeen -and $LastUpdateAttempt) {
            if ($LastUpdateAttempt -gt $LastSeen) {
                $daysApart = [math]::Round(($LastUpdateAttempt - $LastSeen).TotalDays, 2)
                Write-Host "- Difference between LastUpdateAttempt and LastSeen (days): $daysApart"
                if ($daysApart -gt 10) {
                    Write-Host "! Agent appears removed from portal. LastUpdateAttempt is more than 10 days after LastSeen."
                    $status = "Removed from portal"
                    $alert  = $true
                }
                else {
                    Write-Host "- LastSeen and LastUpdateAttempt are within 10 days."
                }
            }
            else {
                Write-Host "- LastSeen is equal or more recent than LastUpdateAttempt. No portal removal indicated."
            }
        }
        else {
            Write-Host "- Skipping portal removal check due to missing or invalid timestamps."
        }
    }

    # Staleness: LastSeen older than $StaleHours, outside the boot/wake/service-start grace window
    if (!($alert)) {
        $ageHours = $null
        if ($LastSeen) { $ageHours = [math]::Round(($Now - $LastSeen).TotalHours, 1) }

        if ($null -ne $ageHours -and $ageHours -le $StaleHours) {
            Write-Host "- LastSeen is $ageHours hours old (threshold: $StaleHours hours)."
        }
        else {
            if ($null -eq $ageHours) { Write-Host "- LastSeen is unavailable; treating as stale." }
            else                     { Write-Host "- LastSeen is $ageHours hours old (threshold: $StaleHours hours)." }

            # Last boot
            $BootTime = $null
            try { $BootTime = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime } catch { }
            if ($BootTime) { Write-Host "- Last boot time: $BootTime" }

            # Last wake: Power-Troubleshooter event 1 = system resumed from sleep/hibernate
            $WakeTime = $null
            try {
                $w = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Power-Troubleshooter'; Id = 1 } -MaxEvents 1 -ErrorAction Stop
                $WakeTime = $w.TimeCreated
            } catch { }
            if ($WakeTime) { Write-Host "- Last wake time: $WakeTime" } else { Write-Host "- No wake event found in the System log." }

            # Zorus service process start time
            $ServiceStart = $null
            try {
                $svcCim = Get-CimInstance Win32_Service -Filter "Name='ZorusDeploymentService'" -ErrorAction Stop
                if ($svcCim.ProcessId -gt 0) { $ServiceStart = (Get-Process -Id $svcCim.ProcessId -ErrorAction Stop).StartTime }
            } catch { }
            if ($ServiceStart) { Write-Host "- Zorus service started: $ServiceStart" }

            # Most recent of boot / wake / service start
            $reference = $null
            foreach ($t in @($BootTime, $WakeTime, $ServiceStart)) {
                if ($t -and ($null -eq $reference -or $t -gt $reference)) { $reference = $t }
            }

            if ($reference -and $Now -lt $reference.AddHours($GraceHours)) {
                Write-Host "- Less than $GraceHours hour(s) since the latest boot/wake/service start ($reference). LastSeen may be inaccurate. Skipping..."
            }
            else {
                Write-Host "! Agent has not communicated with the platform in over $StaleHours hours. Agent communication may not be functioning."
                $status = "Not connected"
                $alert  = $true
            }
        }
    }

    # ------------------------------------------------------------------------
    # Filtering state
    # IsFilteringEnabled is global (user selection + platform config). UserFilterEnabled is the user selection only.
    # During the ~10 seconds it takes to transition the filtering state this can be briefly wrong.
    # ------------------------------------------------------------------------
    if (!($alert)) {
        $IsFilteringEnabled = $AgentInfoReg.IsFilteringEnabled
        $UserFilterEnabled  = $AgentReg.UserFilterEnabled
        # UserFilterEnabled does not exist until the next service start. If missing, assume enabled.
        if ($null -eq $UserFilterEnabled) { $UserFilterEnabled = 1 }

        if (($IsFilteringEnabled -eq 1) -and ($UserFilterEnabled -eq 1)) {
            Write-Host "- Filtering is enabled."
        }
        elseif ($UserFilterEnabled -eq 0) {
            Write-Host "! Filtering disabled by the user."
            $status = "Filtering disabled by user"
            if ($AlertOnUserDisable) { $alert = $true }
        }
        else {
            Write-Host "! Filtering disabled by the portal."
            $status = "Filtering disabled in portal"
            $alert  = $true
        }
    }

    Write-Host "`nEndpoint Details:"
    Write-Host "`tZorus Customer Name: $($AgentInfoReg.AssignedCustomer)"
    Write-Host "`tLicense ID: $($AgentInfoReg.LicenseId)`n"
}

Write-Host '<-End Diagnostic->'
Write-Host '<-Start Result->'
Write-Host "STATUS=$status"
Write-Host '<-End Result->'
if ($alert) { exit 1 } else { exit 0 }
