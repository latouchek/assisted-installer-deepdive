#!/usr/bin/env bash
# Updates a cluster to the latest recommended version of its channel, and waits until the update is done.
# Run by day2.sh first (DAY2_UPDATE=latest, the default): a new cluster never stays on the release the
# Assisted Installer offered, which is often a few z-streams old. Can be run again at any time.
#
# Usage: scripts/update-cluster.sh <topology> [--to <version>] [--channel <channel>] [--dry-run]
#   --to        a given version instead of the latest recommended one
#   --channel   change the channel first (stable-5.0, fast-4.22, eus-4.22...)
#   --dry-run   print the current version, the channel and the target, change nothing
# Variable: UPDATE_TIMEOUT (seconds, default 5400).
#
# Same as: oc adm upgrade                   (recommended updates of the channel)
#          oc adm upgrade --to=<version>    (then the ClusterVersion history shows the progress)
set -euo pipefail
SCRIPTS="$(dirname "$(readlink -f "$0")")"
source "$SCRIPTS/lib/common.sh"
TOPO=${1:-}
[ -n "$TOPO" ] || { sed -n '2,13p' "$0"; exit 2; }
shift
load_config "$TOPO"
export KUBECONFIG="${KUBECONFIG:-$KUBE_DIR/config-$CLUSTER_NAME}"
TO="" CHANNEL="" DRY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --to) TO=$2; shift 2 ;;
    --channel) CHANNEL=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) die "unknown option $1" ;;
  esac
done
oc whoami >/dev/null 2>&1 || die "oc is not logged in (KUBECONFIG=$KUBECONFIG)"

cv() { oc get clusterversion version -o jsonpath="$1"; }
if [ -n "$CHANNEL" ] && [ "$(cv '{.spec.channel}')" != "$CHANNEL" ]; then
  [ $DRY = 1 ] && log "would set channel $CHANNEL" || { oc adm upgrade channel "$CHANNEL" >/dev/null; log "channel: $CHANNEL"; }
fi

# The cluster asks the update service of Red Hat for its graph a few minutes after the installation
retrieved() { [ "$(cv '{.status.conditions[?(@.type=="RetrievedUpdates")].status}')" = True ]; }
wait_for 600 "update graph retrieved (RetrievedUpdates)" retrieved \
  || die "the cluster cannot read the update graph: $(cv '{.status.conditions[?(@.type=="RetrievedUpdates")].message}')"

CURRENT=$(cv '{.status.desired.version}')
if [ -z "$TO" ]; then
  # availableUpdates holds the recommended updates only (not the conditional ones)
  TO=$(oc get clusterversion version -o json \
       | jq -r '[.status.availableUpdates[]?.version] | sort_by(split(".") | map(tonumber)) | last // empty')
fi
log "$CLUSTER_NAME: version $CURRENT, channel $(cv '{.spec.channel}'), target ${TO:-$CURRENT}"
if [ -z "$TO" ] || [ "$TO" = "$CURRENT" ]; then
  log "Already on the latest recommended version: nothing to do"
  exit 0
fi
[ $DRY = 1 ] && exit 0

oc adm upgrade --to="$TO" >/dev/null
log "Update $CURRENT -> $TO started (SNO: the API is down while the node reboots)"
done_to() {
  [ "$(cv '{.status.history[0].version}')" = "$TO" ] && [ "$(cv '{.status.history[0].state}')" = Completed ]
}
wait_for "${UPDATE_TIMEOUT:-5400}" "update to $TO completed (ClusterVersion history)" done_to \
  || die "update to $TO not completed: $(cv '{.status.conditions[?(@.type=="Progressing")].message}')"
log "$CLUSTER_NAME on $TO"
