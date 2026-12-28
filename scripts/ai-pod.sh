#!/usr/bin/env bash
# Starts or stops the Assisted Installer pod (assisted-installer/pod.yml).
#
#   scripts/ai-pod.sh up|down|restart|render|check [configmap]   configmap: file of assisted-installer/ (default configmap.yml,
#                                                     configmap-okd.yml for OKD, docs/11-okd-sno.md,
#                                                     configmap-disconnected.yml for a disconnected lab, docs/14-disconnected.md)
#
# Same as: cd assisted-installer && podman play kube --configmap configmap.yml pod.yml
# except that SERVICE_BASE_URL, the URL the discovery agents of the nodes call back, is taken from AI_URL
# (config/lab.env: http://<LAB_SUBNET_PREFIX>.1:8090). On the reference host it is the value of the file.
# configmap-disconnected.yml goes with pod-disconnected.yml: images from MIRROR_REGISTRY, and the @...@ values
# filled in from config/lab.env, the oc-mirror resources (MIRROR_RESOURCES_DIR) and the CA (MIRROR_CA_FILE).
# render writes the files 'up' would use to assisted-installer/rendered/ (ignored by git), without starting anything.
# Always up to date (rule of the lab): 'up' reads the latest releases (4.22 and later, 5.x) and the latest Assisted Installer images first.
# A pod that exists and is behind is replaced, unless it holds a cluster that is not installed yet: then it stays, and says so.
# check changes nothing: exit 0 = up to date, 1 = behind, 2 = no pod, 3 = cannot tell (no Internet). OKD and disconnected pods: not compared.
# down removes it: it forgets every cluster, and the next up downloads the ISOs again (docs/00-lab-setup.md).
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
source "$REPO_DIR/config/lab.env"

ACTION=${1:-}
CM_FILE="$REPO_DIR/assisted-installer/${2:-configmap.yml}"
[ -f "$CM_FILE" ] || die "configmap not found: $CM_FILE"
POD="$REPO_DIR/assisted-installer/pod.yml"
DISCONNECTED=""
case "$(basename "$CM_FILE")" in *disconnected*) DISCONNECTED=1; POD="$REPO_DIR/assisted-installer/pod-disconnected.yml" ;; esac

render_disconnected() {   # render_disconnected <configmap out> <pod out>
  for v in MIRROR_RESOURCES_DIR MIRROR_REGISTRY MIRROR_CA_FILE MIRROR_HOST_IP IMAGES_URL; do
    [ -n "${!v}" ] || die "$v is empty: set it in config/local.env (docs/14-disconnected.md)"
  done
  [ -s "$MIRROR_CA_FILE" ] || die "MIRROR_CA_FILE not found: $MIRROR_CA_FILE"
  [ -n "$PY3" ] || die "python3 with PyYAML needed"
  "$PY3" -I - "$CM_FILE" "$POD" "$1" "$2" "$REPO_DIR/scripts/lib/mirror.py" <<'PY'
import os, subprocess, sys, yaml
cm_in, pod_in, cm_out, pod_out, helper = sys.argv[1:]
env = os.environ
values = {"@MIRROR_REGISTRY@": env["MIRROR_REGISTRY"], "@IMAGES_URL@": env["IMAGES_URL"].rstrip("/")}
cm = yaml.safe_load(open(cm_in))
for k, v in cm["data"].items():
    for a, b in values.items():
        v = v.replace(a, b)
    cm["data"][k] = v
cm["data"]["SERVICE_BASE_URL"] = env["AI_URL"]
cm["data"]["registries.conf"] = subprocess.run([sys.executable, "-I", helper, "registries-conf", env["MIRROR_RESOURCES_DIR"]],
                                               check=True, capture_output=True, text=True).stdout
cm["data"]["tls-ca-bundle.pem"] = open(env["MIRROR_CA_FILE"]).read()
yaml.safe_dump(cm, open(cm_out, "w"), sort_keys=False, width=1 << 20)
hosts = sorted({env["MIRROR_REGISTRY"].split("/")[0].split(":")[0], env["IMAGES_URL"].split("//")[-1].split("/")[0].split(":")[0]})
pod = open(pod_in).read().replace("@MIRROR_REGISTRY@", env["MIRROR_REGISTRY"]).replace("@MIRROR_HOST_IP@", env["MIRROR_HOST_IP"])
open(pod_out, "w").write(pod.replace("@MIRROR_HOSTNAMES@", ", ".join(f'"{h}"' for h in hosts)))
PY
}

LATEST="$REPO_DIR/assisted-installer/rendered/latest.yml"       # configmap.yml with the lists of the day
LISTS="$REPO_DIR/assisted-installer/rendered/running.lists"     # the lists given to the pod that exists
STANDARD=""; [ "$(basename "$CM_FILE")" != configmap.yml ] || STANDARD=1
lists() { grep -E '^ *(OS_IMAGES|RELEASE_IMAGES):' "$1"; }

fetch_latest() {
  mkdir -p "$(dirname "$LATEST")"
  "$REPO_DIR/scripts/update-ai-versions.sh" --out "$LATEST.new" >/dev/null && mv "$LATEST.new" "$LATEST"
}

behind() {   # prints why the pod that exists is behind; 0 = behind, 1 = up to date, 3 = cannot tell
  local why="" n want have
  cmp -s <(lists "$LATEST") "$LISTS" || why="OpenShift versions"
  for n in assisted-service:assisted-installer-service assisted-image-service:assisted-installer-image-service assisted-installer-ui:assisted-installer-ui; do
    want=$(curl -sf -m 15 "https://quay.io/api/v1/repository/edge-infrastructure/${n%%:*}/tag/?specificTag=latest&onlyActiveTags=true" | jq -r '.tags[0].manifest_digest // empty') || true
    [ -n "$want" ] || return 3
    # an image of several architectures has the digest of its list, and the one of its own architecture
    have=$(podman image inspect "$(podman container inspect "${n#*:}" --format '{{.Image}}')" --format '{{join .RepoDigests " "}}' 2>/dev/null)
    [[ "$have" == *"$want"* ]] || why+="${why:+, }image ${n%%:*}"
  done
  [ -n "$why" ] || return 1
  echo "$why"
}

busy() {   # clusters that a new pod would lose while they still need it: all but the installed ones
  curl -sf -m 10 "$API/clusters" | jq -r '[.[] | select(.status != "installed") | "\(.name) (\(.status))"] | join(", ")'
}

# Quay sends to a CDN of which some addresses did not answer from this lab (2026-12-22 and 28): podman waits for minutes, and the service, which
# has 2 minutes to take openshift-install out of a new release, starts the hosts without their bootstrap.ign. Prints "<address that answers> <name>"
# for each name with a dead address; nothing when all is well.
cdn_hosts() {
  local h ip a all bad
  for h in cdn01.quay.io cdn02.quay.io cdn03.quay.io; do
    all=$({ getent ahostsv4 "$h" | awk '{print $1}'; for a in $(resolvectl dns 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+){3}' | sort -u) 8.8.8.8 1.1.1.1; do dig +short +time=2 +tries=1 "@$a" "$h" 2>/dev/null; done; } | grep -E '^[0-9.]+$' | sort -u)
    bad=""; ip=""
    for a in $all; do if curl -s -m 3 -o /dev/null --resolve "$h:443:$a" "https://$h/"; then ip=${ip:-$a}; else bad=1; fi; done
    [ -z "$bad" ] || [ -z "$ip" ] || echo "$ip $h"
  done
}
pull_images() {   # all of them before anything is stopped; 0 = every image of the pod is the latest
  local imgs hosts; imgs=$(sed -nE 's/^ *-? *image: *//p' "$POD" | sort -u); hosts=$(cdn_hosts)
  # for this download only, in its own mount namespace: /etc/hosts of the host is not changed, TLS is still checked
  [ -z "$hosts" ] || log "Some addresses of the CDN of Quay do not answer: using $(paste -sd' ' <<<"$hosts")"
  IMGS=$imgs HOSTS=$hosts unshare -m bash -c '
    if [ -n "$HOSTS" ]; then f=$(mktemp); { cat /etc/hosts; printf "%s\n" "$HOSTS"; } > "$f"; chmod 644 "$f"; mount --bind "$f" /etc/hosts; fi
    rc=0; pids=(); for i in $IMGS; do ( for _ in 1 2; do timeout 300 podman pull -q "$i" >/dev/null 2>&1 && exit 0; sleep 3; done; echo "not downloaded: $i" >&2; exit 1 ) & pids+=($!); done
    for p in "${pids[@]}"; do wait "$p" || rc=1; done; [ -z "${f:-}" ] || rm -f "$f"; exit $rc'
}

check() {
  podman pod exists assisted-installer || { echo "no pod"; return 2; }
  [ -n "$STANDARD" ] || { echo "not compared: $(basename "$CM_FILE")"; return 0; }
  fetch_latest || { echo "the latest versions cannot be read (no Internet?)"; return 3; }
  local why rc=0; why=$(behind) || rc=$?
  case $rc in 0) echo "behind: $why"; return 1 ;; 1) echo "up to date"; return 0 ;; *) echo "Quay does not answer"; return 3 ;; esac
}

up() {
  local cm pod state why b rc=0 src=$CM_FILE pulled=""
  if [ -n "$STANDARD" ]; then
    if fetch_latest; then src=$LATEST; log "Latest: $(lists "$LATEST" | grep -oE '"version":"[0-9]+\.[0-9]+\.[0-9]+"' | grep -oE '[0-9.]+' | xargs)"
    elif [ -s "$LATEST" ]; then src=$LATEST; log "WARN: mirror.openshift.com does not answer: versions of $(date -r "$LATEST" +%F)"
    else log "WARN: mirror.openshift.com does not answer: versions of configmap.yml"; fi
  fi
  # A start that was interrupted leaves a pod without its four containers: it holds nothing
  if podman pod exists assisted-installer && ! podman container exists assisted-installer-service; then log "Incomplete pod: removed"; down; fi
  # After a reboot of the host the pod exists, stopped: "play kube" refuses it. Start it, with the clusters it holds
  if podman pod exists assisted-installer; then
    state=$(podman pod inspect assisted-installer | jq -r 'if type == "array" then .[0] else . end | .State')
    if [ "$state" != Running ]; then log "The pod exists ($state): starting it, with the clusters it held"; podman pod start assisted-installer >/dev/null; fi
    [ -n "$STANDARD" ] && [ -s "$LATEST" ] || { log "Running (restart = a new pod, without its clusters)"; return; }
    why=$(behind) || rc=$?
    [ $rc = 1 ] && { log "Up to date"; return; }
    [ $rc = 0 ] || { log "WARN: Quay does not answer, the images were not compared: the pod stays"; return; }
    wait_for 1200 "assisted-service, to read its clusters" ai_ready || die "the pod is behind ($why) and does not answer: podman logs assisted-installer-service, then scripts/ai-pod.sh restart"
    b=$(busy) || die "clusters not readable: $API/clusters"
    [ -z "$b" ] || { log "WARN: behind ($why), kept for its clusters: $b. When they are installed or destroyed: scripts/ai-pod.sh up"; return; }
    log "Behind ($why): downloading the images first"
    pull_images || { log "WARN: images not downloaded: the pod stays as it is. Again later: scripts/ai-pod.sh up"; return; }
    pulled=1
    log "A new pod. It forgets its installed clusters, which do not need it"
    down
  fi
  cm=$(mktemp --suffix=.yml); pod=$(mktemp --suffix=.yml)
  trap 'rm -f "$cm" "$pod"' RETURN
  if [ -n "$DISCONNECTED" ]; then
    export MIRROR_RESOURCES_DIR MIRROR_REGISTRY MIRROR_CA_FILE MIRROR_HOST_IP IMAGES_URL AI_URL
    render_disconnected "$cm" "$pod"
    log "Starting the Assisted Installer (disconnected): images from $MIRROR_REGISTRY, ISOs from $IMAGES_URL, SERVICE_BASE_URL=$AI_URL"
    podman play kube --authfile "$MIRROR_AUTH_FILE" --configmap "$cm" "$pod" >/dev/null
  else
    sed -E "s#^(\s*SERVICE_BASE_URL:).*#\1 $AI_URL#" "$src" > "$cm"
    mkdir -p "$(dirname "$LISTS")"; lists "$src" > "$LISTS"
    log "Starting the Assisted Installer: $(basename "$CM_FILE"), SERVICE_BASE_URL=$AI_URL"
    # Images already here: play kube must not need the network once the former pod is gone
    [ -n "$pulled" ] || pull_images || log "WARN: some images could not be downloaded: those already on this host are used"
    sed 's/imagePullPolicy: Always/imagePullPolicy: IfNotPresent/' "$POD" > "$pod"
    # the service downloads from Quay too (openshift-install of a release): same addresses for its containers
    local alias; alias=$(cdn_hosts | awk '{printf "  - ip: \"%s\"\\n    hostnames: [%s]\\n", $1, $2}')
    [ -z "$alias" ] || sed -i "0,/^spec:/s//spec:\n  hostAliases:\n${alias%\\n}/" "$pod"
    podman play kube --configmap "$cm" "$pod" >/dev/null
  fi
  log "Pod started. The image-service downloads every ISO of OS_IMAGES first: GET $AI_URL/ready, $IMAGE_SERVICE_URL/health"
}

down() {
  log "Stopping the Assisted Installer (it forgets every cluster it holds)"
  # pod.yml in every case: same pod name, and pod-disconnected.yml cannot be read before it is filled in
  podman play kube --down "$REPO_DIR/assisted-installer/pod.yml" >/dev/null 2>&1 || true
  ! podman pod exists assisted-installer || die "the pod assisted-installer is still there: podman pod rm -f assisted-installer"
}

render() {
  local out="$REPO_DIR/assisted-installer/rendered"
  mkdir -p "$out"
  if [ -n "$DISCONNECTED" ]; then
    export MIRROR_RESOURCES_DIR MIRROR_REGISTRY MIRROR_CA_FILE MIRROR_HOST_IP IMAGES_URL AI_URL
    render_disconnected "$out/configmap.yml" "$out/pod.yml"
  else
    sed -E "s#^(\s*SERVICE_BASE_URL:).*#\1 $AI_URL#" "$CM_FILE" > "$out/configmap.yml"; cp "$POD" "$out/pod.yml"
  fi
  log "Written: $out/configmap.yml $out/pod.yml"
}

case "$ACTION" in
  up) up ;;
  render) render ;;
  down) down ;;
  check) check ;;
  restart) down; up ;;
  *) die "usage: $0 up|down|restart|render|check [configmap]" ;;
esac
