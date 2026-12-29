# Guest script (Windows PowerShell 5.1) - run AS the break-glass account: proves the login works, the token is
# elevated (UAC) and the account is a member of Administrators. Read-only. No payload secret.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$res = [ordered]@{
    computer = $env:COMPUTERNAME
    identity = $id.Name
    elevated = ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    adminMember = [bool](@($id.Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544')
    expectedUser = [string]$P.user
}
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress))
