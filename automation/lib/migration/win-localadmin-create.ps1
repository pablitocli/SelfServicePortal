# Guest script (Windows PowerShell 5.1) - create / reset the migration break-glass local administrator.
# Payload: user, password, description, waveId, takeOver, markerKey, dryRun. Contains a secret: sent with -Sensitive.
# Ownership: an account CREATED here is recorded (SID) under markerKey, so the removal step deletes only accounts the portal created.
$P = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__PAYLOAD_B64__')) | ConvertFrom-Json
$res = [ordered]@{ computer = $env:COMPUTERNAME; user = $P.user; action = ''; group = ''; owned = $false; preExisted = $false; status = 'OK'; detail = '' }
$adminSid = New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')
$adminGroup = $adminSid.Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]    # 'Administrators' / 'Administradores' / ...

function Test-IsAdminMember([string] $UserSid) {
    try { return [bool](@(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop) | Where-Object { "$($_.SID.Value)" -eq $UserSid }) }
    catch {
        # Get-LocalGroupMember fails when the group holds an orphaned SID; net.exe lists the members regardless.
        return [bool](@(& net.exe localgroup $adminGroup 2>$null) | Where-Object { $_.Trim() -ieq $P.user -or $_.Trim() -ieq "$env:COMPUTERNAME\$($P.user)" })
    }
}

try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    if ([int]$cs.DomainRole -ge 4) { $res.action = 'Skipped'; $res.detail = 'domain controller - no local accounts'; Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress)); return }
    $pw = ConvertTo-SecureString -String ([string]$P.password) -AsPlainText -Force
    $mk = Get-ItemProperty -Path $P.markerKey -ErrorAction SilentlyContinue
    $u = Get-LocalUser -Name $P.user -ErrorAction SilentlyContinue
    if ($u) {
        $res.preExisted = $true
        $owned = [bool]($mk -and "$($mk.LocalAdminSid)" -eq "$($u.SID.Value)")
        $res.owned = $owned
        if (-not $owned -and -not $P.takeOver) {
            $res.action = 'SkippedExisting'; $res.status = 'Error'
            $res.detail = "a local account named '$($P.user)' already exists and was not created by the portal (its password is unknown). Enable 'take over existing accounts' or use another account name."
        }
        elseif ($P.dryRun) { $res.action = 'WouldResetPassword' }
        else {
            Set-LocalUser -Name $P.user -Password $pw -PasswordNeverExpires $true -AccountNeverExpires -ErrorAction Stop
            Enable-LocalUser -Name $P.user -ErrorAction SilentlyContinue
            $res.action = $(if ($owned) { 'PasswordReset' } else { 'TakenOver' })
        }
    }
    elseif ($P.dryRun) { $res.action = 'WouldCreate' }
    else {
        New-LocalUser -Name $P.user -Password $pw -FullName 'Migration break-glass' -Description ([string]$P.description) -PasswordNeverExpires -AccountNeverExpires -ErrorAction Stop | Out-Null
        $u = Get-LocalUser -Name $P.user -ErrorAction Stop
        if (-not (Test-Path $P.markerKey)) { New-Item -Path $P.markerKey -Force | Out-Null }
        Set-ItemProperty -Path $P.markerKey -Name LocalAdminUser -Value ([string]$P.user)
        Set-ItemProperty -Path $P.markerKey -Name LocalAdminSid -Value ("$($u.SID.Value)")
        Set-ItemProperty -Path $P.markerKey -Name WaveId -Value ([string]$P.waveId)
        Set-ItemProperty -Path $P.markerKey -Name CreatedAt -Value ((Get-Date).ToUniversalTime().ToString('o'))
        $res.action = 'Created'; $res.owned = $true
    }

    if ($res.status -eq 'OK' -and -not $P.dryRun) {
        $u = Get-LocalUser -Name $P.user -ErrorAction Stop
        if (Test-IsAdminMember -UserSid "$($u.SID.Value)") { $res.group = 'AlreadyMember' }
        else {
            try { Add-LocalGroupMember -SID 'S-1-5-32-544' -Member $P.user -ErrorAction Stop; $res.group = 'Added' }
            catch {
                if ($_.FullyQualifiedErrorId -like 'MemberExists*' -or $_.Exception.Message -like '*already a member*') { $res.group = 'AlreadyMember' }
                else { throw }
            }
        }
    }
    elseif ($P.dryRun -and $res.status -eq 'OK') { $res.group = 'WouldEnsureMember' }
}
catch {
    $res.status = 'Error'; $res.detail = $_.Exception.Message
    # Never leave a half-created account behind: remove it if it was created in this run.
    if ($res.action -eq 'Created') {
        try { Remove-LocalUser -Name $P.user -ErrorAction Stop; Remove-Item -Path $P.markerKey -Recurse -Force -ErrorAction SilentlyContinue; $res.detail += ' (the account created in this run was removed again)' } catch { }
        $res.action = 'Failed'
    }
}
Write-Output ('__SSP_JSON=' + (ConvertTo-Json -InputObject ([pscustomobject]$res) -Compress))
