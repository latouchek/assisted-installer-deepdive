#!/usr/bin/env bash
# One administrator login for every cluster of the lab, chosen once: user and password in credentials/lab-admin of this host (mode
# 600, "user password", never in Git). The hub gets it from this script; the spokes, present and future, from the policy lab-admin
# (policies/lab-admin.yaml), which reads the hash on the hub. kubeadmin stays, as a way in when this one fails.
#
# Usage: scripts/lab-admin.sh set [user]     asks for the password (typed, not shown), default user admin, then applies it.
#                                            To be run by a person: an agent must not know the password
#        scripts/lab-admin.sh                applies the file (scripts/prepare-hub.sh does it on a new hub); can be run again
#        scripts/lab-admin.sh --check        logs in to the hub and to each installed spoke with it; exit code = clusters that refuse
# Variables: CREDS_DIR (default /opt/assisted-installer-deepdive). Needs htpasswd (httpd-tools, apache2-utils).
# The user must not be one of scripts/spoke-users.sh: two identity providers cannot hold the same name.
set -euo pipefail
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
FILE=$CREDS/credentials/lab-admin
hub() { oc --kubeconfig "$CREDS/kube/config-hub-cluster" --request-timeout=15s "$@"; }
die() { echo "$*" >&2; exit 1; }
umask 077
MODE=${1:-apply}

if [ "$MODE" = set ]; then
  U=${2:-admin}
  [[ "$U" =~ ^[a-z][a-z0-9._-]*$ ]] && [ "$U" != kubeadmin ] || die "user: lower case letters and digits, not kubeadmin"
  grep -qs "^$U " "$CREDS"/credentials/users-* && die "$U is already a user of the workspaces (credentials/users-*): choose another"
  [ -t 0 ] || die "run it in a terminal: it asks for the password"
  read -r -s -p "Password of $U: " P; echo; read -r -s -p "Again: " P2; echo
  [ -n "$P" ] && [ "$P" = "$P2" ] || die "empty, or not the same twice: nothing changed"
  [[ "$P" != *[[:space:]]* ]] && [ "$(printf %s "$P" | wc -c)" -le 72 ] || die "no space, 72 bytes at most"
  mkdir -p "$CREDS/credentials"; printf '%s %s\n' "$U" "$P" > "$FILE"
  MODE=apply
fi
[ -s "$FILE" ] || die "no $FILE: scripts/lab-admin.sh set, in a terminal"
read -r U P < "$FILE"

if [ "$MODE" = --check ]; then
  W=$(mktemp -d); trap 'rm -rf "$W"' EXIT; bad=0
  for c in hub-cluster $(hub get managedcluster -l 'local-cluster!=true' -o jsonpath='{.items[*].metadata.name}'); do
    [ -s "$CREDS/kube/config-$c" ] || { echo "INFO  $c: no kubeconfig here (scripts/spoke-credentials.sh $c)"; continue; }
    api=$(oc --kubeconfig "$CREDS/kube/config-$c" whoami --show-server)
    # the login service restarts for 1-2 min after a change: before that, a refusal means nothing
    oc --kubeconfig "$CREDS/kube/config-$c" -n openshift-authentication rollout status deploy/oauth-openshift --timeout=150s >/dev/null 2>&1 || true
    if oc login --kubeconfig "$W/$c" -u "$U" -p "$P" "$api" --insecure-skip-tls-verify=true >/dev/null 2>&1 \
       && [ "$(oc --kubeconfig "$W/$c" auth can-i '*' '*' -A 2>/dev/null)" = yes ]; then
      echo "OK    $c: $U logs in, administrator"; oc --kubeconfig "$W/$c" logout >/dev/null 2>&1 || true
    else echo "KO    $c: $U is refused, or is not an administrator"; bad=$((bad + 1)); fi
  done
  exit $bad
fi
[ "$MODE" = apply ] || die "usage: $0 [set [user] | --check]"

command -v htpasswd >/dev/null || die "htpasswd missing (httpd-tools, or apache2-utils)"
# The same password keeps the same hash: no rollout of the login service at each run
OLD=$(hub -n openshift-config get secret lab-admin-htpasswd -o jsonpath='{.data.htpasswd}' 2>/dev/null | base64 -d || true)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
printf '%s\n' "$OLD" > "$W/htpasswd"
if [ "${OLD%%:*}" != "$U" ] || ! htpasswd -i -v "$W/htpasswd" "$U" <<<"$P" >/dev/null 2>&1; then htpasswd -i -B -c "$W/htpasswd" "$U" <<<"$P" 2>/dev/null; fi
printf %s "$U" > "$W/user"
# ztp-policies: the hub templates of a policy can only read its own namespace. Argo CD creates it later on a new hub, and takes it over
hub get namespace ztp-policies >/dev/null 2>&1 || hub create namespace ztp-policies >/dev/null
for ns in openshift-config ztp-policies; do
  hub -n "$ns" create secret generic lab-admin-htpasswd --from-file=htpasswd="$W/htpasswd" --dry-run=client -o yaml \
    | hub apply --server-side --force-conflicts --field-manager=lab-admin -f - >/dev/null
done
# The name is not a secret: in a ConfigMap, because ACM encrypts what a policy reads from a Secret before it could be decoded
hub -n ztp-policies create configmap lab-admin --from-file=user="$W/user" --dry-run=client -o yaml \
  | hub apply --server-side --force-conflicts --field-manager=lab-admin -f - >/dev/null
hub apply --server-side --force-conflicts --field-manager=lab-admin -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: lab-admin}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: cluster-admin}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: User, name: "$U"}]
---
# Argo CD gives its role admin to this group, not to a cluster-admin
apiVersion: user.openshift.io/v1
kind: Group
metadata: {name: cluster-admins}
users: ["$U"]
YAML
# The other identity providers of the hub are kept
NEW=$(hub get oauth cluster -o json | jq -c '{spec: {identityProviders: ([(.spec.identityProviders // [])[] | select(.name != "lab-admin")]
  + [{name: "lab-admin", mappingMethod: "claim", type: "HTPasswd", htpasswd: {fileData: {name: "lab-admin-htpasswd"}}}])}}')
hub patch oauth cluster --type merge -p "$NEW" >/dev/null
echo "hub: login $U ready in ~2 min; spokes: by the policy lab-admin. Then: scripts/lab-admin.sh --check"
