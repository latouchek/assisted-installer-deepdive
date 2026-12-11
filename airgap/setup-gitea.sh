#!/usr/bin/env bash
# Git server of the lab: Gitea (Quadlet airgap-gitea, http://$GIT_HOST:3000, ssh 2222), data in $AIRGAP_DIR/gitea,
# admin gitadmin (password $AIRGAP_DIR/gitea-admin-password), organization lab with a pull mirror of GIT_MIRROR_URL
# refreshed every 10 min. Argo CD of a disconnected hub follows it. Idempotent.
# Refresh the mirror now: curl -u gitadmin:<password> -X POST http://$GIT_HOST:3000/api/v1/repos/lab/<repo>/mirror-sync
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
mkdir -p "$AIRGAP_DIR/gitea"
( umask 077; [ -s "$AIRGAP_DIR/gitea-admin-password" ] || tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24 > "$AIRGAP_DIR/gitea-admin-password" )
U=/etc/containers/systemd/airgap-gitea.container
cat > "$U.new" <<UNIT
# Git server of the air-gapped lab: a mirror of the repository that Argo CD follows (airgap/setup-gitea.sh)
[Unit]
Description=Air-gapped lab: Gitea
Wants=network-online.target
After=network-online.target

[Container]
ContainerName=airgap-gitea
Image=docker.io/gitea/gitea:latest
PublishPort=3000:3000
PublishPort=2222:22
Volume=$AIRGAP_DIR/gitea:/data:Z
Environment=USER_UID=1000 USER_GID=1000
Environment=GITEA__security__INSTALL_LOCK=true
Environment=GITEA__server__DOMAIN=$GIT_HOST
Environment=GITEA__server__ROOT_URL=http://$GIT_HOST:3000/
Environment=GITEA__server__SSH_PORT=2222
Environment=GITEA__database__DB_TYPE=sqlite3
Environment=GITEA__service__DISABLE_REGISTRATION=true
Environment=GITEA__mirror__DEFAULT_INTERVAL=10m

[Service]
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
if cmp -s "$U.new" "$U"; then rm -f "$U.new"; else mv "$U.new" "$U"; systemctl daemon-reload; systemctl restart airgap-gitea.service; fi
systemctl start airgap-gitea.service
for _ in $(seq 1 30); do [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$AIRGAP_HOST_IP:3000/api/healthz" || true)" = 200 ] && break; sleep 5; done
podman exec -u git airgap-gitea gitea admin user list 2>/dev/null | grep -q ' gitadmin ' \
  || podman exec -u git airgap-gitea gitea admin user create --admin --username gitadmin --email gitadmin@lab.test \
       --password "$(cat "$AIRGAP_DIR/gitea-admin-password")" --must-change-password=false
python3 -I - "http://$AIRGAP_HOST_IP:3000/api/v1" "$AIRGAP_DIR/gitea-admin-password" "$GIT_MIRROR_URL" <<'PY'
import base64, json, sys, urllib.request
api, pwfile, src = sys.argv[1:]
auth = "Basic " + base64.b64encode(f"gitadmin:{open(pwfile).read().strip()}".encode()).decode()
def call(method, path, body=None):
    req = urllib.request.Request(api + path, data=json.dumps(body).encode() if body else None, method=method,
                                 headers={"Content-Type": "application/json", "Authorization": auth})
    try:
        return urllib.request.urlopen(req, timeout=600).status
    except urllib.error.HTTPError as e:
        return e.code
repo = src.rstrip("/").split("/")[-1].removesuffix(".git")
if call("GET", "/orgs/lab") != 200:
    print("organization lab:", call("POST", "/orgs", {"username": "lab", "visibility": "public"}))
if call("GET", f"/repos/lab/{repo}") != 200:
    print(f"mirror lab/{repo}:", call("POST", "/repos/migrate", {"clone_addr": src, "repo_name": repo, "repo_owner": "lab",
          "mirror": True, "mirror_interval": "10m", "private": False, "service": "git"}))
else:
    print(f"mirror lab/{repo} present, sync:", call("POST", f"/repos/lab/{repo}/mirror-sync"))
PY
echo "Git: http://$GIT_HOST:3000/lab/ (admin gitadmin, password in $AIRGAP_DIR/gitea-admin-password)"
