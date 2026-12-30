#!/usr/bin/env bash
# Builds vLLM for the Radeon card of the lab and puts it in the registry of the cluster (docs/19-card-swap.md). Start it with scripts/detached.sh.
#
# Usage: ztp/hci/vllm-amd/build.sh [cluster]          builds on this host (60 GB of disk, 20 GB of memory at most), then pushes
#        ztp/hci/vllm-amd/build.sh [cluster] --push   pushes the image already built
# Variables: CREDS_DIR, GFX (gfx1030: the chip, from rocminfo or amd-card-test.sh), JOBS (8)
set -euo pipefail
D=$(dirname "$(readlink -f "$0")"); C=${1:-hci-cluster}; GFX=${GFX:-gfx1030}; TAG=0.26.0-$GFX; IMG=localhost/vllm-amd:$TAG; NS=gpu-models
export KUBECONFIG=${CREDS_DIR:-/opt/assisted-installer-deepdive}/kube/config-$C
log() { printf '%s %s\n' "$(date +%T)" "$*"; }; die() { log "KO: $*" >&2; exit 1; }
if [ "${2:-}" != --push ]; then
  [ "$(df --output=avail -BG /var/lib/containers | tail -1 | tr -dc 0-9)" -ge 100 ] || die "less than 100 GB free in /var/lib/containers"
  log "1. build for $GFX"; nice podman build --memory 20g --build-arg GFX="$GFX" --build-arg JOBS="${JOBS:-8}" -t "$IMG" "$D"
  log "2. check"; podman run --rm --network none --entrypoint python "$IMG" -c '
import amdsmi, torch, triton, vllm, vllm._C
print("vllm", vllm.__version__, "torch", torch.__version__, "triton", triton.__version__)
assert triton.__version__.startswith("3.6.")' || die "the image does not load vLLM"
fi
# a full registry answers HTTP 500, "disk quota exceeded" is only in its log
free=$(oc -n openshift-image-registry exec deploy/image-registry -- df --output=avail -BG /registry | tail -1 | tr -dc 0-9)
[ "$free" -ge 12 ] || die "$free GB free in the registry of the cluster, 12 needed: enlarge it (online, nothing is lost, it cannot be made smaller again): oc -n openshift-image-registry patch pvc image-registry-storage --type=merge -p '{\"spec\":{\"resources\":{\"requests\":{\"storage\":\"<size>Gi\"}}}}'"
log "3. push"; W=$(mktemp -d); umask 077; trap 'rm -rf "$W"' EXIT
R=$(oc -n openshift-image-registry get route default-route -o jsonpath='{.spec.host}'); mkdir "$W/ca"
oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > "$W/ca/ca.crt"
oc -n $NS create token builder --duration=1h | podman login --authfile "$W/auth" --cert-dir "$W/ca" -u builder --password-stdin "$R" >/dev/null
podman push -q --authfile "$W/auth" --cert-dir "$W/ca" "$IMG" "$R/$NS/vllm-amd:$TAG"
log "OK: $(oc -n $NS get istag "vllm-amd:$TAG" -o jsonpath='{.image.dockerImageReference}')"
