# Guest script (Windows PowerShell 5.1) - freeze the current DHCP values of every DHCP adapter as static (same IP /
# prefix / gateway / DNS), so the VM keeps its address after the move even without its DHCP server.
# Payload: dryRun. Link-local (169.254.x.x) adapters are never frozen. On any error the adapter is put back on DHCP.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$out = [ordered]@{ computer = $env:COMPUTERNAME; adapters = @(); status = 'OK'; detail = '' }

function Restore-Dhcp([int] $Idx) {
    Set-NetIPInterface -InterfaceIndex $Idx -Dhcp Enabled -ErrorAction SilentlyContinue
    Set-DnsClientServerAddress -InterfaceIndex $Idx -ResetServerAddresses -ErrorAction SilentlyContinue
    & ipconfig.exe /renew (Get-NetAdapter -InterfaceIndex $Idx).Name | Out-Null
}

try {
    foreach ($cfg in @(Get-NetIPConfiguration -ErrorAction Stop | Where-Object { $_.IPv4Address })) {
        $if = Get-NetIPInterface -InterfaceIndex $cfg.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
        if (-not ($if -and "$($if.Dhcp)" -eq 'Enabled')) { continue }
        $first = @($cfg.IPv4Address)[0]
        $row = [ordered]@{ alias = "$($cfg.InterfaceAlias)"; ip = "$($first.IPAddress)"; prefix = [int]$first.PrefixLength
                           gateway = "$(@($cfg.IPv4DefaultGateway | ForEach-Object { $_.NextHop })[0])"
                           dns = @(@($cfg.DNSServer) | Where-Object { $_.AddressFamily -eq 2 } | ForEach-Object { $_.ServerAddresses } | ForEach-Object { "$_" })
                           extra = [int](@($cfg.IPv4Address).Count - 1); action = ''; detail = '' }
        if ($row.ip -like '169.254.*') { $row.action = 'SkippedApipa'; $row.detail = 'no DHCP lease (link-local address)'; $out.adapters += [pscustomobject]$row; continue }
        if ($P.dryRun) { $row.action = 'WouldFreeze'; $out.adapters += [pscustomobject]$row; continue }
        $idx = [int]$cfg.InterfaceIndex
        try {
            Set-NetIPInterface -InterfaceIndex $idx -Dhcp Disabled -ErrorAction Stop
            Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
            $p = @{ InterfaceIndex = $idx; IPAddress = $row.ip; PrefixLength = $row.prefix; ErrorAction = 'Stop' }
            if ($row.gateway) { $p.DefaultGateway = $row.gateway }
            New-NetIPAddress @p | Out-Null
            if (@($row.dns).Count) { Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses @($row.dns) -ErrorAction Stop }
            $now = Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -IPAddress $row.ip -ErrorAction SilentlyContinue
            if (-not $now -or "$($now.PrefixOrigin)" -ne 'Manual') { throw "the address $($row.ip) is not set as static after the change" }
            $row.action = 'Frozen'
            if ($row.extra -gt 0) { $row.detail = "$($row.extra) secondary DHCP address(es) not kept" }
        }
        catch {
            $row.action = 'RolledBack'; $row.detail = "$($_.Exception.Message) - adapter put back on DHCP"; $out.status = 'Error'
            Restore-Dhcp -Idx $idx
        }
        $out.adapters += [pscustomobject]$row
    }
}
catch { $out.status = 'Error'; $out.detail = $_.Exception.Message }
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$out) -Depth 5 -Compress))
