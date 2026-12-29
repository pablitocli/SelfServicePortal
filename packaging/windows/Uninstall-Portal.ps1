#Requires -Version 7.4
<#
.SYNOPSIS
    Removes the Self-Service Portal scheduled task and firewall rule. Program files, configuration, data, logs and
    the vault key are kept unless -RemoveFiles is given (then everything under -InstallRoot is deleted).
.EXAMPLE
    pwsh -File .\Uninstall-Portal.ps1
.EXAMPLE
    pwsh -File .\Uninstall-Portal.ps1 -RemoveFiles -InstallRoot C:\SelfServicePortal
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param([string] $InstallRoot = 'C:\SelfServicePortal', [switch] $RemoveFiles)
$ErrorActionPreference = 'Stop'
$task = Get-ScheduledTask -TaskName 'SelfServicePortal' -ErrorAction SilentlyContinue
if ($task) { if ($task.State -eq 'Running') { Stop-ScheduledTask -TaskName 'SelfServicePortal' }; Unregister-ScheduledTask -TaskName 'SelfServicePortal' -Confirm:$false; Write-Host '[ok] scheduled task removed' }
Get-NetFirewallRule -DisplayName 'Self-Service Portal' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
Write-Host '[ok] firewall rule removed'
if ($RemoveFiles -and (Test-Path (Join-Path $InstallRoot 'Start-Portal.ps1')) -and $PSCmdlet.ShouldProcess($InstallRoot, 'Delete the portal folder (configuration, data, vault key included)')) {
    Remove-Item -LiteralPath $InstallRoot -Recurse -Force
    Write-Host "[ok] $InstallRoot deleted"
}
elseif (-not $RemoveFiles) { Write-Host "Files kept in $InstallRoot (back up config, data and the vault key before deleting them)." }
