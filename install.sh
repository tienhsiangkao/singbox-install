#!/usr/bin/env bash
# Secure, repeatable sing-box VPS setup (Ubuntu/Debian, systemd).
# SINGBOX_INSTALLER_SCHEMA=2
set -Eeuo pipefail
umask 077

CONFIG_DIR=/etc/sing-box
CONFIG="$CONFIG_DIR/config.json"
PROFILE="$CONFIG_DIR/clash-profile.yaml"
NATIVE_PROFILE="$CONFIG_DIR/sing-box-client.json"
UNIT=/etc/systemd/system/sing-box.service
BIN=/usr/local/bin/sing-box
TLS_NAME=singbox.internal
LOCKDOWN=0
SSH_ONLY=0
UPGRADE_SYSTEM=0
UPGRADE_BINARY=0
RENEW_CERT=0
ADDRESS=
VERSION=1.14.10
VERSION_EXPLICIT=0
NODE_NAME=
BBR_MODE=persistent
KEY_FILES=()

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '\n=== %s ===\n' "$*"; }
usage() {
  cat <<'HELP'
Usage: bash install.sh [options]
  --address IP              Public IPv4/IPv6 address (otherwise detect).
  --version VERSION         Stable release (default 1.14.10; "latest" is explicit opt-in).
  --node-name NAME          Node prefix, e.g. TEST-TOKYO (letters, digits, _ and -, max 40).
  --no-bbr                  Leave the kernel congestion control unchanged on a fresh VPS.
  --temporary-bbr           Enable BBR for this boot only on a fresh VPS.
                            Existing installs always preserve their congestion control.
  --ssh-public-key FILE     Enroll an existing client PUBLIC key file; repeatable.
  --lockdown-ssh            Disable SSH passwords ONLY in a verified key-authenticated root session.
  --ssh-only                Only enroll/harden SSH; do not change the proxy.
  --upgrade-system          Apply available package upgrades on an existing server.
  --upgrade-binary          Upgrade sing-box on an existing server (verified release digest).
  --renew-cert              Replace an existing HY2 leaf certificate, preserving the private key.
                            Existing pinned clients must import the newly generated profile.
  -h, --help                Show this help.
Fresh setup applies system upgrades and enables security updates. Re-runs preserve credentials
and certificates by default. No automatic reboot. Client keys are never generated on the VPS.
HELP
}
parse_args() {
  while (($#)); do
    case "$1" in
      --address) (($# >= 2)) || die "Missing address"; ADDRESS=$2; shift 2 ;;
      --version) (($# >= 2)) || die "Missing version"; VERSION=$2; VERSION_EXPLICIT=1; shift 2 ;;
      --node-name) (($# >= 2)) || die "Missing node name"; NODE_NAME=$2; shift 2 ;;
      --no-bbr) BBR_MODE=off; shift ;;
      --temporary-bbr) BBR_MODE=temporary; shift ;;
      --ssh-public-key) (($# >= 2)) || die "Missing public key file"; KEY_FILES+=("$2"); shift 2 ;;
      --lockdown-ssh) LOCKDOWN=1; shift ;;
      --ssh-only) SSH_ONLY=1; shift ;;
      --upgrade-system) UPGRADE_SYSTEM=1; shift ;;
      --upgrade-binary) UPGRADE_BINARY=1; shift ;;
      --renew-cert) RENEW_CERT=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unknown argument: $1" ;;
    esac
  done
  [[ $VERSION == latest || $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Use a stable numeric version or latest"
  [[ -z $NODE_NAME || $NODE_NAME =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,39}$ ]] || die "Invalid node name"
}
fetch() { curl --fail --silent --show-error --location --retry 3 --connect-timeout 15 --max-time 300 --proto '=https' "$@"; }

require_key_session() {
  local ip port server_ip server_port
  [[ -n ${SSH_CONNECTION:-} ]] || die "Lockdown requires a verified remote SSH key login, not a console or password session."
  read -r ip port server_ip server_port <<< "$SSH_CONNECTION"
  [[ $port =~ ^[0-9]+$ ]] || die "Invalid SSH session metadata."
  # Read all journal output rather than grep -q, to avoid a pipefail/SIGPIPE false negative.
  if ! journalctl -u ssh.service -u sshd.service --since '24 hours ago' --no-pager -o cat |
    grep -F "Accepted publickey for root from $ip port $port " >/dev/null; then
    die "Cannot prove this root session used a public key. Leave passwords enabled; reconnect using a verified key and try again."
  fi
  [[ -s /root/.ssh/authorized_keys ]] || die "No root authorized_keys file."
  ssh-keygen -lf /root/.ssh/authorized_keys >/dev/null || die "No readable public keys."
}

enroll_keys() {
  (("${#KEY_FILES[@]}" > 0)) || return 0
  local file line keytype keyblob
  install -d -m 700 /root/.ssh
  touch /root/.ssh/authorized_keys
  chmod 600 /root/.ssh/authorized_keys
  for file in "${KEY_FILES[@]}"; do
    [[ -r "$file" ]] || die "Cannot read public key file: $file"
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%$'\r'}
      [[ -n $line ]] || continue
      read -r keytype keyblob _ <<< "$line"
      case "$keytype" in ssh-ed25519|ssh-rsa|ecdsa-sha2-*|sk-ssh-*|sk-ecdsa-*) ;; *) die "Expected an OpenSSH PUBLIC key, not a private key: $file" ;; esac
      printf '%s\n' "$line" > "$WORK/public-key"
      ssh-keygen -lf "$WORK/public-key" >/dev/null || die "Invalid public key: $file"
      if ! awk -v t="$keytype" -v b="$keyblob" '$1 == t && $2 == b {found=1} END {exit !found}' /root/.ssh/authorized_keys; then
        printf '%s\n' "$line" >> /root/.ssh/authorized_keys
      fi
    done < "$file"
  done
}

lockdown_ssh() {
  (( LOCKDOWN )) || return 0
  require_key_session
  local dropin=/etc/ssh/sshd_config.d/00-singbox-key-only.conf
  local ip port server_ip server_port effective
  read -r ip port server_ip server_port <<< "$SSH_CONNECTION"
  mkdir -p /etc/ssh/sshd_config.d
  if [[ -f $dropin ]]; then cp -p "$dropin" "$WORK/old-ssh.conf"; fi
  cat > "$WORK/ssh.conf" <<'CONF'
# Managed by singbox-install. Root may log in by public key only.
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
PermitEmptyPasswords no
CONF
  install -m 644 "$WORK/ssh.conf" "$dropin"
  # Check configuration and effective settings, including any earlier or Match directives.
  if sshd -t && effective=$(sshd -T -C "user=root,host=localhost,addr=$ip,laddr=$server_ip,lport=$server_port") &&
    grep -qx 'passwordauthentication no' <<< "$effective" &&
    grep -qx 'kbdinteractiveauthentication no' <<< "$effective" &&
    grep -qx 'pubkeyauthentication yes' <<< "$effective" &&
    grep -Eq '^permitrootlogin (prohibit-password|without-password)$' <<< "$effective" &&
    grep -Eq '^authenticationmethods (any|publickey)$' <<< "$effective" &&
    { systemctl reload ssh.service || systemctl reload sshd.service; }; then
    note "SSH password authentication disabled; current key session remains open"
  else
    if [[ -f "$WORK/old-ssh.conf" ]]; then install -m 644 "$WORK/old-ssh.conf" "$dropin"; else rm -f "$dropin"; fi
    sshd -t && { systemctl reload ssh.service || systemctl reload sshd.service; } || true
    die "SSH lockdown failed validation or reload; prior configuration restored. Password auth not intentionally disabled."
  fi
}

packages() {
  local pkg
  local deps=(ca-certificates curl jq openssl ufw python3 python3-yaml openssh-server unattended-upgrades)
  local missing=()
  for pkg in "${deps[@]}"; do
    if ! dpkg-query -s "$pkg" 2>/dev/null | grep -x 'Status: install ok installed' >/dev/null; then missing+=("$pkg"); fi
  done
  if (( FRESH || UPGRADE_SYSTEM || ${#missing[@]} )); then
    note "Updating package index"
    apt-get update
  fi
  if (( FRESH )); then
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${deps[@]}"
  elif (( ${#missing[@]} )); then
    note "Installing missing dependencies only"
    DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}"
  fi
  if (( FRESH || UPGRADE_SYSTEM )); then
    note "Applying package updates (no automatic reboot)"
    DEBIAN_FRONTEND=noninteractive apt-get -y -o Dpkg::Options::=--force-confold upgrade
    cat > /etc/apt/apt.conf.d/99-singbox-security <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
CONF
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
  fi
}

download_binary() {
  local arch tag asset digest url
  case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) die "Unsupported architecture" ;; esac
  note "Downloading and verifying official stable sing-box release"
  local release=https://api.github.com/repos/SagerNet/sing-box/releases
  if [[ $VERSION == latest ]]; then release+=/latest; else release+=/tags/v$VERSION; fi
  fetch -o "$WORK/release.json" "$release"
  jq -e '.draft == false and .prerelease == false' "$WORK/release.json" >/dev/null || die "Not a stable release"
  tag=$(jq -er '.tag_name' "$WORK/release.json")
  [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected release tag: $tag"
  [[ $VERSION == latest || $tag == "v$VERSION" ]] || die "Unexpected release version"
  if (( ! FRESH && ! VERSION_EXPLICIT )); then
    local installed
    installed=$("$BIN" version | awk 'NR==1{print $3}')
    if [[ ! $installed =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || dpkg --compare-versions "$installed" gt "${tag#v}"; then
      die "Existing version $installed may be newer than $tag. Specify --version explicitly to change it."
    fi
  fi
  asset="sing-box-${tag#v}-linux-$arch.tar.gz"
  url=$(jq -er --arg n "$asset" '.assets[] | select(.name==$n) | .browser_download_url' "$WORK/release.json")
  digest=$(jq -er --arg n "$asset" '.assets[] | select(.name==$n) | .digest' "$WORK/release.json")
  [[ $url == "https://github.com/SagerNet/sing-box/releases/download/$tag/$asset" ]] || die "Unexpected asset URL"
  [[ $digest =~ ^sha256:[a-fA-F0-9]{64}$ ]] || die "Official SHA-256 release digest unavailable; refusing unverified installation."
  fetch -o "$WORK/$asset" "$url"
  printf '%s  %s\n' "${digest#sha256:}" "$WORK/$asset" | sha256sum -c -
  # Extract only the expected binary, not arbitrary archive entries.
  tar -xOzf "$WORK/$asset" "sing-box-${tag#v}-linux-$arch/sing-box" > "$WORK/sing-box.new"
  chmod 755 "$WORK/sing-box.new"
  "$WORK/sing-box.new" version
}

# Fresh installation only. Preserve other host TCP parameters and existing
# congestion-control policy on repeated runs; module availability varies by kernel.
configure_fresh_bbr() {
  if (( ! FRESH )) || [[ $BBR_MODE == off ]]; then return 0; fi
  local old available
  old=$(sysctl -n net.ipv4.tcp_congestion_control) || { note "WARNING: cannot read TCP congestion control; BBR skipped"; return 0; }
  available=$(sysctl -n net.ipv4.tcp_available_congestion_control) || available=""
  if ! grep -qw bbr <<< "$available"; then
    modprobe tcp_bbr 2>/dev/null || true
  fi
  if ! sysctl -n net.ipv4.tcp_available_congestion_control | grep -w bbr >/dev/null ||
     ! sysctl -w net.ipv4.tcp_congestion_control=bbr ||
     [[ $(sysctl -n net.ipv4.tcp_congestion_control) != bbr ]]; then
    sysctl -w "net.ipv4.tcp_congestion_control=$old" >/dev/null 2>&1 || true
    note "WARNING: BBR unavailable; retained previous algorithm where possible ($old)"
    return 0
  fi
  if [[ $BBR_MODE == persistent ]]; then
    # Do not clobber any pre-existing administrator-managed file.
    local sysfile=/etc/sysctl.d/99-singbox-bbr.conf modfile=/etc/modules-load.d/singbox-bbr.conf
    printf '# Managed by singbox-install\nnet.ipv4.tcp_congestion_control = bbr\n' > "$WORK/bbr.conf"
    printf '# Managed by singbox-install\ntcp_bbr\n' > "$WORK/bbr-module.conf"
    if [[ -e $sysfile || -e $modfile ]]; then
      note "WARNING: existing BBR settings file found; runtime BBR active, boot policy unchanged"
    elif install -m 644 "$WORK/bbr-module.conf" "$modfile" && install -m 644 "$WORK/bbr.conf" "$sysfile"; then
      note "BBR active; boot persistence configured (other sysctl overrides may take precedence)"
    else
      rm -f "$sysfile" "$modfile"
      note "WARNING: BBR active for this boot only; could not configure persistence"
    fi
  else
    note "BBR active for this boot only"
  fi
}

detect_address() {
  if [[ -z $ADDRESS ]]; then
    ADDRESS=$(curl -4 -fsS --connect-timeout 4 --max-time 10 https://api.ipify.org || true)
    if [[ -z $ADDRESS ]]; then ADDRESS=$(curl -6 -fsS --connect-timeout 4 --max-time 10 https://api64.ipify.org || true); fi
  fi
  ADDRESS=$(python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$ADDRESS") ||
    die "Cannot detect public IP; rerun with --address IP."
}

make_leaf() {
  local key=$1 cert=$2 ip=$3 name=$4
  if [[ ! -s $key ]]; then openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$key"; fi
  chmod 600 "$key"
  openssl req -new -x509 -key "$key" -out "$cert" -sha256 -days 825 \
    -subj "/CN=$name" \
    -addext "basicConstraints=critical,CA:FALSE" \
    -addext "subjectAltName=DNS:$name,IP:$ip" \
    -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
    -addext "extendedKeyUsage=serverAuth"
}
cert_is_leaf() {
  local info
  info=$(openssl x509 -in "$1" -noout -ext basicConstraints,subjectAltName 2>/dev/null) || return 1
  [[ $info == *"CA:FALSE"* && $info == *"DNS:"* ]] && openssl x509 -in "$1" -noout -checkend 86400 >/dev/null
}

new_config() {
  local keypair uuid password private short
  uuid=$(cat /proc/sys/kernel/random/uuid)
  password=$(openssl rand -hex 32)
  keypair=$("$WORK/sing-box.new" generate reality-keypair)
  private=$(awk '/PrivateKey/{print $2}' <<< "$keypair")
  short=$(openssl rand -hex 8)
  [[ $private =~ ^[A-Za-z0-9_-]{43}$ ]] || die "Could not parse generated Reality key"
  make_leaf "$WORK/self.key" "$WORK/self.crt" "$ADDRESS" "$TLS_NAME"
  install -d -m 700 "$CONFIG_DIR"
  install -m 600 "$WORK/self.key" "$CONFIG_DIR/self.key"
  install -m 644 "$WORK/self.crt" "$CONFIG_DIR/self.crt"
  # Generated values (UUID, hex, base64url) are safe JSON string scalars; no secrets are logged.
  cat > "$WORK/config.json" <<CONF
{
  "log": {"level":"info","timestamp":true},
  "inbounds": [
    {"type":"vless","tag":"vless-reality","listen":"::","listen_port":8443,
     "users":[{"uuid":"$uuid","flow":"xtls-rprx-vision"}],
     "tls":{"enabled":true,"server_name":"www.microsoft.com","reality":{
       "enabled":true,"handshake":{"server":"www.microsoft.com","server_port":443},
       "private_key":"$private","short_id":["$short"]}}},
    {"type":"hysteria2","tag":"hy2","listen":"::","listen_port":2102,
     "users":[{"password":"$password"}],
     "tls":{"enabled":true,"alpn":["h3"],"certificate_path":"$CONFIG_DIR/self.crt","key_path":"$CONFIG_DIR/self.key"}}
  ],
  "outbounds":[{"type":"direct"}]
}
CONF
  "$WORK/sing-box.new" check -c "$WORK/config.json"
  install -m 600 "$WORK/config.json" "$CONFIG"
  install -m 755 "$WORK/sing-box.new" "$BIN"
  cat > "$WORK/sing-box.service" <<'UNITFILE'
[Unit]
Description=sing-box
After=network-online.target
Wants=network-online.target
[Service]
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
[Install]
WantedBy=multi-user.target
UNITFILE
  install -m 644 "$WORK/sing-box.service" "$UNIT"
  systemctl daemon-reload
  CHANGED=1
}

firewall() {
  local p ssh_config ssh_ports
  # Preserve existing firewall policy/rules, and permit every configured SSH port before enabling UFW.
  sshd -t || die "SSHD configuration invalid; refusing to change firewall."
  ssh_config=$(sshd -T)
  ssh_ports=$(awk '$1=="port"{print $2}' <<< "$ssh_config")
  [[ -n "$ssh_ports" ]] || die "No configured SSH port found; refusing firewall changes."
  while read -r p; do
    [[ $p =~ ^[0-9]+$ ]] || die "Invalid SSH port"
    ufw allow "$p/tcp"
  done <<< "$ssh_ports"
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    p=${SSH_CONNECTION##* }
    [[ $p =~ ^[0-9]+$ ]] && ufw allow "$p/tcp"
  fi
  while read -r p; do ufw allow "$p/tcp"; done < <(jq -er '.inbounds[] | select(.type=="vless") | .listen_port' "$CONFIG")
  while read -r p; do ufw allow "$p/udp"; done < <(jq -er '.inbounds[] | select(.type=="hysteria2") | .listen_port' "$CONFIG")
  # An existing host may run unrelated services; never enable its previously disabled firewall without review.
  if (( FRESH )); then ufw default deny incoming; ufw default allow outgoing; ufw --force enable; fi
  ufw status
}

write_profile() {
  # Use the actual configuration and derive the Reality public key without exposing its private key.
  python3 - "$1" "$2" "$3" "$4" "${5:-}" "${6:-$NODE_NAME}" <<'PYTHON' || return 1
import base64, hashlib, json, pathlib, re, subprocess, sys
import yaml
cfg, address, cert, out, native, prefix = sys.argv[1:]
prefix = prefix or address.replace(":", "-").replace(".", "-")
vname, hname = prefix + "-VLESS", prefix + "-HY2"
data = json.loads(pathlib.Path(cfg).read_text())
v = next(x for x in data["inbounds"] if x["type"] == "vless")
h = next(x for x in data["inbounds"] if x["type"] == "hysteria2")
r = v["tls"]["reality"]
raw = base64.urlsafe_b64decode(r["private_key"] + "==")
assert len(raw) == 32, "Invalid Reality private key"
pkcs8 = bytes.fromhex("302e020100300506032b656e04220420") + raw
spki = subprocess.run(["openssl","pkey","-inform","DER","-pubout","-outform","DER"],
                      input=pkcs8,check=True,capture_output=True).stdout
assert len(spki) == 44 and spki.startswith(bytes.fromhex("302a300506032b656e032100")), "Unexpected X25519 public key"
public = base64.urlsafe_b64encode(spki[-32:]).decode().rstrip("=")
fp = subprocess.check_output(["openssl","x509","-in",cert,"-noout","-fingerprint","-sha256"],text=True)
pin = fp.split("=",1)[1].replace(":","").strip().lower()
assert re.fullmatch("[0-9a-f]{64}",pin)
info = subprocess.check_output(["openssl","x509","-in",cert,"-noout","-ext","subjectAltName"],text=True)
sni = re.search(r"DNS:([^,\s]+)",info).group(1)
profile = {
 "mixed-port":7897,"allow-lan":False,"mode":"rule","log-level":"info","ipv6":":" in address,
 "find-process-mode":"strict","profile":{"store-selected":True},
 "tun":{"enable":True,"stack":"system","auto-route":True,"auto-detect-interface":True,
        "strict-route":False,"mtu":1280,"dns-hijack":["any:53"]},
 "dns":{"enable":True,"ipv6":":" in address,"enhanced-mode":"fake-ip","fake-ip-range":"198.18.0.1/16",
        "fake-ip-filter":["*.lan","localhost","*.local"],
        "default-nameserver":["tls://223.5.5.5","tls://223.6.6.6"],
        "nameserver":["https://dns.alidns.com/dns-query","https://doh.pub/dns-query"],
        "fallback":["tls://1.1.1.1","tls://8.8.4.4"],
        "fallback-filter":{"geoip":True,"geoip-code":"CN"}},
 "proxies":[
    {"name":hname,"type":"hysteria2","server":address,"port":h["listen_port"],
     "password":h["users"][0]["password"],"sni":sni,"skip-cert-verify":False,"fingerprint":pin,"alpn":["h3"]},
    {"name":vname,"type":"vless","server":address,"port":v["listen_port"],
     "uuid":v["users"][0]["uuid"],"flow":v["users"][0]["flow"],"network":"tcp","udp":True,
     "packet-encoding":"xudp","tls":True,"servername":v["tls"]["server_name"],
     "client-fingerprint":"chrome","reality-opts":{"public-key":public,"short-id":r["short_id"][0]}}
 ],
 "proxy-groups":[{"name":"Proxy","type":"select","proxies":[vname,hname]}],
 "rules":["IP-CIDR,127.0.0.0/8,DIRECT,no-resolve","IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
          "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve","IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
          "IP-CIDR6,::1/128,DIRECT,no-resolve","IP-CIDR6,fc00::/7,DIRECT,no-resolve",
          "MATCH,Proxy"]
}
profile["proxies"].reverse()
pathlib.Path(out).write_text("# PRIVATE: contains proxy credentials. Do not publish.\n"
 "# Generic profile; review before enabling TUN. No service-specific routing.\n"
 +yaml.safe_dump(profile,sort_keys=False),encoding="utf8")
if native:
    pem = subprocess.check_output(["openssl","x509","-in",cert,"-pubkey","-noout"])
    public_der = subprocess.run(["openssl","pkey","-pubin","-outform","DER"],input=pem,check=True,capture_output=True).stdout
    spki_pin = base64.b64encode(hashlib.sha256(public_der).digest()).decode()
    vless = {"type":"vless","tag":vname,"server":address,"server_port":v["listen_port"],
             "uuid":v["users"][0]["uuid"],"flow":v["users"][0]["flow"],"packet_encoding":"xudp",
             "tls":{"enabled":True,"server_name":v["tls"]["server_name"],"utls":{"enabled":True,"fingerprint":"chrome"},
                    "reality":{"enabled":True,"public_key":public,"short_id":r["short_id"][0]}}}
    hy2 = {"type":"hysteria2","tag":hname,"server":address,"server_port":h["listen_port"],
           "password":h["users"][0]["password"],
           "tls":{"enabled":True,"server_name":sni,"insecure":False,"alpn":["h3"],"certificate_public_key_sha256":[spki_pin]}}
    client = {
      "log":{"level":"info","timestamp":True},
      "dns":{"servers":[{"type":"local","tag":"local-dns"},
                       {"type":"tls","tag":"encrypted-dns","server":"1.1.1.1","server_port":853,
                        "tls":{"enabled":True,"server_name":"cloudflare-dns.com"},"detour":"Proxy"}],
             "rules":[{"domain_suffix":["lan","local","localhost"],"action":"route","server":"local-dns"}],
             "final":"encrypted-dns","strategy":"ipv4_only","reverse_mapping":True},
      "inbounds":[{"type":"tun","tag":"tun-in","address":["172.19.0.1/30","fdfe:dcba:9876::1/126"],
                   "mtu":1280,"auto_route":True,"strict_route":False,"stack":"system"}],
      "outbounds":[{"type":"selector","tag":"Proxy","outbounds":[vname,hname],"default":vname,
                    "interrupt_exist_connections":False},vless,hy2,{"type":"direct","tag":"DIRECT"}],
      "route":{"auto_detect_interface":True,"default_domain_resolver":"local-dns",
               "rules":[{"action":"sniff"},{"protocol":"dns","action":"hijack-dns"},
                        {"ip_is_private":True,"action":"route","outbound":"DIRECT"}],"final":"Proxy"}
    }
    pathlib.Path(native).write_text(json.dumps(client,indent=2)+"\n",encoding="utf8")
PYTHON
  chmod 600 "$4" || return 1
  if [[ -n ${5:-} ]]; then chmod 600 "$5" || return 1; fi
}

# Both tests are local to this VPS; they prove protocol/authentication and
# server HTTPS egress, not connectivity or throughput from a remote client.
check_listeners() {
  local vp hp
  systemctl is-active --quiet sing-box || return 1
  vp=$(jq -er '.inbounds[] | select(.type=="vless") | .listen_port' "$CONFIG") || return 1
  hp=$(jq -er '.inbounds[] | select(.type=="hysteria2") | .listen_port' "$CONFIG") || return 1
  ss -H -ltnp "sport = :$vp" | grep -F 'sing-box' >/dev/null || return 1
  ss -H -lunp "sport = :$hp" | grep -F 'sing-box' >/dev/null || return 1
}
test_protocol() (
  local client=$1 kind=$2 port pid="" code ready=0
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])') || return 1
  trap 'if [[ -n $pid ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi' EXIT
  # Copy one actual outbound, using a loopback address and its original TLS name.
  jq -e --arg kind "$kind" --argjson port "$port" '
    .outbounds | map(select(.type==$kind)) | .[0] | .server="127.0.0.1" |
    . as $node | {log:{level:"error"},inbounds:[{type:"mixed",listen:"127.0.0.1",listen_port:$port}],
                 outbounds:[$node],route:{final:$node.tag}}
  ' "$client" > "$WORK/test-$kind.json" || return 1
  "$BIN" check -c "$WORK/test-$kind.json" > "$WORK/test-$kind.log" 2>&1 || return 1
  "$BIN" run -c "$WORK/test-$kind.json" >> "$WORK/test-$kind.log" 2>&1 & pid=$!
  for _ in {1..50}; do
    kill -0 "$pid" 2>/dev/null || return 1
    if ss -H -ltnp "sport = :$port" | grep -F "pid=$pid," >/dev/null; then ready=1; break; fi
    sleep 0.1
  done
  (( ready )) || return 1
  code=$(curl --silent --show-error --connect-timeout 6 --max-time 20 --noproxy "" \
      --proxy "http://127.0.0.1:$port" --output /dev/null --write-out '%{http_code}' \
      https://www.gstatic.com/generate_204) || return 1
  [[ $code == 204 ]] || return 1
  note "PASS: $kind loopback proxy, authentication and HTTPS egress (HTTP 204)"
)
verify_protocols() {
  check_listeners || { note "Listener or service check failed"; return 1; }
  cert_is_leaf "$CERT" || { note "Cannot test with legacy/non-leaf or expiring HY2 certificate; use --renew-cert explicitly"; return 1; }
  write_profile "$CONFIG" "$ADDRESS" "$CERT" "$WORK/clash-profile.yaml" "$WORK/sing-box-client.json" || return 1
  # Native profile uses the 1.14 schema; do not check TUN on the actual server
  # (only parse/validate, never start a TUN there).
  "$BIN" check -c "$WORK/sing-box-client.json" || return 1
  test_protocol "$WORK/sing-box-client.json" vless || { note "FAIL: VLESS protocol/HTTPS test"; return 1; }
  test_protocol "$WORK/sing-box-client.json" hysteria2 || { note "FAIL: HY2 protocol/HTTPS test"; return 1; }
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || die "Run as root"
  [[ -d /run/systemd/system ]] || die "A systemd-based Ubuntu/Debian VPS is required"
  # Never allow concurrent runs to overwrite security settings.
  exec 9>/run/lock/singbox-install.lock
  flock -n 9 || die "Another installer is running"
  WORK=$(mktemp -d /tmp/singbox-install.XXXXXX)
  trap 'rm -rf -- "$WORK"' EXIT
  FRESH=0; CHANGED=0
  # Check the authenticated session prior to making any changes.
  if (( LOCKDOWN )); then require_key_session; fi
  enroll_keys
  if (( SSH_ONLY )); then lockdown_ssh; exit 0; fi
  if [[ ! -s $CONFIG ]]; then
    [[ ! -e $CONFIG && ! -e $UNIT && ! -e $BIN ]] || die "Partial existing installation detected. Back up and reconcile it instead of overwriting."
    FRESH=1
  fi
  packages
  detect_address
  if (( FRESH )); then
    download_binary
    new_config
    configure_fresh_bbr
  else
    note "Existing installation detected; preserving credentials and configuration"
    [[ -x $BIN && -f $UNIT ]] || die "Incomplete existing installation; recover the backed-up service/binary first"
    "$BIN" check -c "$CONFIG"
  fi
  CERT=$(jq -er '.inbounds[] | select(.type=="hysteria2") | .tls.certificate_path' "$CONFIG")
  KEY=$(jq -er '.inbounds[] | select(.type=="hysteria2") | .tls.key_path' "$CONFIG")
  [[ -f $CERT && -s $KEY ]] || die "Missing HY2 certificate or key"
  [[ $(realpath "$CERT") == "$CONFIG_DIR/"* && $(realpath "$KEY") == "$CONFIG_DIR/"* ]] ||
    die "Refusing to modify a custom certificate layout outside $CONFIG_DIR."
  chmod 700 "$CONFIG_DIR"; chmod 600 "$CONFIG" "$KEY"
  VERIFIED=0
  # Existing deployments are never changed unless the corresponding explicit option is supplied.
  if (( ! FRESH && (UPGRADE_BINARY || RENEW_CERT) )); then
    # Stage and validate all changes before replacing any active file.
    if (( UPGRADE_BINARY )); then download_binary; "$WORK/sing-box.new" check -c "$CONFIG"; fi
    if (( RENEW_CERT )); then
      [[ -s $KEY && $(realpath "$CERT") == "$CONFIG_DIR/"* && $(realpath "$KEY") == "$CONFIG_DIR/"* ]] ||
        die "Refusing to replace certificates outside $CONFIG_DIR or with no existing private key"
      make_leaf "$KEY" "$WORK/renewed.crt" "$ADDRESS" "$TLS_NAME"
      cert_is_leaf "$WORK/renewed.crt" || die "New certificate did not validate"
    fi
    BACKUP=$(mktemp -d /root/singbox-backup.XXXXXX)
    cp -p "$CONFIG" "$BACKUP/config.json"
    cp -p "$CERT" "$BACKUP/self.crt"
    cp -p "$BIN" "$BACKUP/sing-box"
    note "Existing config, certificate and binary backed up in $BACKUP"
    if ! {
      { (( ! UPGRADE_BINARY )) || { install -m 755 "$WORK/sing-box.new" "$BIN.new" && mv -f "$BIN.new" "$BIN"; }; } &&
      { (( ! RENEW_CERT )) || { install -m 644 "$WORK/renewed.crt" "$CERT.new" && mv -f "$CERT.new" "$CERT"; }; } &&
      "$BIN" check -c "$CONFIG" && systemctl restart sing-box && sleep 2 && verify_protocols
    }; then
      note "Change failed; restoring original certificate and binary"
      install -m 755 "$BACKUP/sing-box" "$BIN.new"
      mv -f "$BIN.new" "$BIN"
      install -m 644 "$BACKUP/self.crt" "$CERT.new"
      mv -f "$CERT.new" "$CERT"
      if systemctl restart sing-box && sleep 2 && systemctl is-active --quiet sing-box; then note "Previous service restored"; else note "Previous files restored, but service recovery still needs manual inspection"; fi
      die "Update failed; inspect journalctl -u sing-box"
    fi
    if (( RENEW_CERT )); then note "Certificate changed; existing pinned clients need the new profile"; fi
    CHANGED=0; VERIFIED=1
  fi
  firewall
  systemctl enable sing-box
  if (( CHANGED )); then systemctl restart sing-box; else systemctl start sing-box; fi
  sleep 2
  systemctl is-active --quiet sing-box || die "sing-box did not start"
  if (( ! VERIFIED )); then
    verify_protocols || die "Service is not fully verified. Inspect journalctl -u sing-box; a local protocol or HTTPS test failed. No new client profiles installed."
  fi
  install -m 600 "$WORK/clash-profile.yaml" "$PROFILE"
  install -m 600 "$WORK/sing-box-client.json" "$NATIVE_PROFILE"
  note "Private client profiles: $PROFILE and $NATIVE_PROFILE (contain credentials)"
  lockdown_ssh
  note "DONE"
  printf 'Server address: %s\n' "$ADDRESS"
  systemctl is-active sing-box
  ss -lntup | grep -E 'sing-box' || true
  if (( ! LOCKDOWN )); then printf 'SSH password authentication was left unchanged. Use --ssh-only --lockdown-ssh from a verified key login.\n'; fi
  if [[ -f /var/run/reboot-required ]]; then printf 'System reboot required. Reboot only after verifying key login and provider console access.\n'; fi
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
