# 4. Installing operators

Two moments, two APIs:

| When | How | API |
| --- | --- | --- |
| **With the cluster** | Operators known to the Assisted Installer: `olm_operators` | Assisted Installer |
| **With the cluster** | Any other OLM operator: Subscription added as a manifest | Assisted Installer |
| **Day 2** (cluster running) | Namespace + OperatorGroup + Subscription | Kubernetes (OLM) |

```bash
source config/lab.env && source config/sno.env      # or compact.env
```

## A. With the cluster: `olm_operators`

The Assisted Installer knows a list of operators. For those, it checks the requirements (CPU, RAM,
disks, topology), adds the dependencies, creates the subscriptions and the operator's default
configuration (for example the LVMCluster of `lvm`, the DataScienceCluster of `openshift-ai`), and
waits for them before reporting `installed`.

### What is available

```bash
curl -s $API/supported-operators | jq -c .
curl -s $API/operators/bundles | jq -r '.[] | "\(.id): \(.operators | join(","))"'
curl -s "$API/support-levels/features?openshift_version=$OCP_VERSION&cpu_architecture=x86_64" \
  | jq '.features | with_entries(select(.key | test("LVM|NMSTATE|OPENSHIFT_AI|METALLB|LSO|ODF|CNV")))'
```

### At creation

`olm_operators` in the `POST /v2/clusters` body ([02-sno.md](02-sno.md), step 1):
```json
"olm_operators": [{"name": "lvm"}, {"name": "nmstate"}, {"name": "metallb"}]
```
With the scripts: `OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh`.

### After creation, before the installation

`PATCH` the cluster. **The list replaces the previous one** (it does not add to it): always send
the complete list.

```bash
curl -s -X PATCH $API/clusters/$CLUSTER_ID -H 'Content-Type: application/json' \
  -d '{"olm_operators": [{"name": "lvm"}, {"name": "nmstate"}, {"name": "metallb"}]}' \
  | jq -c '[.monitored_operators[] | select(.operator_type == "olm") | .name]'
# ["lvm","nmstate","metallb"]
```

### What will be installed, and how it goes

```bash
curl -s $API/clusters/$CLUSTER_ID/monitored-operators \
  | jq -r '.[] | "\(.name) [\(.operator_type)] ns=\(.namespace // "-") sub=\(.subscription_name // "-") \(.status // "")"'
```
`builtin` operators (console...) are part of OpenShift; `olm` ones are the requested operators and
their dependencies. During `finalizing`, `status` goes `progressing` → `available` (or `failed`).

### Bundles

A bundle is just a list of operators: put its operators in `olm_operators`. Check what it
contains first. For example, on SNO, the `openshift-ai` bundle adds Serverless, Service Mesh,
Authorino and Pipelines, which are useless because the SNO template disables KServe Serverless and
Service Mesh: `lvm,openshift-ai` is enough ([05-openshift-ai-s3.md](05-openshift-ai-s3.md)).

## B. With the cluster: any OLM operator as a manifest

An operator that the Assisted Installer does not offer can still be installed with the cluster:
upload its Namespace, OperatorGroup and Subscription as a manifest (folder `openshift`). OLM
installs it once the cluster is up. The Assisted Installer does not wait for it nor check its
requirements.

Example: `manifests/examples/cert-manager-operator.yaml`.

```bash
jq -n --rawfile c manifests/examples/cert-manager-operator.yaml \
  '{folder: "openshift", file_name: "cert-manager-operator.yaml", content: ($c | @base64)}' \
| curl -s -X POST $API/clusters/$CLUSTER_ID/manifests -H 'Content-Type: application/json' -d @- | jq .
```
With the scripts: `EXTRA_MANIFESTS="examples/cert-manager-operator.yaml" scripts/deploy-compact.sh`.

Find the package name, channel and install modes in the catalog of a running cluster (section C), or in
the [Red Hat catalog](https://catalog.redhat.com/software/search?deployed_as=Operator).

## C. Day 2: on a running cluster

The Assisted Installer is not involved anymore: this is plain OLM.

### With the script

At deployment time, `DAY2_OPERATORS="web-terminal,openshift-cert-manager-operator:stable-v1"` makes
`scripts/day2.sh` install them right after the cluster ([07-day2.md](07-day2.md)). On its own:

```bash
export KUBECONFIG=$PWD/kube/config-$CLUSTER_NAME
scripts/install-operator.sh openshift-cert-manager-operator              # defaults from the catalog
scripts/install-operator.sh web-terminal --dry-run                       # print the YAML only
scripts/install-operator.sh kubernetes-nmstate-operator -c stable -n openshift-nmstate
```
It reads the PackageManifest (default channel, install modes, suggested namespace), creates the
Namespace, an OperatorGroup if the namespace has none, the Subscription, and waits for the CSV.

### By hand with `oc`

```bash
PKG=openshift-cert-manager-operator

# 1. What the catalog says
oc get packagemanifests -n openshift-marketplace | grep -i cert-manager
oc get packagemanifest $PKG -n openshift-marketplace -o json | jq '{
  catalog: .status.catalogSource,
  defaultChannel: .status.defaultChannel,
  channels: [.status.channels[] | {name, csv: .currentCSV,
    installModes: [.currentCSVDesc.installModes[] | select(.supported) | .type],
    suggestedNamespace: .currentCSVDesc.annotations["operatorframework.io/suggested-namespace"]}]}'
```

2. The objects. The OperatorGroup depends on the install modes:
   `AllNamespaces` → `spec: {}` (or use `openshift-operators`, which already has one);
   `OwnNamespace` only → `targetNamespaces: [<its namespace>]`. **Only one OperatorGroup per namespace.**

```bash
oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: cert-manager-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: cert-manager-operator
  namespace: cert-manager-operator
spec:
  targetNamespaces: [cert-manager-operator]
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: $PKG
  namespace: cert-manager-operator
spec:
  name: $PKG
  channel: stable-v1
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

# 3. Follow: Subscription -> InstallPlan -> CSV Succeeded
oc get subscription,installplan,csv -n cert-manager-operator
```

`installPlanApproval: Manual` stops at the InstallPlan, approved with
`oc patch installplan <name> -n <ns> --type merge -p '{"spec":{"approved":true}}'`.

### By hand with curl on the Kubernetes API

The same objects, sent to the API server directly. A token is needed: the kubeconfig of the
Assisted Installer uses a client certificate, so log in as kubeadmin in a separate kubeconfig:

```bash
APISERVER=https://api.$CLUSTER_NAME.$BASE_DOMAIN:6443
KUBECONFIG=/tmp/kc-token oc login -u kubeadmin -p "$(cat credentials/pwd-$CLUSTER_NAME)" $APISERVER --insecure-skip-tls-verify
TOKEN=$(KUBECONFIG=/tmp/kc-token oc whoami -t)
k() { curl -sk -H "Authorization: Bearer $TOKEN" "$@"; }
NS=cert-manager-operator

# Catalog: default channel of the package
k "$APISERVER/apis/packages.operators.coreos.com/v1/namespaces/openshift-marketplace/packagemanifests/openshift-cert-manager-operator" \
  | jq -r .status.defaultChannel

# Namespace, OperatorGroup, Subscription (the API server accepts YAML bodies)
k -X POST "$APISERVER/api/v1/namespaces" -H 'Content-Type: application/yaml' --data-binary @- <<EOF
apiVersion: v1
kind: Namespace
metadata: {name: $NS}
EOF
k -X POST "$APISERVER/apis/operators.coreos.com/v1/namespaces/$NS/operatorgroups" -H 'Content-Type: application/yaml' --data-binary @- <<EOF
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata: {name: $NS, namespace: $NS}
spec: {targetNamespaces: [$NS]}
EOF
k -X POST "$APISERVER/apis/operators.coreos.com/v1alpha1/namespaces/$NS/subscriptions" -H 'Content-Type: application/yaml' --data-binary @- <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata: {name: openshift-cert-manager-operator, namespace: $NS}
spec:
  name: openshift-cert-manager-operator
  channel: stable-v1
  source: redhat-operators
  sourceNamespace: openshift-marketplace
EOF

# Installed CSV and its phase
CSV=$(k "$APISERVER/apis/operators.coreos.com/v1alpha1/namespaces/$NS/subscriptions/openshift-cert-manager-operator" | jq -r .status.installedCSV)
k "$APISERVER/apis/operators.coreos.com/v1alpha1/namespaces/$NS/clusterserviceversions/$CSV" | jq -r .status.phase
rm -f /tmp/kc-token
```

### Uninstall

```bash
CSV=$(oc get subscription $PKG -n $NS -o jsonpath='{.status.installedCSV}')
oc delete subscription $PKG -n $NS
oc delete csv $CSV -n $NS
# then the operator's CRDs and namespace if nothing uses them anymore
```
