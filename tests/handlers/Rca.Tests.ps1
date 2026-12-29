#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests: root cause analysis (parsers, rules, anonymisation, AI answer checks, runner against a fake service, report).
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Root cause analysis'
foreach ($m in 'Vault', 'Jobs', 'Rca', 'RcaAi', 'RcaReport') { Import-Module (Join-Path $global:SspHandlerTestRoot "modules/Portal.$m.psm1") -Force -Global -DisableNameChecking }
$fx = Join-Path $script:RepoRoot 'tests/fixtures/rca'
$read = { param($n) [IO.File]::ReadAllText((Join-Path $fx $n)) }
$u = [ordered]@{ username = 'CONTOSO\jdoe'; name = 'John Doe'; roles = @('Approver', 'Requester'); teams = @('Infrastructure') }
$other = [ordered]@{ username = 'CONTOSO\other'; name = 'Other'; roles = @('Requester'); teams = @('Cloud') }
$err = { param([scriptblock] $block) try { & $block | Out-Null; '' } catch { $_.Exception.Message } }

#region Library
$lib = Get-PortalRcaLibrary -Force
Assert-Test -Name "Library: $(@($lib.rules).Count) rules load without errors" -Condition (@($lib.rules).Count -ge 25 -and -not @($lib.errors).Count) -Detail ($lib.errors -join '; ')
$bad = @(foreach ($r in $lib.rules) { foreach ($k in @($r.references)) { if (-not $lib.references.Contains($k)) { "$($r.id):$k" } }; foreach ($k in @($r.ask)) { if (-not $lib.ask.Contains($k)) { "$($r.id):$k" } } })
Assert-Test -Name 'Library: every reference and evidence request exists' -Condition (-not $bad.Count) -Detail ($bad -join ', ')
$official = '^https://(learn\.microsoft\.com|support\.microsoft\.com|knowledge\.broadcom\.com|www\.veeam\.com|documentation\.ubuntu\.com|wiki\.almalinux\.org|docs\.redhat\.com)/'
Assert-Test -Name 'Library: only official vendor sites' -Condition (-not @($lib.references.Values | Where-Object { $_.url -notmatch $official }).Count)
#endregion

#region Portal reports
$rs = [DateTimeOffset]'2026-12-01T02:41:00Z'; $re = [DateTimeOffset]'2026-12-01T04:41:00Z'
$csvHosts = "`"Host`",`"Cluster`",`"Connection`",`"Status`"`n`"esx1`",`"CL1`",`"Connected`",`"OK`"`n`"esx2`",`"CL1`",`"NotResponding`",`"FAIL`""
$csvAlarm = "`"Entity`",`"Alarm`",`"Status`",`"Time`",`"Acknowledged`"`n`"DS1`",`"Datastore usage on disk`",`"FAIL`",`"2026-12-01 03:30`",`"False`"`n`"DS2`",`"Datastore usage on disk`",`"WARN`",`"2026-10-01 03:30`",`"False`""
$rh = ConvertFrom-PortalRcaEvidence -Text $csvHosts -Name 'vsphere-health-01-hosts.csv' -Taken '2026-12-20T10:00:00Z' -Start $rs -End $re
Assert-Test -Name 'Reports: a CSV of the health check is recognised; only what is not OK is taken, with the time of the report' -Condition ($rh.source -eq 'report' -and $rh.parsed -eq 2 -and $rh.events.Count -eq 1 -and $rh.events[0].host -eq 'esx2' -and $rh.events[0].state -and $rh.events[0].t -like '2026-12-20T10:00*' -and $rh.events[0].msg -like 'Hosts: esx2 (*NotResponding*') -Detail ($rh | ConvertTo-Json -Depth 5 -Compress)
$ra = ConvertFrom-PortalRcaEvidence -Text $csvAlarm -Name 'x.csv' -Taken '2026-12-20T10:00:00Z' -Start $rs -End $re
Assert-Test -Name 'Reports: an alarm triggered inside the window is an event; an older one is state' -Condition ($ra.events.Count -eq 2 -and -not ($ra.events | Where-Object { $_.msg -match 'DS1' }).state -and ($ra.events | Where-Object { $_.msg -match 'DS2' }).state)
$rc = ConvertFrom-PortalRcaEvidence -Text ($csvHosts -replace '"Status"', '"Status","Collected (UTC)"' -replace '"FAIL"', '"FAIL","2026-12-02 08:15"' -replace '"OK"', '"OK","2026-12-02 08:15"') -Start $rs -End $re
Assert-Test -Name 'Reports: the CSV files made from now on say when they were collected' -Condition ($rc.events[0].t -like '2026-12-02T08:15*' -and -not $rc.warnings.Count)
Assert-Test -Name 'Reports: everything OK is imported with a note, a CSV without status is refused with the reason' -Condition ((ConvertFrom-PortalRcaEvidence -Text ($csvHosts -replace 'FAIL', 'OK') -Start $rs -End $re).warnings[-1] -match 'none is in warning' -and (& $err { ConvertFrom-PortalRcaEvidence -Text "`"Finding`",`"X`"`n1,2" -Source report -Start $rs -End $re }) -match 'no column with a status')
$rcase = New-PortalRcaCase -InputData @{ title = 'Report import'; category = 'other'; incidentTime = '2026-12-01 03:41' } -User $u
$rq = [ordered]@{ id = 'REQ-20261220-ABCDEF'; itemName = 'vSphere health report'; status = 'Succeeded'; inputs = @{}; updatedAt = '2026-12-20T10:00:00Z'; history = @(@{ status = 'Succeeded'; ts = '2026-12-20T10:00:00Z' }) }
$rd = Get-PortalReportDir -Id $rq.id; $null = New-Item -ItemType Directory $rd -Force
[IO.File]::WriteAllText((Join-Path $rd 'vsphere-health-01-hosts.csv'), $csvHosts); [IO.File]::WriteAllText((Join-Path $rd 'vsphere-health-02-triggered-alarms.csv'), $csvAlarm); [IO.File]::WriteAllText((Join-Path $rd 'vsphere-health-03-notes.csv'), "`"Finding`"`n1")
$ri = Import-PortalRcaRequest -Id $rcase.id -Request $rq -User $u; $rk = Get-PortalRcaCase -Id $rcase.id
Assert-Test -Name 'Reports: a finished report request is imported whole, in one piece of evidence' -Condition ($ri.added.Count -eq 1 -and $rk.evidence.Count -eq 1 -and $rk.evidence[0].inWindow -eq 3 -and $rk.analysis.stateCount -eq 2 -and $rk.analysis.eventCount -eq 1) -Detail ($rk.analysis | ConvertTo-Json -Depth 3 -Compress)
Remove-PortalRcaCase -Id $rcase.id -User $u; Remove-Item $rd -Recurse
#endregion

#region Parsers
$s = [DateTimeOffset]'2026-12-01T02:41:00Z'; $e = [DateTimeOffset]'2026-12-01T04:41:00Z'; $ba = [TimeZoneInfo]::FindSystemTimeZoneById('America/Argentina/Buenos_Aires')
$p = @{}; foreach ($f in 'cluster.log', 'windows.csv', 'errorlog.txt', 'vcenter.csv', 'vmkernel.log', 'journal.txt', 'veeam.csv') { $p[$f] = ConvertFrom-PortalRcaEvidence -Text (& $read $f) -Start $s -End $e -Zone $ba }
$want = @{ 'cluster.log' = 'cluster'; 'windows.csv' = 'windows'; 'errorlog.txt' = 'sql'; 'vcenter.csv' = 'vcenter'; 'vmkernel.log' = 'esxi'; 'journal.txt' = 'linux'; 'veeam.csv' = 'veeam' }
$wrong = @($want.Keys | Where-Object { $p[$_].source -ne $want[$_] } | ForEach-Object { "$_=$($p[$_].source)" })
Assert-Test -Name 'Parsers: the source of the 7 formats is detected' -Condition (-not $wrong.Count) -Detail ($wrong -join ', ')
Assert-Test -Name 'Parsers: cluster log in UTC, events outside the window dropped' -Condition ($p['cluster.log'].inWindow -eq 4 -and $p['cluster.log'].parsed -eq 5 -and $p['cluster.log'].events[2].t -eq '2026-12-01T03:41:20.015Z')
Assert-Test -Name 'Parsers: SQL error log in local time, "Error" joined with its text' -Condition ($p['errorlog.txt'].events[0].t -eq '2026-12-01T03:41:19.900Z' -and $p['errorlog.txt'].events[0].code -eq '19407' -and $p['errorlog.txt'].events[0].msg -match 'lease between') -Detail ($p['errorlog.txt'].events | ConvertTo-Json -Compress)
Assert-Test -Name 'Parsers: d/M dates resolved with the whole file, semicolon CSV' -Condition ($p['veeam.csv'].inWindow -eq 2 -and $p['veeam.csv'].events[1].t -eq '2026-12-01T03:40:50.000Z') -Detail ($p['veeam.csv'] | ConvertTo-Json -Depth 4 -Compress)
$us = ConvertFrom-PortalRcaEvidence -Text "TimeCreated,ProviderName,Id,LevelDisplayName,Message`n12/1/2026 12:41:20 AM,disk,153,Warning,retried" -Start $s -End $e -Zone $ba
Assert-Test -Name 'Parsers: M/d dates with AM / PM' -Condition ($us.inWindow -eq 1 -and $us.events[0].t -eq '2026-12-01T03:41:20.000Z') -Detail ($us | ConvertTo-Json -Depth 4 -Compress)
$js = ConvertFrom-PortalRcaEvidence -Source linux -Text ('{"__REALTIME_TIMESTAMP":"1796096472000000","PRIORITY":"2","_HOSTNAME":"web01","SYSLOG_IDENTIFIER":"kernel","MESSAGE":"Kernel panic"}' + "`n" + '{"__REALTIME_TIMESTAMP":"1796096473000000","PRIORITY":"6","MESSAGE":"ok"}') -Start ([DateTimeOffset]::FromUnixTimeSeconds(1796096000)) -End ([DateTimeOffset]::FromUnixTimeSeconds(1796097000))
Assert-Test -Name 'Parsers: journalctl -o json' -Condition ($js.inWindow -eq 2 -and $js.events[0].sev -eq 'CRITICAL')
$out = ConvertFrom-PortalRcaEvidence -Text (& $read 'cluster.log') -Start $s.AddDays(5) -End $e.AddDays(5)
Assert-Test -Name 'Parsers: nothing in the window says what the file covers' -Condition ($out.inWindow -eq 0 -and $out.warnings[0] -match 'covers 2026-11-30')
Assert-Test -Name 'Parsers: unknown text refused' -Condition ((& $err { ConvertFrom-PortalRcaEvidence -Text 'hello world' -Start $s -End $e }) -match 'not recognised')
#endregion

#region Case, rules
$c = New-PortalRcaCase -User $u -InputData ([ordered]@{ title = 'Node SQLPRD02 lost'; category = 'cluster'; incidentTime = '2026-12-01 03:41'; minutesBefore = 60; minutesAfter = 60; systems = "SQLPRD01`nSQLPRD02"; site = 'DC1'; ticket = 'INC-1'; description = 'Customer mail: ops@contoso.lab'; impact = '4 minutes' })
Assert-Test -Name 'Case: visible to its team, not to others' -Condition ((Test-PortalRcaAccess -Case $c -User $u) -and -not (Test-PortalRcaAccess -Case $c -User $other))
$fe = try { New-PortalRcaCase -User $u -InputData @{ title = ''; incidentTime = 'yesterday'; systems = 'bad name;<x>' }; $null } catch { $_.Exception.Data['fields'] }
Assert-Test -Name 'Case: field errors for the form' -Condition ($fe -and $fe.Contains('title') -and $fe.Contains('incidentTime') -and $fe.Contains('systems'))
Assert-Test -Name 'Case: ids cannot leave the folder' -Condition ((& $err { Get-PortalRcaCase -Id '../../config' }) -match 'Invalid case id')
$null = Add-PortalRcaEvidence -Id $c.id -Text (& $read 'windows.csv') -Name 'windows.csv' -User $u
$a = (Get-PortalRcaCase -Id $c.id).analysis
Assert-Test -Name 'Rules: only the consequence is known -> cause not determined' -Condition ($a.verdict.level -eq 'undetermined' -and $a.verdict.text -match '1135') -Detail ($a.verdict | ConvertTo-Json -Compress)
Assert-Test -Name 'Rules: event ids decide in a Windows in Spanish; other providers with the same id do not count' -Condition (($a.findings | Where-Object id -eq 'win-resource-failed').status -eq 'probable' -and ($a.findings | Where-Object id -eq 'win-storage-timeout').status -eq 'discarded')
Assert-Test -Name 'Rules: asks for the cluster log and vCenter, with the times filled in' -Condition (@($a.missing | Where-Object { $_.key -in 'cluster', 'vcenter' }).Count -eq 2 -and -not @($a.missing | Where-Object { $_.command -match '\{(local|utc|iso|esxi|minutes)' }).Count) -Detail (@($a.missing.key) -join ',')
foreach ($f in 'cluster.log', 'vcenter.csv') { $null = Add-PortalRcaEvidence -Id $c.id -Text (& $read $f) -Name $f -User $u }
$null = Add-PortalRcaEvidence -Id $c.id -Text (& $read 'errorlog.txt') -Name 'errorlog.txt' -TimeZone 'America/Argentina/Buenos_Aires' -HostName 'SQLPRD02' -User $u
$c = Get-PortalRcaCase -Id $c.id; $a = $c.analysis; $ev = @(Get-PortalRcaEvents -Id $c.id)
Assert-Test -Name 'Rules: snapshot removal followed by the node loss -> confirmed cause' -Condition ($a.verdict.rule -eq 'vmw-snapshot-stun' -and $a.verdict.level -eq 'confirmed') -Detail ($a.findings | Select-Object -First 3 | ConvertTo-Json -Depth 3 -Compress)
Assert-Test -Name 'Rules: timeline sorted, ids unique' -Condition (@($ev.id | Select-Object -Unique).Count -eq $ev.Count -and -not (Compare-Object @($ev.id) @($ev | Sort-Object { ([datetime]$_.t).Ticks }, { [int]$_.id.Substring(1) } | ForEach-Object id) -SyncWindow 0))
$again = Add-PortalRcaEvidence -Id $c.id -Text (& $read 'cluster.log') -Name 'again' -User $u
Assert-Test -Name 'Evidence: importing the same file twice adds nothing' -Condition (@(Get-PortalRcaEvents -Id $c.id).Count -eq $ev.Count -and "$($again.warnings)" -match 'already in the case')
Remove-PortalRcaEvidence -Id $c.id -EvidenceId $again.id -User $u
Assert-Test -Name 'Case: the incident time is locked once there are logs; the rest can change' -Condition ((& $err { Set-PortalRcaCase -Id $c.id -User $u -InputData @{ title = 'x'; category = 'cluster'; incidentTime = '2026-12-02 03:41'; systems = 'A1' } }) -match 'cannot change' -and
    (Set-PortalRcaCase -Id $c.id -User $u -InputData @{ title = 'Node SQLPRD02 lost'; category = 'cluster'; incidentTime = '2026-12-01 03:41'; systems = 'SQLPRD01,SQLPRD02'; site = 'DC1'; description = 'Customer mail: ops@contoso.lab' }).title -eq 'Node SQLPRD02 lost')
$snapOnly = @([ordered]@{ id = 'E1'; t = '2026-12-01T03:40:52.000Z'; src = 'vcenter'; host = 'VM1'; sev = 'INFO'; code = ''; provider = ''; msg = 'Task: Remove snapshot' })
$r = Invoke-PortalRcaRules -Events $snapOnly -Incident ([DateTimeOffset]'2026-12-01T03:41:00Z') -Category cluster
Assert-Test -Name 'Rules: a snapshot alone is only possible, never the verdict' -Condition (($r.findings | Where-Object id -eq 'vmw-snapshot-stun').status -eq 'possible' -and $r.verdict.level -eq 'undetermined')
$pair = { param($vm, $src) @([ordered]@{ id = 'E1'; t = '2026-12-01T03:40:52.000Z'; src = $src; host = $vm; sev = 'INFO'; code = ''; provider = ''; msg = 'Task: Remove snapshot' }, [ordered]@{ id = 'E2'; t = '2026-12-01T03:41:20.000Z'; src = 'cluster'; host = 'SQL01'; sev = 'ERROR'; code = ''; provider = ''; msg = "Cluster node 'SQL02' was removed from the active failover cluster membership" }) }
$st = { param($vm, $src) ((Invoke-PortalRcaRules -Events (& $pair $vm $src) -Incident ([DateTimeOffset]'2026-12-01T03:41:00Z') -Category cluster).findings | Where-Object id -eq 'vmw-snapshot-stun').status }
Assert-Test -Name 'Rules: same VM confirms, another VM does not, unknown VM stays probable' -Condition ((& $st 'SQL02' 'vcenter') -eq 'confirmed' -and (& $st 'WEB77' 'vcenter') -eq 'possible' -and (& $st '' 'veeam') -eq 'probable') -Detail "$(& $st 'SQL02' 'vcenter') $(& $st 'WEB77' 'vcenter') $(& $st '' 'veeam')"
$late = @($snapOnly[0]) + @([ordered]@{ id = 'E2'; t = '2026-12-01T03:35:00.000Z'; src = 'cluster'; host = 'N1'; sev = 'ERROR'; code = ''; provider = ''; msg = "Cluster node 'N2' was removed from the active failover cluster membership" })
$r = Invoke-PortalRcaRules -Events $late -Incident ([DateTimeOffset]'2026-12-01T03:41:00Z') -Category cluster
Assert-Test -Name 'Rules: an effect that came before is not a confirmation' -Condition (($r.findings | Where-Object id -eq 'vmw-snapshot-stun').status -eq 'possible')
$esx = @((ConvertFrom-PortalRcaEvidence -Text (& $read 'vmkernel.log') -Start $s -End $e).events); $i = 0; $esx | ForEach-Object { $i++; $_['id'] = "E$i" }
$r = Invoke-PortalRcaRules -Events $esx -Incident ([DateTimeOffset]'2026-12-01T03:41:00Z') -Category storage
Assert-Test -Name 'Rules: ESXi latency + lost volume' -Condition (($r.findings | Where-Object id -eq 'vmw-storage-latency').status -eq 'confirmed')
$lx = @($p['journal.txt'].events); $i = 0; $lx | ForEach-Object { $i++; $_['id'] = "E$i" }
$r = Invoke-PortalRcaRules -Events $lx -Incident ([DateTimeOffset]'2026-12-01T03:41:00Z') -Category slow
Assert-Test -Name 'Rules: Linux OOM found' -Condition (($r.findings | Where-Object id -eq 'lnx-oom').status -eq 'probable')
#endregion

#region Anonymisation and prompt
$null = Add-PortalRcaEvidence -Id $c.id -Kind document -Name 'KB 323397' -Url 'https://knowledge.broadcom.com/external/article/323397' -Text ('Imported article text. ' * 5) -User $u
$c = Get-PortalRcaCase -Id $c.id; $ev = @(Get-PortalRcaEvents -Id $c.id)
$set = Get-PortalRcaSettings
$pr = New-PortalRcaPrompt -Case $c -Events $ev -Message 'Is SQLPRD02 at 10.20.30.12 the origin?' -Settings $set
$leak = @('SQLPRD01', 'SQLPRD02', 'contoso', 'svc-veeam', 'jdoe', '10.20.30', 'AG_FINANCE', 'esx07' | Where-Object { $pr.user -match [regex]::Escape($_) })
Assert-Test -Name 'AI: no server, account, domain or address in the text sent' -Condition (-not $leak.Count) -Detail ($leak -join ', ')
Assert-Test -Name 'AI: vendor links, event ids and article numbers survive' -Condition ($pr.user -match 'knowledge\.broadcom\.com/external/article/323397' -and $pr.user -match 'learn\.microsoft\.com' -and $pr.user -match '(?m)^E\d+ \| ')
Assert-Test -Name 'AI: tokens are turned back into names' -Condition ((Unprotect-PortalRcaText -Text (Protect-PortalRcaText -Text 'SQLPRD02 (10.20.30.12), CONTOSO\svc-veeam' -Mask $pr.mask) -Mask $pr.mask) -eq 'SQLPRD02 (10.20.30.12), CONTOSO\svc-veeam')
Assert-Test -Name 'AI: nothing can be sent while it is disabled' -Condition ((& $err { Start-PortalRcaAi -Id $c.id -ApprovedHash $pr.hash -User $u }) -match 'not enabled')
$e1 = ($ev | Where-Object src -eq 'vcenter' | Select-Object -Last 1).id; $e2 = ($ev | Where-Object src -eq 'cluster' | Select-Object -First 1).id
$tok = ($pr.mask | Where-Object real -eq 'SQLPRD02').token
$answer = @{ summary = "$tok was paused."; determined = $true; hypotheses = @(
    @{ title = 'Snapshot'; status = 'confirmed'; reasoning = $tok; events = @($e1, $e2, 'E9999'); references = @('broadcom-323397', 'V05', 'https://evil.example/x', 'KB999') }
    @{ title = 'Alone'; status = 'confirmed'; reasoning = 'x'; events = @($e1); references = @() }
    @{ title = 'Invented'; status = 'probable'; reasoning = 'x'; events = @('E8888'); references = @() }); requests = @(@{ what = 'log'; where = $tok; command = 'Get-ClusterLog'; why = 'x' }); actions = @() }
$x = ConvertFrom-PortalRcaAnswer -Text ("Here it is:`n" + ($answer | ConvertTo-Json -Depth 6)) -Case $c -Events $ev -Mask $pr.mask
Assert-Test -Name 'AI answer: invented events and links removed, names restored' -Condition ($x.summary -match '^SQLPRD02 ' -and $x.hypotheses[0].events.Count -eq 2 -and @($x.hypotheses[0].references | Where-Object { $_.url -match 'evil' }).Count -eq 0 -and "$($x.notes)" -match 'reference\(s\) could not be verified') -Detail ($x | ConvertTo-Json -Depth 6 -Compress)
Assert-Test -Name 'AI answer: "confirmed" needs two sources, "probable" needs events' -Condition ($x.hypotheses[0].status -eq 'confirmed' -and $x.hypotheses[1].status -eq 'probable' -and $x.hypotheses[2].status -eq 'possible')
#endregion

#region Settings
$setf = { param($h) & $err { Set-PortalRcaSettings -Actor t -InputData $h } }
$sf = Join-Path (Get-PortalPath -Name Rca) 'settings.json'
Assert-Test -Name 'Engines: http only for the own network' -Condition ((& $setf @{ engine = 'custom'; baseUrl = 'http://ai.example.com/v1' }) -match 'own network' -and (& $setf @{ engine = 'ollama'; baseUrl = 'http://10.0.0.5:11434/v1'; model = 'llama3' }) -eq '')
Assert-Test -Name 'Engines: the pasted endpoint is reduced to its base' -Condition ((Get-PortalRcaSettings).engines['ollama'].baseUrl -eq 'http://10.0.0.5:11434')
Assert-Test -Name 'Engines: editing one does not put it in use' -Condition ((Get-PortalRcaSettings).active -eq 'claude')
Assert-Test -Name 'Engines: without a key it cannot be enabled' -Condition ((& $setf @{ engine = 'claude'; enabled = $true; activate = $true }) -match 'API key')
Assert-Test -Name 'Engines: unknown engine and wrong credential type' -Condition ((& $setf @{ engine = 'x' }) -match 'Unknown engine' -and (& $setf @{ engine = 'openai'; auth = 'none' }) -match 'does not accept')
Assert-Test -Name 'Engines: basic needs a user' -Condition ((& $setf @{ engine = 'custom'; baseUrl = 'https://llm.lab/v1'; auth = 'basic'; apiKey = 'p' }) -match 'user name')
$k = Set-PortalRcaSettings -Actor t -InputData @{ engine = 'claude'; apiKey = 'test-key-123'; enabled = $true; activate = $true }
Assert-Test -Name 'Engines: the key goes to the vault, never to the settings file' -Condition ($k.keySet -and $k.keyId -eq 'rca-ai-claude' -and (Get-Content -Raw $sf) -notmatch 'test-key-123' -and ($k | ConvertTo-Json -Depth 5) -notmatch 'test-key-123')
Assert-Test -Name 'Engines: a saved key is not sent to another address' -Condition ((& $setf @{ engine = 'claude'; baseUrl = 'https://evil.example.com' }) -match 'enter the credential again' -and (Get-PortalRcaSettings).baseUrl -eq 'https://api.anthropic.com')
Assert-Test -Name 'Engines: the key in use cannot be deleted' -Condition ((& $err { Remove-PortalVaultEntry -Id 'rca-ai-claude' -Actor t }) -match 'rca:claude')
Assert-Test -Name 'Engines: context smaller than the output limit is refused' -Condition ((& $setf @{ engine = 'claude'; contextTokens = 16000 }) -match 'no room')
$keep = Get-Content -Raw $sf
Set-PortalVaultEntry -Id 'rca-ai-key' -Name old -Type ApiToken -Secret 'old-key' -Scope @{ system = $true } -Actor t -New
Write-PortalJson -Path $sf -Value ([ordered]@{ enabled = $true; provider = 'openai'; baseUrl = 'http://10.0.0.5:11434/v1'; model = 'llama3'; language = 'Spanish' })
$mg = Get-PortalRcaSettings
Assert-Test -Name 'Engines: settings of the first 2.0.0 package are kept' -Condition ($mg.active -eq 'custom' -and $mg.enabled -and $mg.model -eq 'llama3' -and $mg.keyId -eq 'rca-ai-key' -and $mg.keySet -and $mg.language -eq 'Spanish')
[IO.File]::WriteAllText($sf, $keep)
$many = @(1..350 | ForEach-Object { [ordered]@{ id = "E$_"; t = '2026-12-01T03:41:20.000Z'; src = 'windows'; host = 'N1'; sev = 'ERROR'; code = '1'; provider = 'p'; msg = ('word ' * 58) } })
$small = Get-PortalRcaSettings; $small.contextTokens = 32768
$ps = New-PortalRcaPrompt -Case $c -Events $many -Settings $small
Assert-Test -Name 'Prompt: a small context gets fewer events, and says how many' -Condition ($ps.events -lt 350 -and $ps.events -ge 20 -and $ps.totalEvents -eq 350 -and ($ps.system.Length + $ps.user.Length) -le (32768 - 16000) * 3) -Detail "$($ps.events) events, $($ps.user.Length) chars"
$small.contextTokens = 17000
Assert-Test -Name 'Prompt: a case that cannot fit is not sent' -Condition ((& $err { New-PortalRcaPrompt -Case $c -Events $many -Settings $small }) -match 'does not fit')
#endregion

#region Runner against a fake service
$port = 20000 + (Get-Random -Maximum 20000); $logFile = Join-Path ([IO.Path]::GetTempPath()) "rca-ai-$port.txt"
$srv = Start-ThreadJob -ArgumentList $port, $logFile, ($answer | ConvertTo-Json -Depth 6 -Compress) -ScriptBlock {
    param($port, $logFile, $answer)
    $l = [System.Net.HttpListener]::new(); $l.Prefixes.Add("http://localhost:$port/"); $l.Start()
    while ($true) {
        $ctx = $l.GetContext()
        if ($ctx.Request.Url.AbsolutePath -eq '/stop') { $ctx.Response.Close(); break }
        $b = [IO.StreamReader]::new($ctx.Request.InputStream, [Text.Encoding]::UTF8).ReadToEnd()
        Add-Content -LiteralPath $logFile -Value ("$($ctx.Request.Url.AbsolutePath)|$($ctx.Request.Headers['x-api-key'])|$($ctx.Request.Headers['anthropic-version'])|$($ctx.Request.Headers['Authorization'])|$($ctx.Request.Headers['api-key'])|$b")
        $code = 200; $j = if ($b) { $b | ConvertFrom-Json -AsHashtable -Depth 30 } else { @{} }; $path = $ctx.Request.Url.AbsolutePath
        if ($path -like '*/api/tags') { $r = @{ models = @(@{ name = 'test-model:latest' }) } }
        elseif ($path -like '*/api/ps') { $r = @{ models = @(@{ name = 'test-model:latest'; context_length = $(if ($global:lastCtx -gt 100000) { 4096 } else { $global:lastCtx }) }) } }
        elseif ($path -like '*/api/chat') { $global:lastCtx = $j.options.num_ctx; $r = @{ done_reason = 'stop'; message = @{ content = $answer }; prompt_eval_count = 7; eval_count = 8 } }
        elseif ($path -like '*/models') { $r = @{ data = @(@{ id = 'test-model' }, @{ id = 'other-model' }) } }
        elseif ($path -like '*/chat/completions' -and $j.Contains('max_tokens') -and $path -like '/strict/*') { $code = 400; $r = @{ error = @{ message = "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead." } } }
        elseif ($ctx.Request.Url.AbsolutePath -like '*/chat/completions') { $r = @{ choices = @(@{ finish_reason = 'stop'; message = @{ content = "<think>a {b}</think>$answer" } }); usage = @{ prompt_tokens = 5; completion_tokens = 6 } } }
        elseif ($j.tools -and $j.tools[0].allowed_domains -contains 'knowledge.broadcom.com') { $code = 400; $r = @{ error = @{ message = "The following domains are not accessible to our user agent: ['knowledge.broadcom.com']" } } }
        elseif (@($j.messages).Count -eq 1) { $r = @{ stop_reason = 'pause_turn'; usage = @{ input_tokens = 10; output_tokens = 1; server_tool_use = @{ web_search_requests = 1 } }; content = @(@{ type = 'server_tool_use'; id = 's1'; name = 'web_search'; input = @{ query = 'x' } }, @{ type = 'web_search_tool_result'; tool_use_id = 's1'; content = @(@{ type = 'web_search_result'; url = 'https://learn.microsoft.com/found'; title = 'Found'; encrypted_content = 'zz' }) }) } }
        else { $r = @{ stop_reason = 'end_turn'; usage = @{ input_tokens = 20; output_tokens = 30 }; content = @(@{ type = 'text'; text = ($answer -replace 'https://evil.example/x', 'https://learn.microsoft.com/found') }) } }
        $o = [Text.Encoding]::UTF8.GetBytes(($r | ConvertTo-Json -Depth 20)); $ctx.Response.StatusCode = $code; $ctx.Response.ContentType = 'application/json'; $ctx.Response.OutputStream.Write($o, 0, $o.Length); $ctx.Response.Close()
    }
    $l.Stop()
}
$cfgp = Get-PortalPath -Name Config; $cf = Read-PortalJson -Path $cfgp; $cf.jobs.pwshPath = (Get-Process -Id $PID).Path; Write-PortalJson -Path $cfgp -Value $cf; $null = Get-PortalConfig -Force
$run = {
    param($engine, $base, $msg, $more = @{})
    $sx = Set-PortalRcaSettings -Actor t -InputData (@{ engine = $engine; activate = $true; enabled = $true; baseUrl = $base; model = 'test-model' } + $more)
    $px = New-PortalRcaPrompt -Case (Get-PortalRcaCase -Id $c.id) -Events @(Get-PortalRcaEvents -Id $c.id) -Message $msg -Settings $sx
    Start-PortalRcaAi -Id $c.id -Message $msg -ApprovedHash $px.hash -User $u
    $dl = (Get-Date).AddSeconds(60); do { Start-Sleep -Milliseconds 500; $v = Get-PortalRcaView -Case (Get-PortalRcaCase -Id $c.id) -User $u } while ($v.ai.state -eq 'running' -and (Get-Date) -lt $dl)
    $v
}
$v = & $run 'claude' "http://localhost:$port" 'Is SQLPRD02 the origin?' @{ apiKey = 'test-key-123' }
$t = if (@($v.ai.turns).Count) { $v.ai.turns[-1] } else { $null }
Assert-Test -Name 'Runner: Claude turn with search, paused turn and refused domain' -Condition ($v.ai.state -eq 'idle' -and $t -and $t.usage.input -eq 30 -and $t.usage.searches -eq 1 -and $t.result.summary -match 'SQLPRD02' -and @($t.result.hypotheses[0].references | Where-Object url -eq 'https://learn.microsoft.com/found').Count -eq 1 -and "$($t.result.notes)" -match 'Not searchable.*broadcom') -Detail ($v.ai | ConvertTo-Json -Depth 7 -Compress)
$sent = Get-Content -Raw $logFile
Assert-Test -Name 'Runner: key in the header; no real name in what was sent' -Condition ($sent -match '\|test-key-123\|2026-10-21\|' -and $sent -notmatch 'SQLPRD0|contoso|10\.20\.30')
Assert-Test -Name 'Runner: the request file is deleted when it ends' -Condition (-not (Test-Path (Join-Path (Get-PortalPath -Name Rca) "$($c.id)/ai-request.json")))
Assert-Test -Name 'Runner: the answer and the view say which engine is used' -Condition ($t.usage.engine -eq 'Claude Platform' -and $t.usage.model -eq 'test-model' -and $v.ai.engine.name -eq 'Claude Platform' -and $v.ai.engine.location -eq 'private')
$v = & $run 'custom' "http://localhost:$port/strict" '' @{ auth = 'basic'; username = 'svc-ai'; apiKey = 'pw-1' }
Assert-Test -Name 'Runner: dedicated server, user and password, other token parameter' -Condition (@($v.ai.turns).Count -eq 2 -and $v.ai.turns[-1].result.summary -match 'SQLPRD02' -and (Get-Content -Raw $logFile) -match [regex]::Escape('Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('svc-ai:pw-1')))) -Detail ($v.ai.error)
$v = & $run 'azure-openai' "http://localhost:$port/openai/v1" '' @{ apiKey = 'az-key' }
Assert-Test -Name 'Runner: Azure OpenAI, api-key header' -Condition (@($v.ai.turns).Count -eq 3 -and (Get-Content -Raw $logFile) -match '\|az-key\|') -Detail ($v.ai.error)
$v = & $run 'ollama' "http://localhost:$port" '' @{ auth = 'none' }
Assert-Test -Name 'Runner: Ollama receives the context of the settings' -Condition (@($v.ai.turns).Count -eq 4 -and $v.ai.turns[-1].usage.input -eq 7 -and (Get-Content -Raw $logFile) -match '"num_ctx":32768') -Detail ($v.ai.error)
$v = & $run 'ollama' "http://localhost:$port" '' @{ contextTokens = 200000 }
Assert-Test -Name 'Runner: an answer of Ollama with less context is discarded' -Condition ($v.ai.state -eq 'failed' -and $v.ai.error -match '4096 tokens instead of 200000' -and @($v.ai.turns).Count -eq 4) -Detail ($v.ai.error)
$test = { param($e) Start-PortalRcaEngineTest -Engine $e -Actor t; $dl = (Get-Date).AddSeconds(60); do { Start-Sleep -Milliseconds 400; $r = Get-PortalRcaEngineTest -Engine $e } while ($r.state -eq 'running' -and (Get-Date) -lt $dl); $r }
$r1 = & $test 'custom'; $null = Set-PortalRcaSettings -Actor t -InputData @{ engine = 'custom'; model = '' }; $r2 = & $test 'custom'
Assert-Test -Name 'Engine test: answers, lists the models, no model yet' -Condition ($r1.ok -and $r1.models -contains 'other-model' -and -not $r2.ok -and $r2.message -match 'Choose one of the 2 models') -Detail "$($r1.message) / $($r2.message)"
$null = Set-PortalRcaSettings -Actor t -InputData @{ engine = 'gemini'; baseUrl = 'http://localhost:1'; apiKey = 'g-key' }; $r3 = & $test 'gemini'
Assert-Test -Name 'Engine test: failure is explained and the key is not in the result' -Condition ($r3.state -eq 'done' -and -not $r3.ok -and $r3.message -and ($r3 | ConvertTo-Json) -notmatch 'g-key') -Detail $r3.message
Assert-Test -Name 'AI: a case changed after the preview is not sent' -Condition ((& $err { Start-PortalRcaAi -Id $c.id -ApprovedHash $pr.hash -User $u }) -match 'changed after the preview')
$v = & $run 'custom' 'http://localhost:1/v1' '' @{ auth = 'none' }
Assert-Test -Name 'Runner: an unreachable service leaves an error, not a blocked case' -Condition ($v.ai.state -eq 'failed' -and $v.ai.error) -Detail $v.ai.state
try { $null = Invoke-WebRequest "http://localhost:$port/stop" -TimeoutSec 5 } catch { }
$null = $srv | Wait-Job -Timeout 10; $srv | Remove-Job -Force -ErrorAction SilentlyContinue; Remove-Item $logFile -ErrorAction SilentlyContinue
#endregion

#region Report, closing
Assert-Test -Name 'Closing needs a written conclusion' -Condition ((& $err { Set-PortalRcaCase -Id $c.id -User $u -InputData ([ordered]@{ status = 'Closed' }) }) -match 'conclusion')
$c = Set-PortalRcaCase -Id $c.id -User $u -InputData ([ordered]@{ conclusion = @{ cause = "Snapshot removal <b>paused</b> the VM & the cluster"; actions = "- Move the backup`n- Review latency" }; status = 'Closed' })
Assert-Test -Name 'Closed case accepts no evidence' -Condition ((& $err { Add-PortalRcaEvidence -Id $c.id -Text (& $read 'cluster.log') -User $u }) -match 'closed')
$m = New-PortalRcaReportModel -Case $c -Events @(Get-PortalRcaEvents -Id $c.id) -Organization 'Lab'
$html = ConvertTo-PortalRcaHtml -Model $m
Assert-Test -Name 'Report HTML: escaped, with cause, actions, timeline and references' -Condition ($html -match '&lt;b&gt;paused' -and $html -notmatch '<b>paused' -and $html -match '<li>Move the backup' -and $html -match 'Timeline' -and $html -match 'href="https://knowledge\.broadcom\.com')
$docx = ConvertTo-PortalRcaDocx -Model $m
$zip = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($docx)); $ok = $true
foreach ($en in $zip.Entries) { try { $null = [xml]([IO.StreamReader]::new($en.Open()).ReadToEnd()) } catch { $ok = $false } }
Assert-Test -Name "Report Word: valid package ($($zip.Entries.Count) parts)" -Condition ($ok -and $zip.Entries.Count -eq 7)
if ($env:SSP_RCA_KEEP) { [IO.File]::WriteAllBytes((Join-Path $env:SSP_RCA_KEEP 'report.docx'), $docx); [IO.File]::WriteAllText((Join-Path $env:SSP_RCA_KEEP 'report.html'), $html) }
#endregion

#region Guest event collection
$global:RcaFamily = 'windows'; $global:RcaGuestOut = ''
function global:Get-VM { param($Name, $Server, [Parameter(ValueFromRemainingArguments)] $Rest) [pscustomobject]@{ Name = $Name; PowerState = 'PoweredOn' } }
function global:Get-VMGuest { param($VM, $Server, [Parameter(ValueFromRemainingArguments)] $Rest) [pscustomobject]@{ State = 'Running'; GuestFamily = "$($global:RcaFamily)Guest"; OSFullName = $(if ($global:RcaFamily -eq 'windows') { 'Microsoft Windows Server 2025 (64-bit)' } else { 'AlmaLinux 9 (64-bit)' }) } }
function global:Invoke-VMScript { param($VM, $ScriptText, $ScriptType, $GuestCredential, $Server, [Parameter(ValueFromRemainingArguments)] $Rest) $global:RcaScript = $ScriptText; [pscustomobject]@{ ScriptOutput = "$($global:RcaGuestOut)`n__SSP_EXIT=0"; ExitCode = 0 } }
$guestCred = [pscredential]::new('CONTOSO\svc', (ConvertTo-SecureString 'x' -AsPlainText -Force))
$c2 = New-PortalRcaCase -User $u -InputData @{ title = 'Restart'; category = 'reboot'; incidentTime = '2026-12-01 03:41'; systems = 'APP01' }
$global:RcaGuestOut = '__SSP_JSON={"total":2,"events":[{"t":"2026-12-01T03:41:20.0000000Z","id":41,"p":"Microsoft-Windows-Kernel-Power","l":1,"m":"El sistema se reinicio sin apagarse limpiamente primero."},{"t":"2026-12-01T03:41:25.0000000Z","id":1001,"p":"Microsoft-Windows-WER-SystemErrorReporting","l":2,"m":"El equipo se reinicio despues de una comprobacion de errores."}]}'
$ctx = New-TestContext -ItemId 'rca-guest-events'
$r = Invoke-TestHandler -Handler 'Get-RcaGuestEvents.ps1' -Parameters @{ Site = 'DC1'; VMName = 'APP01'; IncidentTime = '2026-12-01 03:41'; GuestCredential = $guestCred; Context = $ctx }
Assert-Test -Name 'Guest events: Windows collected with id and UTC time' -Condition ($null -eq $r.Error -and $r.Result.Events -eq 2) -Detail "$($r.Error)"
$rep = Get-PortalReportDir -Id $ctx.RequestId; if ($rep -ne $ctx.ReportDir) { $null = New-Item -ItemType Directory -Path $rep -Force; Copy-Item (Join-Path $ctx.ReportDir '*') $rep }
$imp = Import-PortalRcaRequest -Id $c2.id -Request ([ordered]@{ id = $ctx.RequestId; status = 'Succeeded'; inputs = @{ VMName = 'APP01' } }) -User $u
$a2 = (Get-PortalRcaCase -Id $c2.id).analysis
Assert-Test -Name 'Guest events: imported into the case, bug check is the cause of the restart' -Condition ($imp.added.Count -eq 1 -and $a2.verdict.rule -eq 'win-bugcheck' -and $a2.verdict.level -eq 'confirmed') -Detail ($a2.verdict | ConvertTo-Json -Compress)
$global:RcaFamily = 'linux'; $global:RcaGuestOut = "EVT|2026-12-01T03:41:12+00:00 web01 kernel: Out of memory: Killed process 2417 (java)`nEVT|-- No entries --"
$ctx = New-TestContext -ItemId 'rca-guest-events'
$r = Invoke-TestHandler -Handler 'Get-RcaGuestEvents.ps1' -Parameters @{ Site = 'DC1'; VMName = 'WEB01'; IncidentTime = '2026-12-01 03:41'; GuestCredential = $guestCred; Context = $ctx }
Assert-Test -Name 'Guest events: Linux journal' -Condition ($null -eq $r.Error -and $r.Result.Events -eq 1) -Detail "$($r.Error)"
'Get-VM', 'Get-VMGuest', 'Invoke-VMScript' | ForEach-Object { Remove-Item "function:global:$_" -ErrorAction SilentlyContinue }
#endregion
