# 5. OpenShift AI on SNO, with S3 object storage

```bash
scripts/deploy-sno-ai.sh                     # SNO + lvm,openshift-ai, then day 2: KServe RawDeployment,
                                             # registry on LVM, S3 with ODF MCG (~46 min in all)
scripts/mcg-s3-install.sh [project]          # S3 alone, on a cluster deployed with DAY2_S3=no (project demo-ai by default)
scripts/status.sh sno-ai
scripts/day2.sh sno-ai                       # day 2 again with this profile (config/sno-ai.env)
```

On a compact cluster with full ODF instead: [08-compact-odf-ai.md](08-compact-odf-ai.md).

## What the Assisted Installer does with `openshift-ai` on SNO

From the assisted-service code (`internal/operators/openshiftai/`):

- `OPENSHIFT_AI` is supported from OpenShift 4.21 (dev preview before), x86_64 only.
- On SNO the only dependency added is **`lvm`** (LVM Storage); the "2 workers, 8 cores, 32 GiB"
  requirement is skipped. A GPU is optional (without `nvidia-gpu` / `amd-gpu`: warning only).
- Deployed: Subscription `rhods-operator` (channel `stable`), a Job that makes `lvms-vg1` the
  default StorageClass, `DSCInitialization` (Service Mesh **Removed** on SNO) and a
  `DataScienceCluster`: dashboard, workbenches, pipelines, ModelMesh, Ray, Kueue, CodeFlare
  Managed; **KServe Removed on SNO**, TrustyAI and training operator Removed.
- The `odf` operator of the Assisted Installer is not compatible with SNO + LVM: S3 storage is added
  after the installation (section below).

## KServe Removed breaks odh-model-controller (RHOAI 2.25)

With RHOAI 2.25, `odh-model-controller` always watches `LLMInferenceService`, even with KServe
and NIM removed. That CRD is installed by KServe only. With the SNO template the controller
crash-loops:

```
no matches for kind "LLMInferenceService" in version "serving.kserve.io/v1alpha1"
failed to wait for llminferenceservice caches to sync
```

and the `DataScienceCluster` stays `NotReady` (`ModelControllerReady=False`; it can look `Ready`
for a few minutes between two restarts). The fix, applied by `scripts/day2.sh` once the DSC
exists, is KServe in **RawDeployment** mode, which needs neither Serverless nor Service Mesh:

```bash
oc patch datasciencecluster default-dsc --type merge -p \
  '{"spec":{"components":{"kserve":{"managementState":"Managed","defaultDeploymentMode":"RawDeployment","serving":{"managementState":"Removed"}}}}}'
oc get crd llminferenceservices.serving.kserve.io
oc get dsc default-dsc -o jsonpath='{.status.phase}'      # Ready in less than a minute
```
Bonus: single-model serving with KServe (raw deployments) is available.

## S3 object storage: ODF Multicloud Object Gateway

| Option | Verdict |
| --- | --- |
| **ODF MCG standalone (NooBaa) on `lvms-vg1`** | **Chosen**: supported, works on SNO + LVM, ObjectBucketClaim gives a bucket and its credentials. Single copy of the NooBaa database |
| SeaweedFS | Light, Apache 2.0, no Red Hat support |
| Garage | Very light, AGPL, partial S3 API |
| MinIO community | Avoid: archived, images no longer published |
| Ceph RGW (Rook / full ODF) | Too heavy for one node |

What `scripts/mcg-s3-install.sh` does, by hand:

```bash
export KUBECONFIG=$PWD/kube/config-hub-cluster

# 1. ODF operator. LVM Storage already created the OperatorGroup of openshift-storage: reuse it,
#    a second one would block OLM (TooManyOperatorGroups).
scripts/install-operator.sh odf-operator -n openshift-storage

# 2. MCG only, lean profile, NooBaa database on LVM
oc label nodes --all cluster.ocs.openshift.io/openshift-storage=''
oc apply -f - <<EOF
apiVersion: ocs.openshift.io/v1
kind: StorageCluster
metadata:
  name: ocs-storagecluster
  namespace: openshift-storage
spec:
  resourceProfile: lean
  multiCloudGateway:
    dbStorageClassName: lvms-vg1
    reconcileStrategy: standalone
    disableLoadBalancerService: true
EOF
oc get noobaa noobaa -n openshift-storage -w           # Ready after ~5 min

# 3. A bucket for a data science project
oc new-project demo-ai
oc label namespace demo-ai opendatahub.io/dashboard=true
oc apply -f - <<EOF
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: demo-ai-bucket
  namespace: demo-ai
spec:
  generateBucketName: demo-ai
  storageClassName: openshift-storage.noobaa.io
EOF
oc get obc demo-ai-bucket -n demo-ai                   # Bound
oc extract secret/demo-ai-bucket -n demo-ai --to=-     # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY
oc get cm demo-ai-bucket -n demo-ai -o jsonpath='{.data.BUCKET_NAME}'
```

4. The script then creates the S3 **connection** shown in the RHOAI dashboard: a Secret labelled
`opendatahub.io/dashboard=true`, annotated `opendatahub.io/connection-type-ref: s3`, with
`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_S3_ENDPOINT` (`http://s3.openshift-storage.svc`),
`AWS_S3_BUCKET`, `AWS_DEFAULT_REGION`. It applies it with `oc apply --server-side`, so the keys do
not end up in clear text in the `last-applied-configuration` annotation.

5. S3 test from the host, through the `s3` route, with curl's SigV4 support:

```bash
ROUTE=$(oc get route s3 -n openshift-storage -o jsonpath='{.spec.host}')
BUCKET=$(oc get cm demo-ai-bucket -n demo-ai -o jsonpath='{.data.BUCKET_NAME}')
AK=$(oc get secret demo-ai-bucket -n demo-ai -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
SK=$(oc get secret demo-ai-bucket -n demo-ai -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
S3="curl -sk --aws-sigv4 aws:amz:us-east-1:s3 --user $AK:$SK"
echo hello > /tmp/hello.txt
$S3 -T /tmp/hello.txt https://$ROUTE/$BUCKET/hello.txt      # PUT
$S3 https://$ROUTE/$BUCKET/hello.txt                        # GET
$S3 -X DELETE https://$ROUTE/$BUCKET/hello.txt              # DELETE
```
A curl older than ~7.80 (UBI 9 has 7.76) does not send `x-amz-content-sha256` and gets
`SignatureDoesNotMatch` from NooBaa: use a recent curl, the `aws` CLI or boto3.
