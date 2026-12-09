#!/usr/bin/env bash
# Starts or stops the Assisted Installer pod (assisted-installer/pod.yml).
#
#   scripts/ai-pod.sh up|down|restart [configmap]     configmap: file of assisted-installer/ (default configmap.yml,
#                                                     configmap-okd.yml for OKD, docs/11-okd-sno.md)
#
# Same as: cd assisted-installer && podman play kube --configmap configmap.yml pod.yml
# except that SERVICE_BASE_URL, the URL the discovery agents of the nodes call back, is taken from AI_URL
# (config/lab.env: http://<LAB_SUBNET_PREFIX>.1:8090). On the reference host it is the value of the file.
# The pod keeps nothing: down forgets every cluster, up downloads the ISOs again (docs/00-lab-setup.md).
set -euo pipefail
source "$(dirname "$0")/lib/common.sh"
source "$REPO_DIR/config/lab.env"

ACTION=${1:-}
CM_FILE="$REPO_DIR/assisted-installer/${2:-configmap.yml}"
[ -f "$CM_FILE" ] || die "configmap not found: $CM_FILE"
POD="$REPO_DIR/assisted-installer/pod.yml"

up() {
  local cm
  cm=$(mktemp --suffix=.yml)
  trap 'rm -f "$cm"' RETURN
  sed -E "s#^(\s*SERVICE_BASE_URL:).*#\1 $AI_URL#" "$CM_FILE" > "$cm"
  log "Starting the Assisted Installer: $(basename "$CM_FILE"), SERVICE_BASE_URL=$AI_URL"
  podman play kube --configmap "$cm" "$POD" >/dev/null
  log "Pod started. The image-service downloads every ISO of OS_IMAGES first: GET $AI_URL/ready, $IMAGE_SERVICE_URL/health"
}

down() {
  log "Stopping the Assisted Installer (it forgets every cluster it holds)"
  podman play kube --down "$POD" >/dev/null 2>&1 || true
}

case "$ACTION" in
  up) up ;;
  down) down ;;
  restart) down; up ;;
  *) die "usage: $0 up|down|restart [configmap]" ;;
esac
