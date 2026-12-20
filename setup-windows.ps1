# Windows 10/11: run on the client PC, never on the VPS.
# Review before execution. No passwords/private keys are uploaded or committed.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Server,
    [ValidateRange(1,65535)][int]$SshPort = 22,
    [string]$KeyPath = (Join-Path $env:USERPROFILE '.ssh\vps_ed25519'),
    [string[]]$AdditionalPublicKeyFiles = @(),
    [switch]$KeepPasswordAuth,
    [switch]$UpgradeSystem,
    [ValidatePattern('^(latest|[0-9]+\.[0-9]+\.[0-9]+)$')][string]$Version = '1.14.10',
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$')][string]$NodeName,
    [switch]$NoBbr,
    [switch]$TemporaryBbr,
    [switch]$RebootIfRequired
)

$ErrorActionPreference = 'Stop'
if ($NoBbr -and $TemporaryBbr) { throw 'Choose at most one BBR option.' }
$ip = $null
if (-not [System.Net.IPAddress]::TryParse($Server, [ref]$ip)) {
    throw 'Provide the actual public IPv4 or IPv6 address of your VPS.'
}
$Server = $ip.ToString()
if ($Server.Contains('%')) { throw 'Do not use an IPv6 zone identifier.' }

$null = Get-Command ssh, ssh-keygen, scp -ErrorAction Stop
$parent = Split-Path -Parent $KeyPath
if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
$pubPath = "$KeyPath.pub"
if ((Test-Path -LiteralPath $pubPath) -and -not (Test-Path -LiteralPath $KeyPath)) {
    throw 'Public key exists but the matching private key is missing. Choose a different -KeyPath; do not overwrite.'
}
if (-not (Test-Path -LiteralPath $KeyPath)) {
    Write-Host 'Creating a local ED25519 key; set a strong passphrase and keep it in your password manager.'
    & ssh-keygen -t ed25519 -f $KeyPath -C "$($env:COMPUTERNAME)-vps"
    if ($LASTEXITCODE -ne 0) { throw 'Key generation failed.' }
}
if (-not (Test-Path -LiteralPath $pubPath)) {
    $public = & ssh-keygen -y -f $KeyPath
    if ($LASTEXITCODE -ne 0 -or -not $public) { throw 'Could not derive public key.' }
    [System.IO.File]::WriteAllText($pubPath, ($public -join "`n") + " $($env:COMPUTERNAME)-vps`n", [System.Text.Encoding]::ASCII)
}

# Convenience only: if Windows service start is unavailable, key login still works with passphrase.
$agentReady = $false
try {
    $svc = Get-Service -Name ssh-agent -ErrorAction Stop
    if ($svc.Status -ne 'Running') {
        Set-Service -Name ssh-agent -StartupType Automatic
        try { Start-Service -Name ssh-agent }
        catch { & sc.exe start ssh-agent; if ((Get-Service ssh-agent).Status -ne 'Running') { throw 'Agent failed to start.' } }
    }
    # Avoid asking for a passphrase again if the exact key is already loaded.
    $fp = & ssh-keygen -lf $pubPath
    if ($LASTEXITCODE -ne 0) { throw 'Cannot read key fingerprint.' }
    $fingerprint = ($fp -split '\s+')[1]
    $loaded = ''
    try { $loaded = (& ssh-add -l 2>$null | Out-String) } catch { $loaded = '' }
    if ($loaded -notlike "*$fingerprint*") {
        & ssh-add $KeyPath
        if ($LASTEXITCODE -ne 0) { throw 'ssh-add failed.' }
    }
    $agentReady = $true
} catch {
    Write-Warning 'SSH Agent is unavailable or the key was not added. You may be prompted for the key passphrase. If desired, start ssh-agent from an Administrator PowerShell.'
}

# Only public keys from explicit files are transmitted. Do not read or transmit private keys.
$publicLines = @()
foreach ($path in (@($pubPath) + $AdditionalPublicKeyFiles)) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing public key file: $path" }
    & ssh-keygen -lf $path
    if ($LASTEXITCODE -ne 0) { throw "Invalid public key file: $path" }
    foreach ($line in (Get-Content -LiteralPath $path)) {
        $line = $line.Trim()
        if (-not $line) { continue }
        if ($line -notmatch '^(ssh-ed25519|ssh-rsa|ecdsa-sha2-[\w-]+|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-[\w-]+@openssh\.com)\s+[A-Za-z0-9+/=]+(?:\s+.*)?$') {
            throw "Invalid OpenSSH public key in $path. Never provide a private key file."
        }
        $publicLines += $line
    }
}
if (-not $publicLines.Count) { throw 'No public keys to enroll.' }

$target = "root@$Server"
$common = @('-p', "$SshPort", '-i', $KeyPath, '-o', 'IdentitiesOnly=yes',
            '-o', 'StrictHostKeyChecking=ask', '-o', 'ConnectTimeout=15')
$keyOnly = $common + @('-o','PasswordAuthentication=no','-o','KbdInteractiveAuthentication=no')

# Windows PowerShell 5.1 native argument parsing can strip embedded quotes.
# Base64-encode the PUBLIC-key enrollment command and installer command only for reliable shell quoting.
function ConvertTo-RemoteCommand([string]$Script) {
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($Script.Replace("`r", '')))
    return "printf %s $encoded | base64 -d | bash"
}
Write-Host 'Enrolling public key(s). On the FIRST connection verify the host fingerprint from the provider console before accepting; enter the VPS root password if requested.'
$publicEncoded = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($publicLines -join "`n") + "`n"))
$enroll = 'set -e; umask 077; mkdir -p /root/.ssh; chmod 700 /root/.ssh; touch /root/.ssh/authorized_keys; chmod 600 /root/.ssh/authorized_keys; printf %s ' + $publicEncoded + ' | base64 -d | while IFS= read -r line || [ -n "$line" ]; do [ -n "$line" ] || continue; grep -Fqx -- "$line" /root/.ssh/authorized_keys || printf "%s\n" "$line" >> /root/.ssh/authorized_keys; done'
$enrollCommand = ConvertTo-RemoteCommand $enroll
& ssh @common $target $enrollCommand
if ($LASTEXITCODE -ne 0) { throw 'Public key enrollment failed. No password-authentication settings have been changed.' }

Write-Host 'Verifying a NEW connection using only the key.'
& ssh @keyOnly $target 'echo KEY_LOGIN_OK'
if ($LASTEXITCODE -ne 0) { throw 'Key verification failed. Password authentication remains unchanged.' }

# Fetch and execute the server installer via the verified key-only connection.
# Check the repository and script before invoking this Windows bootstrap.
$installUrl = 'https://raw.githubusercontent.com/tienhsiangkao/singbox-install/main/install.sh'
$flags = "--address '$Server'"
if (-not $KeepPasswordAuth) { $flags += ' --lockdown-ssh' }
if ($UpgradeSystem) { $flags += ' --upgrade-system' }
$flags += " --version '$Version'"
if ($NodeName) { $flags += " --node-name '$NodeName'" }
if ($NoBbr) { $flags += ' --no-bbr' }
if ($TemporaryBbr) { $flags += ' --temporary-bbr' }
$remote = 'set -e; command -v curl >/dev/null || { apt-get update && apt-get install -y curl ca-certificates; }; f=$(mktemp /tmp/singbox-install.XXXXXX); trap ''rm -f "$f"'' EXIT; curl -fsSL --proto "=https" --connect-timeout 15 -o "$f" ' + $installUrl + '; grep -Fx "# SINGBOX_INSTALLER_SCHEMA=2" "$f" >/dev/null; bash -n "$f"; bash "$f" ' + $flags
$remoteCommand = ConvertTo-RemoteCommand $remote
& ssh @keyOnly $target $remoteCommand
if ($LASTEXITCODE -ne 0) { throw 'Installer reported an error. Keep the provider console available and inspect the server; do not disable any other access.' }

Write-Host 'Rechecking SSH key access after hardening.'
& ssh @keyOnly $target 'echo KEY_LOGIN_OK; systemctl is-active sing-box'
if ($LASTEXITCODE -ne 0) { throw 'Post-install check failed; use your verified session or provider console.' }

# Store the generated private client profile inside the Windows user profile, not the public repository.
$profileDir = Join-Path $env:LOCALAPPDATA 'singbox-install\profiles'
New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
$stem = "singbox-" + ($Server -replace ':','_')
if ($NodeName) { $stem = "$NodeName-$stem" }
$profile = Join-Path $profileDir ($stem + '.yaml')
$native = Join-Path $profileDir ($stem + '.json')
$scpCommon = @('-P', "$SshPort", '-i', $KeyPath, '-o','IdentitiesOnly=yes',
               '-o','PasswordAuthentication=no','-o','KbdInteractiveAuthentication=no','-o','StrictHostKeyChecking=yes')
$scpHost = $Server
if ($Server.Contains(':')) { $scpHost = "[$Server]" }
$remoteProfile = "root@${scpHost}:/etc/sing-box/clash-profile.yaml"
& scp @scpCommon $remoteProfile $profile
if ($LASTEXITCODE -ne 0) {
    throw 'Unable to download profile. If the existing HY2 certificate is legacy, deliberately renew it first with --renew-cert. A fresh VPS should have a profile.'
}
$remoteNative = "root@${scpHost}:/etc/sing-box/sing-box-client.json"
& scp @scpCommon $remoteNative $native
if ($LASTEXITCODE -ne 0) { throw 'Unable to download native sing-box profile.' }
Write-Host "PRIVATE Clash/Mihomo profile: $profile"
Write-Host "PRIVATE sing-box 1.14.x profile: $native"
Write-Host 'VLESS is the initial selection; HY2 is selectable manually. Review generic TUN routing, close other TUN clients before starting, and do not share the profiles.'

& ssh @keyOnly $target 'test -f /var/run/reboot-required'
$needsReboot = ($LASTEXITCODE -eq 0)
if ($needsReboot -and $RebootIfRequired) {
    if (-not $agentReady) {
        Write-Warning 'Automatic reboot skipped: SSH Agent unavailable. Reboot manually during a maintenance window.'
    } else {
        $batch = $keyOnly + @('-o','BatchMode=yes')
        $oldBoot = (& ssh @batch $target 'cat /proc/sys/kernel/random/boot_id' | Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or -not $oldBoot) { throw 'Cannot confirm noninteractive key access; refusing automatic reboot.' }
        Write-Host 'Rebooting as explicitly requested; waiting for key access and sing-box.'
        # The connection can close with exit 255 while the machine reboots.
        try { & ssh @batch $target 'systemctl reboot' } catch { Write-Warning 'SSH connection closed during reboot.' }
        $deadline = (Get-Date).AddMinutes(4)
        $ready = $false
        Start-Sleep -Seconds 10
        while ((Get-Date) -lt $deadline) {
            $state = ''; $ok = $false
            try {
                $state = (& ssh @batch $target 'cat /proc/sys/kernel/random/boot_id; systemctl is-active sing-box' 2>$null | Out-String).Trim()
                $ok = ($LASTEXITCODE -eq 0)
            } catch { $ok = $false }
            if ($ok -and $state -match '(?m)^active\s*$' -and $state -notlike "*$oldBoot*") { $ready = $true; break }
            Start-Sleep -Seconds 5
        }
        if (-not $ready) { throw 'Reboot recovery not confirmed; check the cloud provider console.' }
        Write-Host 'New boot and active sing-box verified.'
    }
} elseif ($needsReboot) {
    Write-Warning 'System reboot required. Reboot at a safe time, or rerun with -RebootIfRequired.'
}
Write-Host 'Setup complete. Never commit the private keys, server passwords, or generated YAML/JSON.'
