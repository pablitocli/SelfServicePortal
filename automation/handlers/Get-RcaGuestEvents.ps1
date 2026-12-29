#Requires -Version 7.2
<#
.SYNOPSIS
    Catalog handler - guest event collection for a root cause analysis case (read-only).
.DESCRIPTION
    Runs a read-only script through VMware Tools and returns the individual events of the window, with their id and time in
    UTC: Windows System, Application and Failover Clustering logs (critical, error, warning and the information events that
    explain a restart), or the Linux journal (warning and above, plus kernel messages).
    Output: rca-guest-events.json, which RCA imports into the case.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Site,
    [Parameter(Mandatory)] [string] $VMName,
    [Parameter(Mandatory)] [string] $IncidentTime,
    [ValidateRange(5, 1440)] [int] $MinutesBefore = 60,
    [ValidateRange(5, 1440)] [int] $MinutesAfter = 60,
    [Parameter(Mandatory)] [pscredential] $GuestCredential,
    [Parameter(Mandatory)] $Context
)

$ErrorActionPreference = 'Stop'
if (-not (Get-Command Write-JobLog -ErrorAction SilentlyContinue)) {
    function Write-JobLog { param([string] $Message, [string] $Level = 'INFO') Write-Host "[$Level] $Message" }
}
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Guest.psm1') -Force -DisableNameChecking
Import-Module (Join-Path $Context.PortalRoot 'automation/lib/Portal.Diagnostics.psm1') -Force -DisableNameChecking

$ops = if ($Context.Operations -and $Context.Operations.Contains('troubleshooting')) { $Context.Operations.troubleshooting } else { @{} }
$tz  = if ($ops -and $ops['timeZone']) { [string]$ops['timeZone'] } else { 'UTC' }
$window = Resolve-PortalTimeWindow -Mode Incident -IncidentTime $IncidentTime -MinutesBefore $MinutesBefore -MinutesAfter $MinutesAfter -TimeZone $tz
Write-JobLog -Level STEP "Window: $($window.Label)"

$g = Resolve-PortalGuestVM -Name $VMName -Server $Context.VIServer -TimeoutSeconds 60
if (-not $g.Family) { throw "The guest OS family of $VMName could not be determined (VMware Tools)." }
$max = 250
if ($g.Family -eq 'windows') {
    $s = $window.Start.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ'); $e = $window.End.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $script = @"
`$st = [DateTime]::Parse('$s', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal).ToLocalTime()
`$en = [DateTime]::Parse('$e', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal).ToLocalTime()
`$ev = @()
foreach (`$log in 'System', 'Application', 'Microsoft-Windows-FailoverClustering/Operational') { try { `$ev += @(Get-WinEvent -FilterHashtable @{ LogName = `$log; Level = 1, 2, 3; StartTime = `$st; EndTime = `$en } -MaxEvents 400 -ErrorAction Stop) } catch { } }
try { `$ev += @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1074, 6005, 6006, 6008, 6009, 12, 13; StartTime = `$st; EndTime = `$en } -MaxEvents 60 -ErrorAction Stop | Where-Object { `$_.ProviderName -match 'User32|EventLog|Kernel-General' }) } catch { }
`$total = `$ev.Count
`$sel = @(`$ev | Sort-Object LogName, RecordId -Unique | Sort-Object @{ e = { if (`$_.Level -eq 0 -or `$_.Level -eq 4) { 2 } else { `$_.Level } } }, TimeCreated | Select-Object -First $max)
`$rows = @(`$sel | Sort-Object TimeCreated | ForEach-Object { `$m = ([string]`$_.Message -replace '\s+', ' '); if (`$m.Length -gt 350) { `$m = `$m.Substring(0, 350) }
    [ordered]@{ t = `$_.TimeCreated.ToUniversalTime().ToString('o'); id = `$_.Id; p = `$_.ProviderName; l = `$_.Level; m = `$m } })
`$o = [ordered]@{ total = `$total; events = `$rows }
Write-Output ('__SSP_JSON=' + (`$o | ConvertTo-Json -Depth 4 -Compress))
"@
    $type = 'PowerShell'
}
else {
    $s = $window.Start.UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss'); $e = $window.End.UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')
    $script = @"
command -v journalctl >/dev/null 2>&1 || { echo 'ERROR: journalctl is not available'; exit 1; }
{ journalctl --utc -p 4 --since '$s UTC' --until '$e UTC' -o short-iso --no-pager -q 2>/dev/null; journalctl --utc -k -p 5 --since '$s UTC' --until '$e UTC' -o short-iso --no-pager -q 2>/dev/null; } | sort -u | cut -c1-420 | tail -n $max | sed 's/^/EVT|/' || true
exit 0
"@
    $type = 'Bash'
}
Write-JobLog -Level STEP "Reading events of $VMName ($($g.Family)) through VMware Tools"
$out = Invoke-PortalGuestScript -VM $g.VM -Credential $GuestCredential -ScriptText $script -Type $type -Server $Context.VIServer -TimeoutSeconds 300 -Description 'read-only event collection'

$levels = @{ 1 = 'Critical'; 2 = 'Error'; 3 = 'Warning' }
$events = [System.Collections.Generic.List[object]]::new(); $total = 0
if ($g.Family -eq 'windows') {
    $d = Get-PortalGuestData -Output $out
    $total = [int]$d['total']
    foreach ($x in @($d['events'])) {
        if (-not $x) { continue }
        $at = if ($x['t'] -is [datetime]) { $x['t'].ToUniversalTime().ToString('o') } else { [string]$x['t'] }
        $events.Add([ordered]@{ t = $at; src = 'windows'; host = $VMName; sev = $(if ($levels.ContainsKey([int]$x['l'])) { $levels[[int]$x['l']] } else { 'Information' }); code = [string]$x['id']; provider = [string]$x['p']; msg = [string]$x['m'] })
    }
}
else {
    foreach ($l in @($out -split "\r?\n")) {
        if ($l -notmatch '^EVT\|(\S+)\s+(\S+)\s+([^\s:\[]+)(?:\[\d+\])?:\s*(.*)$') { continue }
        $total++
        $events.Add([ordered]@{ t = $Matches[1]; src = 'linux'; host = $VMName; sev = ''; code = ''; provider = $Matches[3]; msg = $Matches[4] })
    }
}
if ($total -gt $events.Count) { Write-JobLog -Level WARN "$total events in the window: the $($events.Count) most severe were returned." }
$null = New-Item -ItemType Directory -Path $Context.ReportDir -Force
ConvertTo-Json -InputObject ([ordered]@{ vm = $VMName; family = $g.Family; window = $window.Label; total = $total; events = $events.ToArray() }) -Depth 5 |
    Set-Content -LiteralPath (Join-Path $Context.ReportDir 'rca-guest-events.json') -Encoding utf8
Write-JobLog -Level OK "$($events.Count) event(s) collected."
return [ordered]@{ VM = $VMName; Window = $window.Label; Events = $events.Count; Report = 'rca-guest-events.json' }
