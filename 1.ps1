# Run in elevated PowerShell:
#   irm https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.ps1 | iex
# Or auto-elevate from a normal PowerShell:
#   Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -Command "irm https://raw.githubusercontent.com/megapro17/s/refs/heads/master/1.ps1 | iex"'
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

function Test-SshFirewallRule([object]$Rule) {
    if (-not $Rule) { return $false }
    if ([string]$Rule.Enabled -ne 'True') { return $false }
    if ([string]$Rule.Direction -ne 'Inbound') { return $false }
    if ([string]$Rule.Action -ne 'Allow') { return $false }
    if ([string]$Rule.Profile -ne 'Any') { return $false }

    $portFilter = @($Rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue) | Select-Object -First 1
    if (-not $portFilter) { return $false }
    if ([string]$portFilter.Protocol -ne 'TCP') { return $false }
    $ports = @($portFilter.LocalPort)
    if (($ports -notcontains '22') -and ($ports -notcontains 'Any')) { return $false }
    return $true
}

function Ensure-SshFirewallRule {
    try {
        $sshRules = @(Get-NetFirewallRule -ErrorAction SilentlyContinue | Where-Object {
            $_.Name -match 'ssh' -or $_.DisplayName -match 'ssh'
        })
        foreach ($rule in $sshRules) {
            if (Test-SshFirewallRule $rule) {
                Write-Host ("Firewall rule OK: " + $rule.DisplayName)
                return
            }
        }

        $ruleName = 'OpenSSH-Server-In-TCP'
        $existing = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
        if ($existing) {
            Set-NetFirewallRule -Name $ruleName -Enabled True -Direction Inbound -Action Allow -Profile Any -ErrorAction Stop | Out-Null
            $portFilter = @($existing | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue) | Select-Object -First 1
            if ($portFilter) {
                $ports = @($portFilter.LocalPort)
                if ((([string]$portFilter.Protocol) -ne 'TCP') -or (($ports -notcontains '22') -and ($ports -notcontains 'Any'))) {
                    $portFilter | Set-NetFirewallPortFilter -Protocol TCP -LocalPort 22 -ErrorAction Stop | Out-Null
                }
            }
            Write-Host "Updated firewall rule: $ruleName (TCP 22, Any profile)"
        } else {
            New-NetFirewallRule -Name $ruleName -DisplayName 'OpenSSH SSH Server (sshd) TCP 22' `
                -Enabled True -Direction Inbound -Protocol TCP -Action Allow `
                -LocalPort 22 -Profile Any -ErrorAction Stop | Out-Null
            Write-Host "Added firewall rule: $ruleName (TCP 22, Any profile)"
        }
    } catch {
        Write-Warning ("Firewall check failed: " + $_.Exception.Message)
    }
}

function Test-SshListener {
    $listeners = @(Get-NetTCPConnection -State Listen -LocalPort 22 -ErrorAction SilentlyContinue)
    if ($listeners.Count -eq 0) {
        Write-Warning 'sshd is not listening on port 22.'
        $log = Join-Path $sshProgramData 'logs\sshd.log'
        if (Test-Path -LiteralPath $log) {
            Write-Host "Last lines of ${log}:"
            Get-Content -LiteralPath $log -Tail 20 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        }
        return
    }

    $addresses = @($listeners | ForEach-Object { $_.LocalAddress } | Select-Object -Unique)
    Write-Host ("sshd listening on port 22: " + ($addresses -join ', '))
    if (-not (($addresses -contains '0.0.0.0') -or ($addresses -contains '::'))) {
        Write-Warning 'sshd listens only on loopback. Remove/comment ListenAddress in sshd_config to accept remote connections.'
    }
}

function ConvertTo-SidValue([object]$Identity) {
    if ($Identity -is [Security.Principal.SecurityIdentifier]) { return $Identity.Value }
    $name = [string]$Identity.Value
    if ($name -match '^S-\d-') {
        try { return (New-Object Security.Principal.SecurityIdentifier($name)).Value } catch { return $null }
    }
    try {
        return (New-Object Security.Principal.NTAccount($name)).Translate(
            [Security.Principal.SecurityIdentifier]
        ).Value
    } catch {
        return $null
    }
}

function Get-OwnerSidValue([object]$Acl) {
    $owner = [string]$Acl.Owner
    if (-not $owner) { return $null }
    if ($owner -match '^S-\d-') {
        try { return (New-Object Security.Principal.SecurityIdentifier($owner)).Value } catch { return $null }
    }
    try {
        return (New-Object Security.Principal.NTAccount($owner)).Translate(
            [Security.Principal.SecurityIdentifier]
        ).Value
    } catch {
        return $null
    }
}

function Test-KeysAcl([string]$Path, [string[]]$GrantSids, [string]$OwnerSid) {
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try { $acl = Get-Acl -LiteralPath $Path } catch { return $false }
    if (-not $acl.AreAccessRulesProtected) { return $false }

    if ($OwnerSid) {
        $actualOwner = Get-OwnerSidValue $acl
        if ($actualOwner -ne $OwnerSid) { return $false }
    }

    $rules = @($acl.Access)
    if ($rules.Count -ne $GrantSids.Count) { return $false }

    $seen = @{}
    foreach ($rule in $rules) {
        if ([string]$rule.AccessControlType -ne 'Allow') { return $false }
        if ($rule.IsInherited) { return $false }
        if ([string]$rule.FileSystemRights -ne 'FullControl') { return $false }
        if ([string]$rule.InheritanceFlags -ne 'None') { return $false }
        if ([string]$rule.PropagationFlags -ne 'None') { return $false }

        $sid = ConvertTo-SidValue $rule.IdentityReference
        if (-not $sid) { return $false }
        if ($GrantSids -notcontains $sid) { return $false }
        if ($seen.ContainsKey($sid)) { return $false }
        $seen[$sid] = $true
    }

    foreach ($sid in $GrantSids) {
        if (-not $seen.ContainsKey($sid)) { return $false }
    }
    return $true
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

    if (-not $isElevated) {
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
        if (-not (Test-Path -LiteralPath $adminKeys)) {
            [IO.File]::WriteAllText($adminKeys, '', (New-Object System.Text.UTF8Encoding($false)))
        }

        $adminSids = @('S-1-5-18', 'S-1-5-32-544')
        if (Test-KeysAcl -Path $adminKeys -GrantSids $adminSids -OwnerSid 'S-1-5-32-544') {
            Write-Host "ACL up to date: $adminKeys"
        } else {
            $adminsAccount = (New-Object Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate(
                [Security.Principal.NTAccount]
            ).Value
            Set-KeysAcl -Path $adminKeys -GrantSids $adminSids -Owner $adminsAccount
            Write-Host "Fixed ACL: $adminKeys"
        }
        Update-KeysFile $adminKeys
    }

    $userSshDir = Join-Path $env:USERPROFILE '.ssh'
    if (-not (Test-Path -LiteralPath $userSshDir)) {
        New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null
    }
    $userKeys = Join-Path $userSshDir 'authorized_keys'
    if (-not (Test-Path -LiteralPath $userKeys)) {
        [IO.File]::WriteAllText($userKeys, '', (New-Object System.Text.UTF8Encoding($false)))
    }
    $userSids = @($meSid, 'S-1-5-18')
    if (Test-KeysAcl -Path $userKeys -GrantSids $userSids -OwnerSid '') {
        Write-Host "ACL up to date: $userKeys"
    } else {
        Set-KeysAcl -Path $userKeys -GrantSids $userSids -Owner ''
        Write-Host "Fixed ACL: $userKeys"
    }
    Update-KeysFile $userKeys

    $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if ($service -and $service.StartType -ne 'Automatic') {
        try {
            Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
            Write-Host 'sshd startup type set to Automatic.'
            $service = Get-Service -Name sshd -ErrorAction SilentlyContinue
        } catch {
            Write-Warning ("Could not set sshd startup type: " + $_.Exception.Message)
        }
    }
    $svcInfo = Get-CimInstance Win32_Service -Filter "Name='sshd'" -ErrorAction SilentlyContinue
    $sshdExe = $null
    if ($svcInfo -and $svcInfo.PathName) {
        if ($svcInfo.PathName -match '^\s*"([^"]+)"') { $sshdExe = $Matches[1] }
        elseif ($svcInfo.PathName -match '^\s*(\S+)') { $sshdExe = $Matches[1] }
    }
    if (-not $sshdExe) {
        foreach ($exeCandidate in @(
            (Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'),
            (Join-Path $env:ProgramFiles 'OpenSSH\sshd.exe')
        )) {
            if (Test-Path -LiteralPath $exeCandidate -PathType Leaf) { $sshdExe = $exeCandidate; break }
        }
    }

    $configCandidates = New-Object System.Collections.Generic.List[string]
    # Если служба запускает sshd с явным -f, именно этот конфиг редактируем первым.
    if ($svcInfo -and $svcInfo.PathName) {
        if ($svcInfo.PathName -match '-f\s+"([^"]+)"') { $configCandidates.Add($Matches[1]) }
        elseif ($svcInfo.PathName -match '-f\s+(\S+)') { $configCandidates.Add($Matches[1]) }
    }
    if ($sshdExe) {
        $exeDir = Split-Path -Parent $sshdExe
        if ($exeDir) { $configCandidates.Add((Join-Path $exeDir 'sshd_config')) }
    }
    $configCandidates.Add((Join-Path $sshProgramData 'sshd_config'))
    $configCandidates.Add((Join-Path $env:ProgramFiles 'OpenSSH\sshd_config'))
    if ($env:ProgramW6432) {
        $configCandidates.Add((Join-Path $env:ProgramW6432 'OpenSSH\sshd_config'))
    }
    $configCandidates.Add((Join-Path $env:SystemRoot 'System32\OpenSSH\sshd_config'))

    $sshdConfig = $null
    foreach ($candidate in $configCandidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $sshdConfig = $candidate
            break
        }
    }

    if (-not $sshdConfig) {
        Write-Warning 'sshd_config not found (OpenSSH Server may not be installed). Keys are installed; password-login settings were not changed.'
        if ($service) {
            Ensure-SshFirewallRule
            Test-SshListener
        }
        Write-Host 'DONE: keys installed (sshd_config not found).'
    } else {
        # OpenSSH uses the first value of each keyword, so replace all active copies
        # globally and prepend one canonical key-only block.
        $managedPattern = '^\s*(PubkeyAuthentication|PasswordAuthentication|KbdInteractiveAuthentication|ChallengeResponseAuthentication|AuthenticationMethods)\b'
        $oldText = [IO.File]::ReadAllText($sshdConfig)

        if ($oldText -eq '') { $eol = "`r`n" }
        elseif ($oldText -match "`r`n") { $eol = "`r`n" }
        else { $eol = "`n" }

        $oldLines = @($oldText -split "`r?`n")
        $sftpSubsystemLine = $null
        $sftpInMatch = $false
        foreach ($line in $oldLines) {
            if ($line -match '^\s*Match\b') { $sftpInMatch = $true }
            if (-not $sftpInMatch -and $line -match '^\s*Subsystem\s+sftp(?:\s|$)') {
                $sftpSubsystemLine = $line.Trim()
                break
            }
        }

        $sftpCmdValid = $false
        if ($sftpSubsystemLine) {
            $sftpCmd = ($sftpSubsystemLine -replace '^\s*Subsystem\s+sftp\s*', '').Trim()
            if ($sftpCmd -match '^"([^"]+)"') { $sftpCmdToken = $Matches[1] }
            else { $sftpCmdToken = @($sftpCmd -split '\s+')[0] }

            if ($sftpCmdToken -eq 'internal-sftp') {
                $sftpCmdValid = $true
            } elseif ($sftpCmdToken -match '^[A-Za-z]:\\|^\\\\') {
                $sftpCmdValid = Test-Path -LiteralPath $sftpCmdToken -PathType Leaf
            } else {
                $sftpSearchDirs = @()
                if ($sshdExe) {
                    $sshdDir = Split-Path -Parent $sshdExe
                    if ($sshdDir) { $sftpSearchDirs += $sshdDir }
                }
                $sftpSearchDirs += @(
                    (Join-Path $env:SystemRoot 'System32\OpenSSH'),
                    (Join-Path $env:ProgramFiles 'OpenSSH')
                )
                if ($env:ProgramW6432) { $sftpSearchDirs += (Join-Path $env:ProgramW6432 'OpenSSH') }
                foreach ($dir in $sftpSearchDirs) {
                    if ($dir -and (Test-Path -LiteralPath (Join-Path $dir $sftpCmdToken) -PathType Leaf)) {
                        $sftpCmdValid = $true
                        break
                    }
                }
            }
            if (-not $sftpCmdValid) {
                Write-Warning "Existing Subsystem sftp points to a missing executable: $sftpSubsystemLine"
            }
        }

        $sftpExe = $null
        $sftpExeCandidates = @()
        if ($sshdExe) {
            $sshdDir = Split-Path -Parent $sshdExe
            if ($sshdDir) { $sftpExeCandidates += (Join-Path $sshdDir 'sftp-server.exe') }
        }
        $sftpExeCandidates += (Join-Path $env:SystemRoot 'System32\OpenSSH\sftp-server.exe')
        $sftpExeCandidates += (Join-Path $env:ProgramFiles 'OpenSSH\sftp-server.exe')
        if ($env:ProgramW6432) { $sftpExeCandidates += (Join-Path $env:ProgramW6432 'OpenSSH\sftp-server.exe') }
        foreach ($candidate in $sftpExeCandidates) {
            if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                $sftpExe = $candidate
                break
            }
        }

        $desired = @(
            'PubkeyAuthentication yes',
            'PasswordAuthentication no',
            'KbdInteractiveAuthentication no',
            'AuthenticationMethods publickey'
        )
        $needsSftp = (-not $sftpSubsystemLine) -or (-not $sftpCmdValid)
        if ($needsSftp) {
            if ($sftpExe) {
                $desired += 'Subsystem sftp sftp-server.exe'
            } else {
                Write-Warning 'sftp-server.exe not found; enabling Subsystem sftp internal-sftp.'
                $desired += 'Subsystem sftp internal-sftp'
            }
        }

        $kept = New-Object System.Collections.Generic.List[string]
        $sawMatch = $false
        foreach ($line in $oldLines) {
            if ($line -match '^\s*Match\b') { $sawMatch = $true }
            if ($line -match $managedPattern) { continue }
            if ($needsSftp -and -not $sawMatch -and $line -match '^\s*Subsystem\s+sftp(?:\s|$)') { continue }
            $kept.Add($line)
        }
        $newLines = @($desired) + $kept.ToArray()
        $newText = $newLines -join $eol
        if (-not $newText.EndsWith($eol)) { $newText += $eol }

        $configChanged = $false
        if ($newText -cne $oldText) {
            Copy-Item -LiteralPath $sshdConfig -Destination ($sshdConfig + '.bak') -Force
            [IO.File]::WriteAllText($sshdConfig, $newText, (New-Object System.Text.UTF8Encoding($false)))
            $configChanged = $true
            Write-Host "Updated config: $sshdConfig"
        } else {
            Write-Host "Config up to date: $sshdConfig"
        }

        if ($configChanged -and $sshdExe -and (Test-Path -LiteralPath $sshdExe)) {
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            & $sshdExe -t -f $sshdConfig
            $testExit = $LASTEXITCODE
            $ErrorActionPreference = $prevEap
            if ($testExit -ne 0) {
                [IO.File]::WriteAllText($sshdConfig, $oldText, (New-Object System.Text.UTF8Encoding($false)))
                $configChanged = $false
                throw 'sshd -t failed; restored previous sshd_config.'
            }
        }

        if ($service) {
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

            Ensure-SshFirewallRule
            Test-SshListener
            Write-Host 'DONE: keys installed, password login disabled.'
        } else {
            Write-Warning "sshd service not found; config updated at $sshdConfig and will apply when OpenSSH Server is started."
            Write-Host 'DONE: keys installed (sshd service not found).'
        }
    }
} catch {
    Write-Host ("ERROR: " + $_.Exception.Message) -ForegroundColor Red
    throw
}
