#Requires -Version 5.1
<#
.SYNOPSIS
Makes SSH reachable over Tailscale on Windows without closing any existing path.

.DESCRIPTION
Uses Windows' own OpenSSH server, since Tailscale SSH has no Windows server.
Installs Tailscale with winget and joins the tailnet if needed, turns on its
auto-update, installs and starts OpenSSH Server, authorizes one key (-PublicKey,
or picked from github.com/<user>.keys), turns password login off once -User has
a key, allows SSH in from the tailnet, and checks sshd answers on the tailnet IP.

Installing OpenSSH Server needs a restart, so a fresh machine takes two runs:
setup stops after the install; after the restart, the same command configures.
When this script installs OpenSSH Server, SSH is reachable from the tailnet only:
the general firewall rule Windows creates with it is disabled (-KeepPublic
keeps it). On a machine that already had SSH it only adds access: the existing
OpenSSH firewall rule is left open unless -TailnetOnly is given. Run from an
elevated PowerShell; self-contained, so the file can be used without the rest
of the repository.

.PARAMETER User
Account shown in the connect line and given the GitHub key; password login is
only turned off once it has a key (default: the account running this).

.PARAMETER PublicKey
Authorize this public key: a path to the client's .pub file, or the key line
itself ("ssh-ed25519 AAAA... comment"). It is checked and its fingerprint shown
for confirmation before it is added. Use instead of -GitHubUser/-KeyId. One of
the two is required unless -User already has a key: Windows has no Tailscale
SSH, so keys are the only way in.

.PARAMETER GitHubUser
Authorize the key from github.com/<GitHubUser>.keys that -KeyId picks.

.PARAMETER KeyId
At least 3 trailing characters of the key's data, to pick one key.

.PARAMETER TailnetOnly
On a machine that already had SSH, also disable the default OpenSSH firewall
rule, so SSH is reachable from the tailnet only. Fresh installs do this anyway.

.PARAMETER KeepPublic
When this script installs OpenSSH Server, keep the general firewall rule Windows
creates with it, so SSH stays reachable from outside the tailnet too.

.PARAMETER Check
Report the current state and what would change, then exit.

.PARAMETER Yes
Don't prompt before changing anything (joining still needs the login URL).

.PARAMETER Only
Run only these steps (comma-separated).

.PARAMETER Skip
Run all steps except these (comma-separated).

.PARAMETER Start
Resume from this step onward.

.PARAMETER ListSteps
Print the steps and exit.

.EXAMPLE
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -Check

.EXAMPLE
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -GitHubUser me -KeyId AbC123

.EXAMPLE
powershell -ExecutionPolicy Bypass -File tailscale-ssh.ps1 -PublicKey .\id_ed25519.pub
#>
[CmdletBinding()]
param(
    [string]$User = $env:USERNAME,
    [string]$PublicKey = "",
    [string]$GitHubUser = "",
    [string]$KeyId = "",
    [switch]$TailnetOnly,
    [switch]$KeepPublic,
    [switch]$Check,
    [switch]$Yes,
    [string[]]$Only = @(),
    [string[]]$Skip = @(),
    [string]$Start = "",
    [switch]$ListSteps,
    [switch]$Help
)

$ErrorActionPreference = "Stop"

$TsExe = "$env:ProgramFiles\Tailscale\tailscale.exe"
$SshdConfig = "$env:ProgramData\ssh\sshd_config"
$AdminKeys = "$env:ProgramData\ssh\administrators_authorized_keys"
$DefaultFwRule = "OpenSSH-Server-In-TCP"
$TsFwRule = "OpenSSH-Tailscale-In-TCP"
$FreshMark = "$env:ProgramData\tailscale-ssh-fresh"
$KeyTypePattern = '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp\d+|sk-\S+@openssh\.com)$'
$TailnetRanges = @("100.64.0.0/10", "fd7a:115c:a1e0::/48")

$KeyLine = ""
$TsIp = ""
$TsName = ""
$Changes = $false
$FreshSshd = Test-Path $FreshMark
$Started = $false


# Usage

function Show-Steps {
    @"
Always first:
  install    Install Tailscale with winget, unless already installed.
  join       'tailscale up' unless already joined, then turn on auto-update.

Then (read-only) report what the steps below would change.

  sshd       Install OpenSSH Server unless present, then stop for the restart it
             needs (run again after it); start it automatically.
  firewall   Allow sshd's port in from tailnet addresses. Also disable the
             default OpenSSH rule when this script installed sshd (unless
             -KeepPublic), or with -TailnetOnly. Runs before keys and auth,
             so sshd is never open to all networks with passwords on.
  keys       Only with -PublicKey or -GitHubUser: add that key (or the one
             -KeyId picks) to -User's authorized keys file
             (administrators_authorized_keys for admins).
  auth       Only if password login is on: confirm -User has a key, then put
             'PasswordAuthentication no' first in sshd_config, restart sshd.
  verify     Check sshd answers on the tailnet IP and print how to connect.
"@
}


# Helpers

function Write-Info([string]$Msg) { Write-Host "[INFO] $Msg" }
function Write-Warn([string]$Msg) { Write-Host "[WARN] $Msg" -ForegroundColor Yellow }
function Write-Hint([string]$Msg) { Write-Host "[HINT] $Msg" -ForegroundColor Cyan }
function Write-Err([string]$Msg) { Write-Host "[ERROR] $Msg" -ForegroundColor Red }

function Stop-Script([string]$Msg) {
    Write-Err $Msg
    exit 1
}

function Test-ShouldRun([string]$Step) {
    if ($Only.Count -gt 0) { return $Only -contains $Step }
    if ($Start) {
        if ($Step -eq $Start) { $script:Started = $true }
        return $script:Started
    }
    return -not ($Skip -contains $Step)
}

# Succeeds when the auth step is due to run, without touching -Start's state.
function Test-AuthDue {
    if ($Only.Count -gt 0) { return $Only -contains "auth" }
    if ($Start) { return $Start -notin @("firewall", "verify") }
    return -not ($Skip -contains "auth")
}

function Confirm-Change([string]$Prompt) {
    if ($Yes) { return $true }
    return (Read-Host "$Prompt [y/N]") -match '^[Yy]$'
}

function Invoke-Tailscale {
    & $TsExe @args
}

function Get-TsJson([string[]]$TsArgs) {
    try {
        return (Invoke-Tailscale @TsArgs 2> $null | Out-String | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Test-AutoUpdateOn {
    $prefs = Get-TsJson @("debug", "prefs")
    return ($prefs -and $prefs.AutoUpdate -and $prefs.AutoUpdate.Apply -eq $true)
}

function Get-UserSid {
    $account = New-Object Security.Principal.NTAccount $User
    return $account.Translate([Security.Principal.SecurityIdentifier]).Value
}

function Test-UserIsAdmin {
    $sid = Get-UserSid
    if ($User -eq $env:USERNAME) {
        $groups = [Security.Principal.WindowsIdentity]::GetCurrent().Groups
        return [bool]($groups | Where-Object { $_.Value -eq "S-1-5-32-544" })
    }
    $members = Get-LocalGroupMember -SID "S-1-5-32-544"
    return [bool]($members | Where-Object { $_.SID.Value -eq $sid })
}

# Settings before the first Match block are global; the first one set wins.
function Get-SshdSetting([string]$Name, [string]$Default) {
    if (-not (Test-Path $SshdConfig)) { return $Default }
    foreach ($line in Get-Content $SshdConfig) {
        $t = $line.Trim()
        if ($t -match '^Match\s') { break }
        if ($t -match "^$Name\s+(\S+)") { return $Matches[1] }
    }
    return $Default
}

function Test-PasswordLoginOn {
    return (Get-SshdSetting "PasswordAuthentication" "yes") -ne "no"
}

# Admins' keys live in administrators_authorized_keys while sshd_config keeps
# its default 'Match Group administrators' block (also before sshd's first
# start writes sshd_config); everyone else's in ~\.ssh.
function Get-KeyFile {
    $pattern = '^\s*Match\s+Group\s+administrators'
    $adminBlock = -not (Test-Path $SshdConfig) -or
        (Select-String -Path $SshdConfig -Pattern $pattern -Quiet)
    if ($adminBlock -and (Test-UserIsAdmin)) { return $AdminKeys }
    $profiles = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList"
    $profileKey = "$profiles\$(Get-UserSid)"
    if (-not (Test-Path $profileKey)) {
        Stop-Script "$User has no profile yet - log in as $User once first"
    }
    $profileDir = (Get-ItemProperty $profileKey).ProfileImagePath
    return "$profileDir\.ssh\authorized_keys"
}

function Test-HasKey([string]$File) {
    if (-not (Test-Path $File)) { return $false }
    return [bool](Get-Content $File | Where-Object { $_ -match '^\s*[^#\s]' })
}

# Returns -PublicKey as one checked key line: read from the file when it
# names one, else taken as the key text itself.
function Resolve-PublicKey {
    $text = $PublicKey
    $from = "-PublicKey"
    if (Test-Path -LiteralPath $PublicKey -PathType Leaf) {
        $from = $PublicKey
        $content = Get-Content -LiteralPath $PublicKey -Raw
        if ($content -match 'PRIVATE KEY') {
            Stop-Script "$PublicKey is a private key - pass the .pub file next to it"
        }
        $text = ($content -split "`n" | Where-Object { $_ -match '^\s*[^#\s]' } |
            Select-Object -First 1)
    }
    $line = "$text".Trim()
    $parts = $line -split '\s+'
    # A single word that looks like a path is a mistyped file, not a key
    if ($from -eq "-PublicKey" -and $parts.Count -eq 1 -and $line -match '\.pub$|[\\/]') {
        Stop-Script "-PublicKey: no such file: $PublicKey"
    }
    if ($parts.Count -lt 2 -or $parts[0] -notmatch $KeyTypePattern) {
        Stop-Script "$from is not a public key line ('ssh-ed25519 AAAA... me@pc')"
    }
    # The key data names its own type; a mismatch means it was cut or mangled
    try {
        $blob = [Convert]::FromBase64String($parts[1])
        $len = ([int]$blob[0] -shl 24) + ([int]$blob[1] -shl 16) +
            ([int]$blob[2] -shl 8) + [int]$blob[3]
        $inner = [Text.Encoding]::ASCII.GetString($blob, 4, $len)
    } catch {
        Stop-Script "$from has unreadable key data - copy the whole line"
    }
    if ($inner -ne $parts[0]) {
        Stop-Script ("$from key data says '$inner', not '$($parts[0])' - " +
            "copy the whole line")
    }
    return $line
}

# Describes a key line by type, SHA256:<base64> fingerprint and comment.
function Get-KeyDescription([string]$Line) {
    $parts = $Line -split '\s+', 3
    $sha = [Security.Cryptography.SHA256]::Create()
    $hash = $sha.ComputeHash([Convert]::FromBase64String($parts[1]))
    $fp = "SHA256:" + [Convert]::ToBase64String($hash).TrimEnd('=')
    $comment = ""
    if ($parts.Count -gt 2) { $comment = " ($($parts[2]))" }
    return "$($parts[0]) $fp$comment"
}

# Names the key to add, for prompts and reports.
function Get-KeySource {
    if ($KeyLine) { return "key $(Get-KeyDescription $KeyLine)" }
    return "the github.com/$GitHubUser key ...$KeyId"
}

# Returns the single key line from github.com/<GitHubUser>.keys that -KeyId
# picks.
function Get-GitHubKey {
    if ($KeyId.Length -lt 3) { Stop-Script "keys: -KeyId needs at least 3 characters" }
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $keys = (Invoke-RestMethod "https://github.com/$GitHubUser.keys") -split "`n" |
        Where-Object { $_.Trim() }
    if (-not $keys) { Stop-Script "keys: github.com/$GitHubUser.keys has no keys" }

    # Case-sensitive first, then case-insensitive
    $picked = @($keys | Where-Object { ($_ -split ' ')[1].EndsWith($KeyId) })
    if ($picked.Count -eq 0) {
        $picked = @($keys | Where-Object { ($_ -split ' ')[1] -like "*$KeyId" })
    }
    if ($picked.Count -ne 1) {
        $tails = $keys | ForEach-Object {
            $d = ($_ -split ' ')[1]
            "..." + $d.Substring($d.Length - 8)
        }
        Write-Hint ($tails -join ", ")
        Stop-Script "keys: '$KeyId' matches $($picked.Count) keys, need exactly 1"
    }
    return $picked[0].Trim()
}

# Ends setup: OpenSSH finishes installing only after a restart.
function Exit-ForRestart {
    New-Item -ItemType File -Force -Path $FreshMark | Out-Null
    Write-Info "sshd: OpenSSH Server is installed but needs a restart to finish"
    Write-Info "Setup done: restart Windows, then run the same command to configure"
    exit 0
}

function Get-SshdExe {
    $svc = Get-CimInstance Win32_Service -Filter "Name='sshd'"
    return $svc.PathName.Trim('"')
}

# Prints the ssh lines to reach this box over the tailnet.
function Write-Connect {
    $port = Get-SshdSetting "Port" "22"
    $flag = ""
    if ($port -ne "22") { $flag = "-p $port " }
    if ($TsName) { Write-Info "Connect: ssh $flag$User@$TsName" }
    Write-Info "Connect: ssh $flag$User@$TsIp"
}


# Detect

# Returns $false if tailscale is missing or not joined to a tailnet.
function Find-Tailnet {
    if (-not (Test-Path $TsExe)) { return $false }
    $status = Get-TsJson @("status", "--json")
    if (-not $status -or -not $status.Self -or -not $status.Self.TailscaleIPs) {
        return $false
    }
    $ip = $status.Self.TailscaleIPs | Where-Object { $_ -match '^\d+\.' } |
        Select-Object -First 1
    if (-not $ip) { return $false }
    $script:TsIp = $ip
    $script:TsName = ($status.Self.DNSName -split '\.')[0]
    return $true
}


# Steps

function Invoke-StepInstall {
    if (Test-Path $TsExe) {
        Write-Info "install: Tailscale already installed"
        return
    }
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        Stop-Script "install: winget not found - install 'App Installer' from the Store"
    }
    Write-Info "install: installing Tailscale with winget"
    winget install --id Tailscale.Tailscale -e --accept-source-agreements `
        --accept-package-agreements
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $TsExe)) {
        Stop-Script "install: winget did not install Tailscale"
    }
}

function Invoke-StepJoin {
    if (Find-Tailnet) {
        Write-Info "join: already on the tailnet ($TsIp)"
    } else {
        Write-Info "join: running 'tailscale up' - open the URL it prints to log in"
        Invoke-Tailscale up
        if (-not (Find-Tailnet)) {
            Stop-Script "join: 'tailscale up' returned but no tailnet IP is assigned"
        }
    }

    if (Test-AutoUpdateOn) {
        Write-Info "join: auto-update already on"
        return
    }
    Invoke-Tailscale set --auto-update
    if ($LASTEXITCODE -eq 0) {
        Write-Info "join: auto-update turned on"
    } else {
        Write-Warn "join: auto-update not supported by this install - left off"
    }
}

function Invoke-StepCheck {
    Write-Info "Tailnet: $TsIp ($TsName)"
    if (Test-AutoUpdateOn) {
        Write-Info "auto-update: on"
    } else {
        Write-Info "auto-update: off - the join step turns it on"
    }

    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        Write-Info "sshd: not installed - would install OpenSSH Server"
        if ($KeepPublic) {
            Write-Info "firewall: would keep Windows' general SSH rule (-KeepPublic)"
        } else {
            Write-Info "firewall: would keep SSH tailnet-only (-KeepPublic widens it)"
        }
        $script:Changes = $true
    } elseif ($svc.Status -ne "Running" -or $svc.StartType -ne "Automatic") {
        Write-Info "sshd: $($svc.Status), $($svc.StartType) - would start it, automatic"
        $script:Changes = $true
    } else {
        Write-Info "sshd: running, port $(Get-SshdSetting 'Port' '22')"
    }

    if (-not (Get-NetFirewallRule -Name $TsFwRule -ErrorAction SilentlyContinue)) {
        Write-Info "firewall: would allow SSH in from the tailnet ($TsFwRule)"
        $script:Changes = $true
    } else {
        Write-Info "firewall: tailnet rule present - no change"
    }
    $default = Get-NetFirewallRule -Name $DefaultFwRule -ErrorAction SilentlyContinue
    if ($default -and $default.Enabled -eq "True") {
        if ($FreshSshd -and -not $KeepPublic) {
            Write-Info "firewall: would disable $DefaultFwRule (added by setup)"
            $script:Changes = $true
        } elseif ($TailnetOnly) {
            Write-Info "firewall: would disable $DefaultFwRule (-TailnetOnly)"
            $script:Changes = $true
        } else {
            Write-Info "firewall: $DefaultFwRule stays open as is"
        }
    }

    if ($svc) {
        $file = Get-KeyFile
        if (Test-HasKey $file) {
            Write-Info "keys: $User has a key in $file"
        } elseif ($PublicKey -or $GitHubUser) {
            Write-Info "keys: would add $(Get-KeySource) to $file"
            $script:Changes = $true
        } else {
            Write-Info "keys: none for $User in $file (-PublicKey/-GitHubUser adds one)"
        }
    }

    if (Test-PasswordLoginOn) {
        Write-Info "auth: password login is ON - would turn it off once $User has a key"
        $script:Changes = $true
    } else {
        Write-Info "auth: already key-only - no change"
    }
}

function Invoke-StepSshd {
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        $cap = Get-WindowsCapability -Online -Name "OpenSSH.Server*" |
            Select-Object -First 1
        if (-not $cap) { Stop-Script "sshd: OpenSSH.Server capability not offered here" }
        if ($cap.State -eq "InstallPending") { Exit-ForRestart }
        $reach = "tailnet only"
        if ($KeepPublic) { $reach = "tailnet and any network (-KeepPublic)" }
        if (-not (Confirm-Change "Install OpenSSH Server? Reachable from: $reach")) {
            Stop-Script "sshd: skipped - the later steps need it"
        }
        Write-Info "sshd: installing $($cap.Name) (can take a few minutes)"
        $result = Add-WindowsCapability -Online -Name $cap.Name
        # The service can take a moment to register after the install returns
        for ($i = 0; $i -lt 15 -and -not $svc; $i++) {
            Start-Sleep -Seconds 2
            $svc = Get-Service sshd -ErrorAction SilentlyContinue
        }
        if (-not $svc) {
            $state = (Get-WindowsCapability -Online -Name $cap.Name).State
            if ($result.RestartNeeded -or $state -eq "InstallPending") { Exit-ForRestart }
            New-Item -ItemType File -Force -Path $FreshMark | Out-Null
            Write-Hint ("Add 'OpenSSH Server' in Settings > System > Optional " +
                "features, then run the same command again")
            Stop-Script "sshd: no sshd service after the install (state: $state)"
        }
        $script:FreshSshd = $true
    } elseif ($FreshSshd) {
        Write-Info "sshd: installed by setup, configuring"
    } else {
        Write-Info "sshd: already installed"
    }
    if ($svc.StartType -ne "Automatic") {
        Set-Service sshd -StartupType Automatic
        Write-Info "sshd: set to start automatically"
    }
    # The first start also writes sshd_config and the host keys
    if ($svc.Status -ne "Running") {
        Start-Service sshd
        Write-Info "sshd: started"
    }
}

function Invoke-StepKeys {
    if ($KeyLine) { $key = $KeyLine } else { $key = Get-GitHubKey }
    $data = ($key -split '\s+')[1]
    Write-Info "keys: $(Get-KeyDescription $key)"

    $file = Get-KeyFile
    if ((Test-Path $file) -and (Select-String -Path $file -SimpleMatch $data -Quiet)) {
        Write-Info "keys: key already in $file"
        return
    }
    if (-not (Confirm-Change "Add this key to ${file}?")) {
        Write-Warn "keys: skipped, nothing changed"
        return
    }
    New-Item -ItemType Directory -Force -Path (Split-Path $file) | Out-Null
    $text = "$key`r`n"
    if ((Test-Path $file) -and -not ((Get-Content $file -Raw) -match "`n$")) {
        $text = "`r`n$text"
    }
    [IO.File]::AppendAllText($file, $text, [Text.Encoding]::ASCII)
    # sshd ignores this file unless only Administrators and SYSTEM can access it
    if ($file -eq $AdminKeys) {
        icacls $file /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" |
            Out-Null
    }
    Write-Info "keys: added to $file"
}

function Invoke-StepAuth {
    if (-not (Test-PasswordLoginOn)) {
        Write-Info "auth: password login already off - left untouched"
        return
    }
    $file = Get-KeyFile
    if (-not (Test-HasKey $file)) {
        Stop-Script ("auth: no key for $User in $file - pass -PublicKey or " +
            "-GitHubUser/-KeyId, or add one")
    }

    $prompt = "Turn password login off? First check from another device that"
    $prompt += " 'ssh $User@$TsName' logs in with the key, not a password."
    $prompt += " Restarting sshd may close open SSH sessions."
    if (-not (Confirm-Change $prompt)) {
        Write-Warn "auth: skipped, nothing changed"
        return
    }

    $backup = "$SshdConfig.bak-$(Get-Date -Format yyyyMMddHHmmss)"
    Copy-Item $SshdConfig $backup
    $lines = @("# Added by tailscale-ssh.ps1", "PasswordAuthentication no") +
        (Get-Content $SshdConfig)
    [IO.File]::WriteAllLines($SshdConfig, $lines, (New-Object Text.UTF8Encoding $false))
    & (Get-SshdExe) -t
    if ($LASTEXITCODE -ne 0) {
        Copy-Item $backup $SshdConfig -Force
        Stop-Script "auth: sshd -t rejected the new config - restored $backup"
    }
    Restart-Service sshd
    Write-Info "auth: password login off, sshd restarted (old config: $backup)"
}

function Invoke-StepFirewall {
    $port = Get-SshdSetting "Port" "22"
    if (Get-NetFirewallRule -Name $TsFwRule -ErrorAction SilentlyContinue) {
        Write-Info "firewall: $TsFwRule already present"
    } else {
        New-NetFirewallRule -Name $TsFwRule -DisplayName "OpenSSH over Tailscale" `
            -Direction Inbound -Protocol TCP -LocalPort $port -Action Allow `
            -RemoteAddress $TailnetRanges -Profile Any | Out-Null
        Write-Info "firewall: SSH allowed in on port $port from the tailnet"
    }

    # The marker goes only once the rule is handled, so a failed run retries it
    $default = Get-NetFirewallRule -Name $DefaultFwRule -ErrorAction SilentlyContinue
    if (-not $default -or $default.Enabled -ne "True") {
        Remove-Item $FreshMark -ErrorAction SilentlyContinue
        return
    }
    # This script opened that rule by installing sshd, so there is nothing to keep
    if ($FreshSshd -and -not $KeepPublic) {
        Disable-NetFirewallRule -Name $DefaultFwRule
        Remove-Item $FreshMark -ErrorAction SilentlyContinue
        Write-Info "firewall: $DefaultFwRule (added by the OpenSSH install) disabled"
        Write-Info "firewall: SSH is reachable from the tailnet only"
        return
    }
    Remove-Item $FreshMark -ErrorAction SilentlyContinue
    if (-not $TailnetOnly) {
        Write-Info "firewall: $DefaultFwRule left open (-TailnetOnly closes it)"
        return
    }
    $prompt = "Disable ${DefaultFwRule}? SSH from outside the tailnet stops working."
    if (-not (Confirm-Change $prompt)) {
        Write-Warn "firewall: $DefaultFwRule left open"
        return
    }
    Disable-NetFirewallRule -Name $DefaultFwRule
    Write-Info "firewall: $DefaultFwRule disabled (Enable-NetFirewallRule undoes it)"
}

function Invoke-StepVerify {
    $port = [int](Get-SshdSetting "Port" "22")
    $banner = ""
    $client = New-Object Net.Sockets.TcpClient
    try {
        if ($client.ConnectAsync($TsIp, $port).Wait(5000)) {
            $client.GetStream().ReadTimeout = 5000
            $buf = New-Object byte[] 7
            $n = $client.GetStream().Read($buf, 0, 7)
            $banner = [Text.Encoding]::ASCII.GetString($buf, 0, $n)
        }
    } catch {
        $banner = ""
    } finally {
        $client.Close()
    }
    if ($banner -notlike "SSH-*") {
        Write-Warn "verify: no SSH banner on ${TsIp}:$port"
        return
    }
    Write-Info "verify: sshd answers on ${TsIp}:$port"
    if (Test-PasswordLoginOn) { Write-Warn "verify: sshd still allows password login" }
    Write-Hint "This box reaching itself skips the firewall - test from another device"
    Write-Connect
}


# Run

if ($Help) { Get-Help $PSCommandPath -Detailed; exit 0 }
if ($ListSteps) { Show-Steps; exit 0 }

$Only = @($Only | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$Skip = @($Skip | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Script "Not elevated - run from PowerShell opened with 'Run as administrator'"
}
try { Get-UserSid | Out-Null } catch { Stop-Script "No such user: $User" }
if ($GitHubUser -and -not $KeyId) { Stop-Script "-GitHubUser needs -KeyId to pick a key" }
if ($PublicKey -and $GitHubUser) { Stop-Script "Use -PublicKey or -GitHubUser, not both" }
if ($TailnetOnly -and $KeepPublic) {
    Stop-Script "Use -TailnetOnly or -KeepPublic, not both"
}
if ($PublicKey) { $KeyLine = Resolve-PublicKey }
# Windows has no Tailscale SSH, so without a key nobody could log in
if (-not $Check -and -not $PublicKey -and -not $GitHubUser -and (Test-AuthDue) -and
    -not (Test-HasKey (Get-KeyFile))) {
    Write-Err "A key is required: Windows has no Tailscale SSH, so only keys can log in."
    Write-Hint ("Pass -PublicKey <.pub file or key line>, " +
        "or -GitHubUser <user> -KeyId <chars>.")
    exit 1
}

if ($Check) {
    if (-not (Find-Tailnet)) {
        Write-Info "tailscale: not installed or not joined - would install and join"
        Write-Info "Changes needed - re-run without -Check"
        exit 0
    }
    Invoke-StepCheck
    if ($Changes) {
        Write-Info "Changes needed - re-run without -Check"
        exit 0
    }
    Write-Info "No change needed - SSH is already reachable over the tailnet"
    Write-Connect
    exit 0
}

if (Test-ShouldRun "install") { Invoke-StepInstall }
if (Test-ShouldRun "join") { Invoke-StepJoin }
if (-not (Find-Tailnet)) {
    Stop-Script "Not joined to a tailnet - run without skipping install/join"
}
Invoke-StepCheck

if (Test-ShouldRun "sshd") { Invoke-StepSshd }
if (Test-ShouldRun "firewall") { Invoke-StepFirewall }
if (($PublicKey -or $GitHubUser) -and (Test-ShouldRun "keys")) { Invoke-StepKeys }
if (Test-ShouldRun "auth") { Invoke-StepAuth }
if (Test-ShouldRun "verify") { Invoke-StepVerify }

Write-Info "Done"
