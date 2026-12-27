#!/usr/bin/env bash
# State of the local registry and of the services around it (docs/14-disconnected.md). Reads only. Run it on the host of the
# registry, or from another host of the lab: it then runs itself there by SSH.
#
# Usage: airgap/registry-status.sh                   services, certificate, disk, running mirror, sets, versions the spokes ask for
#        airgap/registry-status.sh --images <set>    every image of the list of the set (last --dry-run) is in the registry
# exit code = number of KO. Variables: those of airgap.env; MIN_FREE_GB (200, as mirror.sh)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
MIN_FREE_GB=${MIN_FREE_GB:-200}; W=$AIRGAP_DIR/oc-mirror; AUTH=$AIRGAP_DIR/auth.json; R=$REGISTRY_HOST:8443/$MIRROR_PATH
KO=0; ok() { echo "OK    $*"; }; ko() { echo "KO    $*"; KO=$((KO + 1)); }; info() { echo "INFO  $*"; }
if ! ip -4 -o addr | grep -qF " $AIRGAP_HOST_IP/"; then
  REPO=${REMOTE_REPO:-/opt/assisted-installer-deepdive}
  exec ssh -n -o BatchMode=yes -o ConnectTimeout=8 "root@$AIRGAP_HOST_IP" "$(printf '%q ' env MIN_FREE_GB="$MIN_FREE_GB" "$REPO/airgap/registry-status.sh" "$@")"
fi
case "${1:-}" in ""|--images) ;; *) echo "usage: $0 [--images <set>]" >&2; exit 2 ;; esac

if [ "${1:-}" = --images ]; then
  s=${2:?usage: $0 --images <set>}; M=$W/ws-$s/working-dir/dry-run/mapping.txt
  [ -s "$M" ] || { echo "no list $M: airgap/mirror.sh $s --dry-run" >&2; exit 1; }
  n=$(wc -l < "$M")
  info "list of $(date -r "$M" '+%F %H:%M') (a set changed since: airgap/mirror.sh $s --dry-run first)"
  # 127.0.0.1: the cache of oc-mirror. The tag is checked, not the digest: Quay deletes an image without a tag after a while
  # One login for 10 repositories (more: the token is too long for the server), then one HEAD request for each image
  miss=$(sed 's/.*=docker:\/\///' "$M" | grep -v '^127\.0\.0\.1:' | sort -u | python3 -I -c '
import base64, json, sys, urllib.error, urllib.parse, urllib.request as u
from concurrent.futures import ThreadPoolExecutor
reg, auth = sys.argv[1:]
basic = json.load(open(auth))["auths"][reg]["auth"]
images = [l.strip() for l in sys.stdin if l.strip()]
split = {}
for i in images:
    path = i.split("/", 1)[1]
    split[i] = path.split("@", 1) if "@" in path else path.rsplit(":", 1)
repos = sorted({r for r, _ in split.values()})
def login(part):
    q = urllib.parse.urlencode([("service", reg)] + [("scope", f"repository:{r}:pull") for r in part])
    t = json.load(u.urlopen(u.Request(f"https://{reg}/v2/auth?{q}", headers={"Authorization": "Basic " + basic}), timeout=60))["token"]
    return {r: t for r in part}
tokens = {}
for n in range(0, len(repos), 10): tokens.update(login(repos[n:n + 10]))
accept = ", ".join("application/vnd." + x for x in ("oci.image.index.v1+json", "oci.image.manifest.v1+json",
    "docker.distribution.manifest.list.v2+json", "docker.distribution.manifest.v2+json"))
def there(i):
    r, ref = split[i]
    for n in range(3):
        try: u.urlopen(u.Request(f"https://{reg}/v2/{r}/manifests/{ref}", method="HEAD", headers={"Authorization": "Bearer " + tokens[r], "Accept": accept}), timeout=30); return None
        except urllib.error.HTTPError as e:
            if e.code == 404: return i
            err = e
        except OSError as e: err = e
    sys.exit(f"{i}: {err}")
with ThreadPoolExecutor(8) as x: print("\n".join(sorted(filter(None, x.map(there, images)))))
' "$REGISTRY_HOST:8443" "$AUTH") || { echo "the check itself failed: nothing is known about the images" >&2; exit 1; }
  refused=$(sed 's/\x1b\[[0-9;]*m//g' "$W/mirror-$s.log" 2>/dev/null | grep -aE 'manifest invalid|Manifest list must be converted' | sed -nE 's/.*error mirroring image docker:\/\/[^\/ ]+\/([^:@ ]+).*/\1/p' | sort -u)
  for i in $miss; do
    p=${i#*"/$MIRROR_PATH/"}; p=${p%%[:@]*}
    if grep -qxF "$p" <<<"$refused"; then echo "WARN  refused by the registry for its format, another try cannot help: $p"; else ko "missing: $i"; fi
  done
  [ $KO = 0 ] && ok "$s: every other image of the list ($n lines) is in the registry"
  exit $KO
fi

echo "== Services on $AIRGAP_HOST_IP"
[ "$(curl -s -m 8 -o /dev/null -w '%{http_code}' "https://$REGISTRY_HOST:8443/health/instance")" = 200 ] && ok "registry https://$REGISTRY_HOST:8443" || ko "registry https://$REGISTRY_HOST:8443 does not answer (or its CA is not trusted here): systemctl status quay-app; not installed: airgap/setup-registry.sh"
curl -fs -m 8 -o /dev/null "http://$IMAGES_HOST/healthz" && ok "image server http://$IMAGES_HOST" || ko "image server http://$IMAGES_HOST: systemctl status airgap-images; not installed: airgap/setup-images.sh"
curl -fs -m 8 -o /dev/null "http://$GIT_HOST:3000/api/healthz" && ok "Git server http://$GIT_HOST:3000" || ko "Git server http://$GIT_HOST:3000: systemctl status airgap-gitea; not installed: airgap/setup-gitea.sh"
[ -s "$AUTH" ] && ok "credentials $AUTH" || ko "no $AUTH: airgap/setup-registry.sh"
c=$AIRGAP_DIR/ca/registry.crt
if openssl x509 -noout -checkend 2592000 -in "$c" >/dev/null 2>&1; then ok "certificate valid until $(openssl x509 -noout -enddate -in "$c" | cut -d= -f2)"; else ko "certificate $c missing, or it ends within 30 days: airgap/lab-ca.sh --renew, then airgap/setup-registry.sh"; fi

echo "== Disk and mirror"
free=$(df -BG --output=avail "$AIRGAP_DIR" | tail -1 | tr -dc 0-9)
[ "$free" -ge "$MIN_FREE_GB" ] && ok "$free GB free ($MIN_FREE_GB at least: the VMs of this host may share the disk)" || ko "$free GB free, under $MIN_FREE_GB: no mirror now; ask the user what to remove"
if pgrep -x oc-mirror >/dev/null; then info "a mirror is running: $(tail -1 "$W/mirror.log" 2>/dev/null). Never start a second one"; else info "no mirror running"; fi

echo "== Image sets"
for f in "$HERE"/imageset-*.yaml; do
  s=$(basename "$f" .yaml); s=${s#imageset-}; d=$AIRGAP_DIR/cluster-resources/$s
  if [ -d "$d" ]; then
    m=$W/.done-$s; [ -s "$m" ] || m=""
    if [ -z "$m" ]; then ok "$s: mirrored on $(date -r "$d" +%F) (with which image set: not recorded)"
    elif cmp -s "$m" "$f"; then ok "$s: mirrored on $(date -r "$m" +%F), the image set has not changed since"
    else info "$s: mirrored on $(date -r "$m" +%F), but $(basename "$f") has changed since: Loop 2 of skills/local-registry"; fi
  else info "$s: not mirrored"; fi
done

echo "== OpenShift versions"
have=$(skopeo list-tags --authfile "$AUTH" "docker://$R/openshift/release-images" 2>/dev/null | jq -r '.Tags[]' | sed -n 's/-x86_64$//p' | sort -uV | paste -sd' ')
info "in the registry: ${have:-none}"
for d in siteconfig siteconfig-disconnected; do
  for v in $(grep -rhE '^ *releaseImage:.*(ocp-release|release-images):' "$HERE/../ztp/$d" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -uV); do
    [[ " $have " == *" $v "* ]] && ok "ztp/$d: $v" || info "ztp/$d names $v: not in the registry (an offline installation of it cannot work)"
  done
done
info "live ISOs: $(cd "$AIRGAP_DIR/images/pub/openshift-v4/x86_64/dependencies/rhcos" 2>/dev/null && ls -d */* | paste -sd' ')"
echo "== $KO KO"; exit $KO
