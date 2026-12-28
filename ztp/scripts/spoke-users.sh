#!/usr/bin/env bash
# Creates the users of the workspaces on a spoke (README part 22): a random password per user, kept on the host in
# credentials/users-<spoke> (mode 600, "user password" per line), and the htpasswd file of the identity provider
# lab-users (policies/waas.yaml) as the Secret htpass-secret of openshift-config on the spoke. Nothing goes to Git;
# the passwords are never printed. Run it again with more users: existing passwords are kept.
#
# Usage: scripts/spoke-users.sh <spoke> [user...]          default: every user who has a workspace in Git (waas/users/*.yaml)
#        scripts/spoke-users.sh <spoke> --check            exit 0 = each of them has a login on the spoke, 1 = names those who do not
# Variables: CREDS_DIR (default /opt/assisted-installer-deepdive). Needs htpasswd (httpd-tools).
set -euo pipefail
SPOKE=${1:?usage: $0 <spoke> [user...]}; shift
mapfile -t DECLARED < <(sed -nE 's/^user: *([a-z0-9._-]+).*/\1/p' "$(dirname "$(readlink -f "$0")")"/../waas/users/*.yaml)
CHECK=; [ "${1:-}" = --check ] && { CHECK=1; shift; }
[ $# -gt 0 ] || set -- "${DECLARED[@]}"
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
KUBE=$CREDS/kube/config-$SPOKE
FILE=$CREDS/credentials/users-$SPOKE
[ -s "$KUBE" ] || { echo "no kubeconfig $KUBE: scripts/spoke-credentials.sh $SPOKE" >&2; exit 1; }
if [ -n "$CHECK" ]; then
  have=$(oc --kubeconfig "$KUBE" --request-timeout=10s -n openshift-config get secret htpass-secret -o jsonpath='{.data.htpasswd}' 2>/dev/null | base64 -d | cut -d: -f1) || true
  miss=$(printf '%s\n' "${DECLARED[@]}" | grep -vxF -f <(echo "${have:--}") | paste -sd' ' || true)
  [ -z "$miss" ] && { echo "OK    every user with a workspace has a login on $SPOKE"; exit 0; }
  echo "KO    workspace without a login on $SPOKE: $miss; fix: scripts/spoke-users.sh $SPOKE"; exit 1
fi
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
