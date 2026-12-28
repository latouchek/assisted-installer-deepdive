#!/usr/bin/env bash
# Mirrors the OKD lab (ztp/README.md part 18) into the registry of the lab and writes its cluster resources to
# $AIRGAP_DIR/cluster-resources/okd (MIRROR_RESOURCES_DIR and ZTP_MIRROR_RESOURCES_DIRS of an OKD hub):
#   1. the OKD releases (OKD_RELEASES) with oc adm release mirror: oc-mirror's type okd reads an update graph endpoint
#      (origin-release.ci.openshift.org) that answers 503, and the release images are all we need from it;
#   2. the operator catalog of the lab and its images, the images outside any catalog (airgap/imageset-okd.yaml), with
#      oc-mirror v2;
#   3. idms-okd-release.yaml (from the mirror instructions of oc adm release mirror), and the IDMS, ITMS and
#      CatalogSource of oc-mirror, side by side.
# Each step is rerun until it succeeds (TLS errors seen with the registry of the lab, docs/14). Long: run it as a unit,
#   systemd-run --unit airgap-okd-mirror --setenv HOME=/root $PWD/airgap/mirror-okd.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
OKD_RELEASES=${OKD_RELEASES:-5.0.0-okd-scos.10 4.22.0-okd-scos.10}
OC_MIRROR=${OC_MIRROR:-$AIRGAP_DIR/tools/oc-mirror}
TRIES=${TRIES:-20}
export HOME=${HOME:-/root} GODEBUG=http2client=0
W=$AIRGAP_DIR/okd-mirror; R=$AIRGAP_DIR/cluster-resources/okd
mkdir -p "$W" "$R"
REG=$REGISTRY_HOST:8443/$MIRROR_PATH

# 1. Releases
for rel in $OKD_RELEASES; do
  for try in $(seq 1 "$TRIES"); do
    # --keep-manifest-list: the release references some components (the node image of OKD 4.22) by the digest of a
    # manifest list; without it only the image of the architecture is copied, and the node never finds its image
    oc adm release mirror -a "$AIRGAP_DIR/auth.json" --max-per-registry=3 --keep-manifest-list=true \
      --from="quay.io/okd/scos-release:$rel" --to="$REG/okd/release" \
      --to-release-image="$REG/okd/release-images:$rel" --print-mirror-instructions=idms > "$W/release-$rel.log" 2>&1
    rc=$?; echo "$(date +%T) release $rel try=$try rc=$rc"
    [ $rc = 0 ] && break; sleep 60
  done
  [ $rc = 0 ] || { echo "release $rel: still failing, $W/release-$rel.log" >&2; exit 1; }
done
# The mirror instructions are the same for every release (quay.io/okd/scos-release and scos-content): keep the last
/usr/bin/python3 -I - "$W/release-${OKD_RELEASES##* }.log" "$R/idms-okd-release.yaml" <<'PY'
import sys, yaml
text = open(sys.argv[1]).read()
start = text.index("apiVersion: config.openshift.io/v1")
docs = [d for d in yaml.safe_load_all(text[start:]) if d and d.get("kind") == "ImageDigestMirrorSet"]
for d in docs:
    d["metadata"] = {"name": "okd-release"}
open(sys.argv[2], "w").write(yaml.safe_dump_all(docs, sort_keys=False))
print("IDMS of the releases:", [m["source"] for d in docs for m in d["spec"]["imageDigestMirrors"]])
PY

# 2. Catalog of the lab, images outside any catalog
for try in $(seq 1 "$TRIES"); do
  "$OC_MIRROR" --v2 -c "$HERE/imageset-okd.yaml" --workspace "file://$W/ws" --authfile "$AIRGAP_DIR/auth.json" \
    --retry-times 10 --parallel-images 4 "docker://$REG" > "$W/operators.log" 2>&1
  rc=$?; echo "$(date +%T) catalog and images try=$try rc=$rc"
  [ $rc = 0 ] && break; sleep 120
done
[ $rc = 0 ] || { echo "oc-mirror: still failing, $W/operators.log" >&2; exit 1; }
cp -a "$W/ws/working-dir/cluster-resources/." "$R/"
echo "Cluster resources of the OKD lab in $R: $(ls "$R" | tr '\n' ' ')"
