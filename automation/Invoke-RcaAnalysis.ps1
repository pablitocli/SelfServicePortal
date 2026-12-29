#Requires -Version 7.2
<#
.SYNOPSIS
    Runs one AI turn of a root cause analysis case, out of the web process (started by Start-PortalRcaAi).
.DESCRIPTION
    Reads data/rca/<case>/ai-request.json - exactly the text that the user reviewed - and calls the service of
    Admin > RCA: the Claude API (with web search limited to the vendor domains) or an OpenAI-compatible service
    (Ollama, LM Studio, vLLM...). The answer is checked (events and references must exist) and stored in the case.
#>
[CmdletBinding()] param([Parameter(Mandatory)] [ValidatePattern('^RCA-\d{8}-[A-Z0-9]{6}$')] [string] $CaseId)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = if ($env:SSP_PORTAL_ROOT) { $env:SSP_PORTAL_ROOT } else { Split-Path -Parent $PSScriptRoot }
$env:SSP_PORTAL_ROOT = $root
foreach ($m in 'Core', 'Security', 'Vault', 'Jobs', 'Rca') { Import-Module (Join-Path $root "modules/Portal.$m.psm1") -Force -DisableNameChecking }

function Invoke-AiPost {
    <# POST with the error text of the service and a retry when it is busy. #>
    param([string] $Uri, [hashtable] $Headers, $Body, [int] $TimeoutSec)
    $json = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 40 -Compress))
    for ($i = 0; ; $i++) {
        $r = Invoke-WebRequest -Uri $Uri -Method Post -Headers $Headers -Body $json -ContentType 'application/json; charset=utf-8' -TimeoutSec $TimeoutSec -SkipHttpErrorCheck -MaximumRedirection 0
        $code = [int]$r.StatusCode
        $text = if ($r.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
        if ($code -lt 300) { return ($text | ConvertFrom-Json -AsHashtable -Depth 64) }
        if ($code -in 429, 500, 502, 503, 529 -and $i -lt 2) { Start-Sleep -Seconds (10 * ($i + 1)); continue }
        $msg = try { $e = ($text | ConvertFrom-Json -AsHashtable).error; if ($e -is [string]) { $e } else { [string]$e.message } } catch { '' }
        if (-not $msg) { $msg = if ($text.Length -gt 300) { $text.Substring(0, 300) } else { $text } }
        $hint = switch ($code) { 401 { ' Check the API key in Admin > RCA.' } 404 { ' Check the address and the model in Admin > RCA.' } default { '' } }
        $ex = [System.InvalidOperationException]::new("The AI service answered HTTP ${code}: $msg$hint"); $ex.Data['code'] = $code; $ex.Data['text'] = $msg
        throw $ex
    }
}

function Invoke-ClaudeTurn {
    param($Request, $Settings, [string] $Key, [datetime] $Deadline)
    $domains = [System.Collections.Generic.List[string]]::new(); foreach ($d in $Settings.domains) { $domains.Add($d) }
    $search = $Settings.webSearch -and $Settings.maxSearches -gt 0 -and $domains.Count
    $messages = @([ordered]@{ role = 'user'; content = $Request.user })
    $headers = @{ 'x-api-key' = $Key; 'anthropic-version' = '2026-10-21' }
    $text = [System.Text.StringBuilder]::new(); $urls = [ordered]@{}; $cited = [ordered]@{}; $u = [ordered]@{ input = 0; output = 0; searches = 0 }; $notes = @()
    for ($n = 0; $n -lt 12; $n++) {
        $left = [int]($Deadline - [datetime]::UtcNow).TotalSeconds; if ($left -lt 10) { throw 'The analysis took longer than the configured timeout.' }
        $body = [ordered]@{ model = $Settings.model; max_tokens = [int]$Settings.maxTokens; system = $Request.system; messages = $messages }
        if ($search) { $body['tools'] = @([ordered]@{ type = 'web_search_20250305'; name = 'web_search'; max_uses = [int]$Settings.maxSearches; allowed_domains = $domains.ToArray() }) }
        try { $r = Invoke-AiPost -Uri ($Settings.baseUrl.TrimEnd('/') + '/v1/messages') -Headers $headers -Body $body -TimeoutSec $left }
        catch {
            $t = [string]$_.Exception.Data['text']
            if ($search -and $_.Exception.Data['code'] -eq 400) {
                # A site can refuse the search service: go on without that site, or without search.
                $out = @($domains | Where-Object { $t -match [regex]::Escape($_) })
                if ($out.Count) { foreach ($d in $out) { $null = $domains.Remove($d) }; $notes += "Not searchable by the AI service: $($out -join ', ')."; if (-not $domains.Count) { $search = $false }; continue }
                if ($t -match '(?i)web.?search') { $search = $false; $notes += 'Web search is not available for this API key: only the library was used.'; continue }
            }
            throw
        }
        $u.input += [int]$r.usage.input_tokens; $u.output += [int]$r.usage.output_tokens
        if ($r.usage.Contains('server_tool_use') -and $r.usage.server_tool_use) { $u.searches += [int]$r.usage.server_tool_use['web_search_requests'] }
        foreach ($b in @($r.content)) {
            if ($b.type -eq 'text') {
                [void]$text.Append($b.text)
                if ($b.Contains('citations') -and $b.citations) { foreach ($c in $b.citations) { if ($c['url'] -match '^https://') { $cited[$c.url] = [string]$c['title'] } } }
            }
            elseif ($b.type -eq 'web_search_tool_result') { foreach ($c in @($b.content)) { if ($c -is [System.Collections.IDictionary] -and $c['url'] -match '^https://') { $urls[$c.url] = [string]$c['title'] } } }
        }
        if ($r.stop_reason -eq 'pause_turn') { $messages += [ordered]@{ role = 'assistant'; content = $r.content }; continue }
        if ($r.stop_reason -eq 'max_tokens') { throw 'The answer was cut by the output limit. Raise "Output limit" in Admin > RCA.' }
        if ($r.stop_reason -eq 'refusal') { throw 'The AI service declined this request.' }
        break
    }
    return @{ text = $text.ToString(); urls = @($urls.Keys | ForEach-Object { @{ url = $_; title = $urls[$_] } }); cited = @($cited.Keys | ForEach-Object { [ordered]@{ url = $_; title = $cited[$_] } }); usage = $u; notes = $notes }
}

function Invoke-OpenAiTurn {
    param($Request, $Settings, [string] $Key, [datetime] $Deadline)
    $headers = @{}; if ($Key) { $headers['Authorization'] = "Bearer $Key" }
    $body = [ordered]@{ model = $Settings.model; max_tokens = [int]$Settings.maxTokens; stream = $false; response_format = @{ type = 'json_object' }
                        messages = @([ordered]@{ role = 'system'; content = $Request.system }, [ordered]@{ role = 'user'; content = $Request.user }) }
    $uri = $Settings.baseUrl.TrimEnd('/') + '/chat/completions'
    $sec = [int]($Deadline - [datetime]::UtcNow).TotalSeconds
    try { $r = Invoke-AiPost -Uri $uri -Headers $headers -Body $body -TimeoutSec $sec }
    catch { if ($_.Exception.Data['code'] -ne 400) { throw }; $body.Remove('response_format'); $r = Invoke-AiPost -Uri $uri -Headers $headers -Body $body -TimeoutSec $sec }
    $c = @($r.choices)[0]
    if ($c['finish_reason'] -eq 'length') { throw 'The answer was cut by the output or context limit of the model.' }
    $us = if ($r.Contains('usage') -and $r.usage) { $r.usage } else { @{} }
    return @{ text = ([string]$c.message.content -replace '(?s)<think>.*?</think>', ''); urls = @(); cited = @(); usage = [ordered]@{ input = [int]$us['prompt_tokens']; output = [int]$us['completion_tokens']; searches = 0 }; notes = @() }
}

$reqPath = Join-Path (Get-PortalPath -Name Rca) "$CaseId/ai-request.json"
$req = $null
try {
    $req = Read-PortalJson -Path $reqPath
    if (-not $req) { throw 'The request of the analysis was not found.' }
    $set = Get-PortalRcaSettings
    if (-not $set.enabled) { throw 'The AI was disabled in Admin > RCA.' }
    $key = if ($set.keySet) { (Get-PortalVaultSecret -Id $set.keyId -Purpose system -Actor ([string]$req.by) -RequestId $CaseId).Credential.GetNetworkCredential().Password } else { '' }
    $deadline = [datetime]::UtcNow.AddMinutes([int]$set.timeoutMinutes)
    $a = if ($set.provider -eq 'anthropic') { Invoke-ClaudeTurn -Request $req -Settings $set -Key $key -Deadline $deadline } else { Invoke-OpenAiTurn -Request $req -Settings $set -Key $key -Deadline $deadline }
    $case = Get-PortalRcaCase -Id $CaseId
    $res = ConvertFrom-PortalRcaAnswer -Text $a.text -Case $case -Events @(Get-PortalRcaEvents -Id $CaseId) -Mask @($req.mask) -Urls (@($a.urls) + @($a.cited))
    $res['notes'] = @(@($res.notes) + @($a.notes)); $res['pages'] = @($a.cited)
    Complete-PortalRcaAi -Id $CaseId -Result $res -Message ([string]$req.message) -By ([string]$req.by) -Usage ([ordered]@{ model = $set.model; input = $a.usage.input; output = $a.usage.output; searches = $a.usage.searches })
    Write-Host "Analysis of $CaseId finished ($($a.usage.input) + $($a.usage.output) tokens, $($a.usage.searches) searches)."
}
catch {
    $m = $_.Exception.Message
    if ($_.Exception -is [System.Threading.Tasks.TaskCanceledException] -or $m -match 'Timeout') { $m = 'The AI service did not answer within the configured timeout.' }
    Write-Host "ERROR: $m"
    Complete-PortalRcaAi -Id $CaseId -ErrorText $m -Message '' -By ''
    exit 1
}
