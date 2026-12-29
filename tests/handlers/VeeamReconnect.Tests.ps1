#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of Invoke-MigVeeamCall: a dropped link to the VBR server (gRPC / HTTP2 keep-alive, reset, timeout)
    is retried after a reconnect; an error of the operation itself is thrown at once; the retries are bounded.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Veeam: reconnect when the link to the VBR server drops'
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking
$vrMod = Get-Module Portal.MigrationOps
& $vrMod { $script:VrConnects = 0; function script:Connect-MigVeeam { param($Job) $script:VrConnects++ }; function script:Disconnect-MigVeeam { } }
$vrJob = [pscustomobject]@{ Settings = @{}; Context = $null }
$grpc = 'The request failed due to an internal error. -> Status(StatusCode="Internal", Detail="Error starting gRPC call. HttpRequestException: The HTTP/2 server didn''t respond to a ping request within the configured KeepAlivePingDelay. (HttpProtocolError)")'

Assert-Test -Name 'Transient: the gRPC keep-alive error of VBR 12 is recognised' -Condition ((Test-MigVeeamTransient $grpc) -and (Test-MigVeeamTransient 'Unable to connect: No connection could be made because the target machine actively refused it') -and -not (Test-MigVeeamTransient 'Job "Migration X" is already running'))

$global:VrCalls = 0
$r = Invoke-MigVeeamCall -Job $vrJob -What 'test' -WaitSeconds 0 -Script { $global:VrCalls++; if ($global:VrCalls -lt 3) { throw $grpc }; 'session-ok' }
Assert-Test -Name 'Dropped link: reconnects and returns the answer of the next try' -Condition ($r -eq 'session-ok' -and $global:VrCalls -eq 3 -and (& $vrMod { $script:VrConnects }) -eq 2 -and (@($global:JobLog | Where-Object { $_ -match 'lost contact with Veeam' }).Count -eq 2)) -Detail "calls $global:VrCalls"

$global:VrCalls = 0; $err = $null
try { $null = Invoke-MigVeeamCall -Job $vrJob -WaitSeconds 0 -Script { $global:VrCalls++; throw 'Job "Migration X" is already running' } } catch { $err = $_.Exception.Message }
Assert-Test -Name 'Operation error: thrown at once, no retry' -Condition ($err -match 'already running' -and $global:VrCalls -eq 1)

$global:VrCalls = 0; $err = $null
try { $null = Invoke-MigVeeamCall -Job $vrJob -Attempts 3 -WaitSeconds 0 -Script { $global:VrCalls++; throw $grpc } } catch { $err = $_.Exception.Message }
Assert-Test -Name 'Link down for good: bounded tries, the last error is thrown' -Condition ($err -match 'KeepAlivePingDelay' -and $global:VrCalls -eq 3)

$global:VrCalls = 0
$r = @(Invoke-MigVeeamCall -Job $vrJob -WaitSeconds 0 -Script { @('a', 'b') })
Assert-Test -Name 'Arrays come back as arrays' -Condition ($r.Count -eq 2)
Import-Module (Join-Path $global:SspHandlerTestRoot 'automation/lib/Portal.MigrationOps.psm1') -Force -Global -DisableNameChecking   # drop the stubs
