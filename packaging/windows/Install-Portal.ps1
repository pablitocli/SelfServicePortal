#Requires -Version 7.4
<#
.SYNOPSIS
    Self-Service Portal - Windows installer (Windows Server 2019 / 2022 / 2025, PowerShell 7.4+).
.DESCRIPTION
    Run from an extracted release (packaging\windows\Install-Portal.ps1), in an elevated PowerShell 7 console.
    Idempotent: re-running upgrades the program files and keeps configuration, data, logs, the vault key,
    edited catalog items and the logo.

    Steps:
      1. Copies the portal to -InstallRoot (default C:\SelfServicePortal). Never overwrites config\*.json (live
         configuration), data\, logs\ or edited catalog items.
      2. Installs the PowerShell modules (Pode, VMware PowerCLI; -SkipModules to skip).
      3. Creates the session secret (machine environment variable SSP_SESSION_SECRET) once.
      4. Grants the service account Modify on config, data, logs and catalog (the tools in tools\ must run as the
         same account or as an administrator).
      5. Endpoint: port and TLS certificate (-CertificateThumbprint from LocalMachine\My; without it Pode uses a
         self-signed certificate - replace it before production).
      6. First install: creates the local 'admin' account with a generated password (shown once, change required at
         the first sign-in, MFA enrolment required).
      7. Registers the scheduled task 'SelfServicePortal' (at startup, restarts on failure) and starts it.
      8. Opens the port in Windows Firewall.

    After the installation sign in at https://<server>:<port>/ and connect the vCenters (Admin > vCenter
    connections): address + account only, the portal discovers and fills the rest.
.EXAMPLE
    pwsh -File .\packaging\windows\Install-Portal.ps1 -ServiceAccount 'CORP\svc-ssp' -ServicePassword (Read-Host -AsSecureString)
.EXAMPLE
    pwsh -File .\packaging\windows\Install-Portal.ps1 -CertificateThumbprint 3F2A...   # runs as SYSTEM
#>
[CmdletBinding()]
param(
    [string] $InstallRoot = 'C:\SelfServicePortal',
    [string] $ServiceAccount = 'NT AUTHORITY\SYSTEM',
    [securestring] $ServicePassword,
    [ValidateRange(1, 65535)] [int] $Port = 8443,
    [string] $CertificateThumbprint,
    [switch] $SkipModules,
    [switch] $NoSecretPath,           # first install: keep the portal on the root path instead of a random secret path
    [switch] $NoStart
)
$ErrorActionPreference = 'Stop'
$TaskName = 'SelfServicePortal'
function Step([string] $m) { Write-Host "`n== $m" -ForegroundColor Cyan }
function Ok([string] $m) { Write-Host "   [ok] $m" -ForegroundColor Green }

if (-not $IsWindows) { throw 'This installer is for Windows. On Linux use packaging/linux/install.sh.' }
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) { throw 'Run this installer from an elevated PowerShell 7 console (Run as administrator).' }
if ((Get-Process -Id $PID).Path -like '*\WindowsApps\*') {
    throw ('This is the MSIX edition of PowerShell (winget / Microsoft Store): it is installed per user and Task Scheduler cannot start it. ' +
           'Install the MSI (PowerShell-7.6.x-win-x64.msi, https://github.com/PowerShell/PowerShell/releases) and run this again from C:\Program Files\PowerShell\7\pwsh.exe. Nothing was changed.')
}
$src = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
if (-not (Test-Path (Join-Path $src 'Start-Portal.ps1'))) { throw "Start-Portal.ps1 not found in ${src}: run the installer from an extracted release." }
$builtin = $ServiceAccount -in 'NT AUTHORITY\SYSTEM', 'SYSTEM', 'NT AUTHORITY\NETWORK SERVICE', 'NT AUTHORITY\LOCAL SERVICE'
# The account must exist before anything is changed: '.\user' = local account of this server.
if (-not $builtin) {
    if ($ServiceAccount -match '^\.\\(.+)$') { $ServiceAccount = "$env:COMPUTERNAME\$($Matches[1])" }
    try { $null = ([Security.Principal.NTAccount]$ServiceAccount).Translate([Security.Principal.SecurityIdentifier]) }
    catch {
        throw ("Service account '$ServiceAccount' was not found on this server. Use DOMAIN\user (e.g. CORP\svc-portal), " +
               ".\user for a local account (e.g. .\Administrator), DOMAIN\gmsa$ for a gMSA, or leave -ServiceAccount out to run as SYSTEM. Nothing was changed.")
    }
}
if (-not $builtin -and -not $ServiceAccount.EndsWith('$') -and -not $ServicePassword) { $ServicePassword = Read-Host -AsSecureString "Password of $ServiceAccount" }

# --- 1. Program files ------------------------------------------------------------------------------------------
Step "Copying the portal to $InstallRoot"
$existing = Test-Path (Join-Path $InstallRoot 'Start-Portal.ps1')
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($task -and $task.State -eq 'Running') { Stop-ScheduledTask -TaskName $TaskName; Start-Sleep -Seconds 3; Ok 'portal stopped for the upgrade' }
$null = New-Item -ItemType Directory -Path $InstallRoot -Force
$skipTop = @('packaging', 'tests', '.git', '.github', 'demo', 'frontend', 'data', 'logs')
foreach ($item in Get-ChildItem -LiteralPath $src -Force) {
    if ($skipTop -contains $item.Name) { continue }
    $dest = Join-Path $InstallRoot $item.Name
    if ($item.PSIsContainer) {
        foreach ($f in Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Force) {
            $rel = [IO.Path]::GetRelativePath($src, $f.FullName)
            $target = Join-Path $InstallRoot $rel
            # Live configuration (config\*.json except *.default.json) and catalog items already present are kept.
            if ($rel -match '^config[\\/][^\\/]+\.json$' -and $rel -notmatch '\.default\.json$' -and (Test-Path $target)) { continue }
            if ($rel -match '^catalog[\\/]items[\\/]' -and (Test-Path $target) -and $existing) {
                if ((Get-FileHash $target).Hash -ne (Get-FileHash $f.FullName).Hash) { Copy-Item -LiteralPath $f.FullName -Destination "$target.new" -Force; Write-Host "   [keep] $rel (edited: the shipped version is $rel.new)" -ForegroundColor Yellow }
                continue
            }
            $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
        }
    }
    else { Copy-Item -LiteralPath $item.FullName -Destination $dest -Force }
}
foreach ($d in 'data', 'logs', 'logs\jobs') { $null = New-Item -ItemType Directory -Path (Join-Path $InstallRoot $d) -Force }
# Release-specific data shipped with an edition (e.g. data\brand\logo.png) is copied only when missing.
$srcData = Join-Path $src 'data'
if (Test-Path $srcData) {
    foreach ($f in Get-ChildItem -LiteralPath $srcData -Recurse -File) {
        $target = Join-Path $InstallRoot ([IO.Path]::GetRelativePath($src, $f.FullName))
        if (-not (Test-Path $target)) { $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force; Copy-Item -LiteralPath $f.FullName -Destination $target }
    }
}
Get-ChildItem -LiteralPath $InstallRoot -Recurse -File | Unblock-File
Ok $(if ($existing) { 'upgraded (configuration, data and edited items kept)' } else { 'installed' })

# Post-install fixes shipped with a release or an edition (packaging\windows\post-install\*.ps1, run in name order
# with -PortalRoot). They repair kept files (for example edited catalog items) and must be idempotent.
$post = Join-Path $src 'packaging\windows\post-install'
if (Test-Path $post) {
    foreach ($f in Get-ChildItem -LiteralPath $post -Filter '*.ps1' -File | Sort-Object Name) {
        Step "Post-install: $($f.BaseName)"
        & $f.FullName -PortalRoot $InstallRoot
    }
}

# --- 2. Modules ---------------------------------------------------------------------------------------------------
if (-not $SkipModules) {
    Step 'PowerShell modules'
    & (Join-Path $InstallRoot 'tools\Install-PortalPrerequisites.ps1')
}

# --- 3. Session secret ---------------------------------------------------------------------------------------------
Step 'Session secret'
if (-not [Environment]::GetEnvironmentVariable('SSP_SESSION_SECRET', 'Machine')) {
    $bytes = [byte[]]::new(48); [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    [Environment]::SetEnvironmentVariable('SSP_SESSION_SECRET', [Convert]::ToBase64String($bytes), 'Machine')
    Ok 'SSP_SESSION_SECRET created (machine environment)'
}
else { Ok 'SSP_SESSION_SECRET already set' }

# --- 4. Permissions ------------------------------------------------------------------------------------------------
Step "Permissions for $ServiceAccount"
foreach ($d in 'config', 'data', 'logs', 'catalog') {
    $p = Join-Path $InstallRoot $d
    $null = & icacls $p /grant "$($ServiceAccount):(OI)(CI)M" /T /Q
    if ($LASTEXITCODE) { throw "icacls failed on $p" }
}
Ok 'Modify on config, data, logs, catalog'

# --- 5. Configuration and endpoint ---------------------------------------------------------------------------------
Step 'Configuration and endpoint'
$env:SSP_PORTAL_ROOT = $InstallRoot
$usersFile = Join-Path $InstallRoot 'config\local-users.json'
$firstInstall = -not (Test-Path $usersFile)     # the shipped admin has a known password: replace it on a first install
foreach ($m in 'Portal.Core', 'Portal.Security', 'Portal.Vault', 'Portal.Data', 'Portal.Catalog', 'Portal.Sites', 'Portal.Settings') {
    Import-Module (Join-Path $InstallRoot "modules\$m.psm1") -Force -DisableNameChecking
}
$null = Initialize-PortalConfiguration
Ok 'configuration created / upgraded'
$ep = @{ Port = $Port }
if ($firstInstall -and -not $NoSecretPath) { $ep['NewSecretPath'] = $true; $ep['KeepExisting'] = $true }
if ($CertificateThumbprint) { $ep['CertificateThumbprint'] = $CertificateThumbprint }
& (Join-Path $InstallRoot 'tools\Set-PortalEndpoint.ps1') @ep
if (-not $CertificateThumbprint) { Write-Host '   [warn] no certificate thumbprint: a self-signed certificate is used until you set one (tools\Set-PortalEndpoint.ps1 -CertificateThumbprint ...).' -ForegroundColor Yellow }

# --- 6. First administrator ----------------------------------------------------------------------------------------
if ($firstInstall) {
    Step 'Local administrator'
    $alpha = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!#%*+-=?@_'
    do {
        $pw = -join (1..20 | ForEach-Object { $alpha[[Security.Cryptography.RandomNumberGenerator]::GetInt32($alpha.Length)] })
    } until ($pw -cmatch '[A-Z]' -and $pw -cmatch '[a-z]' -and $pw -match '\d' -and $pw -match '[!#%*+\-=?@_]')
    & (Join-Path $InstallRoot 'tools\Set-PortalLocalUser.ps1') -Username admin -Roles Admin -Password (ConvertTo-SecureString $pw -AsPlainText -Force)
    Write-Host "`n   Initial password of 'admin': $pw" -ForegroundColor Yellow
    Write-Host '   It is shown only now. You change it and enrol MFA at the first sign-in.' -ForegroundColor Yellow
    Remove-Variable pw
}

# --- 7. Scheduled task ---------------------------------------------------------------------------------------------
Step "Scheduled task '$TaskName'"
$pwsh = (Get-Process -Id $PID).Path      # not Get-Command: an MSIX pwsh may come first in PATH
$action = New-ScheduledTaskAction -Execute $pwsh -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$InstallRoot\Start-Portal.ps1`" -Supervisor ScheduledTask" -WorkingDirectory $InstallRoot
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
if ($builtin) { $principal = New-ScheduledTaskPrincipal -UserId $ServiceAccount -LogonType ServiceAccount -RunLevel Highest }
elseif ($ServiceAccount.EndsWith('$')) { $principal = New-ScheduledTaskPrincipal -UserId $ServiceAccount -LogonType Password -RunLevel Highest }
else { $principal = $null }
if ($principal) {
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Description 'Self-Service Portal (Start-Portal.ps1)' -Force | Out-Null
}
else {
    $plain = [Net.NetworkCredential]::new('', $ServicePassword).Password
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -User $ServiceAccount -Password $plain -RunLevel Highest -Description 'Self-Service Portal (Start-Portal.ps1)' -Force | Out-Null
    Remove-Variable plain
}
Ok "runs as $ServiceAccount at startup, restarts every minute on failure"

# --- 8. Firewall ---------------------------------------------------------------------------------------------------
Step 'Firewall'
$rule = Get-NetFirewallRule -DisplayName 'Self-Service Portal' -ErrorAction SilentlyContinue
if ($rule) { $rule | Set-NetFirewallRule -Enabled True; Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule | Set-NetFirewallPortFilter -LocalPort $Port -Protocol TCP }
else { New-NetFirewallRule -DisplayName 'Self-Service Portal' -Direction Inbound -Protocol TCP -LocalPort $Port -Action Allow | Out-Null }
Ok "TCP $Port inbound"

if (-not $NoStart) {
    Step 'Starting'
    Start-ScheduledTask -TaskName $TaskName
    Start-Sleep -Seconds 8
    Ok "state: $((Get-ScheduledTask -TaskName $TaskName).State)"
}
$bpNow = [string](Get-PortalConfig -Force).portal['basePath']
Write-Host "`nDone. Open https://$([Net.Dns]::GetHostEntry('').HostName):$Port$bpNow/ and connect the vCenters in Admin > vCenter connections." -ForegroundColor Green
if ($bpNow) { Write-Host "   The portal answers only on this secret path (any other URL returns 404). Keep it private; change it in Admin > Portal." -ForegroundColor Yellow }
Write-Host "Run the tools in $InstallRoot\tools as $ServiceAccount or from an elevated console (for example: tools\Set-PortalLocalUser.ps1 -Username admin -Unlock -ResetMfa)."
