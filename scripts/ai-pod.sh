#!/usr/bin/env bash
# Starts or stops the Assisted Installer pod (assisted-installer/pod.yml).
#
#   scripts/ai-pod.sh up|down|restart|render [configmap]   configmap: file of assisted-installer/ (default configmap.yml,
#                                                     configmap-okd.yml for OKD, docs/11-okd-sno.md,
#                                                     configmap-disconnected.yml for a disconnected lab, docs/14-disconnected.md)
#
# Same as: cd assisted-installer && podman play kube --configmap configmap.yml pod.yml
# except that SERVICE_BASE_URL, the URL the discovery agents of the nodes call back, is taken from AI_URL
# (config/lab.env: http://<LAB_SUBNET_PREFIX>.1:8090). On the reference host it is the value of the file.
# configmap-disconnected.yml goes with pod-disconnected.yml: images from MIRROR_REGISTRY, and the @...@ values
# filled in from config/lab.env, the oc-mirror resources (MIRROR_RESOURCES_DIR) and the CA (MIRROR_CA_FILE).
# render writes the files 'up' would use to assisted-installer/rendered/ (ignored by git), without starting anything.
# up on a stopped pod starts it again with its clusters. down removes it: it forgets every cluster, and the next up downloads the ISOs again (docs/00-lab-setup.md).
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

up() {
  local cm pod state
  # After a reboot of the host the pod exists, stopped: "play kube" refuses it. Start it, with the clusters it holds
  if podman pod exists assisted-installer; then
    state=$(podman pod inspect assisted-installer | jq -r 'if type == "array" then .[0] else . end | .State')
    [ "$state" = Running ] && { log "Already running (restart = a new pod, without its clusters)"; return; }
    log "The pod exists ($state): starting it, with the clusters it held (restart = a new pod, without them)"
    podman pod start assisted-installer >/dev/null
    return
  fi
  cm=$(mktemp --suffix=.yml); pod=$(mktemp --suffix=.yml)
  trap 'rm -f "$cm" "$pod"' RETURN
  if [ -n "$DISCONNECTED" ]; then
    export MIRROR_RESOURCES_DIR MIRROR_REGISTRY MIRROR_CA_FILE MIRROR_HOST_IP IMAGES_URL AI_URL
    render_disconnected "$cm" "$pod"
    log "Starting the Assisted Installer (disconnected): images from $MIRROR_REGISTRY, ISOs from $IMAGES_URL, SERVICE_BASE_URL=$AI_URL"
    podman play kube --authfile "$MIRROR_AUTH_FILE" --configmap "$cm" "$pod" >/dev/null
  else
    sed -E "s#^(\s*SERVICE_BASE_URL:).*#\1 $AI_URL#" "$CM_FILE" > "$cm"
    log "Starting the Assisted Installer: $(basename "$CM_FILE"), SERVICE_BASE_URL=$AI_URL"
    podman play kube --configmap "$cm" "$POD" >/dev/null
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
  restart) down; up ;;
  *) die "usage: $0 up|down|restart|render [configmap]" ;;
esac
