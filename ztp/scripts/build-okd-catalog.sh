#!/usr/bin/env bash
# Builds the operator catalog of the OKD lab (okd/catalog/okd-lab-operators.yaml, an opm basic template) into a
# catalog image and pushes it (part 18). Run on a host with podman, opm and the credentials of the registry.
#   scripts/build-okd-catalog.sh [image]     default registry.lab.test:8443/mirror/okd/okd-lab-operators:v1
# Variables: OPM (default opm, or /opt/airgap/tools/opm), AUTH_FILE (default /opt/airgap/auth.json).
set -euo pipefail
cd "$(dirname "$0")/.."
IMAGE=${1:-registry.lab.test:8443/mirror/okd/okd-lab-operators:v1}
OPM=${OPM:-$(command -v opm || echo /opt/airgap/tools/opm)}
AUTH_FILE=${AUTH_FILE:-/opt/airgap/auth.json}
[ -x "$OPM" ] || { echo "opm not found (mirror.openshift.com clients/ocp/<version>/opm-linux.tar.gz)" >&2; exit 1; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/okd-lab-operators"
"$OPM" alpha render-template basic okd/catalog/okd-lab-operators.yaml -o yaml > "$W/okd-lab-operators/catalog.yaml"
"$OPM" validate "$W/okd-lab-operators"
( cd "$W" && "$OPM" generate dockerfile okd-lab-operators >/dev/null )
podman build -q -t "$IMAGE" -f "$W/okd-lab-operators.Dockerfile" "$W" >/dev/null
podman push -q --authfile "$AUTH_FILE" "$IMAGE"
echo "Catalog image: $IMAGE ($(skopeo inspect --authfile "$AUTH_FILE" --format '{{.Digest}}' "docker://$IMAGE"))"
/usr/bin/python3 -I -c 'import sys, yaml; print("Packages:", *[d["name"] for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("schema") == "olm.package"])' "$W/okd-lab-operators/catalog.yaml"
