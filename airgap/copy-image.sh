#!/usr/bin/env bash
# Copies one image into the mirror registry, by digest, with the tag oc-mirror would give it (sha256-<digest>):
#   airgap/copy-image.sh registry.redhat.io/openshift-service-mesh/istio-pilot-rhel9@sha256:0da1...
# For an image missing from the mirror until the next airgap/mirror.sh run (add it to the image set too).
# Quay removes the manifests that no tag references: an image pushed by digest only disappears within hours.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
SRC=${1:-}
[[ "$SRC" == *@sha256:* ]] || { echo "usage: $0 <registry>/<repo>@sha256:<digest>" >&2; exit 2; }
repo=${SRC%@*}; digest=${SRC#*@sha256:}; path=${repo#*/}
DST="$REGISTRY_HOST:8443/$MIRROR_PATH/$path"
export GODEBUG=http2client=0
skopeo copy --all --preserve-digests --remove-signatures --authfile "$AIRGAP_DIR/auth.json" \
  "docker://$SRC" "docker://$DST:sha256-$digest"
skopeo inspect --raw --authfile "$AIRGAP_DIR/auth.json" "docker://$DST@sha256:$digest" >/dev/null
echo "$DST@sha256:$digest (tag sha256-$digest)"
