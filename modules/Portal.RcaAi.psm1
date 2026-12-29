#Requires -Version 7.2
<#
.SYNOPSIS
    Portal.RcaAi - AI engines of the root cause analysis: catalog, settings, calls and connection test.
.DESCRIPTION
    An engine is a service that answers the analysis: Claude Platform, Claude in Amazon Bedrock or Microsoft Foundry,
    OpenAI, Azure OpenAI, Gemini, Ollama, or any OpenAI-compatible server. Each one keeps its own address, model and
    credential, so changing the engine in use does not lose the others. Credentials live in the vault, one entry per
    engine (rca-ai-<engine>); data/rca/settings.json never holds them.
#>

$ErrorActionPreference = 'Stop'
$script:DefaultDomains = @('learn.microsoft.com', 'support.microsoft.com', 'knowledge.broadcom.com', 'techdocs.broadcom.com', 'veeam.com', 'documentation.ubuntu.com', 'ubuntu.com', 'almalinux.org')

function Get-AV { param($Object, [string] $Key, $Default = $null) if ($Object -is [System.Collections.IDictionary] -and $Object.Contains($Key) -and $null -ne $Object[$Key]) { return $Object[$Key] } return $Default }

#region Catalog

# auth: key = x-api-key, bearer = Authorization: Bearer, apikey = api-key, basic = user and password, none.
$script:Engines = [ordered]@{
    'claude'       = @{ name = 'Claude Platform'; protocol = 'anthropic'; url = 'https://api.anthropic.com'; example = 'https://api.anthropic.com'; model = 'claude-sonnet-5-6'; models = @('claude-sonnet-5-6', 'claude-opus-5-6', 'claude-haiku-5-5'); auth = @('key'); context = 200000; webSearch = $true
                        help = 'Create the API key in the Claude Console (platform.claude.com). The only engine, with Foundry, that searches the vendor sites.' }
    'bedrock'      = @{ name = 'Claude in Amazon Bedrock'; protocol = 'anthropic'; url = ''; example = 'https://bedrock-mantle.us-east-1.api.aws/anthropic'; model = ''; models = @('anthropic.claude-sonnet-5-5', 'anthropic.claude-opus-5-5', 'anthropic.claude-haiku-5-5'); auth = @('key'); context = 200000; webSearch = $false
                        help = 'Credential: an Amazon Bedrock API key (bearer token). Use the region of your account in the address. No web search.' }
    'foundry'      = @{ name = 'Claude in Microsoft Foundry'; protocol = 'anthropic'; url = ''; example = 'https://my-resource.services.ai.azure.com/anthropic'; model = ''; models = @(); auth = @('key'); context = 200000; webSearch = $true
                        help = 'Credential: the key of the Foundry resource. Model: the name of the deployment.' }
    'openai'       = @{ name = 'OpenAI'; protocol = 'openai'; url = 'https://api.openai.com/v1'; example = 'https://api.openai.com/v1'; model = ''; models = @(); auth = @('bearer'); context = 128000; webSearch = $false; tokenParam = 'max_completion_tokens'
                        help = 'Credential: an API key of the OpenAI platform. "Save and test" lists the models of your account.' }
    'azure-openai' = @{ name = 'Azure OpenAI'; protocol = 'openai'; url = ''; example = 'https://my-resource.openai.azure.com/openai/v1'; model = ''; models = @(); auth = @('apikey'); context = 128000; webSearch = $false; tokenParam = 'max_completion_tokens'
                        help = 'Credential: the key of the Azure resource. Model: the name of the deployment.' }
    'gemini'       = @{ name = 'Google Gemini'; protocol = 'openai'; url = 'https://generativelanguage.googleapis.com/v1beta/openai'; example = 'https://generativelanguage.googleapis.com/v1beta/openai'; model = 'gemini-3.8-flash'; models = @('gemini-3.8-flash'); auth = @('bearer'); context = 200000; webSearch = $false
                        help = 'Credential: a Gemini API key of Google AI Studio.' }
    'ollama'       = @{ name = 'Ollama (local model)'; protocol = 'ollama'; url = ''; example = 'http://ollama.lab:11434'; model = ''; models = @(); auth = @('none', 'basic', 'bearer'); context = 32768; webSearch = $false
                        help = 'Ollama has no sign-in of its own: use a credential only if a reverse proxy asks for it. The portal asks Ollama for the context below; more context needs more video memory.' }
    'custom'       = @{ name = 'Dedicated server (OpenAI-compatible)'; protocol = 'openai'; url = ''; example = 'https://llm.example.com/v1'; model = ''; models = @(); auth = @('bearer', 'none', 'apikey', 'basic'); context = 32768; webSearch = $false
                        help = 'vLLM, LM Studio, LiteLLM or another server with /chat/completions. The context must be the one that the server was started with.' }
}

function Get-PortalRcaEngineCatalog {
    <# The engines that Admin > RCA offers. #>
    foreach ($id in $script:Engines.Keys) {
        $e = $script:Engines[$id]
        [ordered]@{ id = $id; name = $e.name; example = $e.example; models = @($e.models); auth = @($e.auth); webSearch = $e.webSearch; help = $e.help }
    }
}

function Test-RcaPrivateHost {
    <# A server of the own network: localhost, private ranges, names without domain or with an internal suffix. #>
    param([string] $Name)
    $ip = $null; $h = $Name.Trim('[', ']')
    if ([System.Net.IPAddress]::TryParse($h, [ref]$ip)) { return [bool](Test-PortalIpInCidr -Ip $ip.ToString() -Cidr '127.0.0.0/8', '10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '::1/128', 'fc00::/7') }
    return ($h -notmatch '\.' -or $h -match '\.(lab|local|lan|internal|corp|home\.arpa)$')
}

function ConvertTo-RcaBaseUrl {
    <# People paste the full endpoint: keep only the base that the protocol needs. #>
    param([string] $Url, [string] $Protocol)
    $u = $Url.Trim().TrimEnd('/')
    switch ($Protocol) {
        'anthropic' { $u = $u -replace '(/v1)?(/messages)?$', '' }
        'openai'    { $u = $u -replace '/chat/completions$', '' }
        'ollama'    { $u = $u -replace '/(v1|api)(/chat(/completions)?)?$', '' }
    }
    return $u
}

#endregion

#region Settings

function Get-RcaEngineSettings {
    <# Saved values of an engine over its defaults. #>
    param([string] $Id, $Saved)
    $d = $script:Engines[$Id]
    $r = [ordered]@{ id = $Id; name = $d.name; protocol = $d.protocol; baseUrl = $d.url; model = $d.model; auth = $d.auth[0]; username = ''; contextTokens = $d.context; keyId = "rca-ai-$Id" }
    foreach ($k in 'baseUrl', 'model', 'auth', 'username', 'contextTokens', 'keyId') { $v = Get-AV $Saved $k; if ($null -ne $v) { $r[$k] = $v } }
    $r['keySet'] = [bool](Get-PortalVaultEntry -Id $r.keyId)
    $r['host'] = $(if ($r.baseUrl) { ([uri]$r.baseUrl).Host } else { '' })
    $r['location'] = $(if ($r.host -and (Test-RcaPrivateHost $r.host)) { 'private' } else { 'external' })
    $r['webSearch'] = $d.webSearch
    $r['configured'] = [bool]($r.baseUrl -and $r.model -and ($r.auth -eq 'none' -or $r.keySet))
    return $r
}

function Get-PortalRcaSettings {
    <#
    .SYNOPSIS General AI settings plus the engine: the one in use, or -Engine.
    .OUTPUTS  Keys of the engine at the top level (provider, baseUrl, model, auth, keySet...) and all of them in 'engines'.
    #>
    [CmdletBinding()] param([string] $Engine)
    $d = [ordered]@{ enabled = $false; engine = 'claude'; anonymize = $true; webSearch = $true; maxSearches = 5; language = 'English'; roles = @('Approver', 'Admin'); domains = @($script:DefaultDomains); maxTokens = 16000; timeoutMinutes = 10 }
    $s = Read-PortalJson -Path (Join-Path (Get-PortalPath -Name Rca) 'settings.json')
    $saved = @{}
    if ($s) {
        foreach ($k in @($s.Keys)) { if ($d.Contains($k) -and $null -ne $s[$k]) { $d[$k] = $s[$k] } }
        $saved = Get-AV $s 'engines' @{}
        # First 2.0.0 packages: one service only, with the key in rca-ai-key.
        if (-not $s.Contains('engine') -and $s.Contains('provider')) {
            $d.engine = if ($s.provider -eq 'anthropic') { 'claude' } else { 'custom' }
            $saved = @{ $d.engine = @{ baseUrl = $s.baseUrl; model = $s.model; keyId = 'rca-ai-key' } }
            if ($d.engine -eq 'custom' -and -not (Get-PortalVaultEntry -Id 'rca-ai-key')) { $saved[$d.engine]['auth'] = 'none' }
        }
    }
    if (-not $script:Engines.Contains([string]$d.engine)) { $d.engine = 'claude'; $d.enabled = $false }
    $d['active'] = $d.engine
    if ($Engine) { if (-not $script:Engines.Contains($Engine)) { throw "Unknown engine '$Engine'." }; $d.engine = $Engine }
    $all = [ordered]@{}; foreach ($id in $script:Engines.Keys) { $all[$id] = Get-RcaEngineSettings -Id $id -Saved (Get-AV $saved $id) }
    $e = $all[$d.engine]
    $d['engineName'] = $e.name; $d['provider'] = $e.protocol; $d['host'] = $e.host; $d['location'] = $e.location; $d['search'] = [bool]($e.webSearch -and $d.webSearch -and [int]$d.maxSearches -gt 0 -and @($d.domains).Count)
    foreach ($k in 'baseUrl', 'model', 'auth', 'username', 'contextTokens', 'keyId', 'keySet') { $d[$k] = $e[$k] }
    $d['engines'] = $all
    return $d
}

function Set-PortalRcaSettings {
    <#
    .SYNOPSIS Saves the general settings and the values of one engine.
    .PARAMETER InputData  engine = the engine being edited (default: the one in use); activate = use it for the analyses.
    #>
    [CmdletBinding()] param([Parameter(Mandatory)] $InputData, [Parameter(Mandatory)] [string] $Actor)
    $cur = Get-PortalRcaSettings
    $id = [string](Get-AV $InputData 'engine' $cur.active)
    if (-not $script:Engines.Contains($id)) { throw "Unknown engine '$id'." }
    $def = $script:Engines[$id]; $c = [ordered]@{}
    foreach ($k in 'enabled', 'anonymize', 'webSearch', 'maxSearches', 'language', 'roles', 'domains', 'maxTokens', 'timeoutMinutes') { $c[$k] = $cur[$k] }
    foreach ($k in 'enabled', 'anonymize', 'webSearch') { if ($InputData.Contains($k)) { $c[$k] = [bool]$InputData[$k] } }
    if ($InputData.Contains('language')) { $c.language = ([string]$InputData['language']).Trim() }
    foreach ($k in 'maxSearches', 'maxTokens', 'timeoutMinutes') { if ($InputData.Contains($k)) { $n = 0; if (-not [int]::TryParse([string]$InputData[$k], [ref]$n)) { throw "$k must be a number." }; $c[$k] = $n } }
    if ($InputData.Contains('roles')) { $c['roles'] = @(@($InputData['roles']) | Where-Object { $_ }) }
    if ($InputData.Contains('domains')) { $c['domains'] = @((([string](@($InputData['domains']) -join "`n")) -split '[\s,;]+') | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() } | Select-Object -Unique) }
    if ($c.language -notmatch '^[\p{L} ()-]{2,40}$') { throw 'The language is not valid.' }
    if ($c.maxSearches -lt 0 -or $c.maxSearches -gt 20) { throw 'Searches per analysis: 0 to 20.' }
    if ($c.maxTokens -lt 2000 -or $c.maxTokens -gt 64000) { throw 'Output limit: 2000 to 64000 tokens.' }
    if ($c.timeoutMinutes -lt 1 -or $c.timeoutMinutes -gt 30) { throw 'Timeout: 1 to 30 minutes.' }
    foreach ($r in $c.roles) { if ((Get-PortalRoleList) -notcontains $r) { throw "Unknown role '$r'." } }
    foreach ($d in $c.domains) { if ($d -notmatch '^[a-z0-9][a-z0-9.-]+\.[a-z]{2,}(/[A-Za-z0-9._/-]*)?$') { throw "'$d' is not a valid domain." } }

    # The engine being edited
    $old = $cur.engines[$id]; $e = [ordered]@{}
    foreach ($k in 'baseUrl', 'model', 'auth', 'username', 'contextTokens', 'keyId') { $e[$k] = $old[$k] }
    foreach ($k in 'baseUrl', 'model', 'auth', 'username') { if ($InputData.Contains($k)) { $e[$k] = ([string]$InputData[$k]).Trim() } }
    if ($InputData.Contains('contextTokens')) { $n = 0; if (-not [int]::TryParse([string]$InputData['contextTokens'], [ref]$n)) { throw 'Context must be a number of tokens.' }; $e.contextTokens = $n }
    if (-not $e.baseUrl) { $e.baseUrl = $def.url }
    if (-not $e.baseUrl) { throw "Enter the address of $($def.name) (for example $($def.example))." }
    if ($e.baseUrl -notmatch '^https?://[A-Za-z0-9.\-\[\]:]+(/[A-Za-z0-9._/-]*)?$') { throw "The service address is not valid (for example $($def.example))." }
    $e.baseUrl = ConvertTo-RcaBaseUrl -Url $e.baseUrl -Protocol $def.protocol
    $newHost = ([uri]$e.baseUrl).Host
    # Plain HTTP only for a server of your own: evidence and key must not cross the Internet in clear.
    if ($e.baseUrl -match '^http://' -and -not (Test-RcaPrivateHost $newHost)) { throw 'http:// is only accepted for a server on your own network. Use https://.' }
    if ($e.model -and $e.model -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/-]{1,100}$') { throw 'The model name is not valid.' }
    if ($e.auth -notin $def.auth) { throw "$($def.name) does not accept this type of credential." }
    if ($e.auth -eq 'basic' -and $e.username -notmatch '^[^\s:<>]{1,100}$') { throw 'Enter the user name of the service.' }
    if ($e.auth -ne 'basic') { $e.username = '' }
    if ($e.contextTokens -lt 8000 -or $e.contextTokens -gt 2000000) { throw 'Context: 8000 to 2000000 tokens.' }

    $secret = [string](Get-AV $InputData 'apiKey' ''); $keySet = $old.keySet
    if ($e.auth -ne 'none') {
        # The saved credential belongs to the address it was entered for: it is never sent to another one.
        $moved = $old.baseUrl -and ([uri]$old.baseUrl).GetLeftPart('Authority') -ne ([uri]$e.baseUrl).GetLeftPart('Authority')
        if ($keySet -and $moved -and -not $secret) { throw 'The address changed: enter the credential again. The saved one is only used with the address it was entered for.' }
        if ($secret) {
            Set-PortalVaultEntry -Id $e.keyId -Name "RCA AI: $($def.name)" -Type ApiToken -Secret $secret -Username $e.username -Target $e.baseUrl -Scope @{ system = $true } -Actor $Actor -New:(-not $keySet)
            $keySet = $true
        }
    }
    $ready = $e.model -and ($e.auth -eq 'none' -or $keySet)
    $use = if ([bool](Get-AV $InputData 'activate' $false)) { $id } else { $cur.active }
    if ($c.enabled) {
        $n = $script:Engines[$use].name; $x = if ($use -eq $id) { $e } else { $cur.engines[$use] }
        if ($use -eq $id -and -not $ready) { throw "$n is not complete: enter $(if ($e.model) { 'the API key or credential' } else { 'the model' })." }
        if ($use -ne $id -and -not $x.configured) { throw "$n is the engine in use and is not configured. Use another engine or complete it." }
        if ($x.contextTokens - $c.maxTokens -lt 6000) { throw "The context of $n ($($x.contextTokens) tokens) leaves no room for the evidence: lower the output limit ($($c.maxTokens)) or raise the context." }
    }
    $engines = [ordered]@{}
    foreach ($k in $script:Engines.Keys) {
        if ($k -eq $id) { $engines[$k] = $e }
        else { $o = $cur.engines[$k]; if ($o.baseUrl -ne $script:Engines[$k].url -or $o.model -ne $script:Engines[$k].model -or $o.keySet) { $x = [ordered]@{}; foreach ($f in 'baseUrl', 'model', 'auth', 'username', 'contextTokens', 'keyId') { $x[$f] = $o[$f] }; $engines[$k] = $x } }
    }
    $save = [ordered]@{ enabled = $c.enabled; engine = $use; engines = $engines }
    foreach ($k in $c.Keys) { if (-not $save.Contains($k)) { $save[$k] = $c[$k] } }
    Write-PortalJson -Path (Join-Path (Get-PortalPath -Name Rca) 'settings.json') -Value $save
    Write-PortalAudit -Actor $Actor -Action 'rca.settings' -Target 'rca' -Details @{ enabled = $c.enabled; engineInUse = $use; edited = $id; address = $e.baseUrl; model = $e.model; anonymize = $c.anonymize; keyChanged = [bool]$secret }
    return (Get-PortalRcaSettings)
}

function Test-PortalRcaAiAccess { param($Settings, $User) return ([bool]$Settings.enabled -and (Test-PortalRole -User $User -Role ([string[]]@($Settings.roles)))) }

function Get-PortalRcaEngineInfo {
    <# What everybody may know about the engine in use: name, model, address and whether the data leaves the network. #>
    param([Parameter(Mandatory)] $Settings)
    return [ordered]@{ id = $Settings.engine; name = $Settings.engineName; model = $Settings.model; service = $Settings.host; location = $Settings.location; webSearch = $Settings.search; anonymize = [bool]$Settings.anonymize }
}

#endregion

#region Calls

function Get-RcaAuthHeader {
    param($Settings, [string] $Key)
    if ($Settings.provider -eq 'anthropic') { return @{ 'x-api-key' = $Key; 'anthropic-version' = '2026-10-21' } }
    switch ($Settings.auth) {
        'bearer' { return @{ Authorization = "Bearer $Key" } }
        'apikey' { return @{ 'api-key' = $Key } }
        'basic'  { return @{ Authorization = 'Basic ' + [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes("$($Settings.username):$Key")) } }
        default  { return @{} }
    }
}

function Invoke-RcaAiHttp {
    <# JSON call with the error text of the service and a retry when it is busy. #>
    param([string] $Uri, [hashtable] $Headers, $Body, [int] $TimeoutSec, [int] $Retries = 2)
    $p = @{ Uri = $Uri; Headers = $Headers; TimeoutSec = $TimeoutSec; SkipHttpErrorCheck = $true; MaximumRedirection = 0; ErrorAction = 'Stop' }
    if ($Body) { $p['Method'] = 'Post'; $p['ContentType'] = 'application/json; charset=utf-8'; $p['Body'] = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Body -Depth 40 -Compress)) }
    for ($i = 0; ; $i++) {
        $r = Invoke-WebRequest @p
        $code = [int]$r.StatusCode
        $text = if ($r.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($r.Content) } else { [string]$r.Content }
        if ($code -lt 300) { try { return ($text | ConvertFrom-Json -AsHashtable -Depth 64) } catch { throw 'The address answered, but not as an AI service. Check the address in Admin > RCA.' } }
        if ($code -in 429, 500, 502, 503, 529 -and $i -lt $Retries) { Start-Sleep -Seconds (10 * ($i + 1)); continue }
        $msg = try { $e = ($text | ConvertFrom-Json -AsHashtable).error; if ($e -is [string]) { $e } else { [string]$e.message } } catch { '' }
        if (-not $msg) { $msg = if ($text.Length -gt 300) { $text.Substring(0, 300) } else { $text } }
        $hint = switch ($code) { { $_ -in 401, 403 } { ' Check the credential in Admin > RCA.' } 404 { ' Check the address and the model in Admin > RCA.' } default { '' } }
        $ex = [System.InvalidOperationException]::new("The AI service answered HTTP ${code}: $msg$hint"); $ex.Data['code'] = $code; $ex.Data['text'] = $msg
        throw $ex
    }
}

function Invoke-ClaudeTurn {
    param($Request, $Settings, [string] $Key, [datetime] $Deadline)
    $domains = [System.Collections.Generic.List[string]]::new(); foreach ($d in $Settings.domains) { $domains.Add($d) }
    $search = [bool]$Settings.search
    $messages = @([ordered]@{ role = 'user'; content = $Request.user })
    $headers = Get-RcaAuthHeader -Settings $Settings -Key $Key
    $text = [System.Text.StringBuilder]::new(); $urls = [ordered]@{}; $cited = [ordered]@{}; $u = [ordered]@{ input = 0; output = 0; searches = 0 }; $notes = @()
    for ($n = 0; $n -lt 12; $n++) {
        $left = [int]($Deadline - [datetime]::UtcNow).TotalSeconds; if ($left -lt 10) { throw 'The analysis took longer than the configured timeout.' }
        $body = [ordered]@{ model = $Settings.model; max_tokens = [int]$Settings.maxTokens; system = $Request.system; messages = $messages }
        if ($search) { $body['tools'] = @([ordered]@{ type = 'web_search_20250305'; name = 'web_search'; max_uses = [int]$Settings.maxSearches; allowed_domains = $domains.ToArray() }) }
        try { $r = Invoke-RcaAiHttp -Uri "$($Settings.baseUrl)/v1/messages" -Headers $headers -Body $body -TimeoutSec $left }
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
    $def = $script:Engines[$Settings.engine]; $tp = if ($def.Contains('tokenParam')) { $def.tokenParam } else { 'max_tokens' }
    $body = [ordered]@{ model = $Settings.model; $tp = [int]$Settings.maxTokens; stream = $false; response_format = @{ type = 'json_object' }
                        messages = @([ordered]@{ role = 'system'; content = $Request.system }, [ordered]@{ role = 'user'; content = $Request.user }) }
    $headers = Get-RcaAuthHeader -Settings $Settings -Key $Key; $r = $null
    # Servers differ in two optional parameters: adapt once to each instead of failing.
    for ($n = 0; -not $r; $n++) {
        $sec = [int]($Deadline - [datetime]::UtcNow).TotalSeconds; if ($sec -lt 5) { throw 'The analysis took longer than the configured timeout.' }
        try { $r = Invoke-RcaAiHttp -Uri "$($Settings.baseUrl)/chat/completions" -Headers $headers -Body $body -TimeoutSec $sec }
        catch {
            if ($_.Exception.Data['code'] -notin 400, 422 -or $n -ge 2) { throw }
            $t = [string]$_.Exception.Data['text']; $other = if ($tp -eq 'max_tokens') { 'max_completion_tokens' } else { 'max_tokens' }
            if ($t -match 'max_(completion_)?tokens' -and $t -match '(?i)unsupported|not supported|unknown|unrecognized|extra|not permitted' -and -not $body.Contains($other)) { $body[$other] = $body[$tp]; $body.Remove($tp) }
            elseif ($body.Contains('response_format')) { $body.Remove('response_format') }
            else { throw }
        }
    }
    $c = @($r.choices)[0]
    if ($c['finish_reason'] -eq 'length') { throw 'The answer was cut by the output or context limit of the model.' }
    $us = Get-AV $r 'usage' @{}
    return @{ text = ([string]$c.message.content -replace '(?s)<think>.*?</think>', ''); urls = @(); cited = @(); usage = [ordered]@{ input = [int]$us['prompt_tokens']; output = [int]$us['completion_tokens']; searches = 0 }; notes = @() }
}

function Get-OllamaContext {
    <# Context that Ollama gave to the loaded model (0 = unknown). #>
    param($Settings, [string] $Key)
    try {
        $ps = Invoke-RcaAiHttp -Uri "$($Settings.baseUrl)/api/ps" -Headers (Get-RcaAuthHeader -Settings $Settings -Key $Key) -TimeoutSec 15 -Retries 0
        $m = @(Get-AV $ps 'models' @()) | Where-Object { $_.name -in $Settings.model, "$($Settings.model):latest" } | Select-Object -First 1
        return [int](Get-AV $m 'context_length' 0)
    }
    catch { return 0 }
}

function Invoke-OllamaTurn {
    <# Native API: unlike the OpenAI-compatible one, it lets the portal choose the context. #>
    param($Request, $Settings, [string] $Key, [datetime] $Deadline)
    $ctx = [int]$Settings.contextTokens
    $body = [ordered]@{ model = $Settings.model; stream = $false; format = 'json'; options = [ordered]@{ num_ctx = $ctx; num_predict = [int]$Settings.maxTokens }
                        messages = @([ordered]@{ role = 'system'; content = $Request.system }, [ordered]@{ role = 'user'; content = $Request.user }) }
    $r = Invoke-RcaAiHttp -Uri "$($Settings.baseUrl)/api/chat" -Headers (Get-RcaAuthHeader -Settings $Settings -Key $Key) -Body $body -TimeoutSec ([int]($Deadline - [datetime]::UtcNow).TotalSeconds)
    # Ollama cuts a text that does not fit and answers anyway: an analysis of half the evidence is worse than none.
    $real = Get-OllamaContext -Settings $Settings -Key $Key
    if ($real -and $real -lt $ctx) { throw "Ollama loaded the model with a context of $real tokens instead of $ctx, so part of the evidence may have been left out. The answer was discarded. Lower the context in Admin > RCA or use a model that accepts it." }
    if ((Get-AV $r 'done_reason' '') -eq 'length') { throw 'The answer was cut by the output or context limit of the model.' }
    return @{ text = ([string]$r.message.content -replace '(?s)<think>.*?</think>', ''); urls = @(); cited = @(); usage = [ordered]@{ input = [int](Get-AV $r 'prompt_eval_count' 0); output = [int](Get-AV $r 'eval_count' 0); searches = 0 }; notes = @() }
}

function Get-RcaEngineKey {
    param($Settings, [string] $Actor, [string] $RequestId)
    if ($Settings.auth -eq 'none') { return '' }
    if (-not $Settings.keySet) { throw "$($Settings.engineName) has no credential. Enter it in Admin > RCA." }
    return (Get-PortalVaultSecret -Id $Settings.keyId -Purpose system -Actor $Actor -RequestId $RequestId).Credential.GetNetworkCredential().Password
}

function Invoke-PortalRcaTurn {
    <# One question to the engine of -Settings. -Request = @{ system; user }. #>
    [CmdletBinding()] param([Parameter(Mandatory)] $Request, [Parameter(Mandatory)] $Settings, [Parameter(Mandatory)] [string] $Actor, [string] $RequestId = '', [Parameter(Mandatory)] [datetime] $Deadline)
    $p = @{ Request = $Request; Settings = $Settings; Key = (Get-RcaEngineKey -Settings $Settings -Actor $Actor -RequestId $RequestId); Deadline = $Deadline }
    switch ($Settings.provider) { 'anthropic' { return (Invoke-ClaudeTurn @p) } 'ollama' { return (Invoke-OllamaTurn @p) } default { return (Invoke-OpenAiTurn @p) } }
}

#endregion

#region Connection test

function Get-EngineTestPath { param([string] $Id) Join-Path (Get-PortalPath -Name Rca) "engine-$Id.test.json" }

function Invoke-PortalRcaEngineTest {
    <# Lists the models and asks one short question without case data. Writes the result for Admin > RCA. #>
    [CmdletBinding()] param([Parameter(Mandatory)] [string] $Engine, [Parameter(Mandatory)] [string] $Actor)
    $s = Get-PortalRcaSettings -Engine $Engine
    $r = [ordered]@{ state = 'done'; ok = $false; engine = $Engine; address = $s.baseUrl; model = $s.model; message = ''; models = @(); context = 0; ms = 0; at = (Get-PortalTimestamp) }
    try {
        $key = Get-RcaEngineKey -Settings $s -Actor $Actor -RequestId 'rca-test'; $h = Get-RcaAuthHeader -Settings $s -Key $key
        $uri = switch ($s.provider) { 'anthropic' { "$($s.baseUrl)/v1/models?limit=100" } 'ollama' { "$($s.baseUrl)/api/tags" } default { "$($s.baseUrl)/models" } }
        try {
            $l = Invoke-RcaAiHttp -Uri $uri -Headers $h -TimeoutSec 30 -Retries 0
            $r.models = @(foreach ($m in @(Get-AV $l 'data' (Get-AV $l 'models' @()))) { [string](Get-AV $m 'id' (Get-AV $m 'name' '')) -replace '^models/', '' }) | Where-Object { $_ } | Sort-Object -Unique | Select-Object -First 200
            $r.models = @($r.models)
        }
        catch { if ($null -eq $_.Exception.Data['code'] -or $_.Exception.Data['code'] -eq 401) { throw } }   # not every service lists its models
        if (-not $s.model) { $r.message = $(if ($r.models.Count) { "Connected. Choose one of the $($r.models.Count) models and test again." } else { 'Enter the model and test again.' }) }
        else {
            $sw = [System.Diagnostics.Stopwatch]::StartNew(); $s.search = $false; $s.maxTokens = 2000
            $a = Invoke-PortalRcaTurn -Request @{ system = 'Connection test. Answer only with JSON.'; user = 'Answer exactly {"ok": true}' } -Settings $s -Actor $Actor -RequestId 'rca-test' -Deadline ([datetime]::UtcNow.AddMinutes([math]::Min(5, [int]$s.timeoutMinutes)))
            $r.ms = [int]$sw.ElapsedMilliseconds
            if ($a.text -notmatch '\{[\s\S]*\}') { throw 'The model answered, but not with the JSON that the analysis needs. Try another model.' }
            if ($s.provider -eq 'ollama') { $r.context = Get-OllamaContext -Settings $s -Key $key }
            $r.ok = $true; $r.message = "$($s.engineName) answered with $($s.model) in $([math]::Round($r.ms / 1000, 1).ToString([Globalization.CultureInfo]::InvariantCulture)) s.$(if ($r.context) { " Context: $($r.context) tokens." })"
        }
    }
    catch {
        $m = $_.Exception.Message
        if ($_.Exception -is [System.Threading.Tasks.TaskCanceledException] -or $m -match 'Timeout') { $m = 'The service did not answer in time.' }
        $r.message = $m
    }
    Write-PortalJson -Path (Get-EngineTestPath $Engine) -Value $r
    Write-PortalAudit -Actor $Actor -Action 'rca.engine-test' -Target $Engine -Details @{ ok = $r.ok; address = $s.baseUrl; model = $s.model }
    return $r
}

function Start-PortalRcaEngineTest {
    <# Out of the web process: loading a local model can take minutes. #>
    [CmdletBinding()] param([Parameter(Mandatory)] [string] $Engine, [Parameter(Mandatory)] [string] $Actor)
    $s = Get-PortalRcaSettings -Engine $Engine
    if (-not $s.baseUrl) { throw 'Save the address of the engine first.' }
    if ((Get-PortalRcaEngineTest -Engine $Engine).state -eq 'running') { throw 'A test of this engine is already running.' }
    Remove-Item -LiteralPath (Get-EngineTestPath $Engine) -ErrorAction SilentlyContinue
    $act = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Actor))
    $p = Start-PortalProcess -Script (Join-Path (Get-PortalPath -Name Automation) 'Test-RcaEngine.ps1') -Arguments @('-Engine', $Engine, '-ActorB64', $act) -LogBase (Join-Path (Get-PortalPath -Name JobLogs) "rca-engine-$Engine")
    Write-PortalJson -Path "$(Get-EngineTestPath $Engine).run" -Value ([ordered]@{ pid = $p.Id })
}

function Get-PortalRcaEngineTest {
    <# Last test of an engine: { state: none | running | done, ok, message, models, at... } #>
    [CmdletBinding()] param([Parameter(Mandatory)] [string] $Engine)
    if (-not $script:Engines.Contains($Engine)) { throw "Unknown engine '$Engine'." }
    $path = Get-EngineTestPath $Engine; $run = Read-PortalJson -Path "$path.run"
    if ($run) {
        if (Test-PortalProcessAlive -ProcessId $run.pid) { return [ordered]@{ state = 'running' } }
        Remove-Item -LiteralPath "$path.run" -ErrorAction SilentlyContinue
    }
    $r = Read-PortalJson -Path $path
    if (-not $r) { return [ordered]@{ state = 'none' } }
    return $r
}

#endregion

Export-ModuleMember -Function Get-PortalRcaEngineCatalog, Get-PortalRcaSettings, Set-PortalRcaSettings, Test-PortalRcaAiAccess, Get-PortalRcaEngineInfo, Invoke-PortalRcaTurn,
    Invoke-PortalRcaEngineTest, Start-PortalRcaEngineTest, Get-PortalRcaEngineTest
