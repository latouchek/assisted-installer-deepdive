# GitOps Zero Touch Provisioning on a single KVM host

Zero Touch Provisioning (ZTP) installs and configures OpenShift clusters from Git. You describe a cluster
in a YAML file, commit it, and a management cluster, the **hub**, does the rest: it powers on the server
through its BMC, boots it on a discovery image, installs OpenShift, adds the new cluster to its fleet and
applies its configuration. Delete the file and the hub removes the cluster.

This guide builds the whole chain on one Linux host. KVM virtual machines play the servers, a Redfish
emulator plays their BMCs, and the hub is a Single Node OpenShift installed with the companion guide
[assisted-installer-deepdive](https://github.com/latouchek/assisted-installer-deepdive). At the end, a
second cluster, **spoke01**, is installed and configured without a single command run on it.

## How to read this guide

- **Step N.** sections are actions: what the step does in one sentence, the commands, what you should
  see. Run them in order.
- **How it works** sections explain. No command in them is needed for the installation.

Commands run as root on the host, from the root of this repository, with `oc` logged in to the hub
(`export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster`).

| Part | Steps | You get |
| --- | --- | --- |
| [1. What ZTP does](#1-what-ztp-does) | (explanation only) | The chain from Git to a configured cluster |
| [2. The lab](#2-the-lab) | (explanation only) | Addresses, sizes, versions |
| [3. The hub](#3-the-hub) | [1](#step-1-deploy-the-hub-cluster) Deploy the hub · [2](#step-2-turn-it-into-a-ztp-hub) Turn it into a ZTP hub | A hub ready to install clusters |
| [4. The bare metal](#4-the-bare-metal) | [3](#step-3-create-the-spoke-machine) Spoke machine · [4](#step-4-give-it-a-bmc) A BMC for it · [5](#step-5-add-the-dns-records) DNS | A powered-off server the hub can drive |
| [5. The cluster in Git](#5-the-cluster-in-git) | [6](#step-6-create-the-secrets) Secrets | The description of spoke01 |
| [6. The configuration in Git](#6-the-configuration-in-git) | (explanation only) | Policies applied wave by wave |
| [7. Start it](#7-start-it) | [7](#step-7-point-argo-cd-at-the-repository) Point Argo CD at Git · [8](#step-8-watch-the-installation) Watch · [9](#step-9-check-the-spoke) Check the spoke | spoke01 installed and configured |
| [8. Living with Git](#8-living-with-git) | | Change, add, remove clusters |
| [9. Troubleshooting](#9-troubleshooting) | | |

---

## 1. What ZTP does

```mermaid
graph LR
  GIT[Git repository] --> ARGO[Argo CD]
  subgraph Hub [Hub cluster]
    ARGO -- siteconfig/ --> SC[SiteConfig operator]
    ARGO -- policies/ --> POL[ACM policies]
    SC --> AI[Assisted Installer service]
    SC --> M3[metal3 / Ironic]
    TALM[TALM] --> POL
  end
  M3 -- Redfish --> BMC[BMC of the server]
  BMC -- power, virtual media --> SPOKE[Spoke cluster]
  AI -- discovery, install --> SPOKE
  POL -- configuration --> SPOKE
```

Each box of the hub has one job:

| Component | Comes from | Job |
| --- | --- | --- |
| Argo CD | OpenShift GitOps | Applies the content of Git to the hub and keeps it identical |
| SiteConfig operator | ACM (MultiClusterHub component) | Turns a `ClusterInstance`, one file per cluster, into the objects below |
| Assisted Installer service | multicluster engine (MCE) | The installer of the deepdive guide, driven by Kubernetes objects instead of REST calls |
| metal3 (Ironic) | OpenShift | Talks to the BMC of the server: power, boot device, virtual media |
| ACM policies | Red Hat Advanced Cluster Management | Describe the configuration a cluster must have, and report or enforce it |
| TALM | Topology Aware Lifecycle Manager | Applies the policies of a new cluster in order, one wave at a time |

### How it works: from one file to many objects

The `ClusterInstance` of a cluster is short (about 80 lines here). The SiteConfig operator renders it
with templates into the objects the installer and metal3 understand:

| Object | Read by | Role |
| --- | --- | --- |
| `ClusterDeployment` | Hive | The cluster: name, domain, pull secret |
| `AgentClusterInstall` | Assisted Installer | Version, networks, number of nodes |
| `InfraEnv` | Assisted Installer | The discovery ISO: SSH key, NTP, static network |
| `NMStateConfig` | Assisted Installer | The static network of each node |
| `BareMetalHost` + Secret | metal3 | The server: BMC address and credentials, boot MAC, root disk |
| `ManagedCluster`, `KlusterletAddonConfig` | ACM | The cluster in the fleet, with its labels |

In the deepdive guide you made the same choices with `curl` calls: create the cluster, create the
infra-env, boot the ISO, set the role and the disk, start the installation. Here metal3 boots the ISO
through the BMC, and the Assisted Installer starts on its own when the host matches the description.

### How it works: what changed since 2025

The first version of this guide (May 2025) used APIs that are now deprecated, and hardware this lab
does not have. This version follows the current way:

| Topic | 2025 | Now |
| --- | --- | --- |
| Cluster description | `ClusterInstance` | Same; the older `SiteConfig` CR is deprecated since OpenShift 4.18 |
| Configuration | `PolicyGenTemplate` | `PolicyGenerator` of ACM (`PolicyGenTemplate` is deprecated, its removal announced) |
| Waves | `ztp-deploy-wave` as a key of the generator | An annotation of each policy, applied by **TALM** (ACM alone applies everything at once) |
| Versions | OpenShift 4.17, ACM 2.13, GitOps 1.12 | OpenShift 5.0, ACM 5.0 (ACM and MCE now follow the OpenShift numbers), GitOps 1.22, TALM 5.0 |
| Content | CNV, SR-IOV, PTP, FEC, ODF on physical servers | LVM Storage and Open Data Hub on a VM |
| Secrets | Placeholders committed in Git | Created on the hub by a script, never in Git |

---

## 2. The lab

| Item | Value |
| --- | --- |
| Host | One Linux machine with 128 GiB of RAM and KVM/libvirt, set up as in the deepdive guide (network `lab-net` 10.17.3.0/24, host = gateway, DNS and NTP `10.17.3.1`) |
| Hub | SNO `hub-cluster.lab.test`, VM `sno-hub`, `10.17.3.10`, 16 vCPU / 48 GiB, OpenShift 5.0.1 |
| Spoke | SNO `spoke01.lab.test`, VM `spoke01-node0`, `10.17.3.30`, 16 vCPU / 48 GiB, disks 120 GiB (system) + 100 GiB (LVM), OpenShift 5.0.1 |
| BMC | sushy-tools on the host, `http://10.17.3.1:8100`, one Redfish system per allowed VM |
| Git | This repository on GitHub, read by Argo CD over HTTPS |

The two VMs use 96 GiB of the 128: stop memory-hungry services on the host (a local LLM server, for
example) while the lab runs.

Repository layout:

```text
hub/          what makes an OpenShift cluster a ZTP hub (operators, MultiClusterHub, ...)
lab/          the fake bare metal: spoke VM (terraform), Redfish emulator, DNS records
siteconfig/   day 1, read by Argo CD: which clusters exist (ClusterImageSet + one folder per cluster)
policies/     day 2, read by Argo CD: the configuration of the clusters (PolicyGenerator)
deployment/   the Argo CD objects that connect the hub to siteconfig/ and policies/
scripts/      prepare-hub.sh, create-spoke-secrets.sh, bootstrap-gitops.sh, status.sh
```

---

## 3. The hub

### Step 1. Deploy the hub cluster

The hub is the SNO of the deepdive guide, with the profile `sno-hub`: OpenShift 5.0, LVM Storage only,
16 vCPU / 48 GiB so that the spoke fits next to it.

```bash
cd /opt/assisted-installer-deepdive
scripts/preflight.sh sno-hub
scripts/deploy-sno-hub.sh                  # ~56 min
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster
oc get clusterversion
```

Expected:

```text
NAME      VERSION   AVAILABLE   PROGRESSING   SINCE   STATUS
version   5.0.1     True        False         9m7s    Cluster version is 5.0.1
```

The profile is described in
[docs/12-sno-hub.md](https://github.com/latouchek/assisted-installer-deepdive/blob/main/docs/12-sno-hub.md)
of the deepdive repository.

### Step 2. Turn it into a ZTP hub

```bash
cd /opt/ztp-blog
scripts/prepare-hub.sh                     # ~10 min
```

Expected, at the end:

```text
04:40:21 OK: MultiClusterHub Running
04:40:21 OK: ClusterInstance API (SiteConfig operator)
04:40:21 OK: default ClusterInstance templates
04:40:21 OK: TALM operator
04:40:22 OK: assisted-service
04:40:22 OK: assisted-image-service
04:40:22 OK: metal3 (Ironic, bare metal operator)
04:40:22    plugin image tag v5.0 (advanced-cluster-management.v5.0.1)
04:40:37 OK: Argo CD repo server with the plugin
04:40:37 Hub ready for GitOps ZTP. Argo CD: https://openshift-gitops-server-openshift-gitops.apps.hub-cluster.lab.test
```

The script applies the files of [`hub/`](hub/) in this order and waits for each result. By hand, it is
one `oc apply -f` per file and the check of the last column:

| # | File | What it adds | Check |
| --- | --- | --- | --- |
| 1 | `operators.yaml` | Subscriptions to ACM (`release-5.0`), OpenShift GitOps (`gitops-1.22`), TALM (`stable`) | `oc get csv -A \| grep -E 'advanced\|gitops\|lifecycle'` |
| 2 | `multiclusterhub.yaml` | ACM itself, which installs MCE; the `siteconfig` component is switched on | `oc get mch -A` shows `Running` |
| 3 | `agentserviceconfig.yaml` | The Assisted Installer service, with the discovery ISO of 5.0 | `oc -n multicluster-engine get pods \| grep assisted` |
| 4 | `provisioning.yaml` | metal3, without provisioning network | `oc -n openshift-machine-api get deploy metal3` |
| 5 | `argocd-policy-generator-patch.yaml` | The PolicyGenerator plugin in Argo CD | the repo server has an init container `policy-generator-install` |

### How it works: the pieces of a hub

**ACM and MCE.** The MultiClusterHub installs the multicluster engine, which holds the cluster
lifecycle: Hive, the Assisted Installer service, the import of clusters. ACM adds the policies and, with
the `siteconfig` component, the `ClusterInstance` API. Since OpenShift 5.0, ACM and MCE use the version
numbers of OpenShift: ACM 5.0 is the release after 2.17.

**The Assisted Installer service.** The `AgentServiceConfig` starts on the hub the same service as the
podman pod of the deepdive guide. Its `osImages` list plays the role of `OS_IMAGES` in the pod
configuration: one discovery ISO per OpenShift minor version. Its database and ISO cache go to the
default StorageClass, `lvms-vg1`.

**metal3 on a hub with platform "none".** A SNO installed by the Assisted Installer has no bare metal
platform, so metal3 does not run by default. The `Provisioning` object starts it anyway, with
`provisioningNetwork: Disabled`: Ironic cannot PXE boot anything, only virtual media drivers work
(`redfish-virtualmedia`). This is enough for ZTP, where the discovery ISO is always mounted through the
BMC.

**The PolicyGenerator plugin.** Argo CD renders `policies/` with kustomize. The `PolicyGenerator` files
are not Kubernetes objects: they configure a kustomize plugin that writes the policies. The patch adds an
init container that copies the plugin from an ACM image (`multicluster-operators-subscription-rhel9`,
same tag as ACM) into the repo server of Argo CD.

**Why ACM is not installed with the cluster.** The Assisted Installer can install MCE (`mce` in its
operator list) but not ACM, GitOps or TALM. Putting their Subscriptions in the install manifests would
save a few minutes at most: the MultiClusterHub, the AgentServiceConfig and the Provisioning need CRDs
that the operators create, so they come after the installation anyway.

---

## 4. The bare metal

A ZTP hub expects servers with a BMC it can reach. Here, a VM and a Redfish emulator.

### Step 3. Create the spoke machine

```bash
terraform -chdir=lab/terraform/spoke init
terraform -chdir=lab/terraform/spoke apply
virsh domstate spoke01-node0
```

Expected: `shut off`. The VM is defined but stays off: the hub powers it on. It has two disks (`vda`
for the system, `vdb` for LVM Storage), one NIC on `lab-net` with the MAC `ba:bb:cc:11:90:20`, and no
CD-ROM: one is added when the hub inserts the virtual media.

### Step 4. Give it a BMC

```bash
lab/setup-sushy.sh spoke01-node0
P=$(cat /etc/sushy/bmc-password)
curl -sL -u admin:$P http://10.17.3.1:8100/redfish/v1/Systems/spoke01-node0 | jq '{Name, PowerState}'
```

Expected:

```text
VM spoke01-node0 (bdb9b42e-...) -> Redfish system http://10.17.3.1:8100/redfish/v1/Systems/spoke01-node0
sushy-tools answers on http://10.17.3.1:8100 (user admin, password in /etc/sushy/bmc-password)
{
  "Name": "spoke01-node0",
  "PowerState": "Off"
}
```

### How it works: sushy-tools

[sushy-tools](https://opendev.org/openstack/sushy-tools) answers the Redfish API like the BMC of a
server and turns each call into libvirt operations: `ComputerSystem.Reset` starts the VM, `InsertMedia`
downloads the ISO and attaches it as a CD-ROM, a `PATCH` of `Boot` changes the boot order. It runs as a
systemd service generated by Quadlet ([`lab/sushy/sushy-tools.container`](lab/sushy/sushy-tools.container)),
with the libvirt socket of the host mounted in the container.

The script restricts it:

- it listens on `10.17.3.1` only, the lab network where the hub lives;
- it asks for a user and a password (`/etc/sushy/htpasswd`, generated, never in Git);
- only the VMs given as arguments are visible: the hub VM cannot be powered off by mistake.

A VM is addressed by its name, `.../Systems/spoke01-node0`, and sushy-tools redirects to its UUID. The
UUID changes each time terraform re-creates the VM, the name does not, so the BMC address in Git stays
valid. The port is 8100 because 8000, the usual one, was already taken on the reference host.

### Step 5. Add the DNS records

```bash
cp lab/dnsmasq-spoke01.conf /etc/dnsmasq.d/ztp-spoke01.conf && systemctl restart dnsmasq
dig +short @10.17.3.1 api.spoke01.lab.test test.apps.spoke01.lab.test
dig +short @10.17.3.1 -x 10.17.3.30
```

Expected: `10.17.3.30` twice, then `spoke01-node0.spoke01.lab.test.`. The reverse record gives the node
its name.

---

## 5. The cluster in Git

[`siteconfig/`](siteconfig/) says which clusters must exist:

```text
siteconfig/
├── kustomization.yaml          clusterimagesets.yaml + one line per cluster
├── clusterimagesets.yaml       the OpenShift releases the clusters can use
└── spoke01/
    ├── kustomization.yaml
    ├── namespace.yaml          every hub object of the cluster lives in the namespace "spoke01"
    └── clusterinstance.yaml    the cluster
```

### How it works: the ClusterInstance, field by field

[`siteconfig/spoke01/clusterinstance.yaml`](siteconfig/spoke01/clusterinstance.yaml):

| Field | Value | Why |
| --- | --- | --- |
| `clusterName`, `baseDomain` | `spoke01`, `lab.test` | API `api.spoke01.lab.test`, applications `*.apps.spoke01.lab.test` |
| `clusterImageSetNameRef` | `img5.0.1-x86-64` | The release, pinned in Git: rebuilding the cluster gives the same version |
| `pullSecretRef` | `pull-secret` | A Secret in the namespace of the cluster, created in Step 6 |
| `machineNetwork`, `clusterNetwork`, `serviceNetwork` | `10.17.3.0/24`, defaults | As in the deepdive guide |
| `additionalNTPSources` | `10.17.3.1` | The host serves time to the lab; the installer checks the clock of each host |
| `extraLabels.ManagedCluster` | `sites: lab`, `ztp-profile: sno-ai` | Labels of the cluster in ACM: the policies select clusters with them |
| `templateRefs` | `ai-cluster-templates-v1` | Default templates of the SiteConfig operator for the Assisted Installer |
| `nodes[].bmcAddress` | `redfish-virtualmedia+http://10.17.3.1:8100/redfish/v1/Systems/spoke01-node0` | Driver (`redfish-virtualmedia`), protocol (`+http`, no TLS here) and Redfish system |
| `nodes[].bmcCredentialsName` | `spoke01-bmc` | Secret with the user and password of the BMC (Step 6) |
| `nodes[].bootMACAddress` | `ba:bb:cc:11:90:20` | How metal3 and the installer recognise the server |
| `nodes[].bootMode` | `legacy` | The VM boots in BIOS mode (machine type `pc`) |
| `nodes[].rootDeviceHints` | `deviceName: /dev/vda` | The system disk; `vdb` stays free for LVM Storage |
| `nodes[].nodeNetwork` | static IP `10.17.3.30` on `ens3` | Rendered into an NMStateConfig, used by the discovery ISO and by the installed node |

Two choices worth knowing:

- **No secret in Git.** The repository is public. The pull secret and the BMC password are created on
  the hub by a script; the ClusterInstance only refers to them by name.
- **The release is an object of its own.** A `ClusterImageSet` names a release image. Adding a release
  to the fleet is adding one there; moving a new cluster to it is changing one line of its
  ClusterInstance.

### Step 6. Create the secrets

```bash
scripts/create-spoke-secrets.sh spoke01
```

Expected:

```text
Secrets in namespace spoke01:
pull-secret   kubernetes.io/dockerconfigjson
spoke01-bmc   Opaque
```

The pull secret comes from `/opt/assisted-installer-deepdive/pull-secret.json` (`PULL_SECRET_FILE`), the
BMC password from `/etc/sushy/bmc-password`.

---

## 6. The configuration in Git

[`policies/`](policies/) says what every cluster of a kind must have once installed. One generator,
[`policies/sno-ai.yaml`](policies/sno-ai.yaml), writes four policies for the clusters labelled
`ztp-profile=sno-ai`:

| Wave | Policy | Manifests ([`source-crs/`](policies/source-crs/)) | Compliant when |
| --- | --- | --- | --- |
| 10 | `sno-ai-lvm-operator` | Namespace, OperatorGroup, Subscription `lvms-operator` (`stable-5.0`) | the Subscription is `AtLatestKnown` |
| 20 | `sno-ai-lvm-storage` | `LVMCluster` on `/dev/vdb`, default StorageClass `lvms-vg1` | the LVMCluster is `Ready` |
| 30 | `sno-ai-odh-operator` | Catalog of the 4.22 community operators, Subscription `opendatahub-operator` (`fast`) | the Subscription is `AtLatestKnown` |
| 40 | `sno-ai-odh-config` | `DSCInitialization`, `DataScienceCluster` (KServe RawDeployment, no Service Mesh) | the DataScienceCluster is `Ready` |

### How it works: PolicyGenerator

Each entry of `policies:` becomes one ACM `Policy`, which wraps its manifests in a
`ConfigurationPolicy`. `policyDefaults` gives the common values:

- `namespace: ztp-policies`: where the policies live on the hub. TALM only handles policies in
  namespaces whose name starts with `ztp`.
- `placement`: one `Placement` that selects the clusters labelled `ztp-profile=sno-ai`. A Placement only
  sees the clusters of the cluster sets bound to its namespace: `policies/namespaces.yaml` binds `global`.
- `remediationAction: inform`: the policies only report. See TALM below.

A `status` field in a manifest is a check, not something to write: `status.state: AtLatestKnown` in a
Subscription makes the policy compliant only once the operator is installed. This is what lets a wave
wait until the previous one is really done, not just applied.

To see what Argo CD will apply, render the policies on your machine with the same plugin:

```bash
mkdir -p /tmp/kplugin/policy.open-cluster-management.io/v1/policygenerator
podman create --name pg registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9:v5.0
podman cp pg:/policy-generator/PolicyGenerator-not-fips-compliant \
  /tmp/kplugin/policy.open-cluster-management.io/v1/policygenerator/PolicyGenerator && podman rm pg
KUSTOMIZE_PLUGIN_HOME=/tmp/kplugin oc kustomize --enable-alpha-plugins policies | grep -E '^kind:' | sort | uniq -c
```

```text
      1 kind: ManagedClusterSetBinding
      2 kind: Namespace
      1 kind: Placement
      1 kind: PlacementBinding
      4 kind: Policy
```

### How it works: TALM and the waves

If the policies were `enforce`, ACM would apply all of them at once on a new cluster: the LVMCluster
before its operator, the DataScienceCluster before its CRD. They would converge in the end, after many
errors. GitOps ZTP does it in order instead:

1. The policies stay `inform`. Each one has the annotation `ran.openshift.io/ztp-deploy-wave`.
2. When a new cluster becomes available, TALM creates a `ClusterGroupUpgrade` named after it in
   `ztp-install`, labels the cluster `ztp-running`, and copies its policies in `enforce` mode, one at a
   time, lowest wave first.
3. Each copy stays until the policy is compliant, then TALM moves to the next one.
4. At the end, TALM labels the cluster `ztp-done` and removes the copies. The `inform` policies keep
   reporting drift afterwards.

### How it works: why Open Data Hub

OpenShift AI (`rhods-operator`) is not published for OpenShift 5.0 yet (December 2026), and the 5.0
community catalog does not have `opendatahub-operator` either. Open Data Hub is the upstream project of
OpenShift AI: the policy adds the public community catalog of 4.22 and installs ODH 2.35, the generation
of OpenShift AI 2.25. The same manifests run on OKD 5.0 in the deepdive guide. When OpenShift AI reaches
the 5.0 catalog, the policy changes to `rhods-operator`, and the clusters follow Git.

---

## 7. Start it

### Step 7. Point Argo CD at the repository

```bash
scripts/bootstrap-gitops.sh main          # or a branch, to test changes before merging them
```

Expected, after a minute:

```text
Argo CD follows https://github.com/latouchek/ztp-blog.git, branch main:
APP        PATH         REVISION   SYNC     HEALTH
clusters   siteconfig   main       Synced   Healthy
policies   policies     main       Synced   Healthy
```

### How it works: the Argo CD side

[`deployment/`](deployment/) holds two `Application`s and two `AppProject`s:

| Application | Reads | Project | The project allows |
| --- | --- | --- | --- |
| `clusters` | `siteconfig/` | `ztp-clusters` | Namespace, ClusterImageSet, ClusterInstance |
| `policies` | `policies/` | `ztp-policies` | ManagedClusterSetBinding, Placement, Policy, PlacementBinding, PolicySet, in `ztp-*` namespaces |

The projects are a safety net: if someone commits a Secret into `siteconfig/`, Argo CD refuses to sync
it. Both Applications sync automatically with `prune` and `selfHeal`: Git wins over manual changes, and
an object removed from Git is removed from the hub.

The script creates the Applications with the right repository and branch from the start. Creating them
with `main` and patching the branch afterwards would let Argo CD sync `main` in between.

### Step 8. Watch the installation

```bash
scripts/status.sh spoke01                 # run it again as often as you like
```

What happens, with the times of the reference run (2026-12-07):

| Time | Layer | What you see |
| --- | --- | --- |
| +0 | Argo CD | `clusters` and `policies` `Synced`; ClusterInstance `RenderedTemplatesApplied=True` |
| +1 min | metal3 | BareMetalHost `inspecting`: Ironic inserts the ISO through Redfish and powers the VM on |
| +8 min | Assisted Installer | Agent `spoke01-node0` registered and approved, then `known` |
| +10 min | Assisted Installer | AgentClusterInstall `installing` |
| +43 min | Assisted Installer | AgentClusterInstall `adding-hosts`, `Completed=True`; ClusterInstance `Provisioned=True` |
| +43 min | ACM, TALM | ManagedCluster available, label `ztp-running`; ClusterGroupUpgrade `spoke01` remediating |
| +44 to +50 min | TALM | Waves 10 to 40 compliant one after the other (LVM operator 1 min, LVMCluster 30 s, ODH operator 1 min, DataScienceCluster 4 min) |
| +50 min | TALM | ClusterGroupUpgrade `Completed`, label `ztp-done`, the policies back to `inform` and `Compliant` |

On the host, the requests of the hub to the BMC show the boot sequence:

```bash
journalctl -u sushy-tools | grep -E 'POST|PATCH'
```

```text
"POST /redfish/v1/Systems/.../VirtualMedia/Cd/Actions/VirtualMedia.InsertMedia HTTP/1.1" 204
"PATCH /redfish/v1/Systems/spoke01-node0 HTTP/1.1" 307
"PATCH /redfish/v1/Systems/... HTTP/1.1" 204
"POST /redfish/v1/Systems/.../Actions/ComputerSystem.Reset HTTP/1.1" 204
```

### Step 9. Check the spoke

```bash
oc -n spoke01 extract secret/spoke01-admin-kubeconfig --keys=kubeconfig --to=- > /tmp/spoke01.kubeconfig
oc --kubeconfig /tmp/spoke01.kubeconfig get nodes,clusterversion
oc --kubeconfig /tmp/spoke01.kubeconfig get storageclass,datasciencecluster
```

Expected:

```text
NAME                 STATUS   ROLES                         AGE   VERSION
node/spoke01-node0   Ready    control-plane,master,worker   33m   v1.36.5

NAME                                         VERSION   AVAILABLE   PROGRESSING   SINCE   STATUS
clusterversion.config.openshift.io/version   5.0.1     True        False         7m46s   Cluster version is 5.0.1

NAME                                             PROVISIONER   RECLAIMPOLICY   VOLUMEBINDINGMODE
storageclass.storage.k8s.io/lvms-vg1 (default)   topolvm.io    Delete          WaitForFirstConsumer

NAME                                                               READY   REASON
datasciencecluster.datasciencecluster.opendatahub.io/default-dsc   True
```

On the hub, the end of the story:

```bash
oc -n ztp-install get clustergroupupgrade spoke01
oc get policies -n spoke01
```

```text
NAME      AGE    STATE       DETAILS
spoke01   7m7s   Completed   All clusters are compliant with all the managed policies

NAME                               REMEDIATION ACTION   COMPLIANCE STATE   AGE
ztp-policies.sno-ai-lvm-operator   inform               Compliant          49m
ztp-policies.sno-ai-lvm-storage    inform               Compliant          49m
ztp-policies.sno-ai-odh-config     inform               Compliant          49m
ztp-policies.sno-ai-odh-operator   inform               Compliant          49m
```

The Open Data Hub dashboard is at `https://odh-dashboard-opendatahub.apps.spoke01.lab.test` (log in with
kubeadmin of the spoke).

The kubeadmin password is in the Secret `spoke01-admin-password` of the same namespace.

---

## 8. Living with Git

Everything goes through commits; Argo CD and TALM do the rest.

| You want to | Change in Git | What the hub does |
| --- | --- | --- |
| Add a cluster | Copy `siteconfig/spoke01` to `siteconfig/spoke02`, change names, IP, MAC and BMC; add `spoke02` to `siteconfig/kustomization.yaml`. Before the commit: its secrets (Step 6), its VM, BMC entry and DNS records (Steps 3 to 5) | Installs it, then TALM applies the policies that match its labels |
| Change the configuration of a kind of cluster | Edit `policies/sno-ai.yaml` or its `source-crs/` | The `inform` policies report the drift; to enforce it, create a `ClusterGroupUpgrade` (below) |
| Give a cluster another configuration | Change its `ztp-profile` label in its ClusterInstance and add a generator for that profile | The placements follow the labels |
| Remove a cluster | Remove its line from `siteconfig/kustomization.yaml` | Argo CD deletes the ClusterInstance (prune); the hub detaches the cluster and deletes its objects. Power the VM off and destroy it with terraform |

A change of policies on an installed cluster (`ztp-done`) is applied by a `ClusterGroupUpgrade` you
create, the same kind of object TALM created for the installation:

```yaml
apiVersion: ran.openshift.io/v1alpha1
kind: ClusterGroupUpgrade
metadata:
  name: spoke01-update
  namespace: ztp-install
spec:
  clusters: [spoke01]
  managedPolicies: [sno-ai-odh-config]
  enable: true
  remediationStrategy:
    maxConcurrency: 1
    timeout: 60
```

---

## 9. Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| TALM pod in `CrashLoopBackOff`: `no matches for work.open-cluster-management.io/v1` | TALM needs the ManifestWork API, which the MultiClusterHub creates | Nothing: it starts once the MultiClusterHub is `Running`. `prepare-hub.sh` checks TALM after it |
| `subscriptions.apps.open-cluster-management.io ... not found`, `applications.app.k8s.io ... not found` | Once ACM is installed, `subscription` and `application` are ambiguous short names | Use the full names: `subscriptions.operators.coreos.com`, `applications.argoproj.io` |
| Argo CD: `resource :Secret is not permitted in project ztp-clusters` | A Secret in `siteconfig/`, or an old revision being synced | Keep secrets out of Git (Step 6); check the revision of the Application |
| Argo CD: destination `namespace ''` does not match `ztp-*` | Application without a destination namespace | `deployment/policies-app.yaml` sets `ztp-policies` |
| sushy-tools: `Port 8000 is in use` | Another service on the host | `SUSHY_PORT=<port> lab/setup-sushy.sh`, and the same port in `bmcAddress` |
| sushy-tools: `access denied` for a VM, or HTTP 500 for a VM name | The VM is not in the allowed list, or was re-created | Run `lab/setup-sushy.sh <vm>` again |
| BareMetalHost stuck in `registering` or `inspecting` | Ironic cannot reach the BMC, or the VM does not boot the ISO | `journalctl -u sushy-tools`, `virsh domblklist spoke01-node0` (a CD-ROM must be listed), the VM console |
| Agent not registering | Static network or DNS | `virsh console spoke01-node0`, DNS records of Step 5, `oc -n spoke01 get nmstateconfig -o yaml` |
| Policies stay `inform` and never apply | No ClusterGroupUpgrade: the cluster already has `ztp-done`, or the policies are not in a `ztp*` namespace | Create a ClusterGroupUpgrade (part 8) |

To start over: remove `spoke01` from `siteconfig/kustomization.yaml` (or delete the ClusterInstance),
wait until the objects of its namespace are gone, then `terraform -chdir=lab/terraform/spoke destroy`
and `apply`, and `lab/setup-sushy.sh` again for the new UUID.
