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
write_profile "$t/fixture.json" 192.0.2.10 "$t/tls.crt" "$t/client.yaml"
python3 - "$t" <<'PY'
import json,pathlib,subprocess,sys,yaml
p=pathlib.Path(sys.argv[1])
d=yaml.safe_load((p/"client.yaml").read_text())
h,v=d["proxies"]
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
print("PASS: real non-CA TLS leaf/SAN, SHA-256 pin, X25519 output, encrypted DNS, profile privacy.")
PY
# Safety guard must refuse to disable passwords without a proven SSH session.
if ( unset SSH_CONNECTION; require_key_session ) >/dev/null 2>&1; then
  echo "Unsafe lockdown accepted" >&2; exit 1
fi
echo "PASS: lockdown rejects missing SSH key session"
