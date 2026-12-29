#Requires -Version 7.2
<#
.SYNOPSIS
    Offline tests of Invoke-PortalGuestScript with large PowerShell scripts: PowerCLI puts the script on the guest
    command line, so past the limit the portal copies it to the guest (Copy-VMGuestFile) and runs a short bootstrap
    that reads it, deletes it and runs it. Small scripts and Bash stay inline.
#>
. (Join-Path $PSScriptRoot '_TestHelpers.ps1')
Start-TestGroup 'Guest scripts: large PowerShell scripts copied to the guest'
$gtSaved = $env:SSP_GUEST_INLINE_MAX
Remove-Item Env:SSP_GUEST_INLINE_MAX -ErrorAction SilentlyContinue

$global:GtFiles = @{}; $global:GtCalls = [System.Collections.Generic.List[string]]::new(); $global:GtCopyFail = $false; $global:GtRunFail = $false
function global:Copy-VMGuestFile {
    param($Source, $Destination, [switch] $LocalToGuest, $VM, $Server, $GuestCredential, [switch] $Force, $ToolsWaitSecs, [Parameter(ValueFromRemainingArguments)] $Rest)
    if ($global:GtCopyFail) { throw 'The operation failed: connection to esx01.test.local:443 refused' }
    $global:GtCalls.Add("copy:$Destination")
    $global:GtFiles[$Destination] = [IO.File]::ReadAllBytes($Source)
}
function global:Invoke-VMScript {
    param($VM, $Server, $GuestCredential, $ScriptText, $ScriptType, $ToolsWaitSecs, [Parameter(ValueFromRemainingArguments)] $Rest)
    $global:GtCalls.Add("run:$($ScriptText.Length)")
    if ($ScriptText -match "^Remove-Item -LiteralPath '([^']+)'") { $global:GtFiles.Remove($Matches[1]); return [pscustomobject]@{ ScriptOutput = ''; ExitCode = 0 } }
    if ($global:GtRunFail) { throw 'Could not locate "Powershell" script interpreter in any of the expected locations.' }
    if ($ScriptText.Length -gt 2000) { throw 'Could not locate "Powershell" script interpreter in any of the expected locations.' }   # what PowerCLI does past the limit
    $text = $ScriptText
    if ($ScriptText -match "^\`$__p = '([^']+)'") {
        $path = $Matches[1]
        if (-not $global:GtFiles.ContainsKey($path)) { throw "file $path not found in the guest" }
        $text = [Text.Encoding]::UTF8.GetString($global:GtFiles[$path]).TrimStart([char]0xFEFF)
        $global:GtFiles.Remove($path)   # the bootstrap deletes it before running it
    }
    $b = if ($text -match "FromBase64String\('([^']+)'\)") { [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Matches[1])) } else { $text }
    $marker = if ($b -match 'MARKER=(\w+)') { $Matches[1] } else { 'none' }
    [pscustomobject]@{ ScriptOutput = "__SSP_KV:marker=$marker`n__SSP_EXIT=0"; ExitCode = 0 }
}
$gtVm = [pscustomobject]@{ Name = 'APP01' }
$gtSrv = [pscustomobject]@{ Name = 'vc-dc1.test.local' }
$gtCred = [pscredential]::new('APP01\Administrator', (ConvertTo-SecureString 'Gu3st-Pa55!' -AsPlainText -Force))
$gtLarge = ('# ' + ('x' * 98) + "`n") * 400 + "Write-Output '__SSP_KV:marker=' # MARKER=big"

$out = Invoke-PortalGuestScript -VM $gtVm -Server $gtSrv -Credential $gtCred -ScriptText "# MARKER=small" -Description 'small'
Assert-Test -Name 'Small script: inline, no file copied' -Condition ((Get-PortalGuestData $out).marker -eq 'small' -and -not @($global:GtCalls | Where-Object { $_ -like 'copy:*' }).Count)

$global:GtCalls.Clear()
$out = Invoke-PortalGuestScript -VM $gtVm -Server $gtSrv -Credential $gtCred -ScriptText $gtLarge -Description 'large'
$copies = @($global:GtCalls | Where-Object { $_ -like 'copy:*' })
Assert-Test -Name 'Large script: copied to C:\Windows\Temp, run through a short bootstrap, file deleted' -Condition ((Get-PortalGuestData $out).marker -eq 'big' -and $copies.Count -eq 1 -and $copies[0] -match '^copy:C:\\Windows\\Temp\\ssp-[0-9a-f]{32}\.ps1$' -and [int]($global:GtCalls[1] -replace 'run:', '') -lt 300 -and -not $global:GtFiles.Count) -Detail ($global:GtCalls -join ', ')
Assert-Test -Name 'Large script: no local copy left on the portal server' -Condition (-not @(Get-ChildItem ([IO.Path]::GetTempPath()) -Filter 'ssp-*.ps1' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) }).Count)

$global:GtCalls.Clear(); $global:GtCopyFail = $true
$err = $null; try { $null = Invoke-PortalGuestScript -VM $gtVm -Server $gtSrv -Credential $gtCred -ScriptText $gtLarge -Description 'large' } catch { $err = $_.Exception.Message }
Assert-Test -Name 'Copy refused: clear message (HTTPS 443 to the ESXi host), nothing run' -Condition ($err -match 'could not be copied' -and $err -match '443' -and -not @($global:GtCalls | Where-Object { $_ -like 'run:*' }).Count) -Detail $err
$global:GtCopyFail = $false

$global:GtCalls.Clear(); $global:GtRunFail = $true
$err = $null; try { $null = Invoke-PortalGuestScript -VM $gtVm -Server $gtSrv -Credential $gtCred -ScriptText ($gtLarge + "`n# Gu3st-Pa55!") -Description 'large' -Sensitive } catch { $err = $_.Exception.Message }
Assert-Test -Name 'Bootstrap failed: the copied script is removed from the guest, secret redacted' -Condition ($err -match 'could not run' -and -not $global:GtFiles.Count -and $err -notmatch 'Gu3st-Pa55') -Detail $err
$global:GtRunFail = $false

$env:SSP_GUEST_INLINE_MAX = '100000000'
$global:GtCalls.Clear()
$err = $null; try { $null = Invoke-PortalGuestScript -VM $gtVm -Server $gtSrv -Credential $gtCred -ScriptText $gtLarge -Description 'large' } catch { $err = $_.Exception.Message }
Assert-Test -Name 'Without the copy (limit raised) PowerCLI fails the same way as on the server' -Condition ($err -match 'Could not locate "Powershell" script interpreter') -Detail $err

$env:SSP_GUEST_INLINE_MAX = $gtSaved
'Copy-VMGuestFile', 'Invoke-VMScript' | ForEach-Object { Remove-Item "function:global:$_" -ErrorAction SilentlyContinue }
