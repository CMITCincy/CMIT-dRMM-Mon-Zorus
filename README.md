# CMIT Datto RMM: Zorus Archon Agent Monitor and Remediation

PowerShell components for Datto RMM that monitor the health of the Zorus Archon Agent on Windows endpoints and repair it when it breaks.

| Script | Version | Datto RMM component type | Purpose |
|---|---|---|---|
| `cmit-drmm-mon-zorus.ps1` | 2026.06.26.001 | Monitor | Current production monitor (header name `Mon-ZorusAgent.ps1`). |
| `Mon-ZorusAgent-v2.ps1` | 2026.11.12.001 | Monitor | Test version of the monitor. Runs alongside the production monitor. |
| `Rem-ZorusAgentRepair.ps1` | 2026.11.12.001 | Script (remediation) | Tiered repair that pairs with the monitor. |

All scripts run as SYSTEM on Windows with Windows PowerShell 5.1 or later.

## How they fit together

1. The monitor runs on a schedule and reads the Zorus service and registry state.
2. If something is wrong, it exits `1`, which raises a Datto RMM alert with a `STATUS=` value describing the problem.
3. The alert's response runs `Rem-ZorusAgentRepair.ps1`, which works through repair tiers and stops at the first one that brings the agent back.
4. If the repair cannot fix it, the repair exits `1` and its output tells the tech what to look at.

## Monitor (`Mon-ZorusAgent-v2.ps1`)

### What it checks

Checks run in order. The first failure sets the status and the remaining checks are skipped.

| Check | Alert `STATUS` |
|---|---|
| `ZorusDeploymentService` exists | `Not installed` (only alerts if `AlertOnServiceMissing` is true) |
| Service is running | `Service not running` |
| `HKLM:\SOFTWARE\Zorus Inc.\Archon Agent` exists (legacy invalid-token installs) | `Not connected` |
| `ValidCredentials` = 1 | `Invalid Credentials` |
| `AgentEnabled` = 1 (license / enabled in portal) | `Not Enabled` |
| Agent version is 4.5.0.0 or later | `Update Required` |
| `AgentHealthState` = 0 | The agent's own `ErrorDetails` text. `Agent disabled locally` and `No internet connection.` are logged but do not alert. |
| `LastUpdateAttempt` is not more than 10 days after `LastSeen` | `Removed from portal` |
| `LastSeen` is newer than `StaleHours`, outside the grace window after boot, wake, or service start | `Not connected` |
| Filtering is enabled by the user and the portal | `Filtering disabled by user` (only alerts if `AlertOnUserDisable` is true) or `Filtering disabled in portal` |

When everything passes, the status is `OK`. The output also lists the Zorus customer name and license ID for the endpoint.

### Component variables

All are optional and have safe defaults.

| Variable | Type | Default | Notes |
|---|---|---|---|
| `AlertOnUserDisable` | Boolean | `true` | Alert when the end user turns filtering off. |
| `AlertOnServiceMissing` | Boolean | `true` | Alert when Zorus is not installed. |
| `StaleHours` | String | `48` | Hours without a `LastSeen` update before `Not connected` fires. Range 1 to 720. |
| `GraceHours` | String | `1` | Hours after boot, wake, or service start before staleness can alert. Range 0 to 24. |

### Output

The script uses the Datto RMM monitor format:

```
<-Start Diagnostic->
- ...check results...
<-End Diagnostic->
<-Start Result->
STATUS=OK
<-End Result->
```

Exit code `0` means healthy, `1` means alert.

## Remediation (`Rem-ZorusAgentRepair.ps1`)

### Repair tiers

| Tier | Action | When it runs |
|---|---|---|
| 0 | Install Zorus with the deployment token. | Service and EXE are both missing. |
| 1 | Restart `ZorusDeploymentService` (sets startup to Automatic if Disabled) and wait for `LastSeen` to advance. | Skipped when a restart cannot help: missing registry key, invalid credentials, or removed from portal. |
| 2 | Connectivity diagnostics: DNS and TCP 443 to Zorus hosts, WinHTTP proxy, Windows Time, DNS servers. | Always after Tier 1. If the network is failing, the script stops here because a reinstall will not help. |
| 3 | Uninstall with the Zorus removal tool, then reinstall. | Only when `AllowReinstall` is true, a token is available, and no automatic reinstall has happened in the last 24 hours. |

If the agent is disabled in the Zorus portal (`AgentEnabled` = 0), the script exits without changes because that needs a tech in the portal.

### Component variables

Names are case sensitive.

| Variable | Type | Default | Notes |
|---|---|---|---|
| `Password` | Password | blank | Zorus uninstall password, if one is set. |
| `ZorusDeploymentToken` | Password | blank | Deployment token. Falls back to the site variable `SiteZorusDeploymentToken`. |
| `AllowReinstall` | Boolean | `false` | Enables Tier 3. |
| `VerifyZorusDownloads` | Boolean | `true` | Checks the Authenticode signature, Zorus signer, and certificate chain of downloaded installers. |
| `RestartWaitSeconds` | String | `300` | How long to wait for a check-in after a restart. Range 60 to 900. |
| `ZorusTestHosts` | String | blank | Extra comma-separated hostnames to test on port 443. Use the endpoints in Zorus's firewall documentation. |
| `ZorusInstallUrl` | String | Zorus default | Override for the installer download. |
| `ZorusRemovalUrl` | String | Zorus default | Override for the removal tool download. |

Store the token and uninstall password as Datto RMM Password variables (or the site variable) so they never appear in the script. The script masks both in its output and scrubs them from the MSI log it leaves in `%TEMP%\ZorusInstallLog.log`.

### State it writes

- `HKLM:\SOFTWARE\CMIT\ZorusRepair\LastReinstallUtc` records the last automatic reinstall for the 24-hour cooldown.

### Exit codes

- `0`: the agent was recovered or installed and checked in with the platform.
- `1`: not recovered. Read the `RESULT:` line and the output above it.

## Deployment notes

- Test any change on a small group of endpoints before rolling it out, and follow normal change approval.
- Before an automatic reinstall, delete the endpoint from the Zorus portal if it still exists there, or a duplicate may consume an extra license. The repair logs a reminder about this.
- Leave `AllowReinstall` off until you are comfortable with Tiers 0 to 2 in your environment.
- The registry dates are parsed in a culture-safe way. If `LastSeen` looks to be in the future, the monitor warns that the value may be stored in UTC.

## Versioning

Versions use `yyyy.MM.dd.nnn`. Each script has a change log in its header comment block. Update the version and change log there when you make a change.

## Author

pellis@cmitsolutions.com
