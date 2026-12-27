#!/usr/bin/env bash
# A bucket on the shared S3 of the lab for a project of any cluster (README part 25). One cluster runs the object storage
# (NooBaa of ODF on spoke03), the others use it through its Route: no ODF on the hub nor on spoke04.
#
# Usage: scripts/shared-s3.sh <cluster> <project>       cluster: hub-cluster, spoke04... (kubeconfig kube/config-<cluster>)
#   1. on the S3 cluster, namespace shared-s3: ObjectBucketClaim <cluster>-<project> = one bucket, its own keys
#   2. on <cluster>, namespace <project>: Secret s3-shared, an S3 connection of the OpenShift AI dashboard
# Run it again: same bucket, same keys. The keys are never printed. The CA of the Route is trusted by OpenShift AI through
# trustedCABundle of the DSCInitialization.
# Variables: S3_CLUSTER (spoke03), KUBE_DIR (/opt/assisted-installer-deepdive/kube)
set -euo pipefail
CLUSTER=${1:?usage: $0 <cluster> <project>}; PROJECT=${2:?usage: $0 <cluster> <project>}
S3_CLUSTER=${S3_CLUSTER:-spoke03}
KUBE_DIR=${KUBE_DIR:-/opt/assisted-installer-deepdive/kube}
CLAIM=$CLUSTER-$PROJECT
s3() { oc --kubeconfig "$KUBE_DIR/config-$S3_CLUSTER" -n shared-s3 "$@"; }
to() { oc --kubeconfig "$KUBE_DIR/config-$CLUSTER" -n "$PROJECT" "$@"; }

to get namespace "$PROJECT" >/dev/null
s3 apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Namespace
metadata:
  name: shared-s3
---
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: $CLAIM
  namespace: shared-s3
spec:
  generateBucketName: $CLAIM
  storageClassName: openshift-storage.noobaa.io
YAML
s3 wait objectbucketclaim/"$CLAIM" --for=jsonpath='{.status.phase}'=Bound --timeout=120s >/dev/null
BUCKET=$(s3 get configmap "$CLAIM" -o jsonpath='{.data.BUCKET_NAME}')
ENDPOINT=https://$(s3 -n openshift-storage get route s3 -o jsonpath='{.spec.host}')
s3 get secret "$CLAIM" -o json | jq --arg p "$PROJECT" --arg b "$BUCKET" --arg e "$ENDPOINT" '{
  apiVersion: "v1", kind: "Secret", type: "Opaque",
  metadata: {name: "s3-shared", namespace: $p,
    labels: {"opendatahub.io/dashboard": "true", "opendatahub.io/managed": "true"},
    annotations: {"opendatahub.io/connection-type-ref": "s3", "opendatahub.io/connection-type": "s3",
      "openshift.io/display-name": "Shared S3 of the lab", "openshift.io/description": ("Bucket " + $b + " on " + $e)}},
  data: {AWS_ACCESS_KEY_ID: .data.AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY: .data.AWS_SECRET_ACCESS_KEY},
  stringData: {AWS_S3_ENDPOINT: $e, AWS_S3_BUCKET: $b, AWS_DEFAULT_REGION: "us-east-1"}}' \
  | to apply --server-side --force-conflicts --field-manager=shared-s3 -f - >/dev/null
echo "$CLUSTER/$PROJECT: Secret s3-shared, bucket $BUCKET on $ENDPOINT"
