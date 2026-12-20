#!/usr/bin/env bash
# Offline tests: no root, no network, no systemd or SSH changes.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
bash -n "$ROOT/install.sh"
bash "$ROOT/install.sh" --help >/dev/null
if bash "$ROOT/install.sh" --invalid-option >/dev/null 2>&1; then echo "Accepted invalid option" >&2; exit 1; fi
# shellcheck source=../install.sh
source "$ROOT/install.sh"
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
make_leaf "$t/tls.key" "$t/tls.crt" 192.0.2.10 singbox.internal 2>/dev/null
cert_is_leaf "$t/tls.crt"
openssl x509 -in "$t/tls.crt" -noout -ext subjectAltName | grep -q 'DNS:singbox.internal, IP Address:192.0.2.10'
python3 - "$t" <<'PY'
import base64,json,pathlib,subprocess,sys
p=pathlib.Path(sys.argv[1])
der=subprocess.check_output(["openssl","genpkey","-algorithm","X25519","-outform","DER"])
assert len(der)==48
private=base64.urlsafe_b64encode(der[-32:]).decode().rstrip("=")
expected=base64.urlsafe_b64encode(subprocess.check_output(
    ["openssl","pkey","-inform","DER","-pubout","-outform","DER"],input=der)[-32:]).decode().rstrip("=")
(p/"expected").write_text(expected)
(p/"fixture.json").write_text(json.dumps({"inbounds":[
 {"type":"vless","listen_port":8443,"users":[{"uuid":"00000000-0000-4000-8000-000000000001","flow":"xtls-rprx-vision"}],
 "tls":{"server_name":"www.microsoft.com","reality":{"private_key":private,"short_id":["0011223344556677"]}}},
 {"type":"hysteria2","listen_port":2102,"users":[{"password":"synthetic-test-only"}]}
]}))
PY
write_profile "$t/fixture.json" 192.0.2.10 "$t/tls.crt" "$t/client.yaml" "$t/client.json" TEST-VPS
python3 - "$t" <<'PY'
import base64,hashlib,json,pathlib,subprocess,sys,yaml
p=pathlib.Path(sys.argv[1])
d=yaml.safe_load((p/"client.yaml").read_text())
v,h=d["proxies"]
assert [v["name"],h["name"]]==["TEST-VPS-VLESS","TEST-VPS-HY2"]
assert d["proxy-groups"][0]["proxies"]==[v["name"],h["name"]]
assert h["sni"]=="singbox.internal" and h["skip-cert-verify"] is False
assert h["password"]=="synthetic-test-only" and h["port"]==2102
assert h["fingerprint"]==subprocess.check_output(
 ["openssl","x509","-in",str(p/"tls.crt"),"-noout","-fingerprint","-sha256"],text=True).split("=")[1].replace(":","").strip().lower()
assert v["reality-opts"]["public-key"]==(p/"expected").read_text()
assert v["port"]==8443 and v["flow"]=="xtls-rprx-vision"
assert all(x.startswith(("https://","tls://")) for k in ("default-nameserver","nameserver","fallback") for x in d["dns"][k])
assert d["allow-lan"] is False and d["tun"]["enable"] is True
private= json.loads((p/"fixture.json").read_text())["inbounds"][0]["tls"]["reality"]["private_key"]
assert private not in (p/"client.yaml").read_text()
assert (p/"client.yaml").stat().st_mode & 0o777 == 0o600
native=json.loads((p/"client.json").read_text())
group,nv,nh,direct=native["outbounds"]
assert group["default"]==v["name"] and group["outbounds"]==[v["name"],h["name"]]
assert nv["tag"]==v["name"] and nh["tag"]==h["name"]
assert nv["tls"]["reality"]["public_key"]==v["reality-opts"]["public-key"]
assert nh["tls"]["server_name"]==h["sni"] and nh["tls"]["insecure"] is False
spki=subprocess.check_output(["openssl","pkey","-in",str(p/"tls.key"),"-pubout","-outform","DER"])
assert nh["tls"]["certificate_public_key_sha256"]==[base64.b64encode(hashlib.sha256(spki).digest()).decode()]
assert native["inbounds"][0]["stack"]=="system" and native["inbounds"][0]["strict_route"] is False
assert private not in (p/"client.json").read_text()
assert (p/"client.json").stat().st_mode & 0o777 == 0o600
print("PASS: real TLS leaf/SAN, certificate and SPKI pins, VLESS-first dual profiles, Reality public key, permissions.")
PY
# Safety guard must refuse to disable passwords without a proven SSH session.
if ( unset SSH_CONNECTION; require_key_session ) >/dev/null 2>&1; then
  echo "Unsafe lockdown accepted" >&2; exit 1
fi
echo "PASS: lockdown rejects missing SSH key session"

# Test BBR policy without touching this machine's kernel or /etc.
( FRESH=0; BBR_MODE=persistent; sysctl() { echo "Unexpected sysctl" >&2; exit 1; }; configure_fresh_bbr )
( FRESH=1; BBR_MODE=off; sysctl() { echo "Unexpected sysctl" >&2; exit 1; }; configure_fresh_bbr )
( FRESH=1; BBR_MODE=temporary
  sysctl() {
    case "$*" in
      '-n net.ipv4.tcp_congestion_control') if [[ -e "$t/bbr-active" ]]; then echo bbr; else echo cubic; fi ;;
      '-n net.ipv4.tcp_available_congestion_control') echo 'reno cubic bbr' ;;
      '-w net.ipv4.tcp_congestion_control=bbr') touch "$t/bbr-active" ;;
      *) exit 1 ;;
    esac
  }
  configure_fresh_bbr
  test -f "$t/bbr-active"
)
for version in 1.14.10 latest; do (parse_args --version "$version" --node-name TEST-VPS); done
if (parse_args --version 1.15.0-beta.1) >/dev/null 2>&1; then echo "Accepted prerelease" >&2; exit 1; fi
if (parse_args --node-name 'bad name') >/dev/null 2>&1; then echo "Accepted invalid label" >&2; exit 1; fi
echo "PASS: stable version and label validation; fresh-only BBR policy"
# Optionally validate the full native config with an actual 1.14.x executable.
if [[ -n ${SING_BOX_TEST_BIN:-} ]]; then
  "$SING_BOX_TEST_BIN" check -c "$t/client.json"
  echo "PASS: native profile accepted by actual sing-box binary"
fi
