#!/usr/bin/env bash
# Stores the credentials of a spoke next to those of the hub, with the same names:
#   <dir>/kube/config-<spoke>        admin kubeconfig       (Secret <spoke>-admin-kubeconfig on the hub)
#   <dir>/credentials/pwd-<spoke>    kubeadmin password     (Secret <spoke>-admin-password on the hub)
# <dir> is the assisted-installer-deepdive repository, where the hub keeps kube/config-hub-cluster and
# credentials/pwd-hub-cluster; both folders are ignored by Git there. Files are readable by root only.
#
# Usage: scripts/spoke-credentials.sh [spoke]            default: spoke03
#        scripts/spoke-credentials.sh <spoke> --remove   delete the files of a removed spoke
# Variable: CREDS_DIR (default /opt/assisted-installer-deepdive). The hub: KUBECONFIG when it is set,
# otherwise <dir>/kube/config-hub-cluster.
set -euo pipefail
SPOKE=${1:-spoke03}
ACTION=${2:-}
DIR=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$DIR/kube/config-$SPOKE
PWD_FILE=$DIR/credentials/pwd-$SPOKE

if [ "$ACTION" = --remove ]; then
  rm -f "$KUBE" "$PWD_FILE"
  echo "Removed $KUBE and $PWD_FILE"
  exit 0
fi

export KUBECONFIG=${KUBECONFIG:-$DIR/kube/config-hub-cluster}   # the hub, also in a shell without it
oc whoami >/dev/null 2>&1 || { echo "oc is not logged in to the hub (KUBECONFIG)" >&2; exit 1; }
oc -n "$SPOKE" get secret "$SPOKE"-admin-kubeconfig >/dev/null 2>&1 \
  || { echo "no Secret $SPOKE-admin-kubeconfig on the hub: is $SPOKE installed?" >&2; exit 1; }

install -d -m 755 "$DIR/kube" "$DIR/credentials"
umask 077
oc -n "$SPOKE" extract secret/"$SPOKE"-admin-kubeconfig --keys=kubeconfig --to=- > "$KUBE.tmp" 2>/dev/null
oc -n "$SPOKE" extract secret/"$SPOKE"-admin-password --keys=password --to=- 2>/dev/null | tr -d "\n" > "$PWD_FILE.tmp"   # same format as the hub: no newline
mv -f "$KUBE.tmp" "$KUBE"
mv -f "$PWD_FILE.tmp" "$PWD_FILE"

API=$(oc --kubeconfig "$KUBE" whoami --show-server)
CONSOLE=$(oc --kubeconfig "$KUBE" whoami --show-console 2>/dev/null || true)
oc --kubeconfig "$KUBE" get clusterversion version -o jsonpath='{.status.desired.version}' >/dev/null \
  || { echo "the kubeconfig does not answer: $API" >&2; exit 1; }
echo "kubeconfig: $KUBE ($API)"
echo "password:   $PWD_FILE (user kubeadmin)"
[ -n "$CONSOLE" ] && echo "console:    $CONSOLE"
echo "Use it:     export KUBECONFIG=$KUBE"
