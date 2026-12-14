#!/usr/bin/env bash
# Workbenches as a Service through the Kubernetes API (README part 22): the calls a self-service portal, a ticketing
# workflow or a pipeline would make. Each operation is a plain REST call (curl) to the API of the spoke; the objects
# are those of the chart ztp/waas/chart (the GitOps path).
#
# Usage: ztp/waas/waas.sh <spoke> <command> [arguments]
#   create <user> [display name]          the platform provisions a workspace: project, owner, quota, storage,
#                                         bucket, workbench; prints how long until the workbench answers
#   workbench <user> <name> <cpu> <memory> a workbench in the workspace of <user> (with AS=<user>: by the user)
#   stop <user> [workbench]               stop a workbench, as the dashboard does (annotation)
#   start <user> [workbench]              start it again
#   delete <user>                         delete the workspace (the namespace and all it holds)
#   status                                the workspaces of the spoke and the state of their workbenches
# Variables: AS=<user> calls the API as that user (password in credentials/users-<spoke>, scripts/spoke-users.sh),
#            default the platform (kubeadmin); CREDS_DIR (default /opt/assisted-installer-deepdive).
# Needs oc logged in to the hub (KUBECONFIG) to read the credentials of the spoke.
set -euo pipefail
SPOKE=${1:?usage: $0 <spoke> <command> ...}; CMD=${2:?usage: $0 <spoke> <command> ...}; shift 2
CREDS=${CREDS_DIR:-/opt/assisted-installer-deepdive}
IMAGE_STREAM=${IMAGE_STREAM:-s2i-generic-data-science-notebook}; IMAGE_TAG=${IMAGE_TAG:-3.6}
FM=waas
log() { printf '%s %s\n' "$(date +%T)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f s", b-a}'; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT; chmod 700 "$WORK"
oc -n "$SPOKE" extract secret/"$SPOKE"-admin-kubeconfig --keys=kubeconfig --to=- > "$WORK/admin.kubeconfig" 2>/dev/null \
  || die "oc is not logged in to the hub, or no spoke $SPOKE"
API=$(oc --kubeconfig "$WORK/admin.kubeconfig" whoami --show-server)

# A token of the caller: OAuth login of kubeadmin (the platform) or of a user of the identity provider lab-users
if [ -n "${AS:-}" ]; then
  WHO=$AS; PASS=$(awk -v u="$AS" '$1 == u {print $2}' "$CREDS/credentials/users-$SPOKE" 2>/dev/null)
  [ -n "$PASS" ] || die "no password for $AS in $CREDS/credentials/users-$SPOKE (scripts/spoke-users.sh)"
else
  WHO=kubeadmin; PASS=$(oc -n "$SPOKE" get secret "$SPOKE"-admin-password -o jsonpath='{.data.password}' | base64 -d)
fi
oc login --kubeconfig "$WORK/caller.kubeconfig" -u "$WHO" -p "$PASS" "$API" --insecure-skip-tls-verify=true >/dev/null \
  || die "login of $WHO failed"
unset PASS
TOKEN=$(oc --kubeconfig "$WORK/caller.kubeconfig" whoami -t)

# api METHOD PATH [content-type]: one call to the Kubernetes API, body on stdin
api() {
  curl -sk -X "$1" "$API$2" -H "Authorization: Bearer $TOKEN" ${3:+-H "Content-Type: $3"} \
    ${3:+--data-binary @-} -w '\n%{http_code}' > "$WORK/resp"
  local code; code=$(tail -1 "$WORK/resp"); sed '$d' "$WORK/resp" > "$WORK/body"
  [ "${code:0:1}" = 2 ] || { echo "HTTP $code on $1 $2: $(jq -r '.message // .' "$WORK/body")" >&2; return 1; }
  cat "$WORK/body"
}
# apply PATH: server-side apply of the YAML on stdin (create or update, same call)
apply() { api PATCH "$1?fieldManager=$FM&force=true" application/apply-patch+yaml >/dev/null && log "PATCH $1"; }
ready() { api GET "/apis/kubeflow.org/v1/namespaces/$1/notebooks/$2" 2>/dev/null | jq -e '(.status.readyReplicas // 0) >= 1' >/dev/null; }
wait_ready() {    # wait_ready NS NAME START: until the workbench answers its readiness probe
  until ready "$1" "$2"; do sleep 2; done
  log "workbench $1/$2 ready after $(since "$3")"
}

notebook() {      # notebook NS NAME CPU MEMORY BUCKET(yes|no): the Notebook of the chart
  local ns=$1 nb=$2 cpu=$3 mem=$4 bucket=$5 base="/notebook/$1/$2"
  local image="image-registry.openshift-image-registry.svc:5000/redhat-ods-applications/$IMAGE_STREAM:$IMAGE_TAG"
  local commit; commit=$(api GET "/apis/image.openshift.io/v1/namespaces/redhat-ods-applications/imagestreams/$IMAGE_STREAM" 2>/dev/null \
    | jq -r --arg t "$IMAGE_TAG" '.spec.tags[] | select(.name == $t) | .annotations["opendatahub.io/notebook-build-commit"] // empty')
  cat <<EOF
apiVersion: kubeflow.org/v1
kind: Notebook
metadata:
  name: $nb
  namespace: $ns
  labels: {app: $nb, opendatahub.io/dashboard: "true", opendatahub.io/odh-managed: "true"}
  annotations:
    openshift.io/display-name: $nb
    notebooks.opendatahub.io/inject-auth: "true"
    notebooks.opendatahub.io/last-image-selection: $IMAGE_STREAM:$IMAGE_TAG
    opendatahub.io/username: ${ns#ws-}
    opendatahub.io/hardware-profile-name: default-profile
    opendatahub.io/hardware-profile-namespace: redhat-ods-applications
${commit:+    notebooks.opendatahub.io/last-image-version-git-commit-selection: "$commit"
}spec:
  template:
    spec:
      containers:
        - name: $nb
          image: $image
          imagePullPolicy: Always
          workingDir: /opt/app-root/src
          env:
            - {name: NOTEBOOK_ARGS, value: "--ServerApp.port=8888 --ServerApp.token='' --ServerApp.password='' --ServerApp.base_url=$base --ServerApp.quit_button=False"}
            - {name: JUPYTER_IMAGE, value: "$image"}
$( [ "$bucket" = yes ] && printf '          envFrom:\n            - secretRef: {name: workbench-bucket}\n            - configMapRef: {name: workbench-bucket}\n' )
          ports: [{name: notebook-port, containerPort: 8888, protocol: TCP}]
          resources:
            requests: {cpu: "$cpu", memory: $mem}
            limits: {cpu: "$cpu", memory: $mem}
          readinessProbe: {httpGet: {path: $base/api, port: notebook-port, scheme: HTTP}, initialDelaySeconds: 10, periodSeconds: 5}
          livenessProbe: {httpGet: {path: $base/api, port: notebook-port, scheme: HTTP}, initialDelaySeconds: 10, periodSeconds: 5}
          volumeMounts:
            - {name: $nb-storage, mountPath: /opt/app-root/src}
            - {name: shm, mountPath: /dev/shm}
      volumes:
        - {name: $nb-storage, persistentVolumeClaim: {claimName: $nb-storage}}
        - {name: shm, emptyDir: {medium: Memory}}
EOF
}
pvc() {           # pvc NS NAME SIZE
  cat <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $2-storage, namespace: $1, labels: {opendatahub.io/dashboard: "true"}}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: $3}}}
EOF
}

case "$CMD" in
create)
  U=${1:?user}; NS=ws-$U; DISPLAY=${2:-"$U's workspace"}; T0=$(now)
  apply "/api/v1/namespaces/$NS" <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: $NS
  labels: {opendatahub.io/dashboard: "true", waas.lab.test/user: $U}
  annotations: {openshift.io/display-name: "$DISPLAY", openshift.io/requester: $U, openshift.io/description: "Workspace of $U, provisioned through the API (README part 22)"}
EOF
  apply "/apis/rbac.authorization.k8s.io/v1/namespaces/$NS/rolebindings/workspace-owner" <<EOF
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: workspace-owner, namespace: $NS}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: admin}
subjects: [{apiGroup: rbac.authorization.k8s.io, kind: User, name: $U}]
EOF
  apply "/api/v1/namespaces/$NS/resourcequotas/workspace" <<EOF
apiVersion: v1
kind: ResourceQuota
metadata: {name: workspace, namespace: $NS}
spec:
  hard: {requests.cpu: "3", limits.cpu: "5", requests.memory: 6Gi, limits.memory: 10Gi, requests.storage: 60Gi, count/notebooks.kubeflow.org: "2"}
EOF
  apply "/api/v1/namespaces/$NS/limitranges/workspace" <<EOF
apiVersion: v1
kind: LimitRange
metadata: {name: workspace, namespace: $NS}
spec: {limits: [{type: Container, default: {cpu: 500m, memory: 512Mi}, defaultRequest: {cpu: 100m, memory: 128Mi}}]}
EOF
  pvc "$NS" workbench 20Gi | apply "/api/v1/namespaces/$NS/persistentvolumeclaims/workbench-storage"
  apply "/apis/objectbucket.io/v1alpha1/namespaces/$NS/objectbucketclaims/workbench-bucket" <<EOF
apiVersion: objectbucket.io/v1alpha1
kind: ObjectBucketClaim
metadata: {name: workbench-bucket, namespace: $NS}
spec: {generateBucketName: $U, storageClassName: openshift-storage.noobaa.io}
EOF
  notebook "$NS" workbench 1 2Gi yes | apply "/apis/kubeflow.org/v1/namespaces/$NS/notebooks/workbench"
  log "workspace $NS: 7 calls in $(since "$T0")"
  wait_ready "$NS" workbench "$T0"
  ;;
workbench)
  U=${1:?user}; NB=${2:?name}; CPU=${3:?cpu}; MEM=${4:?memory}; NS=ws-$U; T0=$(now)
  pvc "$NS" "$NB" 10Gi | apply "/api/v1/namespaces/$NS/persistentvolumeclaims/$NB-storage"
  if ! notebook "$NS" "$NB" "$CPU" "$MEM" no | apply "/apis/kubeflow.org/v1/namespaces/$NS/notebooks/$NB"; then
    api DELETE "/api/v1/namespaces/$NS/persistentvolumeclaims/$NB-storage" >/dev/null   # no orphan volume
    die "the workbench $NB was refused (quota of the workspace: ztp/waas/waas.sh $SPOKE status)"
  fi
  wait_ready "$NS" "$NB" "$T0"
  ;;
stop|start)
  U=${1:?user}; NB=${2:-workbench}; NS=ws-$U; T0=$(now)
  if [ "$CMD" = stop ]; then v="\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\""; else v=null; fi
  echo "{\"metadata\":{\"annotations\":{\"kubeflow-resource-stopped\":$v}}}" \
    | api PATCH "/apis/kubeflow.org/v1/namespaces/$NS/notebooks/$NB" application/merge-patch+json >/dev/null
  log "PATCH /apis/kubeflow.org/v1/namespaces/$NS/notebooks/$NB (kubeflow-resource-stopped: $v)"
  if [ "$CMD" = stop ]; then
    until [ "$(api GET "/api/v1/namespaces/$NS/pods?labelSelector=notebook-name%3D$NB" | jq '.items | length')" = 0 ]; do sleep 2; done
    log "workbench $NS/$NB stopped (pod gone) after $(since "$T0"); its storage stays"
  else
    wait_ready "$NS" "$NB" "$T0"
  fi
  ;;
delete)
  U=${1:?user}; NS=ws-$U; T0=$(now)
  api DELETE "/api/v1/namespaces/$NS" >/dev/null; log "DELETE /api/v1/namespaces/$NS"
  until ! api GET "/api/v1/namespaces/$NS" >/dev/null 2>&1; do sleep 2; done
  log "workspace $NS deleted after $(since "$T0")"
  ;;
status)
  printf '%-14s %-12s %-14s %-10s %s\n' WORKSPACE USER WORKBENCH STATE "QUOTA (cpu req, memory req, workbenches)"
  for ns in $(api GET "/api/v1/namespaces?labelSelector=waas.lab.test%2Fuser" | jq -r '.items[].metadata.name'); do
    u=$(api GET "/api/v1/namespaces/$ns" | jq -r '.metadata.labels["waas.lab.test/user"]')
    q=$(api GET "/api/v1/namespaces/$ns/resourcequotas/workspace" 2>/dev/null \
      | jq -r '"\(.status.used["requests.cpu"])/\(.status.hard["requests.cpu"]) \(.status.used["requests.memory"])/\(.status.hard["requests.memory"]) \(.status.used["count/notebooks.kubeflow.org"])/\(.status.hard["count/notebooks.kubeflow.org"])"')
    api GET "/apis/kubeflow.org/v1/namespaces/$ns/notebooks" | jq -r --arg ns "$ns" --arg u "$u" --arg q "$q" '.items[] |
      [$ns, $u, .metadata.name,
       (if .metadata.annotations["kubeflow-resource-stopped"] then "stopped" elif (.status.readyReplicas // 0) >= 1 then "running" else "starting" end),
       $q] | @tsv' | while IFS=$'\t' read -r a b c d e; do printf '%-14s %-12s %-14s %-10s %s\n' "$a" "$b" "$c" "$d" "$e"; done
  done
  ;;
*) die "unknown command $CMD (create, workbench, stop, start, delete, status)";;
esac
