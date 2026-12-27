#!/usr/bin/env bash
# Mirrors an image set (imageset-<set>.yaml) into the registry with oc-mirror v2 (mirror to mirror), then copies the
# cluster resources it writes (IDMS, ITMS, CatalogSource, release signatures, UpdateService) to
# $AIRGAP_DIR/cluster-resources/<set>: MIRROR_RESOURCES_DIR of config/local.env points there.
#
#   airgap/mirror.sh hub|spoke|spoke-5.0|all [--dry-run]       spoke = 4.22; all = hub and spoke-5.0
#
# A run is rerun until it ends without error (MIRROR_TRIES, 2 min apart): each rerun resumes, the images already in
# the registry are skipped. Seen in the lab (docs/14-disconnected.md, troubleshooting):
#  - "tls: bad record MAC" during uploads: much rarer with HTTP/1.1 (GODEBUG=http2client=0) and 4 images at a time;
#  - CDN edges of quay.io / access.redhat.com that do not answer, transient errors of the signature server;
#  - a complete set rerun re-reads every signature and can fail on them: the set is marked done (.done-<set>).
# REMOVE_SIGNATURES lists the sets copied without their sigstore signatures (default the spokes: the signature server
# answered 500 instead of 404 for many operator images; OpenShift does not check them by default).
# Long run (hours, about 475 GB for both sets): start it as a unit, e.g.
#   systemd-run --unit airgap-mirror --setenv HOME=/root airgap/mirror.sh all       (oc-mirror needs HOME)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/../config/local.env" ] && source "$HERE/../config/local.env"
source "$HERE/airgap.env"
OC_MIRROR=${OC_MIRROR:-$AIRGAP_DIR/tools/oc-mirror}
MIRROR_TRIES=${MIRROR_TRIES:-60}
REMOVE_SIGNATURES=${REMOVE_SIGNATURES:-spoke spoke-5.0}
SETS=${1:-}; DRY=""; [ "${2:-}" = --dry-run ] && DRY=--dry-run
case "$SETS" in hub|spoke|spoke-5.0) ;; all) SETS="hub spoke-5.0" ;; *) echo "usage: $0 hub|spoke|spoke-5.0|all [--dry-run]" >&2; exit 2 ;; esac
[ -x "$OC_MIRROR" ] || { echo "oc-mirror not found: $OC_MIRROR (mirror.openshift.com clients/ocp/<version>/oc-mirror.tar.gz)" >&2; exit 1; }
[ -s "$AIRGAP_DIR/auth.json" ] || { echo "$AIRGAP_DIR/auth.json not found: airgap/setup-registry.sh first" >&2; exit 1; }
export HOME=${HOME:-/root} GODEBUG=http2client=0
W=$AIRGAP_DIR/oc-mirror; mkdir -p "$W"
for s in $SETS; do
  if [ -z "$DRY" ] && [ -f "$W/.done-$s" ]; then echo "$s: already complete ($W/.done-$s), skipped"; continue; fi
  extra=""; [[ " $REMOVE_SIGNATURES " == *" $s "* ]] && extra=--remove-signatures
  for try in $(seq 1 "$MIRROR_TRIES"); do
    "$OC_MIRROR" --v2 -c "$HERE/imageset-$s.yaml" --workspace "file://$W/ws-$s" --authfile "$AIRGAP_DIR/auth.json" \
      --retry-times 10 --parallel-images 4 $extra $DRY "docker://$REGISTRY_HOST:8443/$MIRROR_PATH" > "$W/mirror-$s.log" 2>&1
    rc=$?
    sum=$(sed 's/\x1b\[[0-9;]*m//g' "$W/mirror-$s.log" | grep -oE '[0-9]+ / [0-9]+ (release|operator|additional) images' | tr '\n' ' ')
    echo "$(date +%F_%T) $s try=$try rc=$rc $sum" | tee -a "$W/mirror.log"
    [ $rc = 0 ] && break
    cp "$W/mirror-$s.log" "$W/mirror-$s.fail-$try.log"
    sleep 120
  done
  [ $rc = 0 ] || { echo "$s: still failing after $MIRROR_TRIES tries: $W/mirror-$s.log" >&2; exit 1; }
  [ -n "$DRY" ] && { echo "$s: $(wc -l < "$W/ws-$s/working-dir/dry-run/mapping.txt") images to mirror"; continue; }
  touch "$W/.done-$s"
  mkdir -p "$AIRGAP_DIR/cluster-resources/$s"
  cp -a "$W/ws-$s/working-dir/cluster-resources/." "$AIRGAP_DIR/cluster-resources/$s/"
  echo "$s: complete, cluster resources in $AIRGAP_DIR/cluster-resources/$s"
done
