# 11. OKD on a Single Node, with the Assisted Installer

OKD is the community distribution of OpenShift: the same platform, built from the same sources, on
CentOS Stream CoreOS (SCOS) instead of Red Hat Enterprise Linux CoreOS, with public images and no Red Hat
subscription. The Assisted Installer installs it like OpenShift, with a few differences explained here.

> Tested on 2026-12-06 with OKD `5.0.0-okd-scos.9` on the 4-NIC SNO of this repository, SCOS ISO
> `10.0.20261201-0`. `scripts/deploy-sno-okd-ai.sh` ran end to end in 39 minutes with no manual step:
> cluster installed, LVM Storage (upstream) Ready with the image registry on it, Open Data Hub 2.35
> DataScienceCluster Ready, all 34 ClusterOperators available. The same operators were also tested after
> an installation of the `sno-okd` profile. Three problems of the current SCOS images needed a workaround,
> described below: re-check them with newer OKD releases.

| | OpenShift | OKD |
| --- | --- | --- |
| Release image | `quay.io/openshift-release-dev/ocp-release` | `quay.io/okd/scos-release`, [releases](https://github.com/okd-project/okd/releases) |
| Operating system | RHCOS | CentOS Stream CoreOS (SCOS) |
| Pull secret | Red Hat account | Not needed: images are public (the Assisted Installer still wants one, a placeholder does) |
| Operators of the Assisted Installer (`olm_operators`) | LVM, ODF, OpenShift AI... | None: they subscribe to Red Hat catalogs that OKD does not have |
| Operator catalogs | Red Hat, certified, community | Community catalog only; others can be added (OperatorHub.io...) |

Profiles of this repository: `sno-okd` (OKD alone) and `sno-okd-ai` (OKD with LVM Storage and Open Data
Hub at install time), and `sno-okd-hub` (the hub of a GitOps ZTP lab with OKD only, connected or
disconnected: [ztp/README.md part 18](../ztp/README.md#18-the-same-lab-with-okd)).

## Step 1. Choose the OKD release and its boot image

Stable releases are on GitHub (`prerelease: false`); `5.1.0-okd-scos.ec.*` are previews:

```bash
gh api "repos/okd-project/okd/releases?per_page=100" --paginate \
  --jq '.[] | select(.prerelease == false) | .tag_name' | head -3
oc adm release info quay.io/okd/scos-release:5.0.0-okd-scos.9 | grep -E 'Version:|machine-os'
```
```
5.0.0-okd-scos.9
...
  Version:  5.0.0-okd-scos.9
  machine-os       10.0.20261110-0 CentOS Stream CoreOS 10
```

The discovery ISO is a SCOS live ISO, from
`https://rhcos.mirror.openshift.com/art/storage/prod/streams/c10s/builds/<build>/x86_64/scos-<build>-live-iso.x86_64.iso`
(list: `builds.json` in the same directory). With the current Assisted Installer, which ISO works is not
obvious, see [How it works: which SCOS ISO](#how-it-works-which-scos-iso). In December 2026: `10.0.20261201-0`.

## Step 2. Start the Assisted Installer for OKD

The Assisted Installer indexes its ISOs and releases by minor version: OpenShift 5.0 and OKD 5.0 cannot be
in the same ConfigMap. `assisted-installer/configmap-okd.yml` is `configmap.yml` with the OKD release and
its SCOS ISO:

```bash
cd assisted-installer
podman play kube --down pod.yml                       # forgets every cluster it holds
podman play kube --configmap configmap-okd.yml pod.yml
curl -s http://10.17.3.1:8090/api/assisted-install/v2/openshift-versions | jq -c 'keys'
```
```
["5.0.0-okd-scos.9"]
```

Back to OpenShift later: the same commands with `configmap.yml`.

## Step 3. Deploy

```bash
scripts/preflight.sh sno-okd
scripts/deploy-sno-okd.sh            # OKD alone
scripts/deploy-sno-okd-ai.sh         # or: with LVM Storage and Open Data Hub (step 5)
```

What the profile changes in the calls of the [README](../README.md#4-configure-a-cluster):

- `openshift_version: "5.0.0-okd-scos.9"`, the full version: with `5.0`, an Assisted Installer still
  configured for OpenShift would install OpenShift.
- A placeholder pull secret, created by the script in `okd.pull-secret.json` (ignored by git):
  `{"auths":{"fake":{"auth":"aWQ6cGFzcwo="}}}`.
- No `olm_operators`.
- The infra-env adds `/etc/containers/policy.json` to the discovery ISO through
  `ignition_config_override` (`DISCOVERY_FILES`), see [How it works](#how-it-works-the-discovery-iso-needs-a-policyjson):

```bash
POLICY=$(base64 -w0 config/okd/discovery-policy.json)
IGN=$(jq -nc --arg c "data:;base64,$POLICY" '{ignition: {version: "3.1.0"},
  storage: {files: [{path: "/etc/containers/policy.json", mode: 420, overwrite: true, contents: {source: $c}}]}}')
jq -nc --arg ign "$IGN" '{ignition_config_override: $ign}' \
| curl -s -X PATCH $API/infra-envs/$INFRAENV_ID -H 'Content-Type: application/json' -d @- | jq -r .id
```

The rest is the OpenShift flow: the host registers with its 4 NICs, the installation writes SCOS to the
disk, the node reboots on its static IP.

## Step 4. Operators on OKD

OKD ships one catalog, the community catalog, served from a public Red Hat registry:

```bash
oc get catalogsource -n openshift-marketplace
oc get operatorhub cluster -o jsonpath='{range .status.sources[*]}{.name} disabled={.disabled}{"\n"}{end}'
```
```
NAME                  ...   community-operators   registry.access.redhat.com/redhat/community-operator-index:v5.0   READY
certified-operators disabled=true
community-operators disabled=false
redhat-operators disabled=true
```

More catalogs can be added with a `CatalogSource`, for example OperatorHub.io (479 packages, image public):

```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: operatorhubio-catalog
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: quay.io/operatorhubio/catalog:latest
  displayName: OperatorHub.io
  updateStrategy:
    registryPoll:
      interval: 60m
```

Then `scripts/install-operator.sh <package> -s <catalog>` works as on OpenShift.

What replaces the Red Hat operators, as tested on 2026-12-06:

| On OpenShift | On OKD | Result |
| --- | --- | --- |
| LVM Storage | Upstream LVMS, [openshift/lvm-operator](https://github.com/openshift/lvm-operator), deployed from its manifests (`manifests/okd/lvms-operator.yaml`) | Works: `LVMCluster` Ready, `lvms-vg1` default, PVC bound, registry on it |
| LVM Storage | `topolvm-operator` of OperatorHub.io (Alauda, 2021) | Does not work: waits for a ConfigMap `global-info` of the Alauda platform |
| OpenShift AI | Open Data Hub 2.35, channel `fast` of the community catalog **4.22** | Works with two fixes (step 5): DataScienceCluster Ready, dashboard, KServe RawDeployment |
| OpenShift AI | Open Data Hub 3.x (channel `fast-3`) | Not tested: new APIs (DataScienceCluster v2/v3, Gateway API) |
| ODF | Rook-Ceph, NooBaa (OperatorHub.io) | Not tested |
| OpenShift Virtualization, Service Mesh, GitOps | KubeVirt HyperConverged, Sail (Istio), Argo CD (community catalog) | Not tested |

Open Data Hub is published for the 4.19 to 4.22 community indexes only, not yet for 5.0. Add the 4.22 index
as a second catalog (`community-operators-v422`, in `manifests/okd/odh-operator.yaml`).

## Step 5. LVM Storage and Open Data Hub

After the installation:

```bash
oc apply --server-side -f manifests/okd/lvms-operator.yaml
oc apply -f manifests/okd/lvmcluster.yaml                     # once the lvms-operator pod runs
oc apply -f manifests/okd/odh-operator.yaml
oc apply -f manifests/okd/odh-datasciencecluster.yaml          # once the CSV opendatahub-operator Succeeded
scripts/registry-setup.sh                                      # the registry on lvms-vg1
```

Or with the cluster: `scripts/deploy-sno-okd-ai.sh` gives the operators to the installation as extra
manifests (`EXTRA_MANIFESTS` in `config/sno-okd-ai.env`), and `day2.sh` applies their resources
(`DAY2_MANIFESTS`) once the cluster runs, then waits for the LVMCluster and the DataScienceCluster.

### How it works: what can be an install manifest

Extra manifests are created by the bootstrap control plane, which waits until every one of them exists.
Two kinds of resources never can, and block the installation at "Waiting for bootkube":

- a resource checked by an admission webhook of an operator: the operator does not run during the
  bootstrap, so the webhook never answers. Seen with the `LVMCluster`
  (`failed calling webhook "mlvmcluster.kb.io"`, 600 retries in 20 minutes);
- a resource whose CRD is installed by OLM after the bootstrap, such as the DataScienceCluster.

The operators themselves are fine: CRDs and Deployments (LVMS), or CatalogSource and Subscription (Open
Data Hub, installed by OLM once the cluster runs). Their resources go to `DAY2_MANIFESTS`: `day2.sh` applies
each file as soon as `oc apply --dry-run=server` accepts it. The Assisted Installer does the same for its own
operators, whose resources its controller applies after the installation.

`manifests/okd/odh-operator.yaml` carries the two fixes Open Data Hub 2.35 needs on OKD:

- The operator deploys `registry.redhat.io/openshift4/ose-oauth-proxy-rhel9`, which needs a Red Hat pull
  secret (`ImagePullBackOff`). The Subscription sets `RELATED_IMAGE_OSE_OAUTH_PROXY_IMAGE` to the oauth-proxy
  of the OKD release: `oc adm release info --image-for=oauth-proxy quay.io/okd/scos-release:<version>`.
  Update it with the release.
- The `model-registry-ui` container of the dashboard (image tag `:main`) needs to read the APIServer TLS
  profile, which the 2.35 manifests do not allow: a ClusterRole gives the dashboard service account read
  access to `apiservers.config.openshift.io`.

ODH 2.35 also does not create its DSCInitialization: `odh-datasciencecluster.yaml` contains it.

## How it works: which SCOS ISO

Three SCOS builds were tried with the Assisted Installer of December 2026 (`:latest` images):

| ISO | Result |
| --- | --- |
| `10.0.20251103-0`, the one the release lists in `0000_50_installer_coreos-bootimages.yaml` | Installs, but the node loses its static network at the reboot: the installer (coreos-installer 0.27) puts the network configuration in the initramfs, which this older image cannot read |
| `10.0.20261110-0`, the `machine-os` of the release | The SNO bootstrap fails: `error reading osImageURL from rpm-ostree`. `rpm-ostreed` refuses to start on the live ISO: `/run/ostree-booted found, but no /boot/loader directory` ([okd-project/okd#2381](https://github.com/okd-project/okd/issues/2381), OCPBUGS-145520, OKD-532: ostree 2026.x no longer mounts `/boot` on CoreOS live ISOs) |
| `10.0.20261201-0` | Works, with the `policy.json` fix below |

To see which build a package version arrived in, the `commitmeta.json` of each build lists its packages:

```bash
B=https://rhcos.mirror.openshift.com/art/storage/prod/streams/c10s/builds
curl -s $B/10.0.20261201-0/x86_64/commitmeta.json | jq -r '.["rpmostree.rpmdb.pkglist"][]
  | select(.[0] | test("^(ostree|rpm-ostree|coreos-installer-bootinfra|containers-common|cri-o)$")) | "\(.[0]) \(.[2])"'
```

If no SCOS ISO works with a future release, a RHCOS live ISO (public, from mirror.openshift.com) can serve
for the discovery only: the node installs the operating system of the OKD release anyway.

## How it works: the discovery ISO needs a policy.json

Recent SCOS images ship `containers-common` 6, which installs `policy.json` in `/usr/share/containers/`
only. CRI-O 1.36 looks for it in `/etc/containers/` and `$HOME`. On the discovery ISO, during the SNO
bootstrap, the kubelet then cannot create a single pod:

```
RunPodSandbox ... no policy.json file found at any of the following: "/root/.config/containers/policy.json", "/etc/containers/policy.json"
```

and bootkube loops on `etcdctl failed ... unhealthy cluster`. The installed system is not affected: its
machine configuration writes `/etc/containers/policy.json`. Adding the file to the discovery ISO
(`config/okd/discovery-policy.json`) is enough.

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| Installation stuck at 62 %, node on a DHCP address after the reboot | SCOS ISO too old for the network configuration in the initramfs | A newer ISO (above) |
| Host `error` at the start of the installation: `error reading osImageURL from rpm-ostree` | ostree no longer mounts `/boot` on the live ISO (okd#2381) | An ISO without the problem (above) |
| Stuck at "Waiting for bootkube", `etcdctl failed ... unhealthy cluster` | No `/etc/containers/policy.json` on the discovery ISO | `DISCOVERY_FILES` (step 3) |
| After the installation, pod `assisted-installer/<node>-debug-*` in `ImagePullBackOff` | The installer controller runs `oc debug` with `registry.redhat.io/rhel9/support-tools` | Harmless; `day2.sh` deletes it |
| ODH dashboard in `CrashLoopBackOff`, `oauth-proxy` in `ImagePullBackOff` | Red Hat image | `RELATED_IMAGE_OSE_OAUTH_PROXY_IMAGE` (step 5) |
| ODH dashboard: `denied reading APIServer 'cluster' TLS profile (check RBAC)` | `model-registry-ui:main` | ClusterRole (step 5) |
| Stuck at "Waiting for bootkube", bootkube: `failed calling webhook ...` or `error parsing ... manifest` | An install manifest the bootstrap cannot create, or an invalid one | [What can be an install manifest](#how-it-works-what-can-be-an-install-manifest); `deploy-cluster.sh` now rejects a document without `apiVersion` or `kind` |
