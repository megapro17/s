$ErrorActionPreference = 'Stop'

$keysJoined = $null
$keysText = $null

function Update-KeysFile([string]$Path) {
    $current = ''
    if (Test-Path -LiteralPath $Path) { $current = [IO.File]::ReadAllText($Path) }

    $currentJoined = @(
        (([string]$current) -split "`r?`n") |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -ne '' }
    ) -join "`n"

    if ($currentJoined -cne $keysJoined) {
        [IO.File]::WriteAllText($Path, $keysText, (New-Object System.Text.UTF8Encoding($false)))
        Write-Host "Updated keys: $Path"
    } else {
        Write-Host "Keys up to date: $Path"
    }
}

function Set-KeysAcl([string]$Path, [string[]]$GrantSids, [string]$Owner) {
    & icacls $Path /reset | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls /reset failed: $Path" }

    if ($Owner) {
        & icacls $Path /setowner $Owner | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "icacls /setowner failed: $Path" }
    }

    $grantArgs = @()
    foreach ($sid in $GrantSids) { $grantArgs += "*${sid}:F" }

    & icacls $Path /inheritance:r /grant:r @grantArgs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls grant failed: $Path" }
}

try {
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {}

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $meSid = $identity.User.Value
    $isAdminMember = @($identity.Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544'
    $isElevated = ([Security.Principal.WindowsPrincipal]$identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )

    if ($isAdminMember -and -not $isElevated) {
        throw 'Run this script from an elevated PowerShell (Administrator).'
    }

    $resp = Invoke-WebRequest -Uri 'https://github.com/megapro17.keys' -UseBasicParsing -TimeoutSec 15
    $raw = $resp.Content
    if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }

    $keys = @(
        (([string]$raw) -split "`r?`n") |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -match '^(ssh-|ecdsa-|sk-)' }
    )
    if ($keys.Count -eq 0) { throw 'GitHub returned an empty key list.' }

    $keysJoined = $keys -join "`n"
    $keysText = $keysJoined + "`n"

    $sshProgramData = Join-Path $env:ProgramData 'ssh'
    if (-not (Test-Path -LiteralPath $sshProgramData)) {
        throw "OpenSSH Server is not installed: $sshProgramData not found."
    }

    # Default Win32-OpenSSH sshd_config reads this file for Administrators group members.
    if ($isAdminMember) {
        $adminKeys = Join-Path $sshProgramData 'administrators_authorized_keys'
        Update-KeysFile $adminKeys

        $adminsAccount = (New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate(
            [Security.Principal.NTAccount]
        ).Value
        Set-KeysAcl -Path $adminKeys -GrantSids @('S-1-5-18', 'S-1-5-32-544') -Owner $adminsAccount
        Write-Host "Fixed ACL: $adminKeys"
    }

    $userSshDir = Join-Path $env:USERPROFILE '.ssh'
    if (-not (Test-Path -LiteralPath $userSshDir)) {
        New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null
    }
    $userKeys = Join-Path $userSshDir 'authorized_keys'
    Update-KeysFile $userKeys
    Set-KeysAcl -Path $userKeys -GrantSids @($meSid, 'S-1-5-18') -Owner ''
    Write-Host "Fixed ACL: $userKeys"

    $sshdConfig = Join-Path $sshProgramData 'sshd_config'
    if (-not (Test-Path -LiteralPath $sshdConfig)) {
        throw "sshd_config not found: $sshdConfig"
    }

    # OpenSSH uses the first value of each keyword, so replace all active copies
    # globally and prepend one canonical key-only block.
    $managedPattern = '^\s*(PubkeyAuthentication|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|AuthenticationMethods)\b'
    $desired = @(
        'PubkeyAuthentication yes',
        'PasswordAuthentication no',
        'KbdInteractiveAuthentication no',
        'AuthenticationMethods publickey'
    )

    $oldText = [IO.File]::ReadAllText($sshdConfig)
    $kept = New-Object System.Collections.Generic.List[string]
    foreach ($line in ($oldText -split "`r?`n")) {
        if ($line -match $managedPattern) { continue }
        $kept.Add($line)
    }
    $newLines = @($desired) + $kept.ToArray()
    $newText = $newLines -join "`r`n"
    if (-not $newText.EndsWith("`r`n")) { $newText += "`r`n" }

    $configChanged = $false
    if ($newText -cne $oldText) {
        Copy-Item -LiteralPath $sshdConfig -Destination ($sshdConfig + '.bak') -Force
        [IO.File]::WriteAllText($sshdConfig, $newText, (New-Object System.Text.UTF8Encoding($false)))
        $configChanged = $true
        Write-Host "Updated config: $sshdConfig"
    } else {
        Write-Host "Config up to date: $sshdConfig"
    }

    $service = Get-Service -Name sshd -ErrorAction Stop
    $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction SilentlyContinue
    $sshdExe = $null
    if ($svcInfo -and $svcInfo.PathName) {
        if ($svcInfo.PathName -match '^\s*"([^"]+)"') { $sshdExe = $Matches[1] }
        elseif ($svcInfo.PathName -match '^\s*(\S+)') { $sshdExe = $Matches[1] }
    }
    if ($sshdExe -and (Test-Path -LiteralPath $sshdExe)) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        & $sshdExe -t
        $testExit = $LASTEXITCODE
        $ErrorActionPreference = $prevEap
        if ($testExit -ne 0) {
            [IO.File]::WriteAllText($sshdConfig, $oldText, (New-Object System.Text.UTF8Encoding($false)))
            $configChanged = $false
            throw 'sshd -t failed; restored previous sshd_config.'
        }
    }

    try {
        if ($configChanged) {
            if ($service.Status -eq 'Running') {
                Restart-Service -Name sshd -Force -ErrorAction Stop
            } else {
                Start-Service -Name sshd -ErrorAction Stop
            }
            Write-Host 'Restarted sshd.'
        } elseif ($service.Status -ne 'Running') {
            Start-Service -Name sshd -ErrorAction Stop
            Write-Host 'Started sshd.'
        }
    } catch {
        if ($configChanged) {
            [IO.File]::WriteAllText($sshdConfig, $oldText, (New-Object System.Text.UTF8Encoding($false)))
            try { Start-Service -Name sshd -ErrorAction Stop } catch {}
        }
        throw
    }

    $service = Get-Service -Name sshd
    if ($service.StartType -ne 'Automatic') {
        Set-Service -Name sshd -StartupType Automatic
        Write-Host 'sshd startup type set to Automatic.'
    }

    Write-Host 'DONE: keys installed, password login disabled.'
} catch {
    Write-Host ("ERROR: " + $_.Exception.Message) -ForegroundColor Red
    throw
}
