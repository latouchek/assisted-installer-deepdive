#!/usr/bin/env bash
# Creates the users of the workspaces on a spoke (README part 22): a random password per user, kept on the host in
# credentials/users-<spoke> (mode 600, "user password" per line), and the htpasswd file of the identity provider
# lab-users (policies/waas.yaml) as the Secret htpass-secret of openshift-config on the spoke. Nothing goes to Git;
# the passwords are never printed. Run it again with more users: existing passwords are kept.
#
# Usage: scripts/spoke-users.sh <spoke> <user>...          e.g. scripts/spoke-users.sh spoke03 alice bob carol
# Variables: CREDS_DIR (default /opt/assisted-installer-deepdive). Needs htpasswd (httpd-tools).
set -euo pipefail
SPOKE=${1:?usage: $0 <spoke> <user>...}; shift
[ $# -gt 0 ] || { echo "usage: $0 <spoke> <user>..." >&2; exit 1; }
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$CREDS/kube/config-$SPOKE
FILE=$CREDS/credentials/users-$SPOKE
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }
command -v htpasswd >/dev/null || { echo "htpasswd missing (dnf install httpd-tools)" >&2; exit 1; }
umask 077; touch "$FILE"
for u in "$@"; do
  grep -q "^$u " "$FILE" || printf '%s %s\n' "$u" "$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16)" >> "$FILE"
done
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
while read -r u p; do htpasswd -B -b "$WORK/htpasswd" "$u" "$p" 2>/dev/null || htpasswd -c -B -b "$WORK/htpasswd" "$u" "$p" 2>/dev/null; done < "$FILE"
oc --kubeconfig "$KUBE" -n openshift-config create secret generic htpass-secret --from-file=htpasswd="$WORK/htpasswd" \
  --dry-run=client -o yaml | oc --kubeconfig "$KUBE" apply --server-side --force-conflicts --field-manager=spoke-users -f - >/dev/null
echo "Users of $SPOKE: $(awk '{print $1}' "$FILE" | tr '\n' ' ')(passwords in $FILE)"
