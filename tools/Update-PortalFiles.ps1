#Requires -Version 7.2
<#
.SYNOPSIS
    Updates a portal that is started by hand (pwsh -File .\Start-Portal.ps1) from a release archive, in place: the
    folder keeps its name (no version in the path), configuration, data, logs, the vault and edited catalog items are
    kept. Installations made with packaging\windows\Install-Portal.ps1 or install.sh are updated with the installer.
.DESCRIPTION
    1. -ImportFrom (once, to move to a new folder): copies the live configuration (config\*.json except
       *.default.json), data\ (vault and its key, requests, waves, reports), logs\ and catalog\items\ of an older
       portal folder into -PortalRoot. The vault key is protected for the Windows account that runs the portal: run
       this tool and the portal with that same account.
    2. -Package: copies the program files of the archive (.zip / .tar.gz) or of an extracted folder over -PortalRoot:
         - config\*.json that already exist are kept (the *.default.json are replaced);
         - catalog items that exist and differ are kept; the shipped version is written next to them as <item>.new;
         - data\ and logs\ are never touched (edition files such as data\brand\logo.png only when missing);
         - packaging\windows\post-install\*.ps1 of the release run afterwards (idempotent fixes).
    Stop the portal first (Admin > Portal > Stop). The version in use is shown in the footer and in Admin > Portal.
.EXAMPLE
    # Move from a versioned folder to D:\self-service-portal (portal stopped):
    Rename-Item D:\self-service-portal SelfServicePortal-old   # the folder that holds the versioned copies, if it has the same name
    Expand-Archive .\self-service-portal-1.6.2-windows.zip -DestinationPath D:\
    pwsh -File D:\self-service-portal\tools\Update-PortalFiles.ps1 -ImportFrom 'D:\SelfServicePortal-old\self-service-portal-1.6.0'
.EXAMPLE
    # Later updates (portal stopped), from the portal folder:
    pwsh -File .\tools\Update-PortalFiles.ps1 -Package D:\Downloads\self-service-portal-1.6.3-windows.zip
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Package,
    [string] $ImportFrom,
    [string] $PortalRoot = (Split-Path -Parent $PSScriptRoot),
    [switch] $Force
)
$ErrorActionPreference = 'Stop'
function Step([string] $m) { Write-Host "`n== $m" -ForegroundColor Cyan }
function Ok([string] $m) { Write-Host "   [ok] $m" -ForegroundColor Green }
if (-not $Package -and -not $ImportFrom) { throw 'Give -Package (release archive or extracted folder) and / or -ImportFrom (older portal folder).' }
$PortalRoot = (Resolve-Path -LiteralPath $PortalRoot).Path
if (-not (Test-Path (Join-Path $PortalRoot 'Start-Portal.ps1'))) { throw "$PortalRoot is not a portal folder (Start-Portal.ps1 is missing)." }

# Refuse while a portal answers on the configured port (files in use, half-updated scripts).
$cfgPath = Join-Path $PortalRoot 'config\portal.config.json'
if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $PortalRoot 'config\portal.config.default.json' }
$port = try { [int](Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json).portal.port } catch { 0 }
if ($port -and -not $Force -and (Get-Command Get-NetTCPConnection -ErrorAction SilentlyContinue) -and @(Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue).Count) {
    throw "A portal is listening on port $port. Stop it first (Admin > Portal > Stop, or close its console), then run this again (-Force skips the check)."
}
function Get-Version([string] $root) {
    $p = Join-Path $root 'CHANGELOG.md'
    if (Test-Path $p) { foreach ($l in [IO.File]::ReadAllLines($p)) { if ($l -match '^## \[(\d+\.\d+\.\d+)\]') { return $Matches[1] } } }   # ReadAllLines: a ReadLines loop left by return keeps the file open
    return '?'
}
$before = Get-Version $PortalRoot

# --- 1. Import the state of an older folder ------------------------------------------------------------------------
if ($ImportFrom) {
    $old = (Resolve-Path -LiteralPath $ImportFrom).Path
    if ($old -eq $PortalRoot) { throw '-ImportFrom is the portal folder itself.' }
    if (-not (Test-Path (Join-Path $old 'Start-Portal.ps1'))) { throw "$old is not a portal folder." }
    Step "Importing configuration, data, logs and catalog items from $old ($(Get-Version $old))"
    if (Test-Path (Join-Path $PortalRoot 'data\vault\vault.json')) {
        if (-not $Force) { throw "$PortalRoot already has a vault (data\vault\vault.json): importing would replace it. Use -Force to replace it." }
    }
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path $old 'config') -Filter '*.json' -File | Where-Object Name -notlike '*.default.json') {
        if ($PSCmdlet.ShouldProcess($f.Name, 'import config')) { Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $PortalRoot 'config') -Force }
        Ok "config\$($f.Name)"
    }
    foreach ($d in 'data', 'logs', 'catalog\items') {
        $s = Join-Path $old $d
        if (-not (Test-Path $s)) { continue }
        $t = Join-Path $PortalRoot $d
        $null = New-Item -ItemType Directory -Path $t -Force
        if ($PSCmdlet.ShouldProcess($d, 'import folder')) { Copy-Item -Path (Join-Path $s '*') -Destination $t -Recurse -Force }
        Ok "$d\ ($(@(Get-ChildItem -LiteralPath $s -Recurse -File).Count) files)"
    }
}

# --- 2. Program files from a release ------------------------------------------------------------------------------
if ($Package) {
    $tmp = $null
    $src = (Resolve-Path -LiteralPath $Package).Path
    if (Test-Path -LiteralPath $src -PathType Leaf) {
        $tmp = Join-Path ([IO.Path]::GetTempPath()) ('ssp-update-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path $tmp
        if ($src -match '\.zip$') { Expand-Archive -LiteralPath $src -DestinationPath $tmp }
        elseif ($src -match '\.(tar\.gz|tgz)$') { tar -xzf $src -C $tmp; if ($LASTEXITCODE) { throw "tar could not extract $src" } }
        else { throw "$src is not a .zip / .tar.gz release archive." }
        $src = @(Get-ChildItem -LiteralPath $tmp -Recurse -Filter 'Start-Portal.ps1' -File | Sort-Object { $_.FullName.Length })[0].DirectoryName
        if (-not $src) { throw 'The archive holds no portal (Start-Portal.ps1 not found).' }
    }
    elseif (-not (Test-Path (Join-Path $src 'Start-Portal.ps1'))) { throw "$src holds no portal (Start-Portal.ps1 not found)." }
    if ((Resolve-Path $src).Path -eq $PortalRoot) { Write-Host '   the package is the portal folder itself: nothing to copy' -ForegroundColor Yellow }
    else {
        Step "Updating program files $before -> $(Get-Version $src)"
        $skipTop = @('packaging', 'tests', '.git', '.github', 'demo', 'frontend', 'data', 'logs')
        $kept = 0; $copied = 0
        foreach ($item in Get-ChildItem -LiteralPath $src -Force) {
            if ($skipTop -contains $item.Name) { continue }
            $files = if ($item.PSIsContainer) { @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Force) } else { @($item) }
            foreach ($f in $files) {
                $rel = [IO.Path]::GetRelativePath($src, $f.FullName)
                $target = Join-Path $PortalRoot $rel
                if ($rel -match '^config[\\/][^\\/]+\.json$' -and $rel -notmatch '\.default\.json$' -and (Test-Path $target)) { continue }
                if ($rel -match '^catalog[\\/]items[\\/]' -and (Test-Path $target)) {
                    if ((Get-FileHash $target).Hash -ne (Get-FileHash $f.FullName).Hash) {
                        Copy-Item -LiteralPath $f.FullName -Destination "$target.new" -Force; $kept++
                        Write-Host "   [keep] $rel (edited: the shipped version is $rel.new)" -ForegroundColor Yellow
                    }
                    continue
                }
                $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force
                if ($PSCmdlet.ShouldProcess($rel, 'copy')) { Copy-Item -LiteralPath $f.FullName -Destination $target -Force; $copied++ }
            }
        }
        $srcData = Join-Path $src 'data'
        if (Test-Path $srcData) {
            foreach ($f in Get-ChildItem -LiteralPath $srcData -Recurse -File) {
                $target = Join-Path $PortalRoot ([IO.Path]::GetRelativePath($src, $f.FullName))
                if (-not (Test-Path $target)) { $null = New-Item -ItemType Directory -Path (Split-Path $target) -Force; Copy-Item -LiteralPath $f.FullName -Destination $target }
            }
        }
        if ($IsWindows) { Get-ChildItem -LiteralPath $PortalRoot -Recurse -File | Unblock-File }
        Ok "$copied files updated, $kept edited catalog item(s) kept"
        $post = Join-Path $src 'packaging\windows\post-install'
        if ($IsWindows -and (Test-Path $post)) {
            foreach ($f in Get-ChildItem -LiteralPath $post -Filter '*.ps1' -File | Sort-Object Name) { Step "Post-install: $($f.BaseName)"; & $f.FullName -PortalRoot $PortalRoot }
        }
    }
    if ($tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "`nPortal folder: $PortalRoot  -  version $(Get-Version $PortalRoot)" -ForegroundColor Cyan
Write-Host "Start it with:  cd '$PortalRoot'; pwsh -File .\Start-Portal.ps1" -ForegroundColor Cyan
