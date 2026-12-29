# Guest script (Windows PowerShell 5.1) - change the primary static address of one adapter (found by MAC).
# Payload: mac, old { ip, prefix, gw, dns[] }, new { ip, prefix, gw, dns[] }, dryRun.
# The adapter must still hold old.ip/old.prefix (read in the same job): otherwise nothing is changed ("Stale").
# Only the old and the new address are touched (secondary addresses stay). Any error rolls the old values back.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$old = @{ Ip = [string]$P.old.ip; Prefix = [int]$P.old.prefix; Gw = [string]$P.old.gw; Dns = @($P.old.dns | Where-Object { $_ }) }
$new = @{ Ip = [string]$P.new.ip; Prefix = [int]$P.new.prefix; Gw = [string]$P.new.gw; Dns = @($P.new.dns | Where-Object { $_ }) }
$res = [ordered]@{ status = ''; detail = ''; ip = '' }

# Idempotent: drops the "from" address (and the "to" one, if already there), the adapter's default route, then sets the
# "to" values. Also used to roll back.
function Set-StaticValues($idx, $from, $to) {
    Get-NetRoute -InterfaceIndex $idx -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue | Remove-NetRoute -Confirm:$false -ErrorAction SilentlyContinue
    foreach ($ip in @($from.Ip, $to.Ip | Select-Object -Unique)) {
        Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -IPAddress $ip -ErrorAction SilentlyContinue | Remove-NetIPAddress -Confirm:$false -ErrorAction Stop
    }
    $p = @{ InterfaceIndex = $idx; IPAddress = $to.Ip; PrefixLength = $to.Prefix; ErrorAction = 'Stop' }
    if ($to.Gw) { $p.DefaultGateway = $to.Gw }
    New-NetIPAddress @p | Out-Null
    if ($to.Dns.Count -gt 0) { Set-DnsClientServerAddress -InterfaceIndex $idx -ServerAddresses $to.Dns -ErrorAction Stop }
    else { Set-DnsClientServerAddress -InterfaceIndex $idx -ResetServerAddresses -ErrorAction Stop }
}

try {
    $ad = Get-NetAdapter | Where-Object { ("$($_.MacAddress)" -replace '-', ':') -ieq [string]$P.mac } | Select-Object -First 1
    if (-not $ad) { throw "adapter with MAC $($P.mac) not found" }
    $idx = $ad.ifIndex
    $cur = Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -IPAddress $old.Ip -ErrorAction SilentlyContinue
    $if = Get-NetIPInterface -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue
    if ($if -and "$($if.Dhcp)" -eq 'Enabled') { $res.status = 'Dhcp'; $res.detail = 'the adapter is on DHCP now - not changed' }
    elseif (-not $cur -or [int]$cur.PrefixLength -ne $old.Prefix) { $res.status = 'Stale'; $res.detail = "the adapter no longer holds $($old.Ip)/$($old.Prefix) - not changed" }
    elseif ($P.dryRun) { $res.status = 'WouldChange' }
    else {
        try {
            Set-StaticValues $idx $old $new
            $res.status = 'OK'
            try { Register-DnsClient -ErrorAction SilentlyContinue } catch { }
        }
        catch {
            $res.detail = $_.Exception.Message
            try { Set-StaticValues $idx $new $old; $res.status = 'RolledBack' }
            catch { $res.status = 'FailedNoRollback'; $res.detail += ' | rollback: ' + $_.Exception.Message }
        }
    }
    $res.ip = (@(Get-NetIPAddress -InterfaceIndex $idx -AddressFamily IPv4 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.IPAddress)" }) -join ',')
}
catch { $res.status = 'Failed'; $res.detail = $_.Exception.Message }
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress))
