#!/usr/bin/env bash
# Mirror registry of the lab: mirror registry for Red Hat OpenShift (all-in-one Quay, podman + systemd) on this
# host, https://$REGISTRY_HOST:8443, data in $AIRGAP_DIR/quay, user admin (password $AIRGAP_DIR/quay/admin-password).
#   1. installs it from $AIRGAP_DIR/tools/mirror-registry-amd64.tar.gz (console.redhat.com, Downloads);
#   2. serves the certificate of lab-ca.sh instead of its own;
#   3. creates the user admin (the installer of 2.0.x does not always do it: its health check can run too early
#      and fail although Quay is up);
#   4. lets a push create its organization (FEATURE_CREATE_NAMESPACE_ON_PUSH: the API refuses a password for
#      creating an organization);
#   5. writes $AIRGAP_DIR/auth.json: the Red Hat pull secret plus the credentials of the registry (oc-mirror, podman,
#      the pull secret of the clusters).
# Idempotent: an installed registry is kept. Usage: airgap/setup-registry.sh [pull-secret.json]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
PULL_SECRET=${1:-$HERE/../pull-secret.json}
Q=$AIRGAP_DIR/quay
URL=https://$REGISTRY_HOST:8443
[ -s "$PULL_SECRET" ] || { echo "pull secret not found: $PULL_SECRET" >&2; exit 1; }
"$HERE/lab-ca.sh" >/dev/null
health() { curl -s -m 5 -o /dev/null -w '%{http_code}' "$URL/health/instance" 2>/dev/null || true; }
wait_health() { for _ in $(seq 1 60); do [ "$(health)" = 200 ] && return 0; sleep 5; done; echo "Quay not healthy at $URL" >&2; return 1; }

mkdir -p "$Q/storage" "$Q/sqlite"
( umask 077; [ -s "$Q/admin-password" ] || tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24 > "$Q/admin-password" )
if systemctl list-unit-files quay-app.service >/dev/null 2>&1 && [ -d "$Q/quay-config" ]; then
  echo "1. mirror registry already installed"
else
  T=$AIRGAP_DIR/tools/mr; mkdir -p "$T"
  [ -x "$T/mirror-registry" ] || tar xzf "$AIRGAP_DIR/tools/mirror-registry-amd64.tar.gz" -C "$T"
  ( cd "$T" && ./mirror-registry install --quayHostname "$REGISTRY_HOST:8443" --quayRoot "$Q" \
      --quayStorage "$Q/storage" --sqliteStorage "$Q/sqlite" --initUser admin --initPassword "$(cat "$Q/admin-password")" ) \
    || echo "1. installer reported an error: checking Quay itself"
fi

C=$Q/quay-config
if ! cmp -s <(cat "$AIRGAP_DIR/ca/registry.crt" "$AIRGAP_DIR/ca/lab-ca.pem") "$C/ssl.cert"; then
  [ -f "$C/ssl.cert.mirror-registry" ] || cp -a "$C/ssl.cert" "$C/ssl.cert.mirror-registry"
  [ -f "$C/ssl.key.mirror-registry" ] || cp -a "$C/ssl.key" "$C/ssl.key.mirror-registry"
  cat "$AIRGAP_DIR/ca/registry.crt" "$AIRGAP_DIR/ca/lab-ca.pem" > "$C/ssl.cert"
  cp "$AIRGAP_DIR/ca/registry.key" "$C/ssl.key"; chmod 644 "$C/ssl.cert" "$C/ssl.key"
  RESTART=1; echo "2. certificate of the lab CA installed"
else
  echo "2. certificate of the lab CA already served"
fi
if ! grep -q '^FEATURE_CREATE_NAMESPACE_ON_PUSH: true' "$C/config.yaml"; then
  echo "FEATURE_CREATE_NAMESPACE_ON_PUSH: true" >> "$C/config.yaml"; RESTART=1; echo "4. namespace creation on push enabled"
fi
[ -n "${RESTART:-}" ] && systemctl restart quay-app
wait_health

if podman login -u admin --password-stdin "$REGISTRY_HOST:8443" < "$Q/admin-password" >/dev/null 2>&1; then
  echo "3. user admin exists"
else
  python3 -I - "$URL" "$Q/admin-password" <<'PY'
import json, sys, urllib.request
url, pwfile = sys.argv[1:]
body = json.dumps({"username": "admin", "password": open(pwfile).read().strip(), "email": "admin@lab.test",
                   "access_token": False}).encode()
req = urllib.request.Request(url + "/api/v1/user/initialize", data=body, method="POST",
                             headers={"Content-Type": "application/json"})
print("3. user admin created:", urllib.request.urlopen(req, timeout=60).status)
PY
fi

( umask 077; python3 -I - "$PULL_SECRET" "$Q/admin-password" "$REGISTRY_HOST:8443" "$AIRGAP_DIR/auth.json" <<'PY'
import base64, json, sys
ps_file, pw_file, registry, out = sys.argv[1:]
ps = json.load(open(ps_file))
ps["auths"][registry] = {"auth": base64.b64encode(f"admin:{open(pw_file).read().strip()}".encode()).decode()}
json.dump(ps, open(out, "w"))
print(f"5. {out}: {len(ps['auths'])} registries")
PY
)
echo "Registry: $URL (admin, password in $Q/admin-password)"
