#!/usr/bin/env bash
# OpenShift AI on a spoke, through the Kubernetes API: what the OpenShift AI dashboard does when you click
# "Create project", "Create connection", "Create workbench" and "Configure pipeline server", as REST calls.
#
#   1. log in to the spoke as kubeadmin (OAuth) and get a bearer token
#   2. data science project       = a Namespace labelled opendatahub.io/dashboard=true
#   3. bucket                     = an ObjectBucketClaim on the Multicloud Object Gateway (NooBaa)
#   4. S3 connection              = a Secret in the format of the dashboard (connection type "s3")
#   5. workbench storage          = a PersistentVolumeClaim on the default StorageClass (lvms-vg1 on a SNO,
#                                   ocs-storagecluster-ceph-rbd on hci01)
#   6. workbench                  = a Notebook (Jupyter, Data Science image) with the connection mounted
#   7. pipeline server            = a DataSciencePipelinesApplication that stores its artifacts in the bucket
#   8. check: workbench Running, pipeline server Ready, an S3 PUT/GET/DELETE from inside the workbench
#
# Every object is written with server-side apply (PATCH, Content-Type application/apply-patch+yaml): the
# same call creates or updates, so the script can be run again.
#
# Usage: scripts/rhoai-project.sh [spoke] [project]       defaults: spoke03 demo-ai
# Variables: WORKBENCH=no (no workbench nor its storage: create it in the dashboard), PIPELINE_SERVER=no (no
# pipeline server); WB, IMAGE_STREAM, IMAGE_TAG choose the workbench. README part 21 uses both to prepare the
# projects whose workbenches are then created in the dashboard.
# Needs oc logged in to the hub (KUBECONFIG), the spoke with the profile sno-rhoai compliant.
set -euo pipefail
SPOKE=${1:-spoke03}
P=${2:-demo-ai}
WB=${WB:-workbench}                         # name of the workbench
WORKBENCH=${WORKBENCH:-yes}
PIPELINE_SERVER=${PIPELINE_SERVER:-yes}
IMAGE_STREAM=${IMAGE_STREAM:-s2i-generic-data-science-notebook}
IMAGE_TAG=${IMAGE_TAG:-3.5}
FM=rhoai-project                            # field manager of the server-side apply calls
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

oc whoami >/dev/null 2>&1 || die "oc is not logged in to the hub (KUBECONFIG)"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT; chmod 700 "$WORK"

#### 1. Token for the API of the spoke ####
# The admin kubeconfig of the spoke authenticates with a client certificate. The dashboard works with the
# identity of a user, so we log in as kubeadmin through the OAuth server of the spoke and use its token.
oc -n "$SPOKE" extract secret/"$SPOKE"-admin-kubeconfig --keys=kubeconfig --to=- > "$WORK/admin.kubeconfig" 2>/dev/null
API=$(oc --kubeconfig "$WORK/admin.kubeconfig" whoami --show-server)
PASS=$(oc -n "$SPOKE" get secret "$SPOKE"-admin-password -o jsonpath='{.data.password}' | base64 -d)
oc login --kubeconfig "$WORK/user.kubeconfig" -u kubeadmin -p "$PASS" "$API" --insecure-skip-tls-verify=true >/dev/null
unset PASS
TOKEN=$(oc --kubeconfig "$WORK/user.kubeconfig" whoami -t)
log "API of $SPOKE: $API (user $(oc --kubeconfig "$WORK/user.kubeconfig" whoami))"

# api METHOD PATH [content-type]: one call to the Kubernetes API, body on stdin for PATCH/POST
api() {
  curl -sk -X "$1" "$API$2" -H "Authorization: Bearer $TOKEN" ${3:+-H "Content-Type: $3"} \
    ${3:+--data-binary @-} -w '\n%{http_code}' > "$WORK/resp"
  local code; code=$(tail -1 "$WORK/resp"); sed '$d' "$WORK/resp" > "$WORK/body"
  [ "${code:0:1}" = 2 ] || { echo "HTTP $code on $1 $2:" >&2; jq -r '.message // .' "$WORK/body" >&2; return 1; }
  cat "$WORK/body"
}
# apply PATH: server-side apply of the YAML on stdin
apply() { api PATCH "$1?fieldManager=$FM&force=true" application/apply-patch+yaml >/dev/null && log "applied $1"; }
# wait_for TIMEOUT DESCRIPTION PATH JQ-FILTER: GET PATH until the filter returns true
wait_for() {
  local end=$(( $(date +%s) + $1 ))
  until api GET "$3" 2>/dev/null | jq -e "$4" >/dev/null 2>&1; do
    [ "$(date +%s)" -lt "$end" ] || die "timeout ($1 s) waiting for $2"
    sleep 10
  done
  log "OK: $2"
}

wait_for 60 "DataScienceCluster Ready" \
  /apis/datasciencecluster.opendatahub.io/v2/datascienceclusters/default-dsc '.status.phase == "Ready"'
wait_for 600 "NooBaa default backing store Ready" \
  /apis/noobaa.io/v1alpha1/namespaces/openshift-storage/backingstores/noobaa-default-backing-store '.status.phase == "Ready"'

#### 2. Data science project ####
apply /api/v1/namespaces/"$P" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $P
  labels:
    opendatahub.io/dashboard: "true"
  annotations:
    openshift.io/display-name: $P
    openshift.io/description: Data science project created through the Kubernetes API
    openshift.io/requester: kube:admin
EOF

#### 3. Bucket ####
apply /apis/objectbucket.io/v1alpha1/namespaces/"$P"/objectbucketclaims/"$P"-bucket <<EOF
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata:
  name: $P-bucket
  namespace: $P
spec:
  generateBucketName: $P
  storageClassName: openshift-storage.noobaa.io
EOF
wait_for 300 "ObjectBucketClaim $P-bucket Bound" \
  /apis/objectbucket.io/v1alpha1/namespaces/"$P"/objectbucketclaims/"$P"-bucket '.status.phase == "Bound"'
# The claim creates a ConfigMap (bucket name, endpoint) and a Secret (keys) with its name
BUCKET=$(api GET /api/v1/namespaces/"$P"/configmaps/"$P"-bucket | jq -r .data.BUCKET_NAME)
api GET /api/v1/namespaces/"$P"/secrets/"$P"-bucket > "$WORK/obc-secret.json"
AK=$(jq -r .data.AWS_ACCESS_KEY_ID "$WORK/obc-secret.json" | base64 -d)
SK=$(jq -r .data.AWS_SECRET_ACCESS_KEY "$WORK/obc-secret.json" | base64 -d)
log "bucket $BUCKET"

#### 4. S3 connection, in the format of the dashboard ####
# Inside the cluster, the S3 service of NooBaa answers in HTTP on s3.openshift-storage.svc:80.
apply /api/v1/namespaces/"$P"/secrets/s3-"$P" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: s3-$P
  namespace: $P
  labels:
    opendatahub.io/dashboard: "true"
    opendatahub.io/managed: "true"
  annotations:
    opendatahub.io/connection-type-ref: s3
    opendatahub.io/connection-type: s3              # read by the model controller to build storage-config
    openshift.io/display-name: s3-$P
    openshift.io/description: Bucket $BUCKET on the Multicloud Object Gateway
type: Opaque
stringData:
  AWS_ACCESS_KEY_ID: "$AK"
  AWS_SECRET_ACCESS_KEY: "$SK"
  AWS_S3_ENDPOINT: http://s3.openshift-storage.svc
  AWS_S3_BUCKET: "$BUCKET"
  AWS_DEFAULT_REGION: us-east-1
EOF
unset AK SK

if [ "$WORKBENCH" = yes ]; then
#### 5. Workbench storage ####
apply /api/v1/namespaces/"$P"/persistentvolumeclaims/"$WB"-storage <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: $WB-storage
  namespace: $P
  labels:
    opendatahub.io/dashboard: "true"
  annotations:
    openshift.io/display-name: $WB-storage
spec:
  accessModes: [ReadWriteOnce]
  resources:
    requests:
      storage: 20Gi
  # no storageClassName: the default StorageClass of the spoke (lvms-vg1 on the SNOs, Ceph RBD on hci01)
EOF

#### 6. Workbench ####
# The image comes from an ImageStream of OpenShift AI. A SNO installed by the Assisted Installer has no
# internal registry, so the Notebook uses the reference the ImageStream points to (registry.redhat.io).
IMAGE=$(api GET /apis/image.openshift.io/v1/namespaces/redhat-ods-applications/imagestreams/"$IMAGE_STREAM" \
  | jq -r --arg t "$IMAGE_TAG" '.status.tags[] | select(.tag == $t) | .items[0].dockerImageReference')
[ -n "$IMAGE" ] && [ "$IMAGE" != null ] || die "image $IMAGE_STREAM:$IMAGE_TAG not found"
DISPLAY=$(api GET /apis/image.openshift.io/v1/namespaces/redhat-ods-applications/imagestreams/"$IMAGE_STREAM" \
  | jq -r '.metadata.annotations["opendatahub.io/notebook-image-name"]')
BASE=/notebook/$P/$WB
apply /apis/kubeflow.org/v1/namespaces/"$P"/notebooks/"$WB" <<EOF
apiVersion: kubeflow.org/v1
kind: Notebook
metadata:
  name: $WB
  namespace: $P
  labels:
    app: $WB
    opendatahub.io/dashboard: "true"
    opendatahub.io/odh-managed: "true"
  annotations:
    openshift.io/display-name: $WB
    notebooks.opendatahub.io/inject-auth: "true"          # kube-rbac-proxy sidecar: OpenShift login in front of Jupyter
    notebooks.opendatahub.io/last-image-selection: $IMAGE_STREAM:$IMAGE_TAG
    opendatahub.io/image-display-name: "$DISPLAY"
    opendatahub.io/connections: $P/s3-$P                  # namespace/name, checked by a webhook
    opendatahub.io/username: kube:admin
spec:
  template:
    spec:
      containers:
        - name: $WB
          image: $IMAGE
          imagePullPolicy: IfNotPresent
          workingDir: /opt/app-root/src
          env:
            - name: NOTEBOOK_ARGS
              value: "--ServerApp.port=8888 --ServerApp.token='' --ServerApp.password='' --ServerApp.base_url=$BASE --ServerApp.quit_button=False"
            - name: JUPYTER_IMAGE
              value: $IMAGE
          envFrom:
            - secretRef:
                name: s3-$P                                  # the connection, as AWS_* variables
          ports:
            - name: notebook-port
              containerPort: 8888
              protocol: TCP
          resources:
            requests: {cpu: "1", memory: 2Gi}
            limits: {cpu: "2", memory: 4Gi}
          readinessProbe:
            httpGet: {path: $BASE/api, port: notebook-port, scheme: HTTP}
            initialDelaySeconds: 10
            periodSeconds: 5
          livenessProbe:
            httpGet: {path: $BASE/api, port: notebook-port, scheme: HTTP}
            initialDelaySeconds: 10
            periodSeconds: 5
          volumeMounts:
            - name: $WB-storage
              mountPath: /opt/app-root/src
            - name: shm
              mountPath: /dev/shm
      volumes:
        - name: $WB-storage
          persistentVolumeClaim:
            claimName: $WB-storage
        - name: shm
          emptyDir:
            medium: Memory
EOF

fi

if [ "$PIPELINE_SERVER" = yes ]; then
#### 7. Pipeline server ####
apply /apis/datasciencepipelinesapplications.opendatahub.io/v1/namespaces/"$P"/datasciencepipelinesapplications/dspa <<EOF
apiVersion: datasciencepipelinesapplications.opendatahub.io/v1
kind: DataSciencePipelinesApplication
metadata:
  name: dspa
  namespace: $P
spec:
  dspVersion: v2
  apiServer:
    deploy: true
    enableSamplePipeline: false
  objectStorage:
    externalStorage:
      host: s3.openshift-storage.svc
      scheme: http
      bucket: $BUCKET
      region: us-east-1
      s3CredentialsSecret:
        secretName: s3-$P
        accessKey: AWS_ACCESS_KEY_ID
        secretKey: AWS_SECRET_ACCESS_KEY
EOF

fi

#### 8. Checks ####
[ "$WORKBENCH" = yes ] && wait_for 900 "workbench $WB ready" /apis/kubeflow.org/v1/namespaces/"$P"/notebooks/"$WB" \
  '(.status.readyReplicas // 0) >= 1'
if [ "$PIPELINE_SERVER" = yes ]; then
wait_for 900 "pipeline server Ready" \
  /apis/datasciencepipelinesapplications.opendatahub.io/v1/namespaces/"$P"/datasciencepipelinesapplications/dspa \
  '[.status.conditions[]? | select(.type == "Ready")][0].status == "True"'
fi

if [ "$WORKBENCH" = yes ]; then
# S3 from inside the workbench, with the variables of the connection (boto3 is in the Data Science image)
POD=$(api GET "/api/v1/namespaces/$P/pods?labelSelector=notebook-name%3D$WB" | jq -r '.items[0].metadata.name')
oc --kubeconfig "$WORK/user.kubeconfig" --insecure-skip-tls-verify=true -n "$P" exec "$POD" -c "$WB" -- python3 -c '
import os, boto3
s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name=os.environ["AWS_DEFAULT_REGION"])
b = os.environ["AWS_S3_BUCKET"]
s3.put_object(Bucket=b, Key="hello.txt", Body=b"hello from the workbench")
print("S3 GET:", s3.get_object(Bucket=b, Key="hello.txt")["Body"].read().decode())
s3.delete_object(Bucket=b, Key="hello.txt")
print("objects left:", [o["Key"] for o in s3.list_objects_v2(Bucket=b).get("Contents", []) if o["Key"] == "hello.txt"])
'
fi

# OpenShift AI 3.x serves the dashboard and the workbenches behind one gateway (Gateway API). Its route
# data-science-gateway redirects to the public name of the dashboard: follow the redirect to print it.
GW=$(api GET /apis/route.openshift.io/v1/namespaces/redhat-ods-applications/routes/data-science-gateway | jq -r .spec.host)
URL=$(curl -sk -o /dev/null -w '%{redirect_url}' "https://$GW/"); URL=${URL%/}; URL=${URL:-https://$GW}
log "Done. Dashboard: $URL (user kubeadmin), project $P"
[ "$WORKBENCH" = yes ] && log "Workbench: $URL$BASE/"
true
