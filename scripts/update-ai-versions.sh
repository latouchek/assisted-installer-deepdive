#!/usr/bin/env bash
# Updates the OpenShift versions the Assisted Installer offers (assisted-installer/configmap.yml):
# for each minor version, the latest release of a channel and the latest RHCOS live ISO, both read
# from mirror.openshift.com. Then, with --restart, restarts the pod, which also pulls the newest
# Assisted Installer images (imagePullPolicy: Always in pod.yml).
#
# Usage: scripts/update-ai-versions.sh [options] [minor...]
#   minor...             versions to offer, e.g. 4.21 4.22 5.0 (default: the ones in configmap.yml)
#   -d, --default <x.y>  default version (default: the current default if still listed, else the first)
#   -c, --channel <name> release channel: stable (default), fast or candidate
#   -n, --dry-run        print the new lists, change nothing
#   --restart            restart the Assisted Installer pod afterwards. Refused if it holds clusters:
#                        the pod has no persistent volume, a restart forgets them.
# Examples:
#   scripts/update-ai-versions.sh -n                     # what would change
#   scripts/update-ai-versions.sh --restart              # same versions, latest z-streams, restart
#   scripts/update-ai-versions.sh -d 4.22 4.21 4.22 5.0  # 4.22 becomes the default
set -o pipefail
source "$(dirname "$(readlink -f "$0")")/lib/common.sh"
source "$REPO_DIR/config/lab.env"

MIRROR="${MIRROR:-https://mirror.openshift.com/pub/openshift-v4/x86_64}"
CM="$REPO_DIR/assisted-installer/configmap.yml"
POD="$REPO_DIR/assisted-installer/pod.yml"
CHANNEL=stable; DEFAULT=""; DRY=0; RESTART=0; MINORS=()
while [ $# -gt 0 ]; do
  case "$1" in
    -d|--default) DEFAULT=$2; shift ;;
    -c|--channel) CHANNEL=$2; shift ;;
    -n|--dry-run) DRY=1 ;;
    --restart) RESTART=1 ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) MINORS+=("$1") ;;
  esac
  shift
done

# Current lists, read from the ConfigMap
[ -n "$PY3" ] || die "no python3 with PyYAML found (dnf install python3-pyyaml, or set PYTHON=/path/to/python3)"
current() { "$PY3" -I - "$CM" "$1" <<'PY'
import json, sys, yaml
print(json.dumps(json.loads(yaml.safe_load(open(sys.argv[1]))["data"][sys.argv[2]])))
PY
}
CUR_REL=$(current RELEASE_IMAGES) || die "cannot read RELEASE_IMAGES in $CM"
CUR_OS=$(current OS_IMAGES) || die "cannot read OS_IMAGES in $CM"
[ ${#MINORS[@]} -gt 0 ] || mapfile -t MINORS < <(jq -r '.[].openshift_version' <<<"$CUR_REL")
CUR_DEFAULT=$(jq -r '.[] | select(.default == true) | .openshift_version' <<<"$CUR_REL")
if [ -z "$DEFAULT" ]; then
  DEFAULT=${MINORS[0]}
  for m in "${MINORS[@]}"; do [ "$m" = "$CUR_DEFAULT" ] && DEFAULT=$m; done
fi
[[ " ${MINORS[*]} " == *" $DEFAULT "* ]] || die "default $DEFAULT is not in the list: ${MINORS[*]}"

OS_IMAGES="[]"; RELEASE_IMAGES="[]"
for m in "${MINORS[@]}"; do
  [[ "$m" =~ ^[0-9]+\.[0-9]+$ ]] || die "'$m': expected a minor version such as 4.21"
  # Latest release of the channel
  REL=$(curl -sf -m 20 "$MIRROR/clients/ocp/$CHANNEL-$m/release.txt" | awk '/^Name:/{print $2; exit}')
  [ -n "$REL" ] || die "$m: no release in channel $CHANNEL-$m ($MIRROR/clients/ocp/$CHANNEL-$m/release.txt)"
  # Latest RHCOS live ISO of this minor and its build id (the 'version' field of OS_IMAGES)
  LISTING=$(curl -sf -m 20 "$MIRROR/dependencies/rhcos/$m/latest/") || die "$m: no RHCOS directory on the mirror"
  ISO=$(grep -oE "rhcos-$m\.[0-9]+-x86_64-live-iso\.x86_64\.iso" <<<"$LISTING" | head -1)
  [ -n "$ISO" ] || die "$m: no RHCOS live ISO in $MIRROR/dependencies/rhcos/$m/latest/"
  Z=${ISO#rhcos-}; Z=${Z%%-x86_64*}                 # 4.21.41
  # Versioned directory rather than latest/: the URL stays valid after the next RHCOS release
  ISO_URL="$MIRROR/dependencies/rhcos/$m/$Z/$ISO"
  RHCOS=$(curl -sf -m 20 "$MIRROR/dependencies/rhcos/$m/$Z/rhcos-id.txt" | tr -d '[:space:]')
  [ -n "$RHCOS" ] || die "$m: no rhcos-id.txt"
  # One unreachable URL stops the image-service at startup: check it now
  [ "$(curl -s -m 20 -o /dev/null -I -w '%{http_code}' "$ISO_URL")" = 200 ] || die "$m: ISO not reachable: $ISO_URL"
  log "$m: release $REL ($CHANNEL), RHCOS ISO $Z ($RHCOS)$([ "$m" = "$DEFAULT" ] && echo ', default')"
  OS_IMAGES=$(jq -c --arg m "$m" --arg u "$ISO_URL" --arg v "$RHCOS" \
    '. + [{openshift_version: $m, cpu_architecture: "x86_64", url: $u, version: $v}]' <<<"$OS_IMAGES")
  RELEASE_IMAGES=$(jq -c --arg m "$m" --arg r "$REL" --argjson d "$([ "$m" = "$DEFAULT" ] && echo true || echo false)" \
    '. + [{openshift_version: $m, cpu_architecture: "x86_64", cpu_architectures: ["x86_64"],
           url: "quay.io/openshift-release-dev/ocp-release:\($r)-x86_64", version: $r}
          + (if $d then {default: true} else {} end)]' <<<"$RELEASE_IMAGES")
done

# minor: release, RHCOS ISO (z-stream from the URL), default flag
summary() { jq -rn --argjson rel "$1" --argjson os "$2" '$rel[] | .openshift_version as $m
  | "  \($m): release \(.version), ISO \([$os[] | select(.openshift_version == $m) | .url | capture("rhcos-(?<z>[0-9.]+)-").z][0] // "none")\(if .default then " (default)" else "" end)"'; }
echo "--- before"; summary "$CUR_REL" "$CUR_OS"
echo "--- after";  summary "$RELEASE_IMAGES" "$OS_IMAGES"
[ $DRY = 1 ] && { echo "dry run: $CM not changed"; exit 0; }

# Rewrite only the two lines, keeping the rest of the file as it is
"$PY3" -I - "$CM" "$OS_IMAGES" "$RELEASE_IMAGES" <<'PY'
import re, sys
path, os_images, release_images = sys.argv[1:4]
text = open(path).read()
for key, value in (("OS_IMAGES", os_images), ("RELEASE_IMAGES", release_images)):
    text, n = re.subn(rf"^(\s*{key}: ).*$", lambda m: f"{m.group(1)}'{value}'", text, count=1, flags=re.M)
    if n != 1:
        sys.exit(f"{key} not found in {path}")
open(path, "w").write(text)
PY
[ $? = 0 ] || die "could not update $CM"
log "Updated $CM"

if [ $RESTART = 0 ]; then
  echo "Restart the pod to use it (it forgets every cluster it holds):"
  echo "  cd assisted-installer && podman play kube --down pod.yml && podman play kube --configmap configmap.yml pod.yml"
  exit 0
fi
if ai_ready; then
  N=$(curl -s "$API/clusters" | jq length)
  [ "${N:-0}" = 0 ] || die "the Assisted Installer holds $N cluster(s): destroy them first (scripts/destroy-cluster.sh), or restart by hand"
fi
log "Restarting the Assisted Installer pod (new images are pulled)"
(cd "$REPO_DIR/assisted-installer" && podman play kube --down pod.yml >/dev/null 2>&1; podman play kube --configmap configmap.yml pod.yml) \
  || die "podman play kube failed"
# The image-service downloads every ISO of OS_IMAGES before it answers
wait_for 1200 "image-service ready (ISO downloads)" \
  bash -c "[ \"\$(curl -s -m5 -o /dev/null -w '%{http_code}' $IMAGE_SERVICE_URL/health)\" = 200 ]" \
  || die "image-service not ready: podman logs assisted-installer-image-service"
wait_for 300 "assisted-service ready" ai_ready || die "assisted-service not ready: podman logs assisted-installer-service"
log "Versions offered: $(curl -s "$API/openshift-versions" | jq -r 'to_entries | map(.key + (if .value.default then "*" else "" end)) | join(" ")')"
podman images --format '  {{.Repository}}:{{.Tag}} built {{.CreatedSince}}' | grep edge-infrastructure
