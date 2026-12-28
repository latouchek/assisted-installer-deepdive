#!/usr/bin/env bash
# The CA of the shared S3 (ingress of spoke03, new at each installation of spoke03), given to its clients: the hub directly, the GPU
# spokes by the policy shared-s3-ca, which reads the ConfigMap written here. No Git, no pull request, nothing to approve: it is
# a public certificate, read from spoke03 with its own kubeconfig. Can be run again.
#
# Usage: scripts/shared-s3-ca.sh            applies, then waits for the policy on the clients (TIMEOUT, seconds, 180)
#        scripts/shared-s3-ca.sh --check    exit 0 = every client has the CA of today, 1 = not
# Variables: S3_CLUSTER (spoke03), KUBE_DIR (default /opt/assisted-installer-deepdive/kube)
set -euo pipefail
S3_CLUSTER=${S3_CLUSTER:-spoke03}; KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}; TIMEOUT=${TIMEOUT:-180}
hub() { oc --kubeconfig "$KUBE_DIR/config-hub-cluster" --request-timeout=15s "$@"; }
die() { echo "$*" >&2; exit 1; }
flat() { tr -d ' \n'; }
[ -s "$KUBE_DIR/config-$S3_CLUSTER" ] || die "no $KUBE_DIR/config-$S3_CLUSTER: scripts/spoke-credentials.sh $S3_CLUSTER first"
ALL=$(oc --kubeconfig "$KUBE_DIR/config-$S3_CLUSTER" --request-timeout=15s -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}')
# The bundle holds the certificate of the router, then the CA that signed it: the CA is the one that signed itself
CA=$(/usr/bin/python3 -I - "$ALL" <<'PY'
import re, subprocess, sys
def name(pem, what): return subprocess.run(["openssl", "x509", "-noout", what], input=pem, text=True, capture_output=True, check=True).stdout.split("=", 1)[1]
ca = [b for b in re.findall(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", sys.argv[1], re.S) if name(b, "-subject") == name(b, "-issuer")]
sys.exit("not exactly one CA in default-ingress-cert") if len(ca) != 1 else print(ca[0])
PY
)
has_dsci() { hub get crd dscinitializations.dscinitialization.opendatahub.io >/dev/null 2>&1 && hub get dscinitialization default-dsci >/dev/null 2>&1; }
in_configmap() { [ "$(hub -n ztp-policies get configmap shared-s3-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null | flat)" = "$(flat <<<"$CA")" ]; }
on_hub() { ! has_dsci || [ "$(hub get dscinitialization default-dsci -o jsonpath='{.spec.trustedCABundle.customCABundle}' | flat)" = "$(flat <<<"$CA")" ]; }
# One line per client whose policy is not Compliant; no client = nothing to wait for
late() { hub get policy -A -l policy.open-cluster-management.io/root-policy=ztp-policies.shared-s3-ca -o json | jq -r '.items[] | select(.status.compliant != "Compliant") | .metadata.namespace'; }

if [ "${1:-}" = --check ]; then
  rc=0
  in_configmap && echo "OK    CA of $S3_CLUSTER in the ConfigMap ztp-policies/shared-s3-ca" || { echo "KO    ConfigMap ztp-policies/shared-s3-ca: absent, or a former CA"; rc=1; }
  on_hub && echo "OK    hub" || { echo "KO    hub: OpenShift AI trusts a former CA"; rc=1; }
  l=$(late | paste -sd' '); [ -z "$l" ] && echo "OK    policy shared-s3-ca" || { echo "KO    policy shared-s3-ca not Compliant: $l"; rc=1; }
  exit $rc
fi
[ $# -eq 0 ] || { sed -n '6,7p' "$0"; exit 2; }
hub get namespace ztp-policies >/dev/null 2>&1 || hub create namespace ztp-policies >/dev/null
hub -n ztp-policies create configmap shared-s3-ca --from-literal=ca.crt="$CA" --dry-run=client -o yaml \
  | hub apply --server-side --force-conflicts --field-manager=shared-s3-ca -f - >/dev/null
if ! on_hub; then hub patch dscinitialization default-dsci --type merge -p "$(jq -n --arg ca "$CA"$'\n' '{spec: {trustedCABundle: {managementState: "Managed", customCABundle: $ca}}}')" >/dev/null; fi
end=$((SECONDS + TIMEOUT)); sleep 5
while l=$(late | paste -sd' '); [ -n "$l" ]; do [ $SECONDS -lt $end ] || die "policy shared-s3-ca not Compliant in ${TIMEOUT}s: $l (oc -n <cluster> describe policy ztp-policies.shared-s3-ca)"; sleep 5; done
exec env KUBE_DIR="$KUBE_DIR" S3_CLUSTER="$S3_CLUSTER" "$(readlink -f "$0")" --check
