# singbox-install — secure VPS bootstrap

Ubuntu / Debian (systemd) installer for VLESS + Reality and Hysteria2, plus an
optional Windows client bootstrap. Intended for your **own VPS** and legitimate
network use. A tunnel protects transport; it does not guarantee anonymity,
hide its destination IP, or change the services for which you are eligible.

## Windows: one-pass setup of a fresh VPS (recommended)

1. Create the VPS, retain access to its provider console, and note its real IP.
2. In PowerShell, download and review the bootstrap:

```powershell
$setup = Join-Path $env:TEMP 'singbox-setup-windows.ps1'
Invoke-WebRequest -UseBasicParsing -Uri 'https://raw.githubusercontent.com/tienhsiangkao/singbox-install/main/setup-windows.ps1' -OutFile $setup
Get-Content $setup
```

3. After reviewing the script, run it with the actual VPS address:

```powershell
Unblock-File $setup
& $setup -Server YOUR_VPS_IP -NodeName MY-NEW-VPS
```

If local PowerShell execution policy prevents execution, use a process-scoped
policy only after reviewing the downloaded script. Do not disable your
machine-wide policy. Run PowerShell as administrator if you want the
Windows OpenSSH Agent service enabled automatically.

The bootstrap:

- Reuses your local `~/.ssh/vps_ed25519` key or generates it on this PC.
  Enter and retain a unique passphrase; SSH Agent is optional convenience.
- On first contact, asks you to verify the VPS host key fingerprint against
  the provider console, then enrolls public keys using the original root
  password (if required). **It never uploads a private SSH key.**
- Opens a new, key-only SSH session and proves that it works before requesting
  SSH hardening. The server independently checks the successful public-key
  login in the SSH journal before disabling password authentication.
- Installs the proxy, upgrades packages on fresh systems, enables automatic
  security updates without unattended reboots, creates firewall rules, and
  verifies that sing-box and both listeners are running. Fresh setups use
  sing-box 1.14.10 unless an explicit stable version is requested.
- Enables TCP BBR by default on fresh servers if supported by their kernel,
  and writes boot-time configuration. Existing congestion-control settings
  are left alone on repeat installs. See the BBR section below.
- Tests both protocols separately with temporary loopback-only proxy
  clients and a real HTTPS request (HTTP 204). A listening port alone is
  not considered a successful setup.
- Creates a correctly formed self-signed HY2 leaf certificate with a SHA-256
  pin and two ready-to-import profiles with encrypted DNS:
  Mihomo/Clash YAML (certificate SHA-256 pin) and native sing-box 1.14.x JSON
  (public-key SHA-256 pin). Both initially select VLESS; HY2 is available
  manually.
- Downloads both **private** profiles to
  `%LOCALAPPDATA%\singbox-install\profiles`. Import the applicable file into Clash Verge Rev or a compatible sing-box client.
  The generic profile enables TUN and routes non-local traffic through the
  selected node; review its rules before enabling. No service-specific
  routing or location-change claims are included. Close other TUN clients
  before enabling this generic profile; do not use it as a replacement for
  your existing application-specific rules without reviewing them.

First-contact host confirmation and a password/passphrase prompt may still
be necessary. The script intentionally does not guess or store these secrets.

### Naming nodes, selecting the version and controlling BBR

Use a distinct node prefix, for example `-NodeName MY-NEW-VPS`. The
generated tags end in `-VLESS` and `-HY2`; without a name the address is
used as the prefix. Labels do not change server credentials. Node selection
is initially VLESS in both profiles and can be changed manually.

```powershell
& $setup -Server YOUR_VPS_IP -NodeName MY-NEW-VPS -Version 1.14.10
# Optional on a fresh VPS: use -NoBbr to leave congestion control unchanged;
# or -TemporaryBbr for BBR until the next reboot.
```

BBR is enabled before starting the fresh proxy service. For a supported
kernel, the installer validates the runtime setting and writes
`/etc/sysctl.d/99-singbox-bbr.conf` plus
`/etc/modules-load.d/singbox-bbr.conf` (without replacing pre-existing
files of those names). Existing sysctl overrides may still take precedence
after reboot. If BBR is unavailable, the installer reports the fallback
instead of pretending that it worked. The queue discipline and other TCP
parameters are not changed. Check after reboot with
`sysctl net.ipv4.tcp_congestion_control`. BBR can improve TCP throughput on
some paths, not guarantee bandwidth or repair upstream packet loss.

### Two computers, without syncing private keys

Generate one independent key per computer. You can enroll the second
computer's existing public `.pub` file during the first deployment:

```powershell
& $setup -Server YOUR_VPS_IP -AdditionalPublicKeyFiles 'C:\path\second-computer.pub'
```

Additional public keys are installed but only the current computer's login
can be tested by the bootstrap. Verify the other computer separately; always
retain the provider console as recovery access. Never store private keys or
passwords in this repository.

You can also keep password authentication temporarily while you configure
other devices:

```powershell
& $setup -Server YOUR_VPS_IP -KeepPasswordAuth
```

Later, from an existing root **key-authenticated** SSH session, run the
server command below with `--ssh-only --lockdown-ssh`. To add another
computer after lockdown, use an authorized computer or the provider console
to add its public key to `/root/.ssh/authorized_keys`; there is no need to
re-enable passwords.

### Optional reboot

The default reports when a reboot is required, but never reboots unattended.
For a new VPS when you have verified cloud console access, explicitly opt in:

```powershell
& $setup -Server YOUR_VPS_IP -RebootIfRequired
```

If a reboot is needed, the bootstrap first downloads the profile and verifies
noninteractive key access, then checks for a new boot ID and an active proxy.
It skips automated reboot if the local SSH Agent is unavailable.

## Server-only installation

Run as root on the VPS (Ubuntu 20.04+ or Debian 11+, with systemd; IPv4 preferred):

```bash
curl -fsSL https://raw.githubusercontent.com/tienhsiangkao/singbox-install/main/install.sh -o install.sh
less install.sh
bash install.sh
```

The original one-line Bash invocation still works:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/tienhsiangkao/singbox-install/main/install.sh)
```

The installer accepts `--address YOUR_VPS_IP` to avoid automatic public IP
discovery. Use `--node-name MY-NEW-VPS` for readable labels, `--version
1.14.10` for a pinned release (default), or `--version latest` to opt into
the latest stable release. On fresh installs BBR is enabled with boot
persistence by default; pass `--no-bbr` or `--temporary-bbr` to change
that policy. Re-runs do not modify congestion control. Use `--ssh-public-key /path/to/client.pub` to enroll a pre-existing
**public** key (repeat the option for more PCs). It never creates a client
private SSH key on the server or silently closes password access.

After verifying a **new key-only root login** from your own computer and
checking that the provider console is available, you may run:

```bash
bash install.sh --ssh-only --lockdown-ssh
```

This verifies the current key-authenticated session in the SSH journal,
checks the new drop-in and effective SSH configuration, and reloads SSH. If
validation or reload fails, it restores the previous drop-in. Keep your
current SSH session open and verify a second login before closing it.
An unverified console/password session or unavailable journal causes refusal,
not an automatic password lockout.

Download the private client profile over an authorized SSH/SCP connection
to import it, or use just its two nodes in your existing profile:

```powershell
scp -i "$env:USERPROFILE\.ssh\vps_ed25519" root@YOUR_VPS_IP:/etc/sing-box/clash-profile.yaml .
scp -i "$env:USERPROFILE\.ssh\vps_ed25519" root@YOUR_VPS_IP:/etc/sing-box/sing-box-client.json .
```

The profile contains credentials. Do not share it, commit it, or use it as
evidence of anonymity. Encrypted DNS protects the queries made through the
configured DNS resolvers; it is not a guarantee against all DNS or endpoint
metadata exposure.

## Existing VPS: safe repeat runs and explicit maintenance

By default a recognized installation retains its config, UUID, Reality
private key, HY2 password, certificate, existing service and binary. It
does not re-generate credentials, automatically reboot, or enable an
existing host's previously disabled firewall. The Windows bootstrap is
primarily for fresh VPS setup (or already-pinned installations). Other
custom layouts are intentionally not overwritten.

Explicit options:

```bash
bash install.sh --upgrade-system      # existing VPS: package upgrades/security timer
bash install.sh --upgrade-binary      # upgrade to pinned stable version; verified release digest
bash install.sh --upgrade-binary --version latest # explicitly select newest stable release
bash install.sh --renew-cert         # replace HY2 cert, keep existing private key/password
```

An existing legacy self-signed CA certificate is left as-is and a warning is
printed. Use `--renew-cert` during a maintenance window to generate a proper
leaf certificate, then import the new pinned profile. Changing that
certificate changes its fingerprint and requires updating **all** pinned
clients. Do not replace the certificate during a live connection or depend
on an untested new profile for your sole administrative connection.

The script backs up the existing config/certificate/binary before explicit
binary/certificate replacement, validates staged changes, and attempts
rollback if activation, listener checks or either real protocol check fails. A backup is not a substitute for a provider
snapshot and console recovery. Keep backups private.

## Security choices

| Feature | Default |
|---|---|
| VLESS + Reality | TCP 8443; credentials generated locally on VPS |
| Hysteria2 | UDP 2102; SHA-256 certificate pin, skip-cert-verify: false |
| HY2 certificate | Non-CA leaf with SAN, key kept private |
| Client DNS | DoH primary, encrypted DoT bootstrap and fallback |
| SSH | Existing public keys retained; password lockdown only after verified key login, with config checks |
| Firewall | SSH and configured proxy ports; default-deny inbound on fresh VPS; retain existing rules |
| System updates | Fresh install upgrades packages; security update timers; reboot requires explicit opt-in |
| Release | Pinned stable 1.14.10; explicit override; SHA-256 asset verification |
| TCP congestion control | Fresh: BBR if available, boot persistence by default; existing unchanged |
| Profile | /etc/sing-box/clash-profile.yaml and /etc/sing-box/sing-box-client.json, mode 0600 |

The pinned (or explicitly selected) stable release asset is downloaded via HTTPS and its SHA-256
digest from GitHub's release API is checked. Missing digests are a fatal
error. This integrity check does not replace reviewing/trusting the upstream
project. BBR does not promise a latency or throughput improvement.

## Diagnostics and maintenance

```bash
sing-box check -c /etc/sing-box/config.json
systemctl status sing-box --no-pager
ss -lntup | grep -E '8443|2102'
journalctl -u sing-box --no-pager -n 40
journalctl -u ssh --since '24 hours ago' --no-pager | grep -Ei 'Failed password|Invalid user' | wc -l
ufw status
```

A large number of rejected SSH authentication log lines does not in itself
prove compromise. Unexpected successful logins require incident response.
Treat a VPS as a trusted administration point; maintain OS and proxy software
updates. If UDP is blocked or unreliable upstream, reinstalling does not
fix that network path.

## Offline smoke tests

On a Linux development machine with Bash, OpenSSL, Python 3 and PyYAML:

```bash
bash tests/smoke.sh
```

Tests use synthetic credentials and a real locally generated certificate to
validate certificate shape, both types of pin, both client profiles, Reality
public-key derivation, fresh-only BBR policy and the SSH session guard.
GitHub Actions also downloads and verifies the pinned upstream binary,
then runs its native config check. These tests do not mutate a real host.
At deployment time the installer checks each protocol with actual server-local
HTTPS traffic through an isolated client. This check requires working server
egress to the chosen HTTPS test endpoint and does not establish client-to-VPS
path quality.
End-to-end provisioning, Windows OpenSSH service behavior, and connectivity
must still be tested on a fresh VPS with console access.

MIT License.
