#Requires -Version 7.2
<#
.SYNOPSIS
    Runs one AI turn of a root cause analysis case, out of the web process (started by Start-PortalRcaAi).
.DESCRIPTION
    Reads data/rca/<case>/ai-request.json - exactly the text that the user reviewed - and calls the
    engine in use of Admin > RCA (Portal.RcaAi). The answer is checked (events and references must exist) and stored in the case.
#>
[CmdletBinding()] param([Parameter(Mandatory)] [ValidatePattern('^RCA-\d{8}-[A-Z0-9]{6}$')] [string] $CaseId)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
foreach ($m in 'Core', 'Security', 'Vault', 'Jobs', 'Rca', 'RcaAi') { Import-Module (Join-Path $root "modules/Portal.$m.psm1") -Force -DisableNameChecking }

$reqPath = Join-Path (Get-PortalPath -Name Rca) "$CaseId/ai-request.json"
$req = $null
try {
    $req = Read-PortalJson -Path $reqPath
    if (-not $req) { throw 'The request of the analysis was not found.' }
    $set = Get-PortalRcaSettings
    if (-not $set.enabled) { throw 'The AI was disabled in Admin > RCA.' }
    if ($req.engine -ne "$($set.engine)|$($set.baseUrl)|$($set.model)") { throw 'The AI engine was changed after the review. Review the text again before sending it.' }
    $a = Invoke-PortalRcaTurn -Request $req -Settings $set -Actor ([string]$req.by) -RequestId $CaseId -Deadline ([datetime]::UtcNow.AddMinutes([int]$set.timeoutMinutes))
    $case = Get-PortalRcaCase -Id $CaseId
    $res = ConvertFrom-PortalRcaAnswer -Text $a.text -Case $case -Events @(Get-PortalRcaEvents -Id $CaseId) -Mask @($req.mask) -Urls (@($a.urls) + @($a.cited))
    $res['notes'] = @(@($res.notes) + @($a.notes)); $res['pages'] = @($a.cited)
    Complete-PortalRcaAi -Id $CaseId -Result $res -Message ([string]$req.message) -By ([string]$req.by) -Usage ([ordered]@{ engine = $set.engineName; location = $set.location; model = $set.model; input = $a.usage.input; output = $a.usage.output; searches = $a.usage.searches })
    Write-Host "Analysis of $CaseId finished ($($a.usage.input) + $($a.usage.output) tokens, $($a.usage.searches) searches)."
}
catch {
    $m = $_.Exception.Message
    if ($_.Exception -is [System.Threading.Tasks.TaskCanceledException] -or $m -match 'Timeout') { $m = 'The AI service did not answer within the configured timeout.' }
    Write-Host "ERROR: $m"
    Complete-PortalRcaAi -Id $CaseId -ErrorText $m -Message '' -By ''
    exit 1
}
