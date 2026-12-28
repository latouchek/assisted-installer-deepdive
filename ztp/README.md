# GitOps Zero Touch Provisioning on a single KVM host

Zero Touch Provisioning (ZTP) installs and configures OpenShift clusters from Git. You describe a cluster
in a YAML file, commit it, and a management cluster, the **hub**, does the rest: it powers on the server
through its BMC, boots it on a discovery image, installs OpenShift, adds the new cluster to its fleet and
applies its configuration. Delete the file and the hub removes the cluster.

This guide builds the whole chain on one Linux host. KVM virtual machines play the servers, a Redfish
emulator plays their BMCs, and the hub is a Single Node OpenShift installed with the first guide of this
repository, [the Assisted Installer deep dive](../README.md). A first cluster,
**spoke01** (OpenShift 5.0 with Open Data Hub), is installed and configured without a single command run on
it. Then it is removed and replaced by **spoke02** (OpenShift 4.22 with OpenShift AI), with commits only, and
spoke02 by **spoke03**, which has the network of the hub: four NICs, a bond on a VLAN trunk, a secondary
network.

## How to read this guide

- **Step N.** sections are actions: what the step does in one sentence, the commands, what you should
  see. Run them in order.
- **How it works** sections explain. No command in them is needed for the installation.

Commands run as root on the host, from the folder `ztp/` of this repository, with `oc` logged in to the hub
(`export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster`).

Argo CD reads the clusters and their configuration from Git, and you change them with commits: work in
your own fork of this repository and give its URL to the bootstrap script (`GIT_REPO=...`, Step 7).

| Part | Steps | You get |
| --- | --- | --- |
| [1. What ZTP does](#1-what-ztp-does) | (explanation only) | The chain from Git to a configured cluster |
| [2. The lab](#2-the-lab) | (explanation only) | Addresses, sizes, versions |
| [3. The hub](#3-the-hub) | [1](#step-1-deploy-the-hub-cluster) Deploy the hub · [2](#step-2-turn-it-into-a-ztp-hub) Turn it into a ZTP hub | A hub ready to install clusters |
| [4. The bare metal](#4-the-bare-metal) | [3](#step-3-create-the-spoke-machine) Spoke machine · [4](#step-4-give-it-a-bmc) A BMC for it · [5](#step-5-add-the-dns-records) DNS | A powered-off server the hub can drive |
| [5. The cluster in Git](#5-the-cluster-in-git) | [6](#step-6-create-the-secrets) Secrets | The description of spoke01 |
| [6. The configuration in Git](#6-the-configuration-in-git) | (explanation only) | Policies applied wave by wave |
| [7. Start it](#7-start-it) | [7](#step-7-point-argo-cd-at-the-repository) Point Argo CD at Git · [8](#step-8-watch-the-installation) Watch · [9](#step-9-check-the-spoke) Check the spoke | spoke01 installed and configured |
| [8. Replace the cluster](#8-replace-the-cluster) | [10](#step-10-remove-spoke01-from-git) Remove spoke01 from Git · [11](#step-11-clean-up-the-host) Clean up the host · [12](#step-12-prepare-the-machine-of-spoke02) Machine of spoke02 · [13](#step-13-add-spoke02-to-git) Add spoke02 to Git · [14](#step-14-watch-and-check-spoke02) Watch and check | spoke02 (OpenShift 4.22, OpenShift AI) in place of spoke01 |
| [9. A spoke with the network of the hub](#9-a-spoke-with-the-network-of-the-hub) | [15](#step-15-remove-spoke02) Remove spoke02 · [16](#step-16-prepare-a-machine-with-four-nics) Machine with four NICs · [17](#step-17-add-spoke03-to-git) Add spoke03 · [18](#step-18-check-the-network-of-spoke03) Check its network | spoke03: bond, VLAN, secondary network, OpenShift AI |
| [10. Workloads from Git](#10-workloads-from-git) | [19](#step-19-give-argo-cd-access-to-the-spokes) Argo CD access to the spokes · [20](#step-20-label-the-spoke-and-watch-the-sync) Label the spoke, watch · [21](#step-21-query-the-model) Query the model · [22](#step-22-use-an-external-model) External model · [23](#step-23-the-same-objects-through-the-api) The same through the API | A data science project, an inference service and an external LLM on spoke03, from Git |
| [11. A RAG application on OpenShift AI](#11-a-rag-application-on-openshift-ai) | [24](#step-24-deploy-the-building-blocks) Building blocks · [25](#step-25-build-the-images) Images · [26](#step-26-run-the-ingestion-pipeline) Ingestion pipeline · [27](#step-27-chat-with-the-documentation) Chat · [28](#step-28-follow-the-notebook) Notebook · [29](#step-29-turn-on-ogx-and-gen-ai-studio) OGX and Gen AI Studio · [30](#step-30-the-ogx-server-of-the-project) OGX server · [31](#step-31-fill-the-vector-store) Vector store · [32](#step-32-ask-through-the-responses-api) Responses API · [33](#step-33-the-playground-of-the-dashboard) Playground · [34](#step-34-add-your-own-documents-a-swagger) Your own documents · [35](#step-35-a-legal-knowledge-base-through-the-api) Legal knowledge base, API | A chatbot that answers on the guides of this lab, with its sources: written by hand, then with the RAG of OpenShift AI |
| [12. Monitor and debug](#12-monitor-and-debug) | | Where to look at each layer, from Git to the policies |
| [13. Living with Git](#13-living-with-git) | | Change, add, remove clusters |
| [14. Troubleshooting](#14-troubleshooting) | | Known problems and their fixes |
| [15. An agent for this lab](#15-an-agent-for-this-lab) | | The skill `ztp-lab` for Hermes |
| [16. The hub and the spokes on two hosts](#16-the-hub-and-the-spokes-on-two-hosts) | [36](#step-36-put-both-hosts-on-a-bridge-of-the-lan) Bridge of the LAN · [37](#step-37-deploy-the-hub-on-the-hub-host) Hub on the hub host · [38](#step-38-dns-for-the-two-hosts-and-the-laptop) DNS · [39](#step-39-prepare-the-spokes-host) Spokes host · [40](#step-40-prepare-the-hub-point-argo-cd-at-git) Hub and Argo CD · [41](#step-41-watch-spoke03-and-its-workloads) Watch | The hub on a second machine, every VM on the LAN, the consoles from a laptop |
| [17. A disconnected lab](#17-a-disconnected-lab) | [42](#step-42-prepare-the-hub-from-the-mirror) Hub from the mirror · [43](#step-43-secrets-of-the-spoke) Secrets · [44](#step-44-point-argo-cd-at-gitea) Argo CD on Gitea · [45](#step-45-watch-the-installation) Watch · [46](#step-46-start-again-from-nothing) Start again | The hub and spoke03 installed with no Internet |
| [18. The same lab with OKD](#18-the-same-lab-with-okd) | [47](#step-47-the-okd-hub) OKD hub · [48](#step-48-the-catalog-of-the-lab) Catalog · [49](#step-49-prepare-the-okd-hub) Prepare the hub · [50](#step-50-spoke03-with-okd) spoke03 · [51](#step-51-s3-with-noobaa) S3 · [52](#step-52-the-disconnected-okd-lab) Disconnected | The lab with OKD only, connected and disconnected |
| [19. A hyperconverged cluster](#19-a-hyperconverged-cluster) | [53](#step-53-make-room-remove-spoke03) Remove spoke03 · [54](#step-54-the-vms-their-bmcs-the-dns-ksm) VMs, BMCs, DNS, KSM · [55](#step-55-the-clusterinstance-of-three-nodes) ClusterInstance · [56](#step-56-the-policies-storage-virtualization-trunk) Policies · [57](#step-57-a-virtual-machine-on-vlan-22) VM on VLAN 22 · [58](#step-58-live-migration) Live migration | Three nodes with ODF Ceph and OpenShift Virtualization, VMs on the trunk |
| [20. Change the role of a cluster](#20-change-the-role-of-a-cluster-from-virtual-machines-to-openshift-ai) | [59](#step-59-a-profile-that-also-removes) A profile that removes · [60](#step-60-change-the-labels-in-git) Labels in Git · [61](#step-61-apply-it-a-clustergroupupgrade) ClusterGroupUpgrade · [62](#step-62-check) Check | hci01 from OpenShift Virtualization to OpenShift AI, without reinstalling |
| [21. OpenShift AI workbenches in action](#21-openshift-ai-workbenches-in-action) | [63](#step-63-spoke03-back-without-workloads) spoke03 back · [64](#step-64-prepare-the-projects) Prepare · [65](#step-65-data-exploration-in-jupyterlab) JupyterLab · [66](#step-66-code-against-the-llm-in-code-server) code-server and the LLM · [67](#step-67-a-pipeline-from-a-notebook) Pipeline · [68](#step-68-record-it-yourself) Record | Three projects and workbenches, recorded in the dashboard |
| [22. Workspace as a Service](#22-workspace-as-a-service) | [69](#step-69-users) Users · [70](#step-70-the-workspaces-in-git) Workspaces in Git · [71](#step-71-the-same-through-the-api) API · [72](#step-72-the-users-side) The user's side | A workspace per user, by Git or by the API, with quotas and isolation |
| [23. Any model, any source](#23-any-model-any-source-serving-a-model-of-hugging-face) | [73](#step-73-the-pipeline-from-hugging-face-to-three-endpoints) Pipeline · [74](#step-74-the-same-in-the-dashboard-wui) Dashboard · [75](#step-75-the-same-from-git-ztp) Git · [76](#step-76-a-model-registry-by-policy) Model registry · [77](#step-77-an-app-that-uses-the-model-on-the-hub) App on the hub · [78](#step-78-move-the-app-from-the-hub-to-the-spoke-with-acm) Move it with ACM | A model of Hugging Face served from hf://, S3 and oci://, three ways |
| [24. A model on the GPU of the hub](#24-a-model-on-the-gpu-of-the-hub-used-by-the-spokes) | [79](#step-79-openshift-ai-on-the-hub) OpenShift AI on the hub · [80](#step-80-a-model-for-8-gb) A model for 8 GB · [81](#step-81-serve-it-on-the-gpu) Serve it on the GPU · [82](#step-82-the-spoke-a-relay-a-connection-a-workbench) The spoke · [83](#step-83-gen-ai-studio-on-the-spoke) Gen AI Studio · [84](#step-84-an-app-on-the-spoke-that-troubleshoots-the-hub) Troubleshooter app · [85](#step-85-the-troubleshooter-reads-the-spokes-through-acm-and-shows-the-gpu) Fleet and GPU panel · [86](#step-86-why-the-kv-cache-stays-low-and-the-metrics-of-vllm-every-2-s) KV cache, vLLM every 2 s · [87](#step-87-the-troubleshooter-acts-when-you-approve) actions on approval | Qwen3 4B on the RTX 3070 of the hub, used from the workbench, the playground and a troubleshooting chat on spoke03 |
| [25. A spoke with its own GPU, one S3 for all](#25-a-spoke-with-its-own-gpu-one-s3-for-all) | [88](#step-88-prepare-the-host) Host · [89](#step-89-the-vm-its-bmc-dns-secrets) VM, BMC, DNS, secrets · [90](#step-90-the-cluster-and-its-profile-in-git) Git · [91](#step-91-the-shared-s3) Shared S3 · [92](#step-92-a-14b-model-on-the-gpu-from-the-shared-s3) Model · [93](#step-93-the-troubleshooter-asks-this-model-first) Troubleshooter · [94](#step-94-do-it-again-without-inventing) Do it again | spoke04 on a third host with an RTX 5080, OpenShift AI, Qwen3 14B read from the S3 of spoke03 |

---

## The scenarios of this lab

The guide is also a log: each scenario was run on this lab, and each part keeps what went wrong and how it was fixed
(its troubleshooting table). Read them in order, or jump to the one you need.

| Scenario | Parts | What it teaches |
| --- | --- | --- |
| A hub, then a first SNO spoke from Git | 3 to 7 | The chain Git, Argo CD, SiteConfig, metal3, Assisted Installer, ACM; policies in TALM waves |
| Replace a spoke, add S3 object storage | 8 | A cluster leaves Git, another comes; NooBaa (ODF MCG) without Ceph |
| A spoke with the network of the hub | 9 | Several NICs, an active-backup bond on a VLAN trunk, VLANs added by policy |
| Workloads and OpenShift AI from Git | 10, 11 | The third layer: ApplicationSet and Placement; a RAG application on OpenShift AI |
| Watch, debug, live with Git | 12, 13, 14 | Find the first layer that is not done; apply a policy change with a ClusterGroupUpgrade |
| The hub and the spokes on two hosts | 16 | Clusters on the LAN, DNS for the laptop, which ports between hub and spokes |
| A disconnected lab | 17 | Mirror registry, image server, Git mirror, a boundary that keeps the VMs off the Internet |
| The same lab with OKD only | 18 | The community builds (stolostron, argocd-operator, Open Data Hub, NooBaa) and their gaps |
| A hyperconverged cluster | 19 | Three nodes with ODF Ceph and OpenShift Virtualization, VMs on the trunk, live migration; memory and KSM |
| Change the role of a cluster | 20 | A profile that removes (`mustnothave`): from virtual machines to OpenShift AI without reinstalling |
| OpenShift AI workbenches in action | 21 | Projects, workbenches, connections (a custom connection type for an LLM), code in JupyterLab and code-server, a pipeline from a notebook; recorded as videos |
| Workspace as a Service | 22 | A workspace per user (project, quota, storage, bucket, workbench) from Git or from the API; users, isolation, lifecycle, timings |
| Any model, any source | 23 | A model of Hugging Face outside the catalog, checked, copied, packaged and served from `hf://`, S3 and `oci://` by one runtime; three ways: a pipeline, the dashboard (videos), Git |
| A model on the GPU of the hub | 24 | OpenShift AI on the hub serves a 4-bit model on its GPU behind a token; the OpenShift AI of a spoke uses it from a workbench and Gen AI Studio; choosing a model for 8 GB, the KV cache, a TLS relay; an app on the spoke that troubleshoots the hub and its spokes (through ACM) with read-only tools, with a live GPU panel; recorded |
| A spoke with its own GPU, one S3 for all | 25 | A third host (Ubuntu, netplan), the GPU Operator by policy, a readiness check that lies, one object storage shared by three clusters over HTTPS |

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

### How it works: three layers, one repository

ZTP manages a cluster from the bare metal up, and every layer is a folder of this repository:

| Layer | What | Where in Git | Applied by |
| --- | --- | --- | --- |
| Infrastructure | The server (BMC, boot MAC, disks), its network at installation (NICs, bond, addresses, routes), the cluster (release, networks) | `siteconfig/` (one ClusterInstance per cluster) | Argo CD, SiteConfig operator, metal3, Assisted Installer |
| Configuration and operators | Operators and their configuration, network added after installation (VLANs), storage | `policies/` (PolicyGenerator) | Argo CD, ACM policies, TALM |
| Workloads | What runs on the cluster: data science projects, workbenches, pipelines, inference services | `workloads/` (one folder per workload) | Argo CD of the hub, one Application per spoke (ApplicationSet + ACM Placement) |

Changing any of them is a commit. The parts of this guide follow these layers: the hub (3), the bare
metal and the cluster (4, 5, 9), the configuration (6, 8, 9), the workloads from Git (10), an AI application (11).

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
| First spoke | SNO `spoke01.lab.test`, VM `spoke01-node0`, `10.17.3.30`, 16 vCPU / 48 GiB, disks 120 GiB (system) + 100 GiB (LVM), OpenShift 5.0.1, Open Data Hub 2.35 |
| Second spoke | SNO `spoke02.lab.test`, VM `spoke02-node0`, `10.17.3.31`, same size, OpenShift 4.22.22, OpenShift AI 3.5.4, S3 object storage (ODF 4.22 Multicloud Object Gateway) |
| Third spoke | SNO `spoke03.lab.test`, VM `spoke03-node0`, same size and software as spoke02, the workloads `rhoai-demo` (part 10) and `rag-demo` (part 11), the four NICs of the hub: `ens3` `10.17.3.32` (lab-net), `bond2` = `ens4` + `ens5` on the Open vSwitch trunk with VLAN 21 `10.21.0.32`, `ens6` `192.168.122.32` (rhoso-ctlplane) |
| BMC | sushy-tools on the host, `http://10.17.3.1:8100`, one Redfish system per allowed VM |
| Git | This repository on GitHub, read by Argo CD over HTTPS |
| Credentials | Next to each other in the deepdive repository (folders ignored by Git): hub `kube/config-hub-cluster` and `credentials/pwd-hub-cluster`, each spoke `kube/config-<spoke>` and `credentials/pwd-<spoke>` (`scripts/spoke-credentials.sh`) |

The hub and one spoke use 96 GiB of the 128: stop memory-hungry services on the host (a local LLM
server, for example) while the lab runs. Part 16 moves the hub to a second machine and puts every VM on
the LAN: that is how the lab runs now, `siteconfig/spoke03/` included (`192.168.8.42`). The spokes never run at the same time: each one replaces the
previous one.

Once a spoke is installed and configured, it does not need the hub to run: the hub can be powered off and
the spoke made bigger, for heavier workloads. `lab/terraform/spoke/spoke03.tfvars` gives spoke03 32 vCPU /
96 GiB for that (28 until part 23) (an in-place change of the VM, `terraform apply` while it is off). While the hub is off,
ACM and Argo CD do not manage the spoke: the policies stay as they are, and changes in Git wait for the hub
to come back. With the hub running, go back to 16 vCPU / 48 GiB.

Repository layout:

```text
hub/          what makes an OpenShift cluster a ZTP hub (operators, MultiClusterHub, ...)
lab/          the fake bare metal: spoke VM (terraform), Redfish emulator, DNS records
siteconfig/   day 1, read by Argo CD: which clusters exist (ClusterImageSet + one folder per cluster)
policies/     day 2, read by Argo CD: the configuration of the clusters (PolicyGenerator)
deployment/   the Argo CD objects that connect the hub to siteconfig/ and policies/
scripts/      prepare-hub.sh, create-spoke-secrets.sh, bootstrap-gitops.sh, status.sh, lab-health.sh, spoke-credentials.sh,
              new-spoke.sh, spoke-preflight.py, spoke-wait.sh, render-policies.sh, apply-policies.sh, shared-s3.sh,
              build-next.sh, clean-leftover-pods.sh,
              rhoai-project.sh, llm-key-secret.sh, rag-ingest.sh, law-rag-demo.sh
skills/       ztp-lab, a skill that lets an AI agent drive this lab
docs/         rag-on-openshift-ai.md: how the RAG of OpenShift AI works (components, upstream projects, flows)
              openshift-ai-3.6-early-access.md: OpenShift AI 3.6 Early Access in place of 3.5, what changed
              law-rag-api.md: a legal knowledge base (French codes) through the API of OGX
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
[docs/12-sno-hub.md](../docs/12-sno-hub.md)
of the deepdive repository.

### Step 2. Turn it into a ZTP hub

```bash
cd /opt/assisted-installer-deepdive/ztp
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
    ├── kustomization.yaml      the three files below; network.yaml as a patch of the ClusterInstance
    ├── namespace.yaml          every hub object of the cluster lives in the namespace "spoke01"
    ├── clusterinstance.yaml    the cluster and its node: release, networks of the cluster, BMC, disks, labels
    └── network.yaml            the network of the node: NICs, addresses, bonds, routes, DNS
```

The network of the node has its own file because it is the part that changes the most from one server
to the next, and the longest one (two lines per NIC in `interfaces`, a block per interface in `config`).
Kustomize puts it back into the ClusterInstance; Argo CD applies the merged object. To see it:

```bash
oc kustomize siteconfig/spoke01            # the Namespace and the full ClusterInstance, nodeNetwork included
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
| `extraLabels.ManagedCluster` | `sites: lab`, `ztp-profile: sno-odh` | Labels of the cluster in ACM: the policies select clusters with them |
| `templateRefs` | `ai-cluster-templates-v1` | Default templates of the SiteConfig operator for the Assisted Installer |
| `nodes[].bmcAddress` | `redfish-virtualmedia+http://10.17.3.1:8100/redfish/v1/Systems/spoke01-node0` | Driver (`redfish-virtualmedia`), protocol (`+http`, no TLS here) and Redfish system |
| `nodes[].bmcCredentialsName` | `spoke01-bmc` | Secret with the user and password of the BMC (Step 6) |
| `nodes[].bootMACAddress` | `ba:bb:cc:11:90:20` | How metal3 and the installer recognise the server |
| `nodes[].bootMode` | `legacy` | The VM boots in BIOS mode (machine type `pc`) |
| `nodes[].rootDeviceHints` | `deviceName: /dev/vda` | The system disk; `vdb` stays free for LVM Storage |
| `nodes[].nodeNetwork` | static IP `10.17.3.30` on `ens3`, in [`network.yaml`](siteconfig/spoke01/network.yaml) | Rendered into an NMStateConfig, used by the discovery ISO and by the installed node. Part 9 details a node with four NICs, a bond and VLANs |

### How it works: network.yaml, a patch of the ClusterInstance

[`siteconfig/spoke01/network.yaml`](siteconfig/spoke01/network.yaml) is a JSON patch (RFC 6902) that adds
the field `nodeNetwork` to the first node of the ClusterInstance:

```yaml
- op: add
  path: /spec/nodes/0/nodeNetwork
  value:
    interfaces:
      - name: ens3
        macAddress: ba:bb:cc:11:90:20
    config:
      interfaces:
        - name: ens3
          type: ethernet
          state: up
          ipv4:
            enabled: true
            dhcp: false
            address:
              - ip: 10.17.3.30
                prefix-length: 24
          ipv6:
            enabled: false
      dns-resolver:
        config:
          server:
            - 10.17.3.1
      routes:
        config:
          - destination: 0.0.0.0/0
            next-hop-address: 10.17.3.1
            next-hop-interface: ens3
```

[`siteconfig/spoke01/kustomization.yaml`](siteconfig/spoke01/kustomization.yaml) applies it:

```yaml
patches:
  - path: network.yaml
    target:
      kind: ClusterInstance
      name: spoke01
```

A JSON patch rather than a partial ClusterInstance: kustomize merges the lists of a custom resource by
replacing them, so a partial `nodes:` list would erase the other fields of the node. The path
`/spec/nodes/0` names the node by its position: a cluster with three nodes has three patches (or three
operations in the file), `/spec/nodes/0`, `/spec/nodes/1`, `/spec/nodes/2`, in the order of `nodes` in the
ClusterInstance.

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
[`policies/sno-odh.yaml`](policies/sno-odh.yaml), writes four policies for the clusters labelled
`ztp-profile=sno-odh`:

| Wave | Policy | Manifests ([`source-crs/`](policies/source-crs/)) | Compliant when |
| --- | --- | --- | --- |
| day 2 | `sno-odh-cluster-version` | `ClusterVersion`: channel `stable-5.0`, update to `5.0.4` (no wave: not applied during the installation, part 13) | the history shows `5.0.4` `Completed` |
| 10 | `sno-odh-lvm-operator` | Namespace, OperatorGroup, Subscription `lvms-operator` (`stable-5.0`) | the Subscription is `AtLatestKnown` |
| 20 | `sno-odh-lvm-storage` | `LVMCluster` on `/dev/vdb`, default StorageClass `lvms-vg1` | the LVMCluster is `Ready` |
| 30 | `sno-odh-odh-operator` | Catalog of the 4.22 community operators, Subscription `opendatahub-operator` (`fast`) | the Subscription is `AtLatestKnown` |
| 40 | `sno-odh-odh-config` | `DSCInitialization`, `DataScienceCluster` (KServe RawDeployment, no Service Mesh) | the DataScienceCluster is `Ready` |

### How it works: PolicyGenerator

Each entry of `policies:` becomes one ACM `Policy`, which wraps its manifests in a
`ConfigurationPolicy`. `policyDefaults` gives the common values:

- `namespace: ztp-policies`: where the policies live on the hub. TALM only handles policies in
  namespaces whose name starts with `ztp`.
- `placement`: one `Placement` that selects the clusters labelled `ztp-profile=sno-odh`. A Placement only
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

(Written on 2026-12-06. OpenShift AI 3.6.0 is in the 5.0 catalog since: `scripts/catalog-channels.sh 5.0 rhods-operator`.)

OpenShift AI (`rhods-operator`) was not published for OpenShift 5.0 at that date, and the 5.0
community catalog does not have `opendatahub-operator` either. Open Data Hub is the upstream project of
OpenShift AI: the policy adds the public community catalog of 4.22 and installs ODH 2.35, the generation
of OpenShift AI 2.25. The same manifests run on OKD 5.0 in the deepdive guide. When OpenShift AI reaches
the 5.0 catalog, the policy changes to `rhods-operator`, and the clusters follow Git.

---

## 7. Start it

### Step 7. Point Argo CD at the repository

[`siteconfig/kustomization.yaml`](siteconfig/kustomization.yaml) lists the clusters that must exist. In
this repository it already describes the end of the guide, spoke03. To follow the guide in order, start
your fork with spoke01 only, then point Argo CD at it:

```bash
sed -i -e 's/^  # - spoke01 /  - spoke01   /' -e 's/^  - spoke02 /  # - spoke02 /' -e 's/^  - spoke03 /  # - spoke03 /' \
  siteconfig/kustomization.yaml
git commit -am "Start with spoke01" && git push
GIT_REPO=https://github.com/<you>/assisted-installer-deepdive.git scripts/bootstrap-gitops.sh main
```

Expected, after a minute:

```text
Argo CD follows https://github.com/<you>/assisted-installer-deepdive.git, branch main:
APP        PATH         REVISION   SYNC     HEALTH
clusters   siteconfig   main       Synced   Healthy
policies   policies     main       Synced   Healthy
```

### How it works: the Argo CD side

[`deployment/`](deployment/) holds two `Application`s, an `ApplicationSet` and three `AppProject`s:

| Application | Reads | Applied to | Project | The project allows |
| --- | --- | --- | --- | --- |
| `clusters` | `siteconfig/` | the hub | `ztp-clusters` | Namespace, ClusterImageSet, ClusterInstance |
| `policies` | `policies/` | the hub | `ztp-policies` | ManagedClusterSetBinding, Placement, Policy, PlacementBinding, PolicySet, in `ztp-*` namespaces |
| `rhoai-demo-<spoke>` (ApplicationSet `rhoai-demo`, part 10) | `workloads/rhoai-demo` | each spoke labelled `ztp-workloads=rhoai-demo` | `ztp-workloads` | Namespace, and the kinds of the workload, in the namespace `rhoai-demo` |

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
scripts/spoke-credentials.sh spoke01
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-spoke01
oc get nodes,clusterversion
oc get storageclass,datasciencecluster
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster        # back to the hub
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
ztp-policies.sno-odh-lvm-operator   inform               Compliant          49m
ztp-policies.sno-odh-lvm-storage    inform               Compliant          49m
ztp-policies.sno-odh-odh-config     inform               Compliant          49m
ztp-policies.sno-odh-odh-operator   inform               Compliant          49m
```

The Open Data Hub dashboard is at `https://odh-dashboard-opendatahub.apps.spoke01.lab.test` (log in with
kubeadmin of the spoke).

### How it works: where the credentials of a spoke are

The hub keeps the credentials of every cluster it installs, in two Secrets of the namespace of the
cluster: `spoke01-admin-kubeconfig` and `spoke01-admin-password`. `scripts/spoke-credentials.sh` copies them
next to the credentials of the hub, with the same names, readable by root only:

```text
/opt/assisted-installer-deepdive/kube/config-hub-cluster         /opt/assisted-installer-deepdive/credentials/pwd-hub-cluster
/opt/assisted-installer-deepdive/kube/config-spoke01             /opt/assisted-installer-deepdive/credentials/pwd-spoke01
```

Both folders are ignored by Git in the deepdive repository. The console of the spoke is
`https://console-openshift-console.apps.spoke01.lab.test` (user kubeadmin, password in `pwd-spoke01`).

---

## 8. Replace the cluster

spoke01 runs OpenShift 5.0 with Open Data Hub, because OpenShift AI is not published for 5.0 yet. This
part replaces it with spoke02, on OpenShift 4.22 with OpenShift AI 3.5. In GitOps terms, that is two
commits: one that removes a cluster, one that adds another. The hub, Argo CD and TALM do not change.

### Step 10. Remove spoke01 from Git

```bash
sed -i 's/^  - spoke01   /  # - spoke01 /' siteconfig/kustomization.yaml
git commit -am "Remove spoke01" && git push
oc -n openshift-gitops annotate applications.argoproj.io clusters argocd.argoproj.io/refresh=normal --overwrite
```

The annotation asks Argo CD to read Git now instead of at its next poll (every 3 minutes). What the hub
removed in the reference run (2026-12-07), seconds after the sync:

| Time | Hub objects in the namespace `spoke01` | ManagedCluster | VM |
| --- | --- | --- | --- |
| +0 s | ClusterInstance, ClusterDeployment, AgentClusterInstall, InfraEnv, BareMetalHost, Agent; namespace `Terminating` | present | running |
| +10 s | ClusterInstance only | present | running |
| +63 s | ClusterInstance only | detached and deleted | running |
| +127 s | nothing, namespace gone | gone | **running** |

### How it works: what a removal does, and does not do

The namespace of the cluster is in Git (`siteconfig/spoke01/namespace.yaml`), so Argo CD prunes it along
with the ClusterInstance, and Kubernetes deletes everything inside: the objects rendered by the SiteConfig
operator, the Secrets created in Step 6, the copies of the policies. ACM detaches the cluster: the
klusterlet and the add-ons are removed from it and it leaves the fleet.

The cluster itself is not touched. After the installation, the BareMetalHost is *detached* from metal3
(the installed node belongs to its cluster, not to Ironic), so deleting it does not power the server off
or wipe its disks. On real hardware the server keeps running the old cluster until you reuse it. Here the
VM is still running, with its IP address and its DNS records: the next step removes them.

### Step 11. Clean up the host

```bash
terraform -chdir=lab/terraform/spoke workspace select default      # the state of spoke01
terraform -chdir=lab/terraform/spoke destroy
rm /etc/dnsmasq.d/ztp-spoke01.conf && systemctl restart dnsmasq
scripts/spoke-credentials.sh spoke01 --remove      # kube/config-spoke01 and credentials/pwd-spoke01
virsh vol-list default | grep boot-         # the ISO copied by sushy-tools when the hub inserted it
virsh vol-delete --pool default <boot-...-iso-<uuid of spoke01>.img>
```

Expected: `Destroy complete! Resources: 3 destroyed.`, and `dig +short @10.17.3.1 api.spoke01.lab.test`
answers nothing.

### Step 12. Prepare the machine of spoke02

Same Steps 3 to 6 as for spoke01, with the values of spoke02. Each spoke has its own terraform workspace,
hence its own state, and a variables file ([`lab/terraform/spoke/spoke02.tfvars`](lab/terraform/spoke/spoke02.tfvars)):

```bash
terraform -chdir=lab/terraform/spoke workspace select -or-create spoke02
terraform -chdir=lab/terraform/spoke apply -var-file=spoke02.tfvars
lab/setup-sushy.sh spoke02-node0                 # the BMC now drives spoke02 only
cp lab/dnsmasq-spoke02.conf /etc/dnsmasq.d/ztp-spoke02.conf && systemctl restart dnsmasq
scripts/create-spoke-secrets.sh spoke02
```

Expected: `spoke02-node0` `shut off`, `.../Systems/spoke02-node0` in the output of `setup-sushy.sh`,
`api.spoke02.lab.test` resolving to `10.17.3.31`, the two Secrets in the namespace `spoke02`.

The hub must also be able to build a discovery ISO for 4.22. Its `AgentServiceConfig`
([`hub/agentserviceconfig.yaml`](hub/agentserviceconfig.yaml)) now lists 4.22 next to 5.0:

```bash
oc apply -f hub/agentserviceconfig.yaml
oc get agentserviceconfig agent -o jsonpath='{.spec.osImages[*].openshiftVersion}{"\n"}'
```

Expected: `4.22 5.0`, and the condition `DeploymentsHealthy=True` again after a minute (the image service
restarts to download the ISO).

### Step 13. Add spoke02 to Git

The files are already in the repository:

| File | Content |
| --- | --- |
| [`siteconfig/clusterimagesets.yaml`](siteconfig/clusterimagesets.yaml) | A second ClusterImageSet, `img4.22.22-x86-64` |
| [`siteconfig/spoke02/`](siteconfig/spoke02/) | The files of spoke01 with other names, release `img4.22.22-x86-64` and label `ztp-profile: sno-rhoai` in the ClusterInstance, IP `10.17.3.31` and MAC `ba:bb:cc:11:91:20` in `network.yaml` |
| [`policies/sno-rhoai.yaml`](policies/sno-rhoai.yaml) | A second generator for the clusters labelled `ztp-profile=sno-rhoai` |

Activate spoke02:

```bash
sed -i 's/^  # - spoke02 /  - spoke02   /' siteconfig/kustomization.yaml
git commit -am "Add spoke02" && git push
oc -n openshift-gitops annotate applications.argoproj.io clusters policies argocd.argoproj.io/refresh=normal --overwrite
```

The policies of spoke02:

| Wave | Policy | Manifests | Compliant when |
| --- | --- | --- | --- |
| day 2 | `sno-rhoai-cluster-version` | `source-crs/cluster-version/clusterversion.yaml` with `stable-4.22` and `4.22.25` (no wave: not applied during the installation, part 13) | the history shows `4.22.25` `Completed` |
| 10 | `sno-rhoai-lvm-operator` | `source-crs/lvm/operator.yaml` with the channel `stable-4.22` | the Subscription is `AtLatestKnown` |
| 20 | `sno-rhoai-lvm-storage` | `source-crs/lvm/lvmcluster.yaml` | the LVMCluster is `Ready` |
| 30 | `sno-rhoai-operator` | Namespace `redhat-ods-operator`, OperatorGroup, Subscription `rhods-operator` (`stable-3.x`) | the Subscription is `AtLatestKnown` |
| 40 | `sno-rhoai-config` | `DSCInitialization` and `DataScienceCluster` v2 | the DataScienceCluster is `Ready` |
| 50 | `sno-rhoai-odf-operator` | Namespace `openshift-storage`, OperatorGroup, Subscription `odf-operator` (`stable-4.22`); label `cluster.ocs.openshift.io/openshift-storage` on every node | the Subscription is `AtLatestKnown`, the nodes are labelled |
| 60 | `sno-rhoai-object-storage` | `StorageCluster` with the Multicloud Object Gateway alone (`reconcileStrategy: standalone`), database on `lvms-vg1` | the StorageCluster is `Ready` |

### How it works: S3 object storage without Ceph

OpenShift AI keeps data, pipeline artifacts and models in S3 buckets. On a single node with LVM Storage,
the full ODF (Ceph) does not fit, but its **Multicloud Object Gateway** (NooBaa) runs alone: a
`StorageCluster` with only `multiCloudGateway`, its database on `lvms-vg1`, and a PV pool (a 50 GiB PVC)
as default backing store. It gives the StorageClass `openshift-storage.noobaa.io`: an
`ObjectBucketClaim` in a project gets a bucket and its keys (part 9).

ODF runs its pods on the nodes labelled `cluster.ocs.openshift.io/openshift-storage`. The node names
differ from one cluster to the next, so wave 50 also holds a `ConfigurationPolicy` written by hand
([`source-crs/odf-mcg/node-label.yaml`](policies/source-crs/odf-mcg/node-label.yaml)) with a template the
spoke evaluates: it loops over the nodes it finds (`lookup "v1" "Node"`) and requires the label on each.
PolicyGenerator puts such a manifest in the policy as it is.

The StorageCluster reports `Ready` a few minutes before the backing store of NooBaa: the policy of wave
60 is compliant before the first bucket can be created. Part 9 waits for the backing store.

### How it works: one change of version, three places

Moving from OpenShift 5.0 to 4.22 touches three things, each in its own layer:

- **The release**: a `ClusterImageSet` per version, named by `clusterImageSetNameRef` in the
  ClusterInstance.
- **The discovery ISO**: one entry per minor version in the `AgentServiceConfig` of the hub. Without the
  4.22 entry, the InfraEnv of spoke02 would never get an ISO.
- **The configuration**: the operator channels follow the version of the catalog of the cluster. LVM
  Storage is `stable-5.0` on 5.0 and `stable-4.22` on 4.22. Instead of copying the manifests, the
  generator patches the channel:

```yaml
    manifests:
      - path: source-crs/lvm/operator.yaml
        patches:
          - apiVersion: operators.coreos.com/v1alpha1
            kind: Subscription
            metadata:
              name: lvms-operator
              namespace: openshift-lvm-storage
            spec:
              channel: stable-4.22
```

A hub on OpenShift 5.0 with ACM 5.0 installs and manages a 4.22 cluster: the version of the hub and the
versions of the clusters it manages are independent, within the support matrix of ACM.

### How it works: OpenShift AI 3.x on a single node

OpenShift AI 3.5 (channel `stable-3.x` of the 4.22 catalog) uses the v2 API of the DataScienceCluster:
`aipipelines` replaces `datasciencepipelines`, `codeflare` and `modelmeshserving` are gone, and KServe
deploys models in RawDeployment mode by default, without Serverless or Service Mesh. The policy keeps the
dashboard, the workbenches, the pipelines and KServe, and removes the components that need other
operators or much memory (model registry, TrustyAI, Kueue, Ray, training, Llama Stack...). Monitoring is
removed from the DSCInitialization: it needs the Cluster Observability operator.

### Step 14. Watch and check spoke02

```bash
scripts/status.sh spoke02
```

Reference run (2026-12-07), from the commit of Step 13 (08:15:33):

| Time | What you see |
| --- | --- |
| +9 s | Argo CD synced; ClusterInstance rendered; BareMetalHost `inspecting` |
| +74 s | Ironic inserts the ISO and powers the VM on (`journalctl -u sushy-tools`) |
| +8 min | BareMetalHost `provisioning` |
| +11 min | Agent registered, then approved |
| +14 min | AgentClusterInstall `installing` |
| +40 min | AgentClusterInstall `adding-hosts 100%`; ManagedCluster available; ClusterGroupUpgrade `spoke02` starts |
| +40 to +49 min | Waves 10 to 60 one after the other: LVM operator 1 min 20, LVMCluster 40 s, OpenShift AI operator 40 s, DataScienceCluster 2 min, ODF operator 1 min 40, Multicloud Object Gateway 4 min |
| +49 min | ClusterGroupUpgrade `Completed`, label `ztp-done` |

```bash
scripts/spoke-credentials.sh spoke02
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke02 get nodes,clusterversion
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke02 get storageclass,datasciencecluster
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke02 get csv -n redhat-ods-operator
```

Expected:

```text
NAME                 STATUS   ROLES                         AGE   VERSION
node/spoke02-node0   Ready    control-plane,master,worker   33m   v1.35.9

NAME                                         VERSION   AVAILABLE   PROGRESSING   SINCE   STATUS
clusterversion.config.openshift.io/version   4.22.22   True        False         14m     Cluster version is 4.22.22

NAME                                                      PROVISIONER                       RECLAIMPOLICY   VOLUMEBINDINGMODE
storageclass.storage.k8s.io/lvms-vg1 (default)            topolvm.io                        Delete          WaitForFirstConsumer
storageclass.storage.k8s.io/openshift-storage.noobaa.io   openshift-storage.noobaa.io/obc   Delete          Immediate

NAME                                                               READY   REASON
datasciencecluster.datasciencecluster.opendatahub.io/default-dsc   True

NAME                   DISPLAY                VERSION   REPLACES               PHASE
rhods-operator.3.5.4   Red Hat OpenShift AI   3.5.4     rhods-operator.3.5.3   Succeeded
```

On the hub:

```text
$ oc get policies -n spoke02
NAME                                    REMEDIATION ACTION   COMPLIANCE STATE
ztp-policies.sno-rhoai-config           inform               Compliant
ztp-policies.sno-rhoai-lvm-operator     inform               Compliant
ztp-policies.sno-rhoai-lvm-storage      inform               Compliant
ztp-policies.sno-rhoai-object-storage   inform               Compliant
ztp-policies.sno-rhoai-odf-operator     inform               Compliant
ztp-policies.sno-rhoai-operator         inform               Compliant
```

`scripts/spoke-credentials.sh spoke02` prints where it stored the credentials:

```text
kubeconfig: /opt/assisted-installer-deepdive/kube/config-spoke02 (https://api.spoke02.lab.test:6443)
password:   /opt/assisted-installer-deepdive/credentials/pwd-spoke02 (user kubeadmin)
console:    https://console-openshift-console.apps.spoke02.lab.test
Use it:     export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-spoke02
```

The dashboard of OpenShift AI is at `https://rh-ai.apps.spoke02.lab.test` (user kubeadmin, password in
`/opt/assisted-installer-deepdive/credentials/pwd-spoke02`).

---

## 9. A spoke with the network of the hub

spoke01 and spoke02 have one NIC. Real servers rarely do: a machine network for the cluster, a bond of two
NICs for redundancy carrying VLANs for the workloads, sometimes a separate network for storage or
management. spoke03 gets exactly the network of the hub of the deepdive guide, and this part follows that
network from the VM to the node: what the ClusterInstance says, what the hub renders, what the discovery
ISO and the installed node do with it, and what a policy adds afterwards.

| NIC | libvirt network | At installation (ClusterInstance) | After installation (policy) |
| --- | --- | --- | --- |
| `ens3` | `lab-net` | `10.17.3.32/24`, default route, DNS: the machine network (API, ingress) | - |
| `ens4`, `ens5` | `osp-trunk-network`, port group `vlan-all` (trunk, VLANs 20-25) | legs of `bond2`, active-backup, no IP | `bond2.21`, VLAN 21, `10.21.0.32/24` |
| `ens6` | `rhoso-ctlplane` | `192.168.122.32/24`, no route | - |

The trunk and the VLAN ports of the host (`vlan21` = `10.21.0.1`) are those of the deepdive guide
([docs/10-ovs-vlans.md](../docs/10-ovs-vlans.md)):
after a reboot of the host, run its `terraform/network/setup-ovs.sh` again to give the VLAN ports their
addresses back.

### Step 15. Remove spoke02

Same as Steps 10 and 11:

```bash
sed -i 's/^  - spoke02   /  # - spoke02 /' siteconfig/kustomization.yaml
git commit -am "Remove spoke02" && git push
oc -n openshift-gitops annotate applications.argoproj.io clusters argocd.argoproj.io/refresh=normal --overwrite
# once the namespace spoke02 is gone on the hub (2 min 07 in the reference run):
terraform -chdir=lab/terraform/spoke workspace select spoke02
terraform -chdir=lab/terraform/spoke destroy -var-file=spoke02.tfvars
rm /etc/dnsmasq.d/ztp-spoke02.conf && systemctl restart dnsmasq
virsh vol-list default | grep boot-          # then virsh vol-delete --pool default <the ISO of spoke02>
scripts/spoke-credentials.sh spoke02 --remove
```

### Step 16. Prepare a machine with four NICs

The terraform module of the spokes takes extra NICs after the first one
([`lab/terraform/spoke/spoke03.tfvars`](lab/terraform/spoke/spoke03.tfvars)):

```hcl
name = "spoke03-node0"
mac  = "ba:bb:cc:11:92:20"                                                               # ens3, lab-net
extra_nics = [
  { mac = "ba:bb:cc:11:93:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens4, bond2 leg
  { mac = "ba:bb:cc:11:94:20", network = "osp-trunk-network", port_group = "vlan-all" }, # ens5, bond2 leg
  { mac = "ba:bb:cc:11:95:20", network = "rhoso-ctlplane" },                             # ens6
]
```

```bash
terraform -chdir=lab/terraform/spoke workspace select -or-create spoke03
terraform -chdir=lab/terraform/spoke apply -var-file=spoke03.tfvars
virsh domiflist spoke03-node0
lab/setup-sushy.sh spoke03-node0
cp lab/dnsmasq-spoke03.conf /etc/dnsmasq.d/ztp-spoke03.conf && systemctl restart dnsmasq
scripts/create-spoke-secrets.sh spoke03
```

Expected for `virsh domiflist` (the NICs appear in this order in the guest, hence `ens3` to `ens6` on
the `pc` machine type):

```text
 Interface   Type      Source              Model    MAC
-----------------------------------------------------------------------
 -           network   lab-net             virtio   ba:bb:cc:11:92:20
 -           network   osp-trunk-network   virtio   ba:bb:cc:11:93:20
 -           network   osp-trunk-network   virtio   ba:bb:cc:11:94:20
 -           network   rhoso-ctlplane      virtio   ba:bb:cc:11:95:20
```

The port group `vlan-all` of `osp-trunk-network` makes the two legs trunk ports of the Open vSwitch
bridge: the VM sends and receives tagged frames for every VLAN of the trunk.

### Step 17. Add spoke03 to Git

```bash
sed -i 's/^  # - spoke03 /  - spoke03   /' siteconfig/kustomization.yaml
git commit -am "Add spoke03" && git push
oc -n openshift-gitops annotate applications.argoproj.io clusters policies argocd.argoproj.io/refresh=normal --overwrite
scripts/status.sh spoke03
```

Reference run (2026-12-07), from the commit (10:25:35):

| Time | What you see |
| --- | --- |
| +8 s | ClusterInstance rendered, NMStateConfig `spoke03-node0` created, BareMetalHost `inspecting` |
| +9 min | Agent registered from `10.17.3.32`, with its four NICs and the bond |
| +12 min | AgentClusterInstall `installing` |
| +47 min | Installation done (28 min of `finalizing 80%`); ManagedCluster available; ClusterGroupUpgrade starts |
| +47 to +57 min | Waves 10 to 60 of `sno-rhoai` (8 min), then 70 to 90 of `bond2-trunk` (1 min) |
| +57 min | ClusterGroupUpgrade `Completed`, label `ztp-done`, 9 policies `Compliant` |

What the discovery ISO applied is visible on the hub as soon as the host registers, in the inventory the
agent reports:

```bash
oc -n spoke03 get agent -o json | jq -r '.items[0].status.inventory.interfaces[]
  | "\(.name) \(.macAddress) \([.ipV4Addresses[]?] | join(","))"'
```

```text
ens3 ba:bb:cc:11:92:20 10.17.3.32/24
ens4 ba:bb:cc:11:93:20
ens5 ba:bb:cc:11:94:20
ens6 ba:bb:cc:11:95:20 192.168.122.32/24
bond2 ba:bb:cc:11:93:20
```

The bond takes the MAC address of its first leg. The network validations of the host
(`.status.validationsInfo.network`: `belongs-to-machine-cidr`, `has-default-route`...) all succeed.

### How it works: the network in Git

The network of spoke03 is described in three places, two in
[`siteconfig/spoke03/clusterinstance.yaml`](siteconfig/spoke03/clusterinstance.yaml) and the node network
in [`siteconfig/spoke03/network.yaml`](siteconfig/spoke03/network.yaml):

- **`spec.machineNetwork`** (`10.17.3.0/24`): the subnet of the cluster. The node address that is in it
  becomes the address of the node in Kubernetes (`InternalIP`), the API and the ingress listen on it, and
  OVN-Kubernetes builds its bridge `br-ex` on the NIC that holds it and the default route. Only one NIC
  can play this role: `ens3` here.
- **`nodes[].bootMACAddress`**: the NIC metal3 boots from and that identifies the server (`ens3`).
- **`nodes[].nodeNetwork`**, in `network.yaml`: the full network of the node, in two parts.

`interfaces` gives a name to each MAC address:

```yaml
    interfaces:
      - name: ens3
        macAddress: ba:bb:cc:11:92:20
      - name: ens4
        macAddress: ba:bb:cc:11:93:20
      - name: ens5
        macAddress: ba:bb:cc:11:94:20
      - name: ens6
        macAddress: ba:bb:cc:11:95:20
```

The names are labels for the configuration that follows: the discovery ISO finds each NIC by its MAC
address and gives it that name before applying the configuration, whatever name the kernel chose. The
configuration can then say "bond `ens4` and `ens5`" and be right on every server, even when two models of
servers name their NICs differently. This is the `mac_interface_map` of the deepdive guide.

`config` is the desired state of the node in [nmstate](https://nmstate.io) format, the same
format as the NMState operator and the `static_network_config` of the Assisted Installer API:

```yaml
    config:
      interfaces:
        - name: ens3            # machine network
          type: ethernet
          ipv4: {enabled: true, dhcp: false, address: [{ip: 10.17.3.32, prefix-length: 24}]}
        - name: ens6            # secondary network: an address, no route
          type: ethernet
          ipv4: {enabled: true, dhcp: false, address: [{ip: 192.168.122.32, prefix-length: 24}]}
        - name: ens4            # bond legs: up, no address
          type: ethernet
          ipv4: {enabled: false}
        - name: ens5
          type: ethernet
          ipv4: {enabled: false}
        - name: bond2
          type: bond
          link-aggregation:
            mode: active-backup
            options: {miimon: "100"}
            port: [ens4, ens5]
          ipv4: {enabled: false}
      dns-resolver:
        config: {server: [10.17.3.1]}
      routes:
        config:
          - {destination: 0.0.0.0/0, next-hop-address: 10.17.3.1, next-hop-interface: ens3, table-id: 254}
```

(shortened: the file also sets `state: up`, the MTU and `ipv6: {enabled: false}` on each interface)

Choices worth knowing:

- **One default route**, on the machine network. A second NIC with an address in its own subnet needs no
  route to reach that subnet (`ens6`); give it a gateway only for other destinations, with a route that is
  not the default one.
- **active-backup** works with any switch: one leg carries the traffic, the other takes over when its link
  goes down (`miimon: 100` checks the links every 100 ms). `802.3ad` (LACP) uses both legs but needs a
  port channel on the switch.
- **The bond has no address**: it is the base of VLAN interfaces. They could be in the ClusterInstance too
  (`type: vlan`, `base-iface: bond2`); here they are added after the installation, by a policy, which
  changes them without reinstalling.
- **The machine network can itself be on a bond or a VLAN** (`bond0.146` in the 2025 version of this
  guide): `ens3` would then be replaced by that interface in the routes and in `machineNetwork`.

### How it works: from the ClusterInstance to the node

1. Kustomize adds `network.yaml` to the ClusterInstance (Argo CD runs it), and the SiteConfig operator
   renders `nodeNetwork` into an **NMStateConfig** in the namespace of the cluster,
   labelled with the name of the node:

   ```bash
   oc -n spoke03 get nmstateconfig spoke03-node0 -o yaml
   ```

   ```text
   metadata:
     labels:
       nmstate-label: spoke03-node0
   spec:
     interfaces:            # the name/MAC pairs
     - macAddress: ba:bb:cc:11:92:20
       name: ens3
     ...
     config:                # the nmstate configuration, as written in the ClusterInstance
   ```

2. The **InfraEnv** selects the NMStateConfigs to put in its discovery ISO with a label selector,
   `nmStateConfigLabelSelector: {matchLabels: {nmstate-label: spoke03-node0}}`. The image service builds
   the ISO with them (the log of `assisted-service` says `the amount of nmStateConfigs included in the
   image is: 1`).
3. **Discovery**: the ISO boots, renames the NICs from the name/MAC pairs, applies the configuration with
   nmstate, then the agent registers with the hub from `10.17.3.32`. If the network is wrong, nothing
   registers: look at the console of the VM.
4. **Installation**: the installer writes the same configuration on the disk as NetworkManager
   connections (`/etc/NetworkManager/system-connections/`); the installed node comes back with it after
   each reboot. OVN-Kubernetes then moves `ens3` into the bridge `br-ex`: on the node, the address
   `10.17.3.32` is on `br-ex`, not on `ens3` any more.

### How it works: the network added by a policy

[`policies/bond2-trunk.yaml`](policies/bond2-trunk.yaml) is a third generator, selected by its own label,
`ztp-network: bond2-trunk`. spoke03 carries two labels, `ztp-profile: sno-rhoai` and
`ztp-network: bond2-trunk`: it gets the policies of both generators, and TALM orders them all by wave.
Labels that each describe one aspect (software profile, network, site) combine better than one profile
per kind of cluster.

| Wave | Policy | Content | Compliant when |
| --- | --- | --- | --- |
| 70 | `bond2-trunk-nmstate-operator` | Subscription `kubernetes-nmstate-operator` (`stable`) in `openshift-nmstate` | the operator is installed |
| 80 | `bond2-trunk-nmstate` | `NMState` named `nmstate`: starts the nmstate handler on each node, creates the APIs `NodeNetworkConfigurationPolicy` and `NodeNetworkState` | its condition `Available` is `True` |
| 90 | `bond2-trunk-vlan21` | one `NodeNetworkConfigurationPolicy` per node: `bond2.21`, VLAN 21 on `bond2`, `10.21.0.<last byte of the node address>` | nmstate applied it (`Available`) |

The address on VLAN 21 differs from node to node, so wave 90 is a `ConfigurationPolicy` with a template
the spoke evaluates ([`source-crs/nmstate/bond2-vlan21.yaml`](policies/source-crs/nmstate/bond2-vlan21.yaml)):

```yaml
  object-templates-raw: |
    {{- range $node := (lookup "v1" "Node" "" "").items }}
    {{- range $addr := $node.status.addresses }}
    {{- if and (eq $addr.type "InternalIP") (hasPrefix "10.17.3." $addr.address) }}
    - complianceType: musthave
      objectDefinition:
        apiVersion: nmstate.io/v1
        kind: NodeNetworkConfigurationPolicy
        metadata:
          name: bond2-vlan21-{{ $node.metadata.name }}
        spec:
          nodeSelector:
            kubernetes.io/hostname: {{ $node.metadata.name }}
          desiredState:
            interfaces:
              - name: bond2.21
                type: vlan
                vlan: {base-iface: bond2, id: 21}
                ipv4: {enabled: true, dhcp: false, address: [{ip: {{ replace "10.17.3." "10.21.0." $addr.address }}, prefix-length: 24}]}
    ...
```

The same policy gives `10.21.0.32` to spoke03 and would give `10.21.0.33` to a node at `10.17.3.33`,
without a line per cluster in Git.

The NMState operator also checks a change before keeping it: if a NodeNetworkConfigurationPolicy cuts the
node from the API server, the handler rolls it back after a timeout and the policy stays `Degraded`. A
typo in a VLAN policy does not lose the node.

### Step 18. Check the network of spoke03

```bash
scripts/spoke-credentials.sh spoke03
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-spoke03
oc get nncp
oc get nns spoke03-node0 -o json | jq -r '.status.currentState.interfaces[]
  | select(.name | test("^(br-ex|ens|bond2)")) | "\(.name) \(.type) \(.state) \([.ipv4.address[]?.ip] | join(","))"'
oc debug node/spoke03-node0 -q -- chroot /host cat /proc/net/bonding/bond2 | grep -E 'Mode|Currently Active|Slave Interface|MII Status'
ping -c3 10.21.0.32                     # from the host, through its port vlan21
ping -c3 192.168.122.32                 # from the host, through virbr0
```

Expected (reference run):

```text
NAME                         STATUS      REASON
bond2-vlan21-spoke03-node0   Available   SuccessfullyConfigured

bond2 bond up
bond2.21 vlan up 10.21.0.32
br-ex ovs-bridge up
br-ex ovs-interface up 10.17.3.32,169.254.0.2
ens3 ethernet up
ens4 ethernet up
ens5 ethernet up
ens6 ethernet up 192.168.122.32

Bonding Mode: fault-tolerance (active-backup)
Currently Active Slave: ens4
MII Status: up
Slave Interface: ens4
MII Status: up
Slave Interface: ens5
MII Status: up

3 packets transmitted, 3 received, 0% packet loss
3 packets transmitted, 3 received, 0% packet loss
```

The `NodeNetworkState` (`nns`) is the actual network of the node as nmstate sees it, the
`NodeNetworkConfigurationEnactment` (`oc get nnce`) the result of each policy on each node. `ens3` has no
address any more: OVN-Kubernetes moved `10.17.3.32` to its bridge `br-ex`, as said above.

### How it works: testing the bond, and a trap

A failure of the active leg must be cut on **both** sides of the cable, as a real one would be: the VM must
see its link go down (so that the bond switches legs), and the switch must see its port go down (so that it
forgets the MAC address it learned there). With libvirt and Open vSwitch:

```bash
V=$(virsh domiflist spoke03-node0 | awk '/ba:bb:cc:11:93:20/{print $1}')    # vnet of the active leg (ens4)
ping -D -i 0.2 -c 75 10.21.0.32 > ping.txt &
virsh domif-setlink spoke03-node0 $V down; ip link set $V down     # the VM side, then the switch side
oc debug node/spoke03-node0 -q -- chroot /host grep 'Currently Active' /proc/net/bonding/bond2
ip link set $V up; virsh domif-setlink spoke03-node0 $V up
wait; tail -2 ping.txt
```

Reference run: `Currently Active Slave` changes leg, and the ping loses 2 packets out of 75 (0.6 s).

The trap: `virsh domif-setlink ... down` alone cuts only the VM side. The bond switches to the other leg,
but Open vSwitch keeps the MAC address of the bond on the port of the old leg (up to 300 s, its aging
time) and keeps sending the traffic there, where the bond drops it. The bond does not announce itself on
the new leg: active-backup sends a gratuitous ARP for the addresses of the bond, and `bond2` has none, its
address is on the VLAN interface. In the reference run the VLAN stayed dead until the node sent a packet
itself. A physical switch does not have this problem when a cable or a NIC fails, since its port goes down
too; it can have it when the failure is upstream of a port that stays up. On such networks, `fail_over_mac`
or ARP monitoring (`arp_ip_target`) of the bond are the usual remedies.

---

## 10. Workloads from Git

The third layer: what runs on the clusters. [`workloads/rhoai-demo`](workloads/rhoai-demo/) is an OpenShift
AI data science project with a workbench, a pipeline server and an **inference service** (a model served
over HTTP). Argo CD of the hub deploys it on every spoke whose ManagedCluster has the label
`ztp-workloads: rhoai-demo`, and that label comes from the ClusterInstance of the spoke: adding a spoke to
Git with this label gives it the workload, without any other step.

```mermaid
graph LR
  CI[ClusterInstance<br/>label ztp-workloads] --> MC[ManagedCluster]
  MC --> PL[Placement rhoai-demo]
  PL --> GC[GitOpsCluster]
  GC -- cluster Secret --> ARGO[Argo CD]
  PL --> AS[ApplicationSet]
  AS -- one Application per spoke --> ARGO
  ARGO -- workloads/rhoai-demo --> SPOKE[spoke03]
```

| File | Content | Wave |
| --- | --- | --- |
| [`project.yaml`](workloads/rhoai-demo/project.yaml) | Namespace `rhoai-demo`, label `opendatahub.io/dashboard` | 0 |
| [`bucket.yaml`](workloads/rhoai-demo/bucket.yaml) | ObjectBucketClaim: bucket `rhoai-demo` on the Multicloud Object Gateway | 1 |
| [`s3-connection-job.yaml`](workloads/rhoai-demo/s3-connection-job.yaml) | Job that builds the S3 connection `s3-rhoai-demo` from the keys of the bucket | 2 |
| [`model-upload-job.yaml`](workloads/rhoai-demo/model-upload-job.yaml) | Job that copies the MNIST model (ONNX, 26 KB) into the bucket | 3 |
| [`workbench.yaml`](workloads/rhoai-demo/workbench.yaml) | PVC and Notebook: Jupyter, Data Science image, the connection as variables | 4 |
| [`pipeline-server.yaml`](workloads/rhoai-demo/pipeline-server.yaml) | DataSciencePipelinesApplication, artifacts in the bucket | 4 |
| [`serving-runtime.yaml`](workloads/rhoai-demo/serving-runtime.yaml) | ServingRuntime OpenVINO Model Server (from the template `kserve-ovms` of OpenShift AI) | 4 |
| [`inference-service.yaml`](workloads/rhoai-demo/inference-service.yaml) | InferenceService `mnist`: KServe RawDeployment, model read from the bucket, exposed by a Route | 5 |
| [`remote-llm.yaml`](workloads/rhoai-demo/remote-llm.yaml) | Service `remote-llm` and ConfigMap: an LLM served on another machine, with GPUs (step 22) | 1 |

Argo CD applies the objects wave by wave (annotation `argocd.argoproj.io/sync-wave`) and waits for each
wave to be healthy before the next one: the bucket before the connection, the connection before the
workbench (a webhook of OpenShift AI refuses a Notebook whose connection does not exist yet), the model
before the inference service.

### Step 19. Give Argo CD access to the spokes

[`deployment/workloads-access.yaml`](deployment/workloads-access.yaml) and
[`deployment/workloads-appset.yaml`](deployment/workloads-appset.yaml) are part of `deployment/`: Step 7
applied them. Applied again on an existing hub:

```bash
scripts/bootstrap-gitops.sh main
oc -n openshift-gitops get gitopscluster,placement,policy,applicationset
```

Expected:

```text
NAME                                                      AGE
gitopscluster.apps.open-cluster-management.io/rhoai-demo   1m

NAME                                                        SUCCEEDED   REASON                  SELECTEDCLUSTERS
placement.cluster.open-cluster-management.io/argocd-access-hub   True        AllDecisionsScheduled   1
placement.cluster.open-cluster-management.io/rhoai-demo          True        AllDecisionsScheduled   0

NAME                                                                  REMEDIATION ACTION   COMPLIANCE STATE
policy.policy.open-cluster-management.io/argocd-access-rhoai-demo   enforce              Compliant

NAME                                         AGE
applicationset.argoproj.io/rhoai-demo        1m
```

No spoke is selected yet: none has the label.

### How it works: how Argo CD of the hub reaches a spoke

Argo CD runs on the hub and pushes to the spokes (push model). Three ACM objects connect them:

- The **Placement** `rhoai-demo` selects the ManagedClusters labelled `ztp-workloads=rhoai-demo`; its
  PlacementDecisions list them.
- The **GitOpsCluster** registers each of them in Argo CD: a Secret of type `cluster` in `openshift-gitops`,
  named `<spoke>-argocd-application-manager-cluster-secret`, whose server is the **cluster-proxy** add-on of
  ACM (`https://cluster-proxy-addon-user.multicluster-engine.svc.cluster.local:9092/<spoke>`). Argo CD never
  needs a route to the API of the spoke: the klusterlet of the spoke keeps a tunnel to the hub.
- The token of that Secret is the one of a **ManagedServiceAccount**, `argocd-application-manager`: a
  service account that ACM creates on the spoke (namespace `open-cluster-management-agent-addon`) and whose
  token it rotates. Its rights on the spoke come from a **ClusterPermission**. The Policy of
  `workloads-access.yaml`, enforced on the hub, creates both for each spoke of the Placement: read on
  everything (Argo CD watches every kind of resource of a cluster), write only on the kinds the workload
  uses.

The GitOpsCluster can generate that Policy itself (`createPolicyTemplate: true`), but the ClusterPermission
it generates is empty: the service account would exist without any right. The Policy in Git says what
Argo CD may do.

Then the **ApplicationSet** `rhoai-demo` uses the generator `clusterDecisionResource`: it reads the
PlacementDecisions of the Placement (through the ConfigMap `acm-placement` that the GitOpsCluster created)
and renders one Application per spoke, `rhoai-demo-<spoke>`, with the destination `name: <spoke>`, the
cluster Secret above. It reads the decisions again every `requeueAfterSeconds` (180 s).

### Step 20. Label the spoke and watch the sync

The label is in the ClusterInstance of spoke03 ([`siteconfig/spoke03/clusterinstance.yaml`](siteconfig/spoke03/clusterinstance.yaml)):

```yaml
  extraLabels:
    ManagedCluster:
      sites: lab
      ztp-profile: sno-rhoai
      ztp-network: bond2-trunk
      ztp-workloads: rhoai-demo
```

```bash
git commit -am "spoke03 gets the workload rhoai-demo" && git push
oc -n openshift-gitops annotate applications.argoproj.io clusters argocd.argoproj.io/refresh=normal --overwrite
oc get managedcluster spoke03 -L ztp-workloads
oc -n openshift-gitops get applications.argoproj.io rhoai-demo-spoke03
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 -n rhoai-demo get job,notebook,dspa,isvc,pods
```

Reference run (2026-12-07), from the push:

| Time | What happens |
| --- | --- |
| +11 s | The SiteConfig operator updates the ManagedCluster: label `ztp-workloads=rhoai-demo`; the Placement selects spoke03; the Policy creates the ManagedServiceAccount and the ClusterPermission (`AppliedRBACManifestWork=True`); the GitOpsCluster registers spoke03 in Argo CD |
| +3 min | The ApplicationSet reads the decisions again and creates the Application `rhoai-demo-spoke03` |
| +3 min 15 | Waves 0 to 3: project, bucket, connection (Job, 8 s), model (Job, 16 s) |
| +4 min | Wave 4: workbench, pipeline server, runtime; then wave 5, the inference service |

The first run in the lab then met a few problems, described in [part 14](#14-troubleshooting) (CPU of the
single node, annotation of the connection, hooks of Argo CD): the files of the repository are the
corrected ones. Expected at the end:

```text
spoke03 rhoai-demo

NAME                 SYNC STATUS   HEALTH STATUS
rhoai-demo-spoke03   Synced        Healthy

NAME                      STATUS     COMPLETIONS   DURATION
job.batch/model-upload    Complete   1/1           7s
job.batch/s3-connection   Complete   1/1           6s

NAME
notebook.kubeflow.org/workbench

NAME
datasciencepipelinesapplication.datasciencepipelinesapplications.opendatahub.io/dspa

NAME                                       URL                                              READY
inferenceservice.serving.kserve.io/mnist   https://mnist-rhoai-demo.apps.spoke03.lab.test   True

NAME                                                        READY   STATUS      RESTARTS
pod/ds-pipeline-dspa-78cc5f59fd-z6jgf                       2/2     Running     0
pod/ds-pipeline-metadata-envoy-dspa-7c44bdb57-cwbgx         2/2     Running     0
pod/ds-pipeline-metadata-grpc-dspa-6965ddcc58-m2frg         1/1     Running     0
pod/ds-pipeline-persistenceagent-dspa-5fdb7bb476-jwqvn      1/1     Running     0
pod/ds-pipeline-scheduledworkflow-dspa-55c6964c8-ln4cl      1/1     Running     0
pod/ds-pipeline-workflow-controller-dspa-757d974bcc-d9msn   1/1     Running     0
pod/mariadb-dspa-66d4cf8cb7-knbxz                           1/1     Running     0
pod/mnist-predictor-769dd4c45c-5dfvt                        2/2     Running     0
pod/model-upload-bvfbm                                      0/1     Completed   0
pod/s3-connection-cnlqr                                     0/1     Completed   0
pod/workbench-0                                             2/2     Running     0
```

### How it works: what Git cannot hold, and how the workload deals with it

- **The keys of the bucket.** NooBaa generates them on the spoke when it creates the bucket. The Job
  `s3-connection` (in Git) waits for the claim to be `Bound`, reads its Secret and ConfigMap, and writes the
  connection `s3-rhoai-demo` in the format of OpenShift AI, with server-side apply (no
  `last-applied-configuration` annotation holding the keys). The connection needs both annotations
  `opendatahub.io/connection-type-ref: s3` (read by the dashboard) and `opendatahub.io/connection-type: s3`
  (read by the controller that builds the Secret `storage-config` KServe downloads models with).
- **The model.** A model is data, not a Kubernetes object: the Job `model-upload` copies it into the bucket.
  A real project would point the InferenceService at a model its pipelines put there, or at a model
  registry.
- **The image of the workbench.** The Notebook names the image by its ImageStream tag
  (`s2i-generic-data-science-notebook:3.5`, annotation `notebooks.opendatahub.io/last-image-selection`);
  the notebook controller replaces it with the image of the OpenShift AI of the spoke. No digest in Git.
- **Objects rewritten on admission.** That controller also adds a `kube-rbac-proxy` sidecar to the
  Notebook. A plain comparison with Git would see a difference forever; the Applications compare with a
  server-side dry run that goes through the same webhooks
  (`argocd.argoproj.io/compare-options: ServerSideDiff=true,IncludeMutationWebhook=true`).
- **Jobs.** A Job cannot be changed once created. The two Jobs carry
  `argocd.argoproj.io/sync-options: Force=true,Replace=true`: when Git changes them, Argo CD deletes and
  re-creates them, which runs them again. They are ordinary resources, not Argo CD hooks: a hook is not
  part of the comparison with Git, so changing it does not trigger a sync.

### How it works: the inference service

`inference-service.yaml` is a KServe **InferenceService** in RawDeployment mode: KServe creates a Deployment
`mnist-predictor` (OpenVINO Model Server and a `kube-rbac-proxy`), a Service, and, with the label
`networking.kserve.io/visibility: exposed`, a Route. At startup a storage initializer downloads
`models/mnist` from the bucket into the model server (`storage.key` = the connection, `storage.path`). OVMS
wants a version directory: the model is `models/mnist/1/model.onnx`. On a single node with little CPU left,
the deployment uses the strategy `Recreate` (the default rolling update needs room for two pods).

### Step 21. Query the model

The model takes a 28x28 grey image and returns 10 scores, one per digit. The KServe v2 protocol describes
it, then predicts:

```bash
U=https://mnist-rhoai-demo.apps.spoke03.lab.test
curl -sk $U/v2/models/mnist | jq -c '{name, versions, platform, inputs, outputs}'
python3 -c '
import json
img = [[0.0] * 28 for _ in range(28)]
for r in range(4, 24):
    img[r][13] = img[r][14] = 1.0          # a vertical stroke: a 1
print(json.dumps({"inputs": [{"name": "Input3", "shape": [1, 1, 28, 28], "datatype": "FP32",
                              "data": [v for row in img for v in row]}]}))' > one.json
curl -sk -X POST $U/v2/models/mnist/infer -H 'Content-Type: application/json' -d @one.json \
  | python3 -c 'import json, sys; d = json.load(sys.stdin)["outputs"][0]["data"]; print("digit:", max(range(10), key=lambda i: d[i]))'
```

Expected:

```text
{"name":"mnist","versions":["1"],"platform":"OpenVINO","inputs":[{"name":"Input3","datatype":"FP32","shape":[1,1,28,28]}],"outputs":[{"name":"Plus214_Output_0","datatype":"FP32","shape":[1,10]}]}
digit: 1
```

The same model, from Git, would be served on every spoke labelled `ztp-workloads=rhoai-demo`: a second
spoke with the label gets its own project, bucket, workbench and inference service, with no other change.

### Step 22. Use an external model

The lab has no GPU. Another machine of the same owner has two, and serves a large language model with
[vLLM](https://docs.vllm.ai), behind its OpenAI-compatible API. The workbench of spoke03 uses it as an
external model: `remote-llm.yaml` gives it a name in the project, the key stays out of Git.

```bash
# The key, written once on the lab host by its owner (never in Git, never on a command line)
install -d -m 700 /etc/ztp-lab && (umask 077; read -rs -p "API key: " K && printf '%s' "$K" > /etc/ztp-lab/llm-api-key)
scripts/llm-key-secret.sh spoke03                     # Secret remote-llm-key in rhoai-demo
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 -n rhoai-demo delete pod workbench-0   # reload the variables
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 -n rhoai-demo exec workbench-0 -c workbench -- python3 -c '
import os, requests
r = requests.post(os.environ["OPENAI_BASE_URL"] + "/chat/completions", timeout=120,
                  headers={"Authorization": "Bearer " + os.environ["OPENAI_API_KEY"]},
                  json={"model": os.environ["OPENAI_MODEL"], "max_tokens": 60,
                        "messages": [{"role": "user", "content": "In one sentence: what is GitOps ZTP?"}]})
print(r.status_code, r.json()["choices"][0]["message"]["content"])'
```

Expected (reference run, 2026-12-07, 2.2 s for 43 tokens):

```text
200 GitOps ZTP (Zero Touch Provisioning) is a method of automating infrastructure deployment where the desired state of a device is defined in a Git repository and automatically applied to hardware upon first boot without manual configuration.
```

The answer comes back with `"model": "gemma-4-31b"`: `corpes-local` is the name the server gives to the
model it serves at the moment.

### How it works: the path to the external model

```text
workbench (spoke03) --> remote-llm.rhoai-demo.svc --(ExternalName)--> llm-tunnel.lab.test (lab DNS)
   --> Tailscale address of the LLM machine --> NAT of the lab host --> Tailscale router of the LAN
   --> tailnet --> LLM machine, port 8090 (tailscale serve) --> vLLM
```

- **The tailnet.** The LLM machine publishes vLLM on its Tailscale network only, port 8090, with
  `tailscale serve` (never the public Funnel). The router of the lab LAN is on the same tailnet and routes
  the `100.x` addresses: the lab host and the pods of the spokes, behind the NAT of the host, reach the
  server without running Tailscale themselves, and without a relay. The other machines of the tailnet are
  not involved; the ACLs of the tailnet decide what the router may reach.
- **The name.** The lab DNS maps `llm-tunnel.lab.test` to the Tailscale address of the machine
  ([`lab/dnsmasq-llm-tunnel.conf`](lab/dnsmasq-llm-tunnel.conf), filled in on the host). In the spoke, the
  Service `remote-llm` is an alias of that name (`type: ExternalName`). Git holds neither the address of the
  machine nor the name of the tailnet.
- **The port.** An ExternalName Service is a DNS alias: it does not translate ports, the URL keeps the port of
  the server, `OPENAI_BASE_URL=http://remote-llm.rhoai-demo.svc:8090/v1`.
- **The model.** `OPENAI_MODEL=corpes-local`, a name the server gives to whatever model it serves (Gemma 4
  31B on 2026-12-07): the workbench follows a change of model without a change in Git.
- **Why not a Service with an EndpointSlice.** A Service without selector plus an EndpointSlice pointing to an
  external address would map ports. But Argo CD excludes Endpoints and EndpointSlices from what it manages, by
  default (they are normally written by Kubernetes): the Application shows `Synced`, and the EndpointSlice is
  never created. The first version of this guide fell into it; the ExternalName Service avoids it.

### How it works: the key

The server asks for an API key under `/v1` (`/health` answers without it). The key:

- lives in `/etc/ztp-lab/llm-api-key` on the lab host (root only), written by its owner;
- is copied by [`scripts/llm-key-secret.sh`](scripts/llm-key-secret.sh) into the Secret `remote-llm-key` of
  the project `rhoai-demo` on the spoke, with server-side apply (no copy in an annotation);
- reaches the workbench as `OPENAI_API_KEY` (`envFrom`, `optional: true`: the workbench starts without it).

To change it: write the new key in `/etc/ztp-lab/llm-api-key`, run `scripts/llm-key-secret.sh spoke03`, and
restart the workbench (`delete pod workbench-0`), which reads its variables at startup.

### How it works: capacity, a shared server

This server serves a research platform first, and the lab second. It handles four requests at a time at
most. Rules for the lab:

- **no load from the lab between 23:00 and 06:30, Paris time**: the research platform runs its night batches;
- **no load test, ever**: short interactive requests only (a chat, a test of a notebook);
- the workbench is a user of the server like any other: nothing in the workloads calls it on a schedule.

### Step 23. The same objects through the API

Everything Argo CD created is an object of the Kubernetes API, and so is everything the dashboard of
OpenShift AI creates. [`scripts/rhoai-project.sh`](scripts/rhoai-project.sh) creates a project with a
connection, a workbench and a pipeline server with REST calls to the API of the spoke, the way the deepdive
guide drives the Assisted Installer with `curl`: useful to see each call, or for a project that does not
belong in Git. A second project needs about 3 vCPU of requests (workbench and pipeline server): on the
single node of spoke03, run it in place of the workload above, not next to it.

```bash
scripts/rhoai-project.sh spoke03 demo-ai
```

Expected (reference run, 72 s):

```text
11:25:53 API of spoke03: https://api.spoke03.lab.test:6443 (user kube:admin)
11:25:53 OK: DataScienceCluster Ready
11:25:53 OK: NooBaa default backing store Ready
11:25:53 applied /api/v1/namespaces/demo-ai
11:25:53 applied /apis/objectbucket.io/v1alpha1/namespaces/demo-ai/objectbucketclaims/demo-ai-bucket
11:26:03 OK: ObjectBucketClaim demo-ai-bucket Bound
11:26:03 bucket demo-ai-d2882fef-861e-4c90-84cc-ec93beeeb741
11:26:04 applied /api/v1/namespaces/demo-ai/secrets/s3-demo-ai
11:26:04 applied /api/v1/namespaces/demo-ai/persistentvolumeclaims/workbench-storage
11:26:04 applied /apis/kubeflow.org/v1/namespaces/demo-ai/notebooks/workbench
11:26:04 applied /apis/datasciencepipelinesapplications.opendatahub.io/v1/namespaces/demo-ai/datasciencepipelinesapplications/dspa
11:27:04 OK: workbench workbench ready
11:27:04 OK: pipeline server Ready
S3 GET: hello from the workbench
objects left: []
11:27:05 Done. Dashboard: https://rh-ai.apps.spoke03.lab.test (user kubeadmin), project demo-ai
11:27:05 Workbench: https://rh-ai.apps.spoke03.lab.test/notebook/demo-ai/workbench/
```

The project, its connection, its workbench and its pipeline server then show in the dashboard as if they
had been created there. The script can be run again: it updates what exists.

### How it works: a token and server-side apply

**Authentication.** The admin kubeconfig of the spoke (Secret `spoke03-admin-kubeconfig` on the hub)
uses a client certificate. The dashboard works with users, so the script logs in as kubeadmin through the
OAuth server of the spoke and sends its token with each call:

```bash
oc login --kubeconfig /tmp/user.kubeconfig -u kubeadmin -p "$PASS" https://api.spoke03.lab.test:6443
TOKEN=$(oc --kubeconfig /tmp/user.kubeconfig whoami -t)
curl -sk https://api.spoke03.lab.test:6443/apis/kubeflow.org/v1/namespaces/demo-ai/notebooks \
  -H "Authorization: Bearer $TOKEN" | jq '.items[].metadata.name'
```

**Server-side apply.** Each object is sent as YAML with a `PATCH` and the content type
`application/apply-patch+yaml`: the API server creates the object if it does not exist, or merges the
fields owned by the field manager (`rhoai-project`) if it does. One call, idempotent, and no
`last-applied-configuration` annotation (which would keep the S3 keys of the connection in clear text):

```bash
printf 'apiVersion: v1\nkind: Namespace\nmetadata:\n  name: demo-ai\n  labels:\n    opendatahub.io/dashboard: "true"\n' \
  | curl -sk -X PATCH "$API/api/v1/namespaces/demo-ai?fieldManager=rhoai-project&force=true" \
      -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/apply-patch+yaml" --data-binary @-
```

### How it works: the objects of a data science project

| Dashboard | Object | API path | What makes it an OpenShift AI object |
| --- | --- | --- | --- |
| Data science project | `Namespace` | `/api/v1/namespaces/demo-ai` | label `opendatahub.io/dashboard: "true"` |
| (bucket) | `ObjectBucketClaim` | `/apis/objectbucket.io/v1alpha1/namespaces/demo-ai/objectbucketclaims/demo-ai-bucket` | StorageClass `openshift-storage.noobaa.io`; NooBaa creates the bucket, a ConfigMap (name, endpoint) and a Secret (keys) |
| Connection | `Secret` | `/api/v1/namespaces/demo-ai/secrets/s3-demo-ai` | label `opendatahub.io/dashboard`, annotation `opendatahub.io/connection-type-ref: s3`, keys `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_S3_ENDPOINT`, `AWS_S3_BUCKET`, `AWS_DEFAULT_REGION` |
| Cluster storage | `PersistentVolumeClaim` | `/api/v1/namespaces/demo-ai/persistentvolumeclaims/workbench-storage` | label `opendatahub.io/dashboard`; on `lvms-vg1` |
| Workbench | `Notebook` | `/apis/kubeflow.org/v1/namespaces/demo-ai/notebooks/workbench` | annotations below; the image of an ImageStream of `redhat-ods-applications` |
| Pipeline server | `DataSciencePipelinesApplication` | `/apis/datasciencepipelinesapplications.opendatahub.io/v1/namespaces/demo-ai/datasciencepipelinesapplications/dspa` | `objectStorage.externalStorage` = the bucket and the Secret of the connection |

The annotations of the Notebook that matter:

| Annotation | Effect |
| --- | --- |
| `notebooks.opendatahub.io/inject-auth: "true"` | The notebook controller adds a `kube-rbac-proxy` sidecar: only users allowed in the project reach Jupyter (OpenShift AI 2.x used an oauth-proxy and `inject-oauth`) |
| `opendatahub.io/connections: demo-ai/s3-demo-ai` | The connection attached to the workbench, as `namespace/name`; a webhook refuses another format |
| `notebooks.opendatahub.io/last-image-selection: s2i-generic-data-science-notebook:3.5` | The image the dashboard shows as selected |

The workbench gets the connection as environment variables (`envFrom` the Secret), so code in the
notebook uses the bucket without any key in it; the last check of the script does exactly that with
`boto3`. Jupyter is served under `/notebook/<project>/<workbench>` (`--ServerApp.base_url`): OpenShift
AI 3.x puts the dashboard and all the workbenches behind one gateway (Gateway API, Gateway
`data-science-gateway` in `openshift-ingress`), with one `HTTPRoute` per workbench.

The image comes from the ImageStream `s2i-generic-data-science-notebook` (tag `3.5`). A SNO installed by the
Assisted Installer has no internal image registry, so the Notebook uses the reference the ImageStream
points to, in `registry.redhat.io`. The images available:

```bash
oc -n redhat-ods-applications get imagestreams -l opendatahub.io/notebook-image=true \
  -o custom-columns='NAME:.metadata.name,DISPLAY:.metadata.annotations.opendatahub\.io/notebook-image-name'
```

---

## 11. A RAG application on OpenShift AI

A chatbot that answers questions on the guides of this lab (the README of this repository and the docs of
assisted-installer-deepdive), with the passages it used as sources: retrieval-augmented generation (RAG).
Every object is in Git, in [`workloads/rag-demo`](workloads/rag-demo/).

The demo has two engines, and the chat page lets you pick one:

- **Written by hand** (steps 24 to 28): the pipeline cuts the documents and stores the vectors in PostgreSQL, the
  app embeds the question, runs the SQL search, builds the prompt and calls the LLM. Every step is visible code.
- **The RAG of OpenShift AI** (steps 29 to 33): OGX, the new name of Llama Stack in OpenShift AI 3.5, does all of
  it behind the OpenAI API: files, vector stores, and the Responses API with the tool `file_search`. The app makes
  one call. The dashboard shows the same RAG in its playground (Gen AI Studio).

Both use the same embedding model served by KServe, the same PostgreSQL and the same external LLM. How the RAG of
OpenShift AI works inside, its components and the open source projects they come from:
[docs/rag-on-openshift-ai.md](docs/rag-on-openshift-ai.md).

```mermaid
graph LR
  GH[GitHub: guides of the lab] --> P1
  subgraph PIPE [Pipeline server: rag-ingest]
    P1[fetch documents] --> P2[chunk] --> P3[embed and store]
  end
  P1 --> S3[(bucket rag-demo)]
  P3 --> EMB[embeddings: multilingual-e5-small, KServe + vLLM CPU]
  P3 --> DB[(PostgreSQL + pgvector)]
  U[user] --> APP[rag-chat: Gradio]
  APP --> EMB
  APP --> DB
  APP --> LLM[external LLM: vLLM on GPUs]
  WB[workbench: notebook step by step] --> EMB
  WB --> DB
  WB --> LLM
  APP -- engine OpenShift AI --> OGX[OGX server rag-ogx: Responses API + file_search]
  OGX --> EMB
  OGX --> DB
  OGX --> LLM
  OGX --> S3
```

| Piece | Object | Feature shown |
| --- | --- | --- |
| Project `rag-demo` | Namespace, label `opendatahub.io/dashboard` | data science project |
| Bucket `rag-demo` | ObjectBucketClaim + connection `s3-rag-demo` | connection to S3 (Multicloud Object Gateway) |
| Embedding model | InferenceService `embeddings`, runtime vLLM CPU, model `intfloat/multilingual-e5-small` copied into the bucket | model serving (KServe RawDeployment), OpenAI API `/v1/embeddings` |
| Vector database | PostgreSQL 16 of Red Hat with pgvector 0.8, password generated on the spoke | a database next to the models |
| Ingestion | DataSciencePipelinesApplication + pipeline `rag-ingest` (Kubeflow Pipelines v2) | data science pipelines: runs, artifacts and logs in the dashboard |
| Images | BuildConfigs `rag-chat-base`, `rag-pipeline-base`, pushed into the internal registry | OpenShift Builds |
| Chat | Deployment `rag-chat` (Gradio), Route | an application of the project |
| Explanation | Notebook `workbench`, notebook `rag-demo/rag-walkthrough.ipynb` | workbench |
| Generation | Service `remote-llm` (part 10, step 22) | external model |
| RAG of the platform | OGXServer `rag-ogx`, pipeline `rag-ingest-ogx` | OGX (Llama Stack): vector stores, Responses API, `file_search` |
| Playground | Gen AI Studio of the dashboard: AI asset endpoints, playground | Gen AI Studio (Technology Preview) |

The spoke runs it next to the workload `rhoai-demo`: with the demo and its two OGX servers, the node has 73 %
of its CPU and 60 % of its memory requested (3 % of the CPU and 36 % of the memory really used). It runs on spoke03 enlarged to 28 vCPU / 96 GiB, with the hub off (part 2).

### Step 24. Deploy the building blocks

The internal registry first (a bare metal cluster has none), then the workload. While the hub is off,
`oc apply` replaces Argo CD; the sync waves of the files only matter for Argo CD, and the objects converge
without them (Jobs wait for the bucket, pods restart until their Secret exists).

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-spoke03
CLUSTER_NAME=spoke03 /opt/assisted-installer-deepdive/scripts/registry-setup.sh lvm
oc kustomize workloads/rag-demo | oc apply --server-side --force-conflicts --field-manager=rag-demo -f -
scripts/llm-key-secret.sh spoke03 rag-demo         # the key of the external LLM, in the project
oc -n rag-demo get job,isvc,dspa,pods
```

Expected after a few minutes:

```text
NAME                               STATUS     COMPLETIONS
job.batch/embedding-model-upload   Complete   1/1
job.batch/rag-db-secret            Complete   1/1
job.batch/s3-connection            Complete   1/1
NAME                                         URL                                                    READY
inferenceservice.serving.kserve.io/embeddings   http://embeddings-predictor.rag-demo.svc.cluster.local   True
```

A query of the embedding model, from any pod of the cluster:

```python
import requests, math
u = "http://embeddings-predictor.rag-demo.svc.cluster.local:8080/v1/embeddings"
texts = ["query: Comment ajouter un cluster spoke ?",
         "passage: To add a spoke, copy a folder of siteconfig/, change names, IP, MAC and BMC, ...",
         "passage: The OpenShift AI dashboard is served behind the data-science-gateway."]
v = [d["embedding"] for d in requests.post(u, json={"model": "embeddings", "input": texts}).json()["data"]]
```

```text
HTTP 200 | 0.03 s for 3 texts
dimension: 384
question FR vs relevant passage (EN): 0.881
question FR vs unrelated passage (EN): 0.733
```

A question in French finds a passage in English: the model is multilingual.

### How it works: an embedding model on CPU

[`embeddings.yaml`](workloads/rag-demo/embeddings.yaml) holds three objects: a Job that copies the model from
Hugging Face into the bucket (470 MB of weights), the ServingRuntime `vllm-cpu` (taken from the template
`vllm-cpu-x86-runtime-template` of OpenShift AI, vLLM 0.24), and the InferenceService. vLLM recognises an
embedding model by itself (`Resolved --runner auto to --runner pooling`, architecture BertModel). Three settings
matter on CPU:

- `--gpu-memory-utilization=0.5`: on CPU, the share of the container memory vLLM reserves. The default, 0.92,
  is more than what is free at startup: `Available memory on node 0 (5.42/8.0 GiB) on startup is less than
  desired CPU memory utilization (0.92, 7.36 GiB)`.
- `VLLM_CPU_OMP_THREADS_BIND=0-3`: vLLM binds its OpenMP threads to every core of the node (27 here); the
  container has 4.
- `truncate_prompt_tokens` in the requests (the pipeline sets it to 510): E5 reads 512 tokens, and vLLM answers
  `400 Bad Request` to a longer input instead of truncating it.

The Service of a RawDeployment InferenceService is **headless** on OpenShift AI 3.x: its name resolves to the
pod, and the port it announces (80) leads nowhere. The URL uses the port of the container:
`http://embeddings-predictor.rag-demo.svc.cluster.local:8080`.

### Step 25. Build the images

[`builds.yaml`](workloads/rag-demo/builds.yaml) builds two images on the spoke, from inline Dockerfiles, into the
internal registry: `rag-chat-base` (Gradio, OpenAI client, psycopg) for the app, `rag-pipeline-base` (kfp,
requests, boto3, psycopg) for the steps of the pipeline. They hold the libraries only; the code stays in Git.
The first build starts when the BuildConfig is created; after a change of a Dockerfile:

```bash
oc -n rag-demo start-build rag-pipeline-base --follow
oc -n rag-demo get builds,istag
```

```text
rag-chat-base-1       Complete
rag-pipeline-base-2   Complete
rag-chat-base:latest       image-registry.openshift-image-registry.svc:5000/rag-demo/rag-chat-base@sha256:a75692...
rag-pipeline-base:latest   image-registry.openshift-image-registry.svc:5000/rag-demo/rag-pipeline-base@sha256:6c4279...
```

A new image of `rag-chat-base` redeploys the app (annotation `image.openshift.io/triggers` on the
Deployment). The steps of the pipeline start without installing anything (`install_kfp_package=False`, kfp is
in the image).

### Step 26. Run the ingestion pipeline

[`pipelines/rag_ingest.py`](workloads/rag-demo/pipelines/rag_ingest.py) is a Kubeflow Pipelines v2 pipeline in
three steps; `rag_ingest.yaml` is its compiled form (`python3 rag_ingest.py`, with `kfp` and `kfp-kubernetes`).
[`scripts/rag-ingest.sh`](scripts/rag-ingest.sh) uploads it to the pipeline server of the project, starts a run
and waits, through the API the dashboard uses:

```bash
scripts/rag-ingest.sh spoke03
```

```text
pipeline server: https://ds-pipeline-dspa-rag-demo.apps.spoke03.lab.test
pipeline rag-ingest: uploaded
run 5a9e293c-077f-4d2c-9552-de276b2bfc64 started
run state: SUCCEEDED
  fetch-documents: SUCCEEDED
  chunk-documents: SUCCEEDED
  embed-and-store: SUCCEEDED
```

| Step | Does | In the reference run |
| --- | --- | --- |
| `fetch-documents` | README.md and docs/*.md of the two repositories (GitHub API), copied into the bucket (`docs/`) | 16 documents |
| `chunk-documents` | split by Markdown headings, then pieces of 1200 characters overlapping by 200; each keeps the path of its headings as a title | 324 chunks |
| `embed-and-store` | vectors from the served model (prefix `passage: `), a fresh table `rag_chunks` with an HNSW index (cosine) | 324 vectors of 384 dimensions |

The run, its graph, its logs and its artifacts are in the dashboard (project `rag-demo` > Pipelines). The
secrets of the steps (bucket, database) come from Kubernetes Secrets (`kubernetes.use_secret_as_env`), never
from the pipeline definition. Run it again when the guides change: it rebuilds the table.

### Step 27. Chat with the documentation

```bash
oc -n rag-demo get route rag-chat -o jsonpath='https://{.spec.host}{"\n"}'
```

`https://rag-chat-rag-demo.apps.spoke03.lab.test`: a chat page. A question of the reference run:

```text
QUESTION: Comment le hub démarre-t-il un spoke sans console, et quel BMC utilise le lab ?
  passage 1: 0.83 | GitOps Zero Touch Provisioning on a single KVM host > 8. Replace the c... | README.md
  passage 2: 0.83 | GitOps Zero Touch Provisioning on a single KVM host > 4. The bare meta... | README.md
  passage 3: 0.83 | A SNO hub for GitOps ZTP > What comes next | docs/12-sno-hub.md
  ...
RÉPONSE (3.5 s):
Le hub démarre le spoke en insérant un média virtuel [2]. Le lab utilise un BMC émulé par `sushy-tools` [3].

Sources
[1] GitOps Zero Touch Provisioning on a single KVM host > 8. Replace the cluster > Step 12. ...
[2] GitOps Zero Touch Provisioning on a single KVM host > 4. The bare metal > Step 3. Create the spoke machine
[3] A SNO hub for GitOps ZTP > What comes next
```

[`app/app.py`](workloads/rag-demo/app/app.py): the question is embedded (prefix `query: `), the 5 nearest
chunks come from pgvector (`ORDER BY embedding <=> query`), and the LLM answers from them only, citing them. The
app enforces the rule of the shared LLM server: at most 2 requests at a time, none between 23:00 and 06:30
(Paris time). During those hours it answers with the passages it found, without the LLM: the retrieval half of
RAG still works at night.

### Step 28. Follow the notebook

In the dashboard, project `rag-demo` > Workbenches > `workbench` > Open, then `rag-demo/rag-walkthrough.ipynb`
(read only: copy it to change it). The same RAG in four cells: embed the question, search pgvector in SQL, build
the prompt, call the LLM on its OpenAI API. The last cell of the reference run:

```text
The hub reaches the BMC of the server via metal3 (Ironic), which talks to the BMC to manage power, boot device,
and virtual media [4].
```

### Step 29. Turn on OGX and Gen AI Studio

OpenShift AI 3.5 renamed Llama Stack to OGX (the upstream project [ogx-ai/ogx](https://github.com/ogx-ai/ogx)
changed its name). The guide of Red Hat is [Working with OGX](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_with_ogx/overview-of-ogx_rag); it documents the integration of OGX as a Technology Preview in
3.5. The component of the DataScienceCluster is `ogx` (chapter 5 of the guide); the old one, `llamastackoperator`,
is deprecated (`Deprecated: Use OGX instead`) and setting it to `Managed` installs nothing. The guide lists GPUs
among the prerequisites; this lab runs OGX on a node without GPU, the LLM being served elsewhere.
The playground of the dashboard also needs `trustyai`: before each answer it looks for NeMo Guardrails, and without
the TrustyAI APIs every answer fails. Gen AI Studio is a switch of the dashboard.

```bash
oc patch datasciencecluster default-dsc --type merge \
  -p '{"spec":{"components":{"ogx":{"managementState":"Managed"},"trustyai":{"managementState":"Managed"}}}}'
oc -n redhat-ods-applications patch odhdashboardconfig odh-dashboard-config --type merge -p \
  '{"spec":{"dashboardConfig":{"genAiStudio":true,"aiAssetCustomEndpoints":true},
    "genAiStudioConfig":{"aiAssetCustomEndpoints":{"externalProviders":true,"clusterDomains":["cluster.local"]}}}}'
oc get datasciencecluster default-dsc -o jsonpath='{range .status.conditions[?(@.type=="OGXReady")]}{.type}={.status}{"\n"}{end}'
oc get crd ogxservers.ogx.io
```

```text
OGXReady=True
ogxservers.ogx.io   2026-12-08T09:53:12Z
```

The operators are small (requests of 10m CPU and 64 to 256 MiB each). In Git, the profile `sno-rhoai` has the
same settings: `ogx` and `trustyai` in `source-crs/rhoai/datasciencecluster.yaml`, and the policy
`sno-rhoai-genai-studio` (wave 66, `source-crs/rhoai/dashboard-genai-studio.yaml`).

### Step 30. The OGX server of the project

[`ogx-server.yaml`](workloads/rag-demo/ogx-server.yaml) creates an `OGXServer` (the old `LlamaStackDistribution`)
named `rag-ogx`, configured as in chapters 6 and 10 of the guide: the distribution `rh` brings its configuration,
and environment variables turn its providers on.

| Variables | Provider | Uses |
| --- | --- | --- |
| `VLLM_URL`, `VLLM_API_TOKEN`, `INFERENCE_MODEL` | inference `vllm-inference` (`remote::vllm`) | the external LLM, through the Service `remote-llm` |
| `VLLM_EMBEDDING_URL`, `EMBEDDING_MODEL`, `EMBEDDING_DIMENSION` | inference `vllm-embedding` (`remote::vllm`) | the InferenceService `embeddings` (step 24) |
| `POSTGRES_HOST`, `POSTGRES_DB`, ... | metadata store (`kv_postgres`, `sql_postgres`) | the database `ogx` of the PostgreSQL of the demo: vector stores, files, responses, conversations |
| `ENABLE_PGVECTOR`, `PGVECTOR_*` | vector_io `pgvector` (`remote::pgvector`) | the database `rag`: OGX creates one table per vector store (`vs_<id>`) next to `rag_chunks` |
| `ENABLE_S3`, `S3_*`, `AWS_*` | files `s3` (`remote::s3`) | the bucket `rag-demo` |
| on by default | file_processors `auto`, tool_runtime `file-search`, responses `meta-reference` | extraction and chunking, the tool `file_search`, the Responses API |

PostgreSQL is required as the metadata store in OpenShift AI (guide, section 10.3.1); the database `ogx` is created
by the start script of the PostgreSQL of the demo. One instance serves both roles here, the guide allows it.

```bash
oc kustomize workloads/rag-demo | oc apply --server-side --force-conflicts --field-manager=rag-demo -f -
oc -n rag-demo get ogxserver rag-ogx
oc -n rag-demo exec deploy/rag-chat -- python3 -c "import requests; \
  print([m['id'] for m in requests.get('http://rag-ogx-service.rag-demo.svc.cluster.local:8321/v1/models').json()['data']])"
```

```text
NAME      PHASE   PROVIDERS   AVAILABLE   AGE
rag-ogx   Ready               1           31s
['vllm-embedding/embeddings', 'vllm-inference/gemma-4-31b', 'vllm-inference/corpes-local']
```

The server listens on port 8321 of the Service `rag-ogx-service` (OpenAI clients use the base URL
`http://rag-ogx-service:8321/v1`, with `/v1`); the operator adds a NetworkPolicy that lets in the pods of the project
and the dashboard only. The models are named after their provider: `vllm-inference/corpes-local` for the LLM,
`vllm-embedding/embeddings` for the embedding model. The vLLM server of the LLM serves two models, both are listed.

### How it works: OGX in OpenShift AI 3.5

An `OGXServer` can be configured three ways:

| Way | In the guide | In this lab |
| --- | --- | --- |
| Environment variables on the configuration of the distribution (`workload.overrides.env`) | yes, the method of chapters 6 and 10 | used: it works as documented |
| A whole configuration file in a ConfigMap (`spec.overrideConfig`) | yes, for the providers marked "dependency only" (Docling, MarkItDown, pypdf, inline FAISS and Milvus...) | works; the playground of the dashboard is built this way |
| Declarative fields (`spec.providers`, `spec.resources`, `spec.storage`) | no | fails with the operator 0.13 and OGX 1.2.5, see below |

The declarative fields exist in the CRD, and the operator writes a configuration from them, but on OpenShift AI
3.5.4 that configuration did not start, one problem after another:

| Symptom | Cause |
| --- | --- |
| `failed to fetch OCI labels for "registry.redhat.io/rhoai/odh-ogx-core-rhel9@sha256:..." : HTTP 401` | the operator reads the base configuration from a label of the image, without the pull secret of the cluster |
| `Provider inline::rag-runtime is not available for API Api.tool_runtime` | `spec.providers.toolRuntime.inline.fileSearch` becomes a provider OGX 1.2 no longer has (`inline::file-search`) |
| `1 validation error for S3FilesImplConfig metadata_store Field required` | the S3 provider written without its metadata store |

The Secrets the server reads (here the API key of the LLM, the password of PostgreSQL, the keys of the bucket) need
the label `ogx.io/watch: "true"`: the Jobs and `scripts/llm-key-secret.sh` add it.

The configuration of the distribution has no default embedding model for vector stores: a vector store is created
with its model (`"embedding_model": "vllm-embedding/embeddings"`), and keeps it. Two more settings come from the
embedding model:

- OGX always sends `dimensions` in its embedding requests, and vLLM refuses that parameter for a model that is not
  "matryoshka", even at its native size: `Model "embeddings" does not support matryoshka representation`. The
  InferenceService declares it with `--hf-overrides={"is_matryoshka": true}`; at 384 dimensions, its native size,
  the vectors do not change.
- OGX counts tokens with the tokenizer of OpenAI (`tiktoken:cl100k_base`); E5 has its own and reads 512 at most.
  Chunks of 300 tokens of OGX were still too long for some Markdown (`maximum context length is 512 tokens`): the
  pipeline asks for 200, with an overlap of 40.

### Step 31. Fill the vector store

[`pipelines/rag_ingest_ogx.py`](workloads/rag-demo/pipelines/rag_ingest_ogx.py) keeps the first step of
`rag-ingest` (the documents from GitHub, copied into the bucket) and replaces the two others with one call per
document to the OGX server: `POST /v1/files`, then `POST /v1/vector_stores/{id}/files`. OGX cuts, embeds and
stores. The same script starts it:

```bash
scripts/rag-ingest.sh spoke03 rag-ingest-ogx
```

```text
pipeline rag-ingest-ogx: uploaded
run 29edb184-fe64-460a-b948-52c818972557 started
run state: SUCCEEDED
  fetch-documents: SUCCEEDED
  index-in-ogx: SUCCEEDED
```

The vector store `lab-guides`: 16 files, 449 chunks in a table `vs_vs_<id>` of the database `rag`, embedding model
`vllm-embedding/embeddings` (parameter `embedding_model` of the pipeline, used when the store is created). A new run
replaces the files of its previous run, not the documents added from the chat page (step 34).

### Step 32. Ask through the Responses API

One call: the question, the tool `file_search` on the store, and an instruction. The model decides whether to call
the tool; without the instruction, Gemma answered from memory (a generic answer on cloud networks, no
`file_search_call`), and `tool_choice: "required"` is ignored by OGX 1.2.5.

```bash
oc -n rag-demo exec deploy/rag-chat -- python3 - <<'EOF'
import requests
ogx = "http://rag-ogx-service.rag-demo.svc.cluster.local:8321/v1"
store = next(s["id"] for s in requests.get(f"{ogx}/vector_stores").json()["data"] if s["name"] == "lab-guides")
r = requests.post(f"{ogx}/responses", timeout=300, json={
    "model": "vllm-inference/corpes-local", "max_output_tokens": 500, "temperature": 0.2,
    "input": "Comment le hub démarre-t-il un spoke sans console, et quel BMC utilise le lab ?",
    "instructions": "Always search the lab documentation with the file_search tool before answering, "
                    "answer only from what it returns, briefly, and cite the sources.",
    "tools": [{"type": "file_search", "vector_store_ids": [store], "max_num_results": 5}]}).json()
print([o["type"] for o in r["output"]], r["usage"]["input_tokens"], r["usage"]["output_tokens"])
print("".join(c["text"] for o in r["output"] if o["type"] == "message" for c in o["content"]))
EOF
```

```text
['file_search_call', 'message'] 3141 150
Le hub démarre un spoke sans console en utilisant le protocole Redfish pour gérer l'alimentation et insérer un
média virtuel (Virtual Media) <|cb2d5b70-...|>.
Le lab utilise un BMC émulé via `sushy-tools` <|cb2d5b70-...|>.
```

The guide (section 4.4) describes citations as OpenAI `file_citation` annotations, with the id and the name of the
source file, in the `annotations` of the answer. In this lab the annotations stay empty and the text carries markers
`<|id|>` instead, with both server configurations tried (environment variables and whole file), Gemma as the LLM
and pgvector as the store: the id is an internal document id, which is also what OGX 1.2.5 puts in `file_id` and
`filename` of each result. The real file is in the `attributes` of the results (`file_id`, `filename`, and the
`source`, `repo`, `path` the pipeline attached): the clients replace the markers with [1], [2] and list the files.

In the chat page (step 27), the engine **OpenShift AI (OGX)** is this call, streamed (`"stream": true`); the
engine **Hand-made** is the code of step 27. Same question, both engines:

| | Hand-made | OpenShift AI (OGX) |
| --- | --- | --- |
| Code of the app for the RAG | embedding, SQL query, prompt, call of the LLM | one call of the Responses API |
| Chunking | by Markdown heading, 1200 characters | 200 tokens, overlap of 40, no notion of heading |
| Time of an answer | 3.5 s | 13 to 18 s (the model first writes the call of the tool, then the answer) |
| Context sent to the LLM | 5 chunks, 4 539 characters in the notebook run | 3 141 tokens (instructions, description of the tool, 5 chunks) |
| Night (23:00 to 06:30) | passages from pgvector | passages from `/v1/vector_stores/{id}/search` |
| Support | code of the demo | OGX: Technology Preview; per API, see [docs/rag-on-openshift-ai.md](docs/rag-on-openshift-ai.md) |

The notebook of step 28 has a section 5 with the same two calls (search, then Responses API).

### Step 33. The playground of the dashboard

Gen AI Studio puts the same RAG in the dashboard, project `rag-demo`:

1. **AI asset endpoints**: the models the playground can use. An InferenceService appears with the label
   `opendatahub.io/genai-asset: "true"` (set on `embeddings`). The external LLM is added with **Add endpoint**:
   URL `http://remote-llm.rag-demo.svc.cluster.local:8090/v1`, model `corpes-local`, the API key. The button
   **Verify** fails with a timeout: the NetworkPolicy of the dashboard module (`gen-ai-allow-ports`) lets it reach
   ports 80, 443 and 6443 outside the cluster, and the vLLM listens on 8090. Registration works without it. In
   OpenShift AI 3.6 the playground sends the requests to the model through that module: the endpoint points to the
   relay `llm-relay` instead ([docs/openshift-ai-3.6-early-access.md](docs/openshift-ai-3.6-early-access.md)).
2. **Playground** > create, with the two models: the dashboard creates its own OGX server
   (`lsd-genai-playground`) and its own PostgreSQL with pgvector (`genai-pgvector`, 5 GiB), and registers the
   external model with the key it keeps in a Secret (`endpoint-api-key-1`).
3. **Knowledge**: the vector stores of that server. The pipeline fills one, with the embedding model served by
   KServe:

```bash
scripts/rag-ingest.sh spoke03 rag-ingest-ogx \
  ogx_url=http://lsd-genai-playground-service.rag-demo.svc.cluster.local:8321 \
  vector_store=lab-guides embedding_model=vllm-inference-2/embeddings
```

4. In the chat of the playground: the model `corpes-local`, the knowledge `lab-guides`, and a system instruction
   such as "Always search the lab documentation with the file_search tool before answering". A question of the
   reference run:

```text
Pourquoi les policies sont-elles en inform et pas en enforce ?
Les policies sont initialement en mode `inform` car elles servent uniquement à rapporter l'état (reporting).
1. Phase d'installation : lorsqu'un nouveau cluster est disponible, l'outil TALM crée des copies de ces policies
   en mode `enforce`, une par une et selon l'ordre des "waves".
2. Validation : TALM passe à la policy suivante seulement quand la précédente est devenue conforme.
3. Post-installation : les copies en mode `enforce` sont supprimées, et seules les policies en mode `inform`
   subsistent pour continuer à rapporter tout éventuel drift.
```

The playground is for trying things, not for keeping them: its server keeps its state in the filesystem of the
container (a restart forgets the vector stores, the vectors stay in `genai-pgvector`), and a vector store created
from the dashboard takes the embedding model of the playground (`granite-embedding-125m-english`, inside the pod)
whatever model is asked. The server of the demo, `rag-ogx`, is the one in Git.

### Step 34. Add your own documents (a Swagger)

The chatbot only knows what is in its knowledge base. For the engine **OpenShift AI (OGX)**, that is the vector
store `lab-guides`: the guides loaded by the pipeline, and whatever you add in the tab **Documents** of the chat
page. Example: the API of Assisted Installer, from its Swagger file.

1. Get the file: `curl -LO https://raw.githubusercontent.com/openshift/assisted-service/master/swagger.yaml`
   (260 KB, Swagger 2.0, 82 operations, 182 schemas).
2. Tab **Documents** > drop `swagger.yaml` > **Add to the knowledge base**. The table lists the documents of the
   store; **Remove** takes an uploaded document out again.
3. Tab **Chat**, engine **OpenShift AI (OGX)**, ask about the API.

```text
swagger.yaml: OpenAPI 2.0, 264 documents (one per operation and per schema)
264/264 indexed                                                   (64 s)

QUESTION: Which API call starts the installation of a cluster, and what does it need?   (11.4 s)
The API call used to start the installation of an OpenShift cluster is:
`POST /api/assisted-install/v2/clusters/{cluster_id}/actions/install` [1]
Requirements: Path Parameter: it requires the `cluster_id` (string), which identifies the specific cluster [1].
Sources
[1] swagger.yaml > POST /v2/clusters/{cluster_id}/actions/install (uploaded)

QUESTION: Comment créer un infra-env avec une configuration réseau statique par l'API ?   (25.5 s)
Pour créer un `infra-env` avec une configuration réseau statique via l'API, vous devez utiliser le schéma
`infra-env-create-params` [1]. Le corps de la requête doit inclure : `name` (requis), `pull_secret` (requis),
`static_network_config` (array de `host_static_network_config`) [1]. [...]
Sources
[1] swagger.yaml > schema infra-env-create-params (uploaded)
[2] swagger.yaml > GET /v2/infra-envs/{infra_env_id}/downloads/files (uploaded)
```

### How it works: chunking a Swagger

Any text file goes into the store as it is: OGX cuts it every 200 tokens. A Swagger does not survive that. OGX does
not even read YAML (`File type 'unknown' is not supported`), and as text the chunks are slices of YAML that have
lost the operation they belong to: the operations point to their schemas with `$ref`, hundreds of lines further.
On three test questions, the search on the raw file returned none of the expected operations in its first three results.

[`app/openapi_docs.py`](workloads/rag-demo/app/openapi_docs.py) turns a Swagger 2.0 or OpenAPI 3 file into one short
Markdown document per operation and per schema. Each one starts with a line that says what it is, and an operation
lists the fields of its request body:

```text
AssistedInstall API: POST /api/assisted-install/v2/clusters/{cluster_id}/actions/install (operation
v2InstallCluster, tags installer). Installs the OpenShift cluster.
- path parameter `cluster_id` (string, required): The cluster to be installed.
Responses: 202 cluster, 400 error, 401 infra_error, 403 infra_error, 404 error, 405 error, 409 error, 500 error
```

With these documents, "Comment lancer l'installation d'un cluster ?" finds `v2InstallCluster` first. The same idea
applies to any structured document: cut it along its structure before the vector store cuts it by size. The engine
*Hand-made* does not see the uploads: it only reads the table of its own pipeline. The pipeline `rag-ingest-ogx`
replaces only its own files (attribute `origin: pipeline`), not the uploads.

### Step 35. A legal knowledge base through the API

The same platform for another use case: a government agency querying the law it applies, from its applications,
through the API. A second OGX server, `law-ogx`, holds the articles in force of 11 French codes (one document per
article, with its reference, its Légifrance link and its section as attributes), embedded by `BAAI/bge-m3`, chosen
with an evaluation set. The whole use case, the design choices and the API calls with their outputs:
[docs/law-rag-api.md](docs/law-rag-api.md).

```bash
oc kustomize workloads/rag-demo | oc apply --server-side --force-conflicts --field-manager=rag-demo -f -
scripts/rag-ingest.sh spoke03 law-ingest           # the 11 codes, about an hour
scripts/law-rag-demo.sh --pause                    # the API, step by step, with curl
```

### How it works: from a demo to GitOps

The demo was deployed with `oc apply` because the hub was off. The files are ready for Argo CD (sync waves,
Jobs as ordinary resources, secrets generated on the spoke), but three things remain to do before an
ApplicationSet deploys `workloads/rag-demo` like `workloads/rhoai-demo` (part 10):

- the AppProject `ztp-workloads` and the ClusterPermission of Argo CD must allow the new kinds (Deployment,
  Route, BuildConfig, ImageStream, OGXServer, the namespace `rag-demo`);
- the Application must ignore the `image` of the Deployment `rag-chat`, which the image trigger owns (the same
  conflict appeared with `oc apply`: `conflict with "openshift-controller-manager" ... .containers[name="chat"].image`);
- the pipeline runs are actions, not a state: a Job or a scheduled run would start them after a sync.

The playground of Gen AI Studio (step 33) is not in Git: the dashboard creates its objects.

The settings of the spoke the demo needed are already in Git, in the profile `sno-rhoai`: more memory for the
backing store of NooBaa (`source-crs/odf-mcg/backingstore-resources.yaml`), the internal registry (policy
`sno-rhoai-registry`, wave 65), the components `ogx` and `trustyai`, and Gen AI Studio (policy
`sno-rhoai-genai-studio`, wave 66).

---

## 12. Monitor and debug

Start with the whole lab: `scripts/lab-health.sh` (read only) checks both hosts, the VLAN ports, the services, the hub,
the GPU, the models, Argo CD and each spoke, and prints `OK`, `WARN` or `KO`; its exit code is the number of `KO`. Run it
after each reboot of a host: the VLAN ports lose their addresses unless
`lab-ovs.service` is enabled, and a spoke VM starts alone only after `virsh autostart <vm>` (Terraform sets it to false).

A ZTP installation crosses six layers, and each one has its own objects, status and logs. When something
stalls, find the first layer that is not done, from top to bottom: `scripts/status.sh <cluster>` prints
one block per layer in that order.

```mermaid
graph LR
  A[Argo CD] --> B[SiteConfig] --> C[metal3 / BMC] --> D[Assisted Installer] --> E[ACM] --> F[TALM / policies]
```

### Argo CD: is Git applied?

```bash
oc -n openshift-gitops get applications.argoproj.io
oc -n openshift-gitops get applications.argoproj.io clusters -o json \
  | jq '{sync: .status.sync.status, revision: .status.sync.revision, op: .status.operationState.message,
         conditions: .status.conditions, failed: [.status.operationState.syncResult.resources[]? | select(.status != "Synced")]}'
oc -n openshift-gitops annotate applications.argoproj.io clusters argocd.argoproj.io/refresh=normal --overwrite
```

`revision` is the commit Argo CD applied: compare it with `git log -1`. `conditions` holds the errors that
stop a sync before it starts (`InvalidSpecError`, a destination not allowed by the AppProject);
`failed` lists the objects a sync could not apply, with the reason. The web console of Argo CD shows the
same: `https://openshift-gitops-server-openshift-gitops.apps.hub-cluster.lab.test` (log in with
OpenShift).

### SiteConfig: was the ClusterInstance rendered?

```bash
oc -n spoke03 get clusterinstance spoke03 -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.message)"'
oc -n spoke03 get clusterinstance spoke03 -o json | jq -r '.status.manifestsRendered[] | "\(.kind) \(.name) \(.status)"'
oc -n open-cluster-management logs deploy/siteconfig-controller-manager --tail=100 | grep spoke03
```

The four conditions go to `True` in order: `ClusterInstanceValidated` (the spec and the templates exist),
`RenderedTemplates`, `RenderedTemplatesValidated` (a dry run of every object), `RenderedTemplatesApplied`.
`manifestsRendered` lists every object created, with its status. `Provisioned` then follows the
installation. A typo in the ClusterInstance shows in the first condition; a missing Secret only shows
later, in the object that reads it.

### metal3 and the BMC: did the server boot the ISO?

```bash
oc -n spoke03 get baremetalhost -o wide
oc -n spoke03 get events --sort-by=.lastTimestamp | grep -i baremetalhost
oc -n openshift-machine-api logs deploy/metal3 -c metal3-ironic --tail=200 | grep -iE 'error|power|virtual'
journalctl -u sushy-tools --since -30min | grep -E 'POST|PATCH|rror'            # on the host
virsh domblklist spoke03-node0; virsh console spoke03-node0                       # on the host
```

The BareMetalHost goes `registering` → `inspecting` → `provisioning` → `provisioned`. Its events in the
reference run (spoke02):

```text
Normal    InspectionStarted      baremetalhost/spoke02-node0   Hardware inspection started
Normal    InspectionComplete     baremetalhost/spoke02-node0   Hardware inspection completed
Normal    ProvisioningStarted    baremetalhost/spoke02-node0   Image provisioning started for ...
Normal    ProvisioningComplete   baremetalhost/spoke02-node0   Image provisioning completed for ...
```

`registering` that never ends means Ironic cannot talk to the BMC: wrong address or credentials, or the
BMC is down (`curl -u admin:... http://10.17.3.1:8100/redfish/v1/Systems`). An ISO that does not boot shows
on the console of the VM; `virsh domblklist` must list a CD-ROM (`hdc`) while the host is provisioning.
With real servers, the BMC web console plays the role of `virsh console`.

### Assisted Installer: did the host register, and how is the installation going?

The Assisted Installer service on the hub is the one of the deepdive guide, so its REST API, its events
and its logs are available too, through two URLs it publishes in the AgentClusterInstall:

```bash
oc -n spoke03 get agent -o wide
oc -n spoke03 get agent -o json | jq -r '.items[0].status.validationsInfo | to_entries[] | .value[]
  | select(.status != "success") | "\(.id): \(.status) \(.message)"'           # failed validations only
oc -n spoke03 get agentclusterinstall spoke03 -o json | jq '.status.debugInfo | {state, stateInfo}'
E=$(oc -n spoke03 get agentclusterinstall spoke03 -o jsonpath='{.status.debugInfo.eventsURL}')
curl -sk "$E" | jq -r '.[-8:][] | "\(.event_time[11:19]) \(.severity) \(.message)"'
L=$(oc -n spoke03 get agentclusterinstall spoke03 -o jsonpath='{.status.debugInfo.logsURL}')
curl -sk -o spoke03-logs.tar "$L" && tar -tf spoke03-logs.tar
```

The events are the timeline of the deepdive guide, here for spoke02 (reference run):

```text
13:36:20 info Host: spoke02-node0, reached installation stage Done
13:36:25 info Updated status of the cluster to finalizing
13:36:50 info Updated finalizing stage of the cluster to 'Waiting for cluster operators'
13:40:20 info Uploaded logs for the cluster
```

The log archive holds the bootstrap logs of the node (`<cluster>_bootstrap_<node>.tar`), the events
(`cluster_events.json`) and the manifests the installer generated. The URLs carry a token: do not paste
them in a ticket.

A host that stays `insufficient` has a failed validation: the jq filter above prints it (NTP not synced,
not enough memory or disk, hostname not unique...). The Agent object is also where the hardware the host
reported is: `oc -n spoke03 get agent -o json | jq '.items[0].status.inventory'`.

While the host runs the discovery ISO, and after the installation, you can log in to it with the SSH key
of the ClusterInstance:

```bash
ssh core@10.17.3.32
sudo journalctl -u agent -f                 # during discovery: the agent that talks to the hub
sudo journalctl -u kubelet --since -10min   # after the installation
sudo nmcli -f NAME,DEVICE,TYPE con show     # the network connections written from the NMStateConfig
```

Behind the objects, two controllers do the work; their logs are the last resort:

```bash
oc -n multicluster-engine logs deploy/infrastructure-operator --tail=200 | grep spoke03    # objects -> API calls
oc -n multicluster-engine logs deploy/assisted-service -c assisted-service --tail=200 | grep spoke03
```

### ACM: is the cluster in the fleet?

```bash
oc get managedcluster
oc get managedcluster spoke03 -o json | jq -r '.status.conditions[] | "\(.type)=\(.status) \(.message)"'
oc get managedclusteraddon -n spoke03
```

After the installation, the hub deploys the klusterlet on the spoke, which reports back:
`ManagedClusterJoined` and `ManagedClusterConditionAvailable` must be `True`. The add-ons (policy
framework, search, work manager...) must be `Available`: the policies need `governance-policy-framework`
and `config-policy-controller`.

### TALM and the policies: is the configuration applied?

```bash
oc -n ztp-install get clustergroupupgrade spoke03 -o yaml | yq '.status'      # or: -o json | jq .status
oc get policies -n spoke03
oc get policy -n spoke03 ztp-policies.sno-rhoai-object-storage -o json \
  | jq '.status.details[] | {template: .templateMeta.name, compliant, history: [.history[0:2][] | .message]}'
```

The ClusterGroupUpgrade lists the policies it manages in order (`status.remediationPlan`,
`status.managedPoliciesForUpgrade`), its conditions say which one it is enforcing, and `status.status`
holds `startedAt` and, at the end, `completedAt`. For a policy that stays `NonCompliant`, the details give
the message of the configuration policy on the spoke, for example
`storageclusters [ocs-storagecluster] found as specified` once compliant, `... found but not as specified`
while the object exists but has not reached the expected status, or
`... missing` (the object could not be created: CRD not there, admission webhook refusing it).

On the spoke, the configuration policy controller reports the same in more detail:

```bash
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 get configurationpolicies -A
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 -n open-cluster-management-agent-addon logs deploy/config-policy-controller --tail=100
```

A policy with a `status` check that never becomes compliant is often an operator that is installed but
not working: look at the operator itself on the spoke (`oc get csv -A`, the pods of its namespace).

### Collect everything

For a support case, `must-gather` with the ACM image collects the hub side, and the standard one the spoke:

```bash
oc adm must-gather --image=registry.redhat.io/rhacm2/acm-must-gather-rhel9:v5.0 --dest-dir=hub-must-gather
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-spoke03 adm must-gather --dest-dir=spoke03-must-gather
```

---

## 13. Living with Git

Everything goes through commits; Argo CD and TALM do the rest.

| You want to | Change in Git | What the hub does |
| --- | --- | --- |
| Add a cluster | Copy a folder of `siteconfig/`, change the names, release, BMC and labels in `clusterinstance.yaml`, the MACs and addresses in `network.yaml`, and list it in `siteconfig/kustomization.yaml`. Before the commit: its VM, BMC entry, DNS records and secrets (Steps 3 to 6, or Step 12) | Installs it, then TALM applies the policies that match its labels |
| Change the configuration of a kind of cluster | Edit `policies/sno-odh.yaml` or its `source-crs/` | The `inform` policies report the drift; to enforce it, create a `ClusterGroupUpgrade` (below) |
| Give a workload to a cluster | Add its label (`ztp-workloads: rhoai-demo`) to `extraLabels` of its ClusterInstance | The Placement selects it, ACM registers it in Argo CD, the ApplicationSet creates its Application (part 10) |
| Change a workload on every cluster that has it | Edit `workloads/<workload>/` | Argo CD syncs each spoke; Jobs changed in Git run again |
| Give a cluster another configuration | Change its `ztp-profile` label in its ClusterInstance and add a generator for that profile | The placements follow the labels |
| Remove a cluster | Remove its line from `siteconfig/kustomization.yaml` | Argo CD deletes the ClusterInstance and the namespace (prune); the hub detaches the cluster and deletes its objects, but leaves the server running (part 8) |
| Replace a cluster | One commit that removes it, one that adds the new one | Part 8 |

A change of policies on an installed cluster (`ztp-done`) is applied by a `ClusterGroupUpgrade` you
create, the same kind of object TALM created for the installation (`scripts/apply-policies.sh <spoke>` writes it):

```yaml
apiVersion: ran.openshift.io/v1alpha1
kind: ClusterGroupUpgrade
metadata:
  name: spoke01-update
  namespace: ztp-install
spec:
  clusters: [spoke01]
  managedPolicies: [sno-odh-odh-config]
  enable: true
  remediationStrategy:
    maxConcurrency: 1
    timeout: 60
```

### Update the OpenShift version of a cluster

Each profile has a policy [`<profile>-cluster-version`](policies/source-crs/cluster-version/clusterversion.yaml)
that holds the channel and the release of its clusters, without a `ztp-deploy-wave` annotation. TALM puts in
the installation ClusterGroupUpgrade only the policies that have a wave ("Policy without a wave is not
managed", controller `managedclusterForCGU` of TALM): a new cluster is installed and configured with the
release of its ClusterImageSet, without the hour an update of a single node takes, and the policy reports
`NonCompliant` until the update is done. The update is a day-2 operation, the ClusterGroupUpgrade below.
For a newer release, check that it is a recommended update (`oc adm upgrade` on a cluster of that minor),
change the version in the generator (`sno-rhoai.yaml`: `desiredUpdate` and `status.history`), commit, then
run the same ClusterGroupUpgrade:

```yaml
apiVersion: ran.openshift.io/v1alpha1
kind: ClusterGroupUpgrade
metadata:
  name: spoke03-update                   # short: TALM names its Placement <cgu>-<policy>-placement-xxxxx
  namespace: ztp-install
spec:
  clusters: [spoke03]
  managedPolicies: [sno-rhoai-cluster-version]
  enable: true
  remediationStrategy:
    maxConcurrency: 1
    timeout: 120                         # minutes: an update of a single node takes about an hour
```

The reference run: spoke03 from 4.22.22 to 4.22.25, the hub from 5.0.1 to 5.0.4 (deepdive guide,
`scripts/update-cluster.sh`, step 0 of its day 2).

---

## 14. Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| Spoke installed, but `ManagedCluster` stays `Unknown`; on the spoke the `klusterlet` pod is in `ImagePullBackOff`: `reading signatures: Get "https://access.redhat.com/webassets/docker/content/sigstore/...": i/o timeout` | CRI-O fetches the signatures of the Red Hat images from `access.redhat.com` (Akamai). On 2026-12-12 the router of the LAN lost the traffic to the Akamai edges in `23.x` that the usual resolvers return; `registry.redhat.io` itself answered | Find the route that loses it (`traceroute -n` to the address, compared with a working one). Workaround on each host: `/etc/dnsmasq.d/redhat-sigstore.conf` pinning `access.redhat.com` to edges that answer (`host-record=access.redhat.com,<ip>`, tested with `curl --resolve`; forwarding to another resolver was not enough, they all return blocked edges in turn), `systemctl restart dnsmasq`, then delete the klusterlet pod |
| TALM pod in `CrashLoopBackOff`: `no matches for work.open-cluster-management.io/v1` | TALM needs the ManifestWork API, which the MultiClusterHub creates | Nothing: it starts once the MultiClusterHub is `Running`. `prepare-hub.sh` checks TALM after it |
| `subscriptions.apps.open-cluster-management.io ... not found`, `applications.app.k8s.io ... not found` | Once ACM is installed, `subscription` and `application` are ambiguous short names | Use the full names: `subscriptions.operators.coreos.com`, `applications.argoproj.io` |
| Argo CD: `resource :Secret is not permitted in project ztp-clusters` | A Secret in `siteconfig/`, or an old revision being synced | Keep secrets out of Git (Step 6); check the revision of the Application |
| Argo CD: destination `namespace ''` does not match `ztp-*` | Application without a destination namespace | `deployment/policies-app.yaml` sets `ztp-policies` |
| sushy-tools: `Port 8000 is in use` | Another service on the host | `SUSHY_PORT=<port> lab/setup-sushy.sh`, and the same port in `bmcAddress` |
| sushy-tools: `access denied` for a VM, or HTTP 500 for a VM name | The VM is not in the allowed list, or was re-created | Run `lab/setup-sushy.sh <vm>` again |
| BareMetalHost stuck in `registering` or `inspecting` | Ironic cannot reach the BMC, or the VM does not boot the ISO | `journalctl -u sushy-tools`, `virsh domblklist spoke01-node0` (a CD-ROM must be listed), the VM console |
| Agent not registering | Static network or DNS | `virsh console spoke01-node0`, DNS records of Step 5, `oc -n spoke01 get nmstateconfig -o yaml` |
| `admission webhook "connection-notebook.opendatahub.io" denied the request: ... expected 'namespace/name'` | The annotation `opendatahub.io/connections` of a Notebook holds only the name of the Secret | `<project>/<secret>` |
| An ObjectBucketClaim stays `Pending` although the StorageCluster is `Ready` | The default backing store of NooBaa is still `Creating` (a few minutes after the StorageCluster) | Wait until `oc -n openshift-storage get backingstore` shows `Ready` |
| The URL `data-science-gateway.apps...` answers 301 | OpenShift AI 3.x redirects it to the public name of the dashboard | Use `https://rh-ai.apps.<cluster>.<domain>` |
| The host never registers, the BareMetalHost stays `provisioning` | Static network of the discovery ISO wrong: MAC address not matching the VM, typo in an interface name used by the bond or the route | `virsh console <vm>`, then `ip -br addr` and `nmcli con`; compare `virsh domiflist <vm>` with `interfaces` in `siteconfig/<cluster>/network.yaml` |
| The node address is on the wrong NIC, or the installation stops in `Waiting for control plane` | `machineNetwork` does not contain the address of the NIC with the default route | One NIC in `machineNetwork`, the default route on it |
| A VLAN on the bond does not answer | VLAN ports of the host without address after a reboot, or the legs not on the trunk port group | `setup-ovs.sh` of the deepdive guide; `port_group = "vlan-all"` in the tfvars; `oc get nncp` and `nnce` on the spoke |
| InferenceService not ready: `storage type must be one of [s3, hdfs, webhdfs]. storage type [] is not supported` | The connection Secret has no annotation `opendatahub.io/connection-type`: the entry of `storage-config` has an empty type | Both annotations, `opendatahub.io/connection-type` and `opendatahub.io/connection-type-ref`, set to `s3` |
| A Job changed in Git does not run again | It is an Argo CD hook (hooks are not compared with Git), or a former hook still carries the annotation on the cluster | Ordinary Job with `argocd.argoproj.io/sync-options: Force=true,Replace=true`; delete once a Job created as a hook |
| Sync fails: `Job.batch ... is invalid: spec.selector: Required value` | `Replace=true` alone replaces the Job in place, which Kubernetes refuses | `Force=true,Replace=true`: delete, then create |
| Pods `Pending`: `Insufficient cpu` on a spoke | The requests of OpenShift AI, ODF and the workloads exceed the 16 vCPU of the node (94 % here) | Smaller requests in `workloads/`, one data science project at a time, or a bigger VM |
| A new predictor pod stays `Pending` after a change, the old one keeps running | Rolling update on a full node | `deploymentStrategy: {type: Recreate}` in the InferenceService |
| The Application of a new spoke appears only after a few minutes | The ApplicationSet reads the PlacementDecisions every `requeueAfterSeconds` (180 s) | Wait, or lower the value |
| A Service without selector points nowhere; its EndpointSlice (or Endpoints) is in Git, the Application is `Synced`, but the object does not exist | Argo CD excludes Endpoints and EndpointSlices by default | An ExternalName Service to a DNS name (`remote-llm.yaml`), or change `resourceExclusions` of Argo CD |
| The external model answers 401 | No key, or an old one: the workbench reads `OPENAI_API_KEY` at startup | `scripts/llm-key-secret.sh <spoke>`, then restart the workbench |
| The external model does not answer at all from a pod | The Tailscale router of the LAN is down, or the tailnet does not route to the machine; or `llm-tunnel.lab.test` has an old address | `curl http://llm-tunnel.lab.test:8090/health` from the host; `getent hosts <machine>.<tailnet>.ts.net` and `/etc/dnsmasq.d/ztp-llm-tunnel.conf` |
| Uploads of large files into a bucket fail: `InvalidBucketState` on `UploadPart`; backing store `Rejected`, `ALL_NODES_OFFLINE` | The pod of the default backing store of NooBaa is `OOMKilled` (400 MiB by default) | More memory in `spec.pvPool.resources` of the BackingStore (`source-crs/odf-mcg/backingstore-resources.yaml`) |
| vLLM on CPU does not start: `Available memory on node 0 ... is less than desired CPU memory utilization (0.92 ...)` | On CPU, `--gpu-memory-utilization` is the share of the container memory vLLM reserves | `--gpu-memory-utilization=0.5` (or less) in the InferenceService |
| `Connection refused` on the Service of an InferenceService | RawDeployment Services are headless on OpenShift AI 3.x: no port translation | Use the port of the container (`:8080` for vLLM, `:8888` for OVMS) |
| Embeddings: `400 Bad Request` from vLLM | An input longer than the model reads (512 tokens for E5) | `"truncate_prompt_tokens": 510` in the request, or smaller chunks |
| A workbench stays `ContainerCreating`: `configmap "<name>" not found` | kustomize adds a hash to generated ConfigMaps and does not rewrite the references in custom resources (Notebook) | `disableNameSuffixHash: true` for that generator |
| `oc apply --server-side`: `conflict with "openshift-controller-manager" ... .image` | The image trigger of the Deployment owns the field | `--force-conflicts` once; in Argo CD, ignore that field |
| A BuildConfig changed but no build started | The trigger `ConfigChange` fires only when the BuildConfig is created | `oc start-build <name> --follow` |
| A podman container on the host does not resolve `*.lab.test` | Its own network namespace has no access to the DNS of the host | `podman run --network host` |
| `OGXServer` `Failed`: `failed to fetch OCI labels ... HTTP 401` | The declarative fields (`spec.providers`): the operator reads the base configuration from the image without the pull secret | Configure the server with environment variables, as in the guide of Red Hat (`workloads/rag-demo/ogx-server.yaml`) |
| OGX pod in `CrashLoopBackOff`: `Provider inline::rag-runtime is not available` or `S3FilesImplConfig metadata_store Field required` | The declarative fields of the operator 0.13 write a configuration OGX 1.2 refuses | Environment variables, or a whole `config.yaml` in `spec.overrideConfig` |
| Creating a vector store: `Model 'None' not found` | The configuration of the distribution `rh` has no default embedding model | Give `embedding_model` (`vllm-embedding/embeddings`) when creating the store |
| A file of a vector store `failed`: `does not support matryoshka representation` | OGX sends `dimensions`; vLLM refuses it for a model that is not matryoshka | `--hf-overrides={"is_matryoshka": true}` in the InferenceService (native size only) |
| A file of a vector store `failed`: `maximum context length is 512 tokens` | Chunks counted with the tokenizer of OpenAI, too long for E5 | Static chunking of 200 tokens (`chunking_strategy`) |
| Responses API: an answer without `file_search_call`, not about the documents | The model chooses not to call the tool; `tool_choice: "required"` is ignored by OGX 1.2.5 | An instruction that asks to search first (`instructions`, or the system instruction of the playground) |
| Playground: every answer fails (HTTP 500), `gen-ai-ui` logs `failed to list NemoGuardrails CRs ... no matches for trustyai.opendatahub.io` | The module looks for guardrails before each answer | Component `trustyai` `Managed` |
| Gen AI Studio: **Verify** of an endpoint ends in `TIMEOUT` | NetworkPolicy `gen-ai-allow-ports`: outside the cluster, ports 80, 443 and 6443 only | Register the endpoint without verifying it: the OGX server calls the model, not the dashboard |
| Upload of a YAML file into a vector store: `File type 'unknown' is not supported` | OGX reads text, Markdown, JSON, PDF, office files, not YAML | Upload it as `.txt`; a Swagger / OpenAPI file is converted to Markdown by the tab Documents of the chat app |
| A large upload in the chat page ends in `504 Gateway Time-out` | The router closes a request after 30 s by default | Annotation `haproxy.router.openshift.io/timeout: 10m` on the Route `rag-chat` |
| `llamastackoperator: Managed` installs nothing | Renamed `ogx` in OpenShift AI 3.5 | Component `ogx` |
| Policies stay `inform` and never apply | No ClusterGroupUpgrade: the cluster already has `ztp-done`, or the policies are not in a `ztp*` namespace | Create a ClusterGroupUpgrade (part 13) |
| The spoke boots the discovery ISO but stops in the emergency shell of the initramfs: `coreos-livepxe-rootfs`: `Connection reset by peer` to `assisted-image-service-...apps.hub-cluster`; the BareMetalHost stays `inspecting`, no Agent; the address of the node answers ping even while the VM is off | Another device of the LAN has the address of the node (DHCP): it receives the answers of the hub and resets the connections | `ip neigh show <address>` on a lab host: a MAC address that is not the one of the VM (`virsh domiflist`). Give the node a free address (`siteconfig/<spoke>/network.yaml`, DNS records) and keep the range of the lab out of the DHCP pool |
| ClusterGroupUpgrade `Validated=InvalidPlatformImage`: `policy with ClusterVersion must have upstream, channel, and version when image is not provided` | The ClusterVersion of the policy has no `spec.upstream` | `upstream: https://api.openshift.com/api/upgrades_info/v1/graph` (`source-crs/cluster-version/clusterversion.yaml`) |
| After an update or a reboot of the spoke: DataScienceCluster `Not Ready`, `Some modules are degraded: ogx`, the component `ogx` `Degraded` `UnhealthyOGXServers`, although the OGX servers are `Ready` and answer | The webhook of the operator was down during the reboot; the condition is not evaluated again until something changes | `oc annotate ogxs.components.platform.opendatahub.io default-ogx lab.test/reconcile="$(date +%s)" --overwrite` |
| ClusterGroupUpgrade `InProgress`, the policy stays `inform` on the cluster; `oc get placementdecision -l cluster.open-cluster-management.io/placement=<name>` answers `must be no more than 63 bytes` | TALM names its Placement `<cgu>-<policy>-placement-xxxxx`: over 63 characters, the label of its decisions is invalid and no cluster is ever selected | A shorter name for the ClusterGroupUpgrade (`spoke03-update`) |
| BareMetalHost without state, `metal3-baremetal-operator`: `provisioner is not ready: cannot reach ironic endpoint`; pod `metal3` in `CrashLoopBackOff`, `metal3-ironic`: `Kernel command line did not parse` | The hub was installed with an SSH key file of two lines: the cluster-baremetal-operator puts it on the kernel command line of the Ironic ramdisk | One key in the MachineConfig `99-master-ssh` and in `sshKey` of the ConfigMap `kube-system/cluster-config-v1`, then delete the pod of the cluster-baremetal-operator (deepdive `docs/troubleshooting.md`) |
| A workload Application of a new spoke fails: `the server has asked for the client to provide credentials` | Argo CD tried the spoke before the token of the ManagedServiceAccount was valid there | Nothing: the next retry works; to go faster, `oc -n openshift-gitops annotate applications.argoproj.io <app> argocd.argoproj.io/refresh=hard` |
| After a reboot of a spoke, an Application stays `Unknown`: `unable to resolve parseableType for GroupVersionKind: route.openshift.io/v1` (or `image.openshift.io/v1`...) | Argo CD cached the API schema of the spoke while its `openshift-apiserver` was still starting; a hard refresh alone does not reload it | Check `oc get apiservices` on the spoke (all `True`), then on the hub `oc -n openshift-gitops delete pod openshift-gitops-application-controller-0`; once it is `1/1`, a hard refresh of each Application still `Unknown` |
| After a reboot of a spoke, DataScienceCluster `Not Ready`: `Some modules are degraded: ogx`, and policy `sno-rhoai-config` `NonCompliant`, while the `OGXServer` is `Ready` | The OGX module operator looked at the OGXServer while it was starting and does not look again (`oc get ogxs default-ogx -o yaml`: `Degraded`, `UnhealthyOGXServers`) | On the spoke, restart its pod: `oc -n redhat-ods-applications get pods \| grep opendatahub-ogx-operator`, then `oc delete pod` of it; `Ready` in ~30 s |

To start over: remove `spoke01` from `siteconfig/kustomization.yaml` (or delete the ClusterInstance),
wait until the objects of its namespace are gone, then `terraform -chdir=lab/terraform/spoke destroy`
and `apply`, and `lab/setup-sushy.sh` again for the new UUID.

---

## 15. An agent for this lab

[`skills/ztp-lab`](skills/ztp-lab/README.md) is a skill ([agentskills.io](https://agentskills.io) format)
that lets an AI agent such as Hermes run this guide for you: state of the lab, prepare the hub, add,
replace or remove a spoke, follow and debug an installation, OpenShift AI projects through the API. It
uses the scripts and the parts of this README, asks before committing, pushing or destroying anything, and
never commits secrets. It works with the skill of the hub,
[assisted-installer-lab](../skills/assisted-installer-lab).

Both skills start with the same short list of hard rules (Git through branches and pull requests only, no secret
printed, ask before destroying, no unverified claim). The same rules are in [`AGENTS.md`](../AGENTS.md) at the root
of the repository, which agents such as Hermes load by themselves from their working directory: they apply even
before a skill is read, and survive when a long session compresses its history. Tests of the agent on this lab
showed why: a rule written only at the end of a skill was forgotten in a procedure that did not repeat it.

The skill is short on purpose: its `SKILL.md` (~3,900 tokens) holds the rules, the constants, the state of the lab
and an index; each procedure is a file of `references/` that the agent opens for its task. Models served on your own
GPUs often have a context of 64K tokens: a skill read whole (it was ~11,900 tokens before) and this guide (~68,000)
would fill it, and the agent would start compressing its history, where rules get lost. The agent reads this guide
part by part.

```bash
ln -sfn "$PWD/skills/ztp-lab" ~/.hermes/skills/devops/ztp-lab
hermes skills list | grep ztp-lab
```

---

## 16. The hub and the spokes on two hosts

One host of 128 GiB holds the hub (48 GiB) and one spoke of 48 GiB, not a spoke sized for OpenShift AI
workloads (96 GiB, part 2). Here the hub moves to a second machine and both hosts put their VMs on the
LAN: hub and spokes talk to each other directly, and the consoles (OpenShift, ACM, Argo CD, OpenShift AI)
open from any machine of the LAN, a laptop for example.

| Item | Value |
| --- | --- |
| LAN | `192.168.8.0/24`, router and DHCP server `192.168.8.1`. The VMs take fixed addresses in `192.168.8.40-44`, on no reservation of the router (`.45` and up are reserved for other devices): keep that range out of the DHCP pool, or reserve it, or a phone or laptop will take one of them sooner or later |
| Hub host | `192.168.8.80`, 16 cores, 93 GiB, Fedora 45 Server: VM `sno-hub` = `hub-cluster.lab.test` `192.168.8.41`, its Assisted Installer, the deepdive repository |
| Spokes host | `192.168.8.83`, 128 GiB: spoke VMs (`spoke03` `192.168.8.42`, 32 vCPU / 96 GiB), sushy-tools on `192.168.8.83:8100`, this repository, the credentials |
| lab-net | On each host, a libvirt network bridged on `br0`, the Linux bridge of the LAN interface: the VMs are on the LAN like their host |
| DNS | dnsmasq of each host: the hub host answers for `hub-cluster.lab.test`, the spokes host for the spokes; each one asks the other for the rest of `lab.test` |
| NTP | chronyd of each host, for `192.168.8.0/24` |

| Step | What | Where |
| --- | --- | --- |
| 36 | Put both hosts on a bridge of the LAN | each host |
| 37 | Deploy the hub on the hub host | hub host |
| 38 | DNS for the two hosts and the laptop | each host, the laptop |
| 39 | Prepare the spokes host | spokes host |
| 40 | Prepare the hub, point Argo CD at Git | spokes host |
| 41 | Watch spoke03 and its workloads | spokes host, laptop |

### Step 36. Put both hosts on a bridge of the LAN

Steps 36, 38 and 39 are done by `scripts/lab-hosts.py` of the repository root ([docs/00](../docs/00-lab-setup.md)), which finds the
hosts, their cards and their GPUs. By hand:

One host at a time. The script of the deepdive guide moves the LAN interface into a bridge `br0` that keeps
its MAC address, hence its DHCP lease, and rolls back by itself if the host loses its address or its
gateway, or if `--confirm` does not come within 5 minutes
([docs/13-lab-subnet.md](../docs/13-lab-subnet.md)):

```bash
/opt/assisted-installer-deepdive/terraform/network/lan-bridge.sh enp46s0        # hub host
/opt/assisted-installer-deepdive/terraform/network/lan-bridge.sh --confirm enp46s0   # new SSH session
```

Then lab-net on the bridge, on each host (the VMs plugged into it must be off):

```bash
virsh net-destroy lab-net && virsh net-undefine lab-net
terraform -chdir=/opt/assisted-installer-deepdive/terraform/network apply \
  -target=libvirt_network.lab -var lab_forward_mode=bridge
```

### Step 37. Deploy the hub on the hub host

Same profile as Step 1, with the settings of this host in `config/local.env` of the deepdive repository:

```bash
cd /opt/assisted-installer-deepdive
cat > config/local.env <<'EOF'
LAB_SUBNET_PREFIX=192.168.8
LAB_HOST_IP=192.168.8.80
SNO_IP=192.168.8.41
EOF
scripts/ai-pod.sh up
scripts/preflight.sh sno-hub
scripts/deploy-sno-hub.sh
```

The scripts and the nmstate file stay the same: the node gets `192.168.8.41`, its default route the router,
its DNS and NTP the hub host, and the discovery agent calls the Assisted Installer back at
`http://192.168.8.80:8090`. Then copy the credentials of the hub to the spokes host, where the scripts of
this repository run:

```bash
scp kube/config-hub-cluster root@192.168.8.83:/opt/assisted-installer-deepdive/kube/
scp credentials/pwd-hub-cluster root@192.168.8.83:/opt/assisted-installer-deepdive/credentials/
```

### Step 38. DNS for the two hosts and the laptop

| Machine | File | What it does |
| --- | --- | --- |
| Hub host | [`lab/two-hosts/dnsmasq-hub-host.conf`](lab/two-hosts/dnsmasq-hub-host.conf) → `/etc/dnsmasq.d/ocp.conf` | Answers for `hub-cluster.lab.test`, asks the spokes host for the rest of `lab.test`, the router for the Internet |
| Spokes host | [`lab/two-hosts/dnsmasq-spokes-host.conf`](lab/two-hosts/dnsmasq-spokes-host.conf) → `/etc/dnsmasq.d/ztp-hub.conf`, and [`lab/dnsmasq-spoke03.conf`](lab/dnsmasq-spoke03.conf) | Asks the hub host for `hub-cluster.lab.test`, answers for the spokes, never forwards other `lab.test` names |
| Laptop | [`lab/two-hosts/dnsmasq-laptop.conf`](lab/two-hosts/dnsmasq-laptop.conf), in the dnsmasq of the laptop | Every name of the lab, consoles included, asked to the hosts |

```bash
dig +short console-openshift-console.apps.hub-cluster.lab.test     # 192.168.8.41, from any of the three
dig +short console-openshift-console.apps.spoke03.lab.test         # 192.168.8.42
```

The consoles need names, not addresses: OAuth redirects the browser to `oauth-openshift.apps.<cluster>`.

### Step 39. Prepare the spokes host

```bash
SUSHY_LISTEN_IP=192.168.8.83 lab/setup-sushy.sh spoke03-node0      # the BMC, now on the LAN
terraform -chdir=lab/terraform/spoke workspace select spoke03
terraform -chdir=lab/terraform/spoke apply -var-file=spoke03.tfvars
```

`siteconfig/spoke03/` describes the LAN: `machineNetwork` `192.168.8.0/24`, the node `192.168.8.42` with the
router as gateway, DNS and NTP on the spokes host, `bmcAddress` on `http://192.168.8.83:8100`.

### Step 40. Prepare the hub, point Argo CD at Git

Steps 2, 6, 7 and 19 of this guide, unchanged, from the spokes host:

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster
scripts/prepare-hub.sh
scripts/create-spoke-secrets.sh spoke03
scripts/bootstrap-gitops.sh main
```

### How it works: what crosses the LAN

| From | To | What |
| --- | --- | --- |
| metal3 (Ironic) on the hub | sushy-tools, `192.168.8.83:8100` | Power and virtual media of the spoke VM |
| sushy-tools on the spokes host | assisted-image-service of the hub (`*.apps.hub-cluster`) | Downloads the discovery ISO it inserts into the VM |
| Discovery agent on the spoke | assisted-service of the hub | Registration, inventory, installation progress |
| Hub (ACM import, Argo CD) | API of the spoke, `192.168.8.42:6443` | Klusterlet installed, workloads applied |
| Klusterlet on the spoke | API of the hub, `192.168.8.41:6443` | Status of the cluster, policies, add-ons |
| Spoke | router, then the tailnet | The external model (part 10) |

Nothing is routed or translated between the two hosts: both labs are the LAN.

### How it works: the ports to open between a hub and a spoke

What a firewall between the hub and the spoke must let through, with real servers. The lab has no firewall
between its hosts; the ports below were read on the hub (`ironic-proxy` and `metal3` listen on the network
of the node).

| Direction | Port | Why |
| --- | --- | --- |
| Hub → BMC of the spoke server | TCP 443 (Redfish over HTTPS; 8100 for sushy-tools in this lab) | The hub drives the BMC: power, virtual media |
| BMC of the spoke server → hub | TCP 443 | The BMC downloads the discovery ISO from the route of the image service |
| Spoke → hub | TCP 443 | Installation: rootfs of the discovery image, registration and progress to assisted-service |
| Spoke → hub | TCP 6385 | Installation: hardware inspection, the agent calls Ironic through `ironic-proxy` |
| Spoke → hub | TCP 6443 | Once installed: the klusterlet stays connected to the API of the hub (policies, status) |
| Hub → spoke | TCP 6443 | Import of the klusterlet, workloads applied by Argo CD |
| Spoke and BMC → hub (optional) | TCP 6180 (HTTP), 6183 (HTTPS) | Only when Ironic serves the boot images itself (httpd of metal3); not used here, the ISO comes from the image service on 443 |

The two lines of the BMC go through the management network of the servers (iDRAC, iLO), the connection most
often forgotten. DNS (53), NTP (123/UDP) and the registries are reached on their own servers, not on the hub.

### Step 41. Watch spoke03 and its workloads

```bash
scripts/status.sh spoke03
```

The reference run, from the commit of Step 40 (`bootstrap-gitops.sh`, 12:37):

| Time | Layer | State |
| --- | --- | --- |
| 12:37 | Argo CD | `clusters` and `policies` Synced, ClusterInstance rendered |
| 12:48 | metal3 | BareMetalHost `inspecting`: Ironic of the hub drives sushy-tools of the spokes host |
| 12:56 | Assisted Installer | Agent registered from the LAN, `192.168.8.42` |
| 12:59 | Assisted Installer | Installation started |
| 13:19 | Assisted Installer | Installed (42 min after the commit) |
| 13:21 | ACM | ManagedCluster joined and available, TALM starts the ClusterGroupUpgrade |
| 13:36 | TALM | 11 policies compliant, `ztp-done`: OpenShift AI 3.6, S3, VLAN 21 `10.21.0.42` on bond2 |
| 13:22 → | Argo CD | Applications `rhoai-demo-spoke03` and `rag-demo-spoke03`, synced once OpenShift AI is there |

From the laptop, with the DNS of Step 38:

| Console | URL |
| --- | --- |
| OpenShift, hub | `https://console-openshift-console.apps.hub-cluster.lab.test` (ACM: menu **All Clusters**) |
| Argo CD | `https://openshift-gitops-server-openshift-gitops.apps.hub-cluster.lab.test` |
| OpenShift, spoke03 | `https://console-openshift-console.apps.spoke03.lab.test` |
| OpenShift AI, spoke03 | `https://rh-ai.apps.spoke03.lab.test` |

The `kubeadmin` passwords are in `credentials/pwd-hub-cluster` and `credentials/pwd-spoke03` of the deepdive
repository, on the spokes host. Every console of the lab, with screenshots: [docs/15-web-consoles.md](../docs/15-web-consoles.md). The workloads need the key of the external model (Step 22), once per
namespace: `scripts/llm-key-secret.sh spoke03 rhoai-demo` and `scripts/llm-key-secret.sh spoke03 rag-demo`.

---

## 17. A disconnected lab

The hub and spoke03 of part 16, with no Internet: images from a mirror registry, discovery ISOs from a web server
of the lab, Git from a Gitea mirror. The services of the lab, the mirror, the boundary that keeps the VMs on the LAN
and the hub installed from the mirror are in [docs/14-disconnected.md](../docs/14-disconnected.md) of the
repository (steps 1 to 4 there). This part is what changes for ZTP.

```mermaid
graph LR
  subgraph LAB [Services of the lab, hub host]
    Q[(Quay<br/>registry.lab.test:8443)]
    NG[nginx<br/>images.lab.test]
    GT[Gitea<br/>git.lab.test:3000]
  end
  subgraph HUB [Hub cluster]
    ARGO[Argo CD] -- siteconfig-disconnected --> SC[SiteConfig]
    ARGO -- policies-disconnected --> POL[policies + catalog in wave 1]
    CM[ConfigMap mirror-registry-config<br/>registries.conf + CA] --> ASC[AgentServiceConfig<br/>mirrorRegistryRef]
    SC --> ASC
  end
  GT --> ARGO
  NG -- RHCOS ISO --> ASC
  ASC -- discovery ISO:<br/>registries.conf, CA, policy.json --> SP[spoke03]
  ASC -- install-config:<br/>imageDigestSources, CA --> SP
  Q -- every image --> SP
  POL -- CatalogSource redhat-operators --> SP

  classDef service fill:#fde2c4,stroke:#d9822b,color:#4a2a00
  classDef hub fill:#cfe2ff,stroke:#2b6cb0,color:#0b2545
  classDef spoke fill:#d1e7dd,stroke:#2f855a,color:#0b3d20
  classDef cfg fill:#fff3bf,stroke:#b7950b,color:#4a3b00
  class Q,NG,GT service
  class ARGO,SC,POL,ASC hub
  class CM cfg
  class SP spoke
```

| Connected (parts 3 to 16) | Disconnected (this part) |
| --- | --- |
| `hub/agentserviceconfig.yaml` as is | ISOs from `IMAGES_URL`, `mirrorRegistryRef` with the mirrors of the hub **and** the spokes |
| `siteconfig/` | `siteconfig-disconnected/`: the clusters of `siteconfig/` with ClusterImageSets on the mirror, day-1 manifests, the signature policy of the discovery ISO |
| `policies/` | `policies-disconnected/`: the policies of `policies/` plus the mirrored catalog in wave 1 |
| Argo CD follows GitHub | Argo CD follows Gitea |
| pull secret of Red Hat | the same plus the mirror registry (`/opt/airgap/auth.json`) |
| workloads (label `ztp-workloads`) | not yet: they still download models and Python packages |

### Step 42. Prepare the hub from the mirror

With the hub of docs/14 (step 4) and `config/local.env` of the hub host listing the image sets of the hub and of
the spokes:

```bash
# config/local.env: ZTP_MIRROR_RESOURCES_DIRS=/opt/airgap/cluster-resources/hub:/opt/airgap/cluster-resources/spoke
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster
scripts/prepare-hub.sh
```

Expected, besides the lines of Step 2:

```
   disconnected: ISOs from http://images.lab.test, mirrors of 20 sources handed to the spokes
   plugin image registry.redhat.io/rhacm2/multicluster-operators-subscription-rhel9@sha256:... (advanced-cluster-management.v5.0.1)
Hub ready for GitOps ZTP.
```

`prepare-hub.sh` reads `config/lab.env` of the repository: with `MIRROR_REGISTRY` set, it creates the ConfigMap
`mirror-registry-config` in `multicluster-engine` (label `app=assisted-service`, keys `registries.conf` and
`ca-bundle.crt`), points the AgentServiceConfig at it and takes the ISOs from `IMAGES_URL`. The Assisted Installer
of the hub then puts those mirrors and the CA in the discovery ISO and the install-config of every spoke. The
spokes are 4.22 clusters: their release images are in `ocp-v4.0-art-dev`, which only the spoke image set mirrors,
hence both folders.

The PolicyGenerator plugin image is now taken by digest from the CSV of ACM: a digest is redirected to the mirror
(ImageDigestMirrorSet), the tag `:v5.0` of Step 2 is not.

### Step 43. Secrets of the spoke

The pull secret of the spoke must also open the mirror registry:

```bash
PULL_SECRET_FILE=/opt/airgap/auth.json scripts/create-spoke-secrets.sh spoke03
```

### Step 44. Point Argo CD at Gitea

```bash
GIT_REPO=http://git.lab.test:3000/lab/assisted-installer-deepdive.git \
SITECONFIG_PATH=ztp/siteconfig-disconnected POLICIES_PATH=ztp/policies-disconnected \
  scripts/bootstrap-gitops.sh main
```

Expected: `clusters ztp/siteconfig-disconnected` and `policies ztp/policies-disconnected`, then `Synced`. Gitea
copies GitHub every 10 minutes; after a push, ask it now:

```bash
curl -u gitadmin:$(cat /opt/airgap/gitea-admin-password) -X POST \
  http://git.lab.test:3000/api/v1/repos/lab/assisted-installer-deepdive/mirror-sync
```

### Step 45. Watch the installation

As in Step 8. In order: BareMetalHost `inspecting` (Ironic ramdisk; it already carries the network of the node,
so the console shows the name and addresses of spoke03), `provisioning`, Agent `known`, installation, import,
then the ztp-install ClusterGroupUpgrade, wave by wave.

```bash
oc -n spoke03 get bmh,agent,agentclusterinstall
oc get managedcluster spoke03
oc -n ztp-install get cgu spoke03
oc -n spoke03 get policy
```

On the spoke, the pods keep the original names of their images (`quay.io/...`, `registry.redhat.io/...`): the
ImageDigestMirrorSets send each pull to the mirror. With the boundary, an image that is not in the mirror cannot
come from anywhere else: the check is that no pod waits for an image, and that the drop counter of the boundary
grows (the cluster tries the Internet, telemetry for instance, and is stopped):

```bash
oc get pods -A | grep -E 'ImagePull|ErrImage'                 # nothing
oc get idms -o jsonpath='{range .items[*].spec.imageDigestMirrors[*]}{.source}{"\n"}{end}'
nft list table bridge airgap | grep counter                    # on the spokes host
```

Measured on 2026-12-11: Argo CD sync 03:35, BareMetalHost `provisioning` 03:45, Agent `known` 04:08 (after the
signature fix below), installation 04:12 to 04:47, ClusterGroupUpgrade 04:47 to 05:04 (12 policies, ten minutes of it
waiting for the Service Mesh images, troubleshooting below). Without both problems: about 1 h 10 from the sync.

### Step 46. Start again from nothing

[scripts/wipe-lab.sh](scripts/wipe-lab.sh) removes the spoke VMs of the spokes host and the hub on the hub host,
and keeps the Assisted Installer, the mirror registry, Gitea, the image server, the network, DNS and sushy-tools:

```bash
scripts/wipe-lab.sh --dry-run
scripts/wipe-lab.sh            # asks first; -y to skip the question
```

A stopped Assisted Installer is started to remove the hub from it: a cluster left there makes the next `preflight.sh sno-hub`
fail with `a cluster named hub-cluster already exists` (2026-12-27).

Then docs/14 step 4 (the hub), Step 42 to 44 here, and the spoke VM again (part 9, Step 16 and Step 17).

### How it works: the folders of the disconnected lab

`siteconfig-disconnected/kustomization.yaml` takes `../siteconfig/spoke03` and patches its ClusterInstance:

| Change | Why |
| --- | --- |
| `clusterImageSetNameRef: img4.22.22-x86-64-mirror` | The Assisted Installer of the hub reads the release image by tag: a tag is not redirected by the digest mirrors, so the ClusterImageSet names the mirror itself |
| `extraManifestsRefs`: OperatorHub without default sources, CatalogSource `redhat-operators` on the mirrored 4.22 catalog, tag mirrors | The spoke uses the mirrored catalog from its first minute |
| `ignitionConfigOverride`: `/etc/containers/policy.json` of the discovery ISO | RHCOS requires a Red Hat GPG signature for `registry.redhat.io` images and fetches it from `registry.redhat.io`, out of reach: the agent image of MCE is refused and the host never registers. The installed nodes accept the images of the mirror (OpenShift default policy); the discovery ISO now does the same |
| `ztp-workloads` label removed | The workloads come back when they stop downloading from the Internet |

`policies-disconnected/` adds the policy `sno-rhoai-mirror-catalog` in wave 1: the same CatalogSource, compliant
once the catalog serves (`status.connectionState.lastObservedState: READY`). On a single node the day-1 manifest
can be lost at the end of the bootstrap (the CatalogSource kind does not exist yet, docs/14 step 4): the policy
creates it before the operators of wave 10 subscribe to it.

### Troubleshooting the disconnected spoke

| Symptom | Cause | Fix |
| --- | --- | --- |
| BareMetalHost `provisioning`, no Agent; on the node `journalctl`: `agent-pull-image ... A signature was required, but no signature exists` | `policy.json` of the discovery ISO requires a Red Hat signature, looked up on the Internet | `ignitionConfigOverride` of `siteconfig-disconnected` (above) |
| The spoke console shows its old name and addresses while the BareMetalHost is `inspecting` | Not the old cluster: the Ironic ramdisk with the network of the node | Nothing |
| Argo CD on an old commit | Gitea mirrors every 10 minutes | `mirror-sync` (Step 44) |
| `istiod-openshift-gateway` in `openshift-ingress` in `ImagePullBackOff` (`registry.redhat.io/openshift-service-mesh/istio-pilot-rhel9@sha256:...`), OpenShift AI policies stay NonCompliant | The ingress operator deploys the Gateway API of OpenShift AI 3 with Service Mesh images pinned in its code: in no catalog and not in the release | Mirror them (`additionalImages` of `airgap/imageset-spoke.yaml`, digests from `oc -n openshift-ingress get cm -o yaml`), then delete the istiod pod |
| ClusterInstance `InProgress`, no InfraEnv image | ClusterImageSet on a release not mirrored | A release of the spoke image set (`skopeo list-tags docker://registry.lab.test:8443/mirror/openshift/release-images`) |

---

## 18. The same lab with OKD

The hub and spoke03 of parts 16 and 17 with OKD only, the community distribution of OpenShift on CentOS Stream
CoreOS (SCOS): no Red Hat product, connected first, then disconnected like part 17. OKD on a single node is in
[docs/11-okd-sno.md](../docs/11-okd-sno.md) of the repository; this part adds the hub and GitOps ZTP.

```mermaid
graph LR
  subgraph RH [OpenShift lab]
    A1[ACM 5.0 + MCE] --- A2[TALM] --- A3[OpenShift GitOps]
    A4[LVMS, NMState] --- A5[OpenShift AI 3.6] --- A6[ODF MCG]
  end
  subgraph OKD [OKD lab]
    B1[stolostron 0.8.2<br/>upstream of ACM 2.15 + MCE 2.10] --- B2[TALM upstream<br/>cluster-group-upgrades-operator] --- B3[argocd-operator 0.19]
    B4[LVMS upstream, NMState upstream] --- B5[Open Data Hub 2.35] --- B6[NooBaa 6.0 upstream]
  end
  A1 -.-> B1
  A2 -.-> B2
  A3 -.-> B3
  A4 -.-> B4
  A5 -.-> B5
  A6 -.-> B6

  classDef rh fill:#f8d7da,stroke:#c0392b,color:#4a0f0b
  classDef okd fill:#d1e7dd,stroke:#2f855a,color:#0b3d20
  class A1,A2,A3,A4,A5,A6 rh
  class B1,B2,B3,B4,B5,B6 okd
```

| | OpenShift lab | OKD lab |
| --- | --- | --- |
| Hub | OpenShift 5.0.1, profile `sno-hub` | OKD 5.0.0-okd-scos.10, profile `sno-okd-hub` |
| Spoke | OpenShift 4.22.22 | OKD 4.22.0-okd-scos.10 |
| Operator catalog | `redhat-operators` | `okd-lab-operators`, built from public bundles ([okd/catalog](okd/catalog/okd-lab-operators.yaml)) |
| ACM / MCE | 5.0 | stolostron 0.8.2 (ACM 2.15, MCE 2.10): the only community release; its bundles stop at OpenShift 4.20 |
| Argo CD | OpenShift GitOps | argocd-operator, instance `openshift-gitops` created by `prepare-hub.sh` |
| AI | OpenShift AI 3.6 EA | Open Data Hub 2.35: ODH 3.x needs the Gateway API, whose istiod images are on registry.redhat.io (okd#2332) |
| S3 | ODF MCG | NooBaa 6.0 upstream, standalone database, same StorageClass `openshift-storage.noobaa.io` |
| Folders | `hub/`, `siteconfig/`, `policies/` | `hub-okd/`, `siteconfig-okd/`, `policies-okd/` (and `siteconfig-okd-disconnected/`) |

### Step 47. The OKD hub

On the hub host, as docs/11, with the hub profile:

```bash
scripts/ai-pod.sh restart configmap-okd.yml
scripts/deploy-sno-okd-hub.sh          # 35 min: OKD 5.0, LVM Storage from manifests/okd
```

### Step 48. The catalog of the lab

OKD has no Red Hat catalog, and its community catalogs do not list stolostron or Open Data Hub 2.x for OKD 5.0.
[okd/catalog/okd-lab-operators.yaml](okd/catalog/okd-lab-operators.yaml) is an opm basic template of six public
bundles, pinned by digest; [scripts/build-okd-catalog.sh](scripts/build-okd-catalog.sh) builds it into an image
and pushes it to the registry of the lab (docs/14, step 1):

```bash
OPM=/opt/airgap/tools/opm scripts/build-okd-catalog.sh   # opm from mirror.openshift.com clients
```

Expected: `Packages: argocd-operator cluster-group-upgrades-operator kubernetes-nmstate-operator opendatahub-operator stolostron stolostron-engine`.

### Step 49. Prepare the OKD hub

The same script as Step 2: it recognizes OKD (version `*-okd-*`) and uses `hub-okd/`.

```bash
scripts/prepare-hub.sh
```

Expected, besides the steps of Step 2: `0. Catalog of the OKD lab`, `OK: catalog okd-lab-operators READY` (the hub
trusts the CA of the registry and gets its credentials in the global pull secret), `OK: ACM operator (stolostron)`,
`OK: GitOps operator (argocd-operator)`, `image overrides: assisted-image-service of the Assisted Installer project,
console plugins of the 5.0 line`, and the plugin image `quay.io/stolostron/multicluster-operators-subscription@sha256:...`.
About 5 minutes for the MultiClusterHub.

The web consoles, as on the OpenShift hub:

| Console | Address | Login |
| --- | --- | --- |
| OKD console, Fleet management perspective | `https://console-openshift-console.apps.hub-cluster.lab.test` | `kubeadmin` |
| Argo CD | `https://openshift-gitops-server-openshift-gitops.apps.hub-cluster.lab.test` | LOG IN VIA OPENSHIFT, `kubeadmin` (group `system:cluster-admins` = Argo CD admin) |

What they look like: [docs/15-web-consoles.md](../docs/15-web-consoles.md#the-okd-lab). Neither comes ready-made with the community operators; `prepare-hub.sh` adds what is missing:

- **Fleet management.** The console plugins of stolostron 0.8.2 use PatternFly 5, and the OKD 5.0 console has
  PatternFly 6 only: without the plugins of the 5.0 line (`hub-okd/acm-image-overrides.yaml`,
  `hub-okd/image-overrides.yaml`, permission in `hub-okd/console-rbac.yaml`) the pages show without styles.
- **Argo CD.** argocd-operator turns on no SSO. `hub-okd/argocd.yaml` adds Dex with the OpenShift login, the
  token permission its bundle forgets, and the CA of the ingress for the server (ConfigMap `okd-lab-ingress-ca`).
  Fallback: user `admin`, password in the Secret `openshift-gitops-cluster`.

### Step 50. spoke03 with OKD

The VM, its BMC and DNS as in part 9. Its pull secret only needs the registry of the lab (the catalog image):

```bash
python3 -c 'import json; a=json.load(open("/opt/airgap/auth.json"))["auths"]["registry.lab.test:8443"]; print(json.dumps({"auths":{"fake":{"auth":"aWQ6cGFzcwo="},"registry.lab.test:8443":a}}))' > /opt/airgap/okd-auth.json
PULL_SECRET_FILE=/opt/airgap/okd-auth.json scripts/create-spoke-secrets.sh spoke03
SITECONFIG_PATH=ztp/siteconfig-okd POLICIES_PATH=ztp/policies-okd scripts/bootstrap-gitops.sh main
```

`siteconfig-okd/spoke03` patches the ClusterInstance of `siteconfig/spoke03`: OKD release, labels `ztp-profile=okd-odh`
and `ztp-network=okd-bond2-trunk`, the CA of the registry in the install-config (`installConfigOverrides`: the
templates of stolostron 0.8.2 ignore `caBundleRef`), and the `policy.json` of the SCOS discovery ISO (docs/11).
`policies-okd/` has 10 policies: the catalog in wave 1, LVM Storage from the manifests of docs/11 (10, 20), Open Data
Hub 2.35 (30, 40), NooBaa (50, 60), NMState, bond2 and VLAN 21 (70, 80, 90).

Measured on 2026-12-11: Argo CD sync 15:21, Agent registered 15:26, installed 16:00, ClusterGroupUpgrade 10/10 at 16:05.

### Step 51. S3 with NooBaa

[okd/noobaa/render-noobaa.py](okd/noobaa/render-noobaa.py) renders the `deploy/` manifests of noobaa-operator v6.0.0
into `openshift-storage`, so the ObjectBucketClaim StorageClass keeps its OpenShift name. The NooBaa resource has no
`dbSpec`: NooBaa then runs its standalone database (no CloudNativePG). On a single node: `disableCoreHA`,
`disableLoadBalancerService`, `pv-pool` on `lvms-vg1`. Check from a pod of the spoke:

```bash
oc -n openshift-storage get noobaa noobaa -o jsonpath='{.status.phase}'      # Ready
# an ObjectBucketClaim on openshift-storage.noobaa.io, then put/get with boto3 on https://s3.openshift-storage.svc
```

### Step 52. The disconnected OKD lab

With the services of docs/14 (registry, image server, Gitea, boundary):

```bash
airgap/mirror-okd.sh                     # OKD releases (oc adm release mirror), catalog of the lab and the images of airgap/imageset-okd.yaml
SCOS_ISOS=10.0.20261201-0 airgap/setup-images.sh
```

`config/local.env` of the hub host:

```bash
MIRROR_RESOURCES_DIR=/opt/airgap/cluster-resources/okd
MIRROR_REGISTRY=registry.lab.test:8443/mirror
MIRROR_CA_FILE=/opt/airgap/ca/lab-ca.pem
MIRROR_HOST_IP=192.168.8.80
IMAGES_URL=http://images.lab.test
OKD_PULL_SECRET_FILE=/opt/airgap/okd-auth.json
MIRROR_AUTH_FILE=/opt/airgap/okd-auth.json
ZTP_MIRROR_RESOURCES_DIRS=/opt/airgap/cluster-resources/okd
```

Then the steps above, with the disconnected files:

```bash
scripts/ai-pod.sh restart configmap-okd-disconnected.yml
scripts/deploy-sno-okd-hub.sh            # 45 min
ztp/scripts/prepare-hub.sh               # mirrors of 15 sources handed to the spokes
GIT_REPO=http://git.lab.test:3000/lab/assisted-installer-deepdive.git \
SITECONFIG_PATH=ztp/siteconfig-okd-disconnected POLICIES_PATH=ztp/policies-okd scripts/bootstrap-gitops.sh main
```

Measured on 2026-12-11: hub 45 min, spoke from Argo CD sync to 10/10 compliant in 1 h 45 (with the incidents of the
table below, all fixed in the repository since).

### How it works: what the mirror must hold for OKD

oc-mirror's `type: okd` reads the update graph of `origin-release.ci.openshift.org`, which answered 503:
`airgap/mirror-okd.sh` copies the releases with `oc adm release mirror --keep-manifest-list` and writes their IDMS
next to the resources of oc-mirror (catalog and other images). Operators deploy images that are in no
`relatedImages`: the Argo CD and Redis images of argocd-operator, the components of Open Data Hub, the console plugin
of NMState. The reliable way to find them is to run the lab connected once, list the images of every pod, and check
each one in the registry (a covered prefix is not enough); `airgap/imageset-okd.yaml` lists them.

### Troubleshooting the OKD lab

| Symptom | Cause | Fix |
| --- | --- | --- |
| On the OKD hub, PVCs `Pending` (`binding volumes: context deadline exceeded`), LVM Storage `nodes is forbidden` | The Hive operator of the engine deletes its legacy ClusterRole `manager-role` / ClusterRoleBinding `manager-rolebinding`: the upstream LVMS manifests used the same names | Cluster RBAC of `manifests/okd/lvms-operator.yaml` prefixed `lvms-` |
| `assisted-image-service` in `CrashLoopBackOff`: `Could not open root.squashfs` | The image service of MCE 2.10 expects a squashfs root; SCOS 10 ISOs have an EROFS root | `hub-okd/image-overrides.yaml`: the image service of the Assisted Installer project (applied by `prepare-hub.sh`) |
| `prepare-hub.sh`: `timeout waiting for assisted-service` while it runs | Community MCE deploys in `stolostron-engine`, not `multicluster-engine` | The script reads the namespace of the MultiClusterEngine |
| MultiClusterHub `Installing`, no `stolostron-engine` Subscription; log `found more than one stolostron-engine catalogSource` | Two catalog sources with the same packages (disconnected: `redhat-operators` created at install time) | `MIRROR_CATALOG_NAME=""` in the OKD profiles: no catalog at install time |
| `prepare-hub.sh` runs in OpenShift mode on a disconnected OKD hub | The release image is on the mirror, not `quay.io/okd` | OKD detected from the version (`*-okd-*`) |
| BareMetalHost `inspection error: Validation of image href ... Read timed out (read timeout=5)` | The Assisted Installer reads every ClusterImageSet for each ISO; releases on quay.io time out behind the boundary (15 s per ISO) | `siteconfig-okd-disconnected` takes only the spoke and the ClusterImageSets on the mirror; then `oc annotate bmh <bmh> inspect.metal3.io=` |
| Spoke installation stuck at 29%, `node-image-pull.service`: `reading manifest sha256:... manifest unknown` | The node image of OKD 4.22 is referenced by a manifest list digest; `oc adm release mirror` without `--keep-manifest-list` copies only the amd64 image | `--keep-manifest-list=true` (`airgap/mirror-okd.sh`) |
| Pods of `opendatahub` in `ImagePullBackOff` on a disconnected spoke | Component images deployed by the operator, not in its bundle | Add them to `airgap/imageset-okd.yaml` (list from a connected run), mirror, apply the new IDMS/ITMS to the running spoke |
| `odh-dashboard` 2/3, `oauth-proxy` image `quay.io/okd/scos-content@sha256:042eab...` cannot be pulled | The subscription pinned the oauth-proxy of another OKD release | The oauth-proxy of the release of the cluster (`oc adm release info --image-for=oauth-proxy`) |
| ClusterVersion `image-registry is degraded`, the installation stays at 87% | The daily `image-pruner` job ran at 00:00 UTC during the installation and failed | Delete the failed `image-pruner-*` job (as `scripts/day2.sh` of the repository) |
| Fleet management pages of the console without styles (raw buttons, toolbar spread down the page) | The plugins of stolostron 0.8.2 (ACM 2.15, MCE 2.10) use PatternFly 5; the OKD 5.0 console provides PatternFly 6 only | `hub-okd/acm-image-overrides.yaml` and `hub-okd/image-overrides.yaml`: the plugins of the 5.0 line (`quay.io/stolostron/console`, `console-mce`), applied by `prepare-hub.sh` |
| The 5.0 plugins in `CrashLoopBackOff`, log `TLS profile watch: Forbidden` | They read `apiservers.config.openshift.io` before listening; the RBAC of 0.8.2 does not allow it | `hub-okd/console-rbac.yaml` (read only, on that resource) |
| Argo CD shows only Username / Password | argocd-operator configures no SSO (OpenShift GitOps turns Dex on by default) | `sso.provider: dex`, `openShiftOAuth: true` in `hub-okd/argocd.yaml`; Dex image in `airgap/imageset-okd.yaml`. Meanwhile: user `admin`, Secret `openshift-gitops-cluster` |
| LOG IN VIA OPENSHIFT ends in `has_sso_error`; Dex: `unauthorized_client`; operator: `failed to create token for dex service account` | The argocd-operator 0.19 bundle does not grant `serviceaccounts/token`: no `oidc.dex.clientSecret` in `argocd-secret` | Role `okd-lab-argocd-operator-dex-token` (`hub-okd/argocd.yaml`) |
| Login done, then `invalid session: failed to verify the token`; server: `x509: certificate signed by unknown authority` | The Argo CD server checks the tokens against Dex at its route and does not trust the CA of the ingress | ConfigMap `okd-lab-ingress-ca` (copy of `default-ingress-cert`, `prepare-hub.sh`) mounted in `/etc/ssl/certs` of the server |
| oc-mirror: `unauthorized` on `quay.io/stolostron/flightctl-*` | Related images of stolostron 0.8.2 that quay.io no longer serves | `blockedImages` of `airgap/imageset-okd.yaml` (components unused by the lab) |
| Argo CD `policies`: `file ... is not in or below ...` | kustomize loads no file outside the folder (a folder is allowed) | `policies-okd/namespaces.yaml`, own copy |

---

## 19. A hyperconverged cluster

A cluster of three nodes that are at the same time control plane, workers, storage and hosts of virtual machines:
OpenShift Data Foundation (Ceph) on a local disk of each node, OpenShift Virtualization on top, and the virtual
machines on the VLANs of the Open vSwitch trunk of the host. Installed by the hub like the spokes, from Git:
ClusterInstance with three nodes, policies for storage, virtualization and the network, a workload for the first VM.

```mermaid
graph TB
  subgraph HUBHOST [hub host 192.168.8.80]
    HUB[hub-cluster<br/>ACM, SiteConfig, TALM, Argo CD]
  end
  subgraph SPOKEHOST [spokes host 192.168.8.83]
    BMC[sushy-tools<br/>3 Redfish BMCs]
    OVS[Open vSwitch ovsbr0<br/>VLANs 20-25, vlan22 = 10.22.0.1]
    subgraph HCI [hci01: three VMs of 12 vCPU / 40 GiB]
      N0[hci01-node0<br/>192.168.8.31]
      N1[hci01-node1<br/>192.168.8.32]
      N2[hci01-node2<br/>192.168.8.33]
      CEPH[(Ceph: one OSD per node<br/>on vdb, 3 replicas)]
      VM[VM fedora-vlan22<br/>disk on Ceph RBD<br/>NIC on VLAN 22: 10.22.0.50]
    end
  end
  HUB -- Redfish --> BMC
  HUB -- policies, workloads --> HCI
  N0 & N1 & N2 --- CEPH
  VM -- ens4: br-trunk, localnet trunk, VLAN 22 --> OVS

  classDef hub fill:#dbeafe,stroke:#1d4ed8,color:#0b2559
  classDef node fill:#fef3c7,stroke:#b45309,color:#4a2a04
  classDef data fill:#dcfce7,stroke:#15803d,color:#0b3d1c
  classDef net fill:#f3e8ff,stroke:#7e22ce,color:#3b0764
  class HUB hub
  class N0,N1,N2 node
  class CEPH,VM data
  class OVS,BMC net
```

| | spoke03 (parts 9-11) | hci01 |
| --- | --- | --- |
| Nodes | 1 (SNO) | 3, `clusterType: HighlyAvailable`, all control plane and workers |
| API and apps | the node | virtual IPs: API `192.168.8.30`, Ingress `192.168.8.34` |
| NICs per node | 4: LAN, bond2 of two trunk legs, `rhoso-ctlplane` | 3: `ens3` LAN, `ens4` trunk, `ens5` `rhoso-ctlplane` |
| Storage | LVM Storage on `vdb` | ODF Ceph: Local Storage turns `vdb` into PVs, one OSD per node, 3 replicas |
| Profile | `ztp-profile=sno-rhoai`, `ztp-network=bond2-trunk` | `ztp-profile=hci`, `ztp-network=hci-trunk`, `ztp-workloads=vm-demo` |
| Workload | OpenShift AI projects, RAG | a Fedora VM, disk on Ceph, a NIC on VLAN 22 |

### Step 53. Make room: remove spoke03

Three nodes of 40 GiB take the memory of the spokes host. Same as Step 15: comment the line out in
`siteconfig/kustomization.yaml`, Argo CD deletes the cluster from the hub, then the VM goes:

```bash
terraform -chdir=lab/terraform/spoke workspace select spoke03
terraform -chdir=lab/terraform/spoke destroy -var-file=spoke03.tfvars
rm /etc/dnsmasq.d/ztp-spoke03.conf
```

### Step 54. The VMs, their BMCs, the DNS, KSM

One terraform workspace per node, with the three files `lab/terraform/spoke/hci01-node{0,1,2}.tfvars`:

```bash
for n in 0 1 2; do
  terraform -chdir=lab/terraform/spoke workspace select -or-create hci01-node$n
  terraform -chdir=lab/terraform/spoke apply -var-file=hci01-node$n.tfvars
done
SUSHY_LISTEN_IP=192.168.8.83 lab/setup-sushy.sh hci01-node0 hci01-node1 hci01-node2   # the three in one call
cp lab/dnsmasq-hci01.conf /etc/dnsmasq.d/ztp-hci01.conf && systemctl restart dnsmasq
cp lab/ksm-lab.conf /etc/tmpfiles.d/ksm-lab.conf && systemd-tmpfiles --create /etc/tmpfiles.d/ksm-lab.conf
```

`lab/setup-sushy.sh` writes the list of the VMs it serves: give it all of them at once, a second call replaces the
list (Troubleshooting below). Expected: `virsh domiflist hci01-node0` lists `lab-net`, `osp-trunk-network` (port
group `vlan-all`) and `rhoso-ctlplane`, in that order; `dig +short api.hci01.lab.test` answers `192.168.8.30`.

### Step 55. The ClusterInstance of three nodes

[siteconfig/hci01/clusterinstance.yaml](siteconfig/hci01/clusterinstance.yaml) differs from a SNO in three places:

```yaml
  clusterType: HighlyAvailable               # three control plane nodes
  apiVIPs: [192.168.8.30]                    # keepalived holds them on one node, moves them if it fails
  ingressVIPs: [192.168.8.34]
  nodes:                                     # three entries, each with its BMC, boot MAC and root disk
```

[siteconfig/hci01/network.yaml](siteconfig/hci01/network.yaml) has one patch per node (`/spec/nodes/0`, `1`, `2`):
`ens3` with its LAN address and the default route, `ens5` on `192.168.122.0/24`, `ens4` up without address. Then
the secrets and the line in `siteconfig/kustomization.yaml`:

```bash
scripts/create-spoke-secrets.sh hci01        # one BMC secret for the three nodes: same sushy-tools
git commit -am "hci01" && git push
```

Measured on 2026-12-14: ClusterInstance applied 01:31, three nodes inspected 01:44, installation 01:46 to 02:10,
imported 02:11.

### Step 56. The policies: storage, virtualization, trunk

[policies/hci.yaml](policies/hci.yaml), label `ztp-profile=hci`:

| Wave | Policy | What it does |
| --- | --- | --- |
| 10 | `hci-storage-operators` | Local Storage and ODF operators |
| 20 | `hci-local-disks` | label the storage nodes; `LocalVolume`: `/dev/vdb` of each node becomes a Block PV of StorageClass `localblock` |
| 30 | `hci-ceph` | `StorageCluster` profile `lean`, one OSD per node on `localblock`, 3 replicas; the Data Foundation page of the console (plugin `odf-console`) |
| 40 | `hci-virtualization-operator` | OpenShift Virtualization operator |
| 50 | `hci-virtualization` | `HyperConverged`: KubeVirt, the Containerized Data Importer, live migration |
| 60 | `hci-default-storage` | default StorageClasses: `ocs-storagecluster-ceph-rbd`, and `...-ceph-rbd-virtualization` for the VM disks |

[policies/hci-trunk.yaml](policies/hci-trunk.yaml), label `ztp-network=hci-trunk`: NMState (70, 80), then (90) the
`NodeNetworkConfigurationPolicy` `br-trunk`: an Open vSwitch bridge on `ens4` of every node, declared to OVN-Kubernetes
as the physical network `trunk`.

Measured: ClusterGroupUpgrade 9/9 compliant 14 minutes after the import (Ceph `HEALTH_OK` after 8 minutes).

### Step 57. A virtual machine on VLAN 22

[workloads/vm-demo](workloads/vm-demo), deployed by the ApplicationSet `vm-demo` on the clusters labelled
`ztp-workloads=vm-demo` (`deployment/workloads-appset.yaml`; run `scripts/bootstrap-gitops.sh` once to create it):

- `vlan22.yaml`: a `NetworkAttachmentDefinition` of topology `localnet`, `physicalNetworkName: trunk`, `vlanID: 22`.
  OVN tags the frames of the VM with VLAN 22 and sends them out of `br-trunk`, so through `ens4` to the trunk;
- `fedora.yaml`: a `VirtualMachine` whose disk is a DataVolume imported from `quay.io/containerdisks/fedora:45`
  onto Ceph, with two NICs: the pod network and VLAN 22, address `10.22.0.50/24` set by cloud-init.

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hci01     # scripts/spoke-credentials.sh hci01
oc -n vm-demo get vm,vmi,dv
ping -I vlan22 10.22.0.50          # from the spokes host: its Open vSwitch port vlan22 is 10.22.0.1
```

### Step 58. Live migration

The disk is Ceph RBD in Block mode with access mode RWX: the VM can move to another node while it runs.

```bash
cat <<'YAML' | oc apply -f -
apiVersion: kubevirt.io/v1
kind: VirtualMachineInstanceMigration
metadata:
  name: fedora-vlan22-migration
  namespace: vm-demo
spec:
  vmiName: fedora-vlan22
YAML
oc -n vm-demo get vmim,vmi
```

Measured: `hci01-node1` to `hci01-node2` in about 30 seconds, `Succeeded`. VLAN 22 lost about 30 seconds of pings
during the move: the Open vSwitch of the host keeps sending the frames of the VM to the trunk port of the old node
until the VM sends a frame from the new one (here, when its ARP entry for 10.22.0.1 expired). The pod network is
not affected the same way: OVN-Kubernetes moves the port itself.

### How it works: memory and KSM

`docs/08-compact-odf-ai.md` measured the minimum of ODF on a cluster without workers: 12 vCPU and 40 GiB per node.
Three of them take 120 GiB of a 128 GiB host. On 2026-12-14 the guests used their memory for real (Ceph, OpenShift
Virtualization, caches): during the live migration the OOM killer of the host stopped one of the VMs. Ceph kept its
quorum (two mons of three) and went back to `HEALTH_OK` 30 seconds after the node came back.

Kernel Samepage Merging fixes it: the three nodes run the same RHCOS and the same images, the kernel keeps one copy of
identical pages. `lab/ksm-lab.conf` turns it on at boot. Measured: 17 GiB saved on two nodes after two scans
(~8.5 GiB per node), the host went from 37 to 55 GiB available.

```bash
grep . /sys/kernel/mm/ksm/{run,pages_sharing,full_scans}     # pages_sharing x 4 KiB = memory saved
```

### Troubleshooting the hyperconverged cluster

| Symptom | Cause | Fix |
| --- | --- | --- |
| BareMetalHost `registration error`: `Failed to get power state ... returned code 500 ... 'function' object has no attribute 'NotFound'` | `lab/setup-sushy.sh` was called once per VM: each call replaces the list of VMs that sushy-tools serves, and sushy-tools fails on an unknown name instead of answering 404 | `lab/setup-sushy.sh hci01-node0 hci01-node1 hci01-node2`, all in one call |
| A node `NotReady`, its VM `shut off`; Ceph `HEALTH_WARN`, 1 mon and 1 OSD down; host journal `Out of memory: Killed process ... (qemu-system-x86)` | 3 x 40 GiB of VMs and the host do not fit in 128 GiB | KSM (`lab/ksm-lab.conf`), then `virsh start` of the VM: the node and Ceph come back by themselves |
| Application `vm-demo-hci01` `OutOfSync` / `Missing`: `could not find kubevirt.io/VirtualMachine` | Argo CD synced the workload at the import, before the policies installed OpenShift Virtualization | Nothing: it retries; or a hard refresh of the Application once `hci-virtualization` is compliant |
| No Data Foundation page in the console | ODF installs its console plugin `odf-console` but does not enable it (the Assisted Installer does, a Subscription does not) | `policies/source-crs/odf/console-plugin.yaml`, in `hci-ceph`; on a cluster already installed, a ClusterGroupUpgrade of `hci-ceph` (part 13) |
| After a restart of the hub: `monitoring` degraded, `oc logs` fails with `remote error: tls: internal error`, a namespace stays `Terminating` (`metrics.k8s.io ... stale GroupVersion`) | The kubelet asked for a new serving certificate and its CSR waits for approval: metrics-server cannot reach the kubelet, the namespace controller needs `metrics.k8s.io` | `oc get csr` then `oc adm certificate approve` of the `kubernetes.io/kubelet-serving` ones |
| VLAN 22 lost for ~30 s during a live migration | MAC learning of the Open vSwitch of the host (Step 58) | Expected in this lab; the VM can send a gratuitous ARP after the move to shorten it |

---

## 20. Change the role of a cluster: from virtual machines to OpenShift AI

A cluster installed by ZTP is not frozen: its role is its labels, its labels are in Git. This part takes hci01 of part
19 (Ceph and OpenShift Virtualization) and makes it a cluster for OpenShift AI, without reinstalling it: Ceph stays,
OpenShift Virtualization and its virtual machine go, OpenShift AI comes. Everything through Git and the hub.

```mermaid
graph LR
  subgraph BEFORE [hci01, profile hci]
    A1[Local Storage + ODF Ceph] --- A2[OpenShift Virtualization] --- A3[VM fedora-vlan22]
  end
  subgraph AFTER [hci01, profile hci-ai]
    B1[Local Storage + ODF Ceph] --- B2[registry on CephFS] --- B3[OpenShift AI 3.6]
  end
  A1 -- kept --> B1
  A2 -. deleted, mustnothave .-> X((removed))
  A3 -. deleted, mustnothave .-> X

  classDef keep fill:#dcfce7,stroke:#15803d,color:#0b3d1c
  classDef gone fill:#fee2e2,stroke:#b91c1c,color:#450a0a
  classDef new fill:#dbeafe,stroke:#1d4ed8,color:#0b2559
  class A1,B1 keep
  class A2,A3,X gone
  class B2,B3 new
```

### Step 59. A profile that also removes

[policies/hci-ai.yaml](policies/hci-ai.yaml), label `ztp-profile=hci-ai`. Its waves 10 to 30 are the storage of
profile `hci` (the same files): on hci01 they are compliant from the start. Its first waves do the opposite of the
usual: `complianceType: mustnothave` makes a policy **delete** the objects it lists when TALM enforces it.

| Wave | Policy | Effect on hci01 |
| --- | --- | --- |
| 4 | `hci-ai-no-vm-demo` | mustnothave Namespace `vm-demo`: the VM, its disk and its network go with it |
| 5 | `hci-ai-no-virtualization` | mustnothave `HyperConverged`: its operator removes KubeVirt, CDI, the network add-ons |
| 6 | `hci-ai-no-virtualization-operator` | mustnothave its Subscription and the namespace `openshift-cnv` |
| 10-30 | `hci-ai-storage-operators`, `-local-disks`, `-ceph` | unchanged storage: already compliant |
| 40 | `hci-ai-default-storage` | default StorageClass `ocs-storagecluster-ceph-rbd` |
| 45 | `hci-ai-registry` | internal registry on CephFS, two replicas (RWX) |
| 50, 60, 66 | `hci-ai-rhoai-*`, `hci-ai-genai-studio` | OpenShift AI 3.6: the files of profile `sno-rhoai` |

Why not just take the virtualization policies out of Git? Because a policy that disappears deletes nothing: the
policies of this lab are `inform`, the objects they created stay on the cluster. Removing something from a cluster
is a policy of its own.

### Step 60. Change the labels in Git

In [siteconfig/hci01/clusterinstance.yaml](siteconfig/hci01/clusterinstance.yaml):

```yaml
  extraLabels:
    ManagedCluster:
      ztp-profile: hci-ai          # was hci
      ztp-network: hci-trunk       # unchanged
                                   # ztp-workloads: vm-demo removed
```

After the push, within a minute: SiteConfig updates the labels of the ManagedCluster, the Placement of `hci` no longer
selects hci01 (its policies leave the cluster, their objects stay), the Placement of `hci-ai` selects it (10 policies,
7 of them NonCompliant), the Placement `vm-demo` empties.

### Step 61. Apply it: a ClusterGroupUpgrade

TALM enforces the policies of a cluster once, at its installation (the CGU `ztp-install` of Step 7). Afterwards, a
change is applied by a ClusterGroupUpgrade, as in part 13; TALM goes through the policies wave by wave:

```yaml
apiVersion: ran.openshift.io/v1alpha1
kind: ClusterGroupUpgrade
metadata:
  name: hci01-ai
  namespace: ztp-install
spec:
  clusters: [hci01]
  managedPolicies: [hci-ai-no-vm-demo, hci-ai-no-virtualization, hci-ai-no-virtualization-operator,
                    hci-ai-storage-operators, hci-ai-local-disks, hci-ai-ceph, hci-ai-default-storage,
                    hci-ai-registry, hci-ai-rhoai-operator, hci-ai-rhoai-config, hci-ai-genai-studio]
  enable: true
  remediationStrategy:
    maxConcurrency: 1
    timeout: 120
```

Measured on 2026-12-14: started 05:52; VM and HyperConverged gone 05:53, OpenShift Virtualization uninstalled 05:54,
registry and operator of OpenShift AI 05:55, `Completed` 05:58: six minutes.

### Step 62. Check

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hci01
oc get datasciencecluster                      # Ready, OpenShift AI Self-Managed 3.6.0-ea.2
oc get ns openshift-cnv vm-demo                # NotFound: both gone
oc get crd | grep -c kubevirt                  # 8: the CRDs of OpenShift Virtualization stay, as documented by Red Hat
oc -n openshift-image-registry get deploy image-registry   # 2/2 on CephFS
scripts/rhoai-project.sh hci01 demo-ai         # project, S3 connection on NooBaa, workbench, pipeline server
```

The dashboard: `https://rh-ai.apps.hci01.lab.test` (docs/15). Memory after the change: 60 to 86 % of each node
requested, against 89 to 93 % with OpenShift Virtualization.

### How it works: CPU requests

Memory was the limit of part 19; with OpenShift AI it was the CPU. The scheduler places a pod only where the CPU its
containers request is still free, and requests are reservations, not use. On three nodes of 12 vCPU (11.5
allocatable): ODF requests 18 cores in its `lean` profile, OpenShift AI, the API servers, etcd and the ingress the
rest: 96 to 99 % of each node requested, and the first workbench (1 core) stayed `Pending`, `Insufficient cpu`.
The nodes went to 16 vCPU (`lab/terraform/spoke/hci01-node*.tfvars`, an in-place change of the VM, active at its
next boot), one node at a time. That makes 48 vCPU on the 32 threads of the host: a lab can do it because the nodes
are mostly idle. The order matters: the VMs are declared `running = false` (the hub powers them through their BMC),
so `terraform apply` on a running node **powers it off at once**, like a power failure. On 2026-12-14 Ceph survived
it on each node, but the clean order is:

```bash
oc adm cordon hci01-node0
virsh -c qemu:///system shutdown hci01-node0             # clean shutdown of the node, wait for shut off
terraform -chdir=lab/terraform/spoke workspace select hci01-node0
terraform -chdir=lab/terraform/spoke apply -var-file=hci01-node0.tfvars
virsh -c qemu:///system start hci01-node0
oc adm uncordon hci01-node0                               # then wait for Ceph HEALTH_OK before the next node
```

```bash
oc describe node hci01-node0 | grep -A6 'Allocated resources'     # requests of the node against its allocatable
```

### Troubleshooting the change of profile

| Symptom | Cause | Fix |
| --- | --- | --- |
| The VM still runs after `ztp-workloads` was removed; its Application is gone | An ApplicationSet deletes the Application of a cluster that leaves its Placement, but Argo CD deletes what the Application created only if it carries the finalizer `resources-finalizer.argocd.argoproj.io` | The finalizer in the template of the ApplicationSet `vm-demo` (`deployment/workloads-appset.yaml`), and the wave-4 policy that deletes the namespace whatever Argo CD does |
| `HyperConverged` not deleted, its operator refuses | OpenShift Virtualization refuses to go while virtual machines or DataVolumes exist | Delete them first: the wave order 4, 5, 6 |
| Workbench `Pending`: `pod has unbound immediate PersistentVolumeClaims` | `scripts/rhoai-project.sh` named the StorageClass of the SNOs, `lvms-vg1`, absent on hci01 | The script now uses the default StorageClass of the spoke; delete the Pending PVC and run it again |
| Workbench `Pending`: `0/3 nodes are available: 3 Insufficient cpu` | The CPU requested on each node (ODF lean, OpenShift AI, control plane) reached its allocatable CPU | More vCPU per node (How it works: CPU requests); `oc describe node` shows the requests |
| A node `NotReady` right after `terraform apply` of its VM; `virsh shutdown` answers `domain is not running` | `running = false` in the VM definition: terraform powers the domain off to match it | Shut the node down cleanly before `terraform apply`, start it after (How it works: CPU requests) |
| `openshift-apiserver` pod `Pending` for a few minutes after the registry policy | The new registry configuration rolls the API servers out one node at a time | Nothing: it ends by itself |

---

## 21. OpenShift AI workbenches in action

What a data scientist does with OpenShift AI, recorded in the dashboard: three projects, a workbench in each, code
typed and run in it. The spoke is spoke03 again, installed by ZTP with OpenShift AI (profile `sno-rhoai`) and no
workload: the projects are made for the demo.

| Project | Workbench | Image | Connection | What the code does |
| --- | --- | --- | --- | --- |
| `data-exploration` | `penguins` | Jupyter, Data Science | `s3-data-exploration` (S3, NooBaa) | pandas on a public dataset, a plot, the result written to S3 |
| `llm-coding` | `llm-dev` | Code Server, Data Science | `Remote LLM` (type OpenAI-compatible API) | a Python script that asks the LLM of the lab |
| `pipelines-demo` | `pipeline-lab` | Jupyter, Data Science | none (the pipeline server has its own) | a Kubeflow pipeline written in a notebook, run on the pipeline server |

```mermaid
graph LR
  subgraph SPOKE [spoke03: OpenShift AI 3.6]
    WB1[penguins<br/>JupyterLab] -- AWS_* --> S3[(NooBaa S3<br/>bucket per project)]
    WB2[llm-dev<br/>code-server] -- OPENAI_* --> SVC[Service remote-llm<br/>ExternalName]
    WB3[pipeline-lab<br/>JupyterLab] -- kfp, token of its<br/>service account --> DSP[pipeline server]
    DSP --> S3
  end
  SVC --> LLM[vLLM of the lab<br/>outside the cluster]

  classDef wb fill:#dbeafe,stroke:#1d4ed8,color:#0b2559
  classDef svc fill:#dcfce7,stroke:#15803d,color:#0b3d1c
  classDef ext fill:#fef3c7,stroke:#b45309,color:#4a2a04
  class WB1,WB2,WB3 wb
  class S3,SVC,DSP svc
  class LLM ext
```

The recordings are WebM files in [docs/videos](../docs/videos); GitHub does not play them in the page: click an
image to open its video.

### Step 63. spoke03 back, without workloads

In Git: `hci01` commented out in `siteconfig/kustomization.yaml` (its three VMs destroyed afterwards), `spoke03`
uncommented, and its label `ztp-workloads` commented out in its ClusterInstance, so Argo CD deploys none of
`workloads/`. Then the VM, its BMC, DNS and secrets as in Step 39. Measured on 2026-12-14: ClusterInstance applied
07:31, installed 08:28, policies `Completed` 08:38 (OpenShift AI 3.6.0-ea.2).

### Step 64. Prepare the projects

[demos/openshift-ai/prepare.sh](demos/openshift-ai/prepare.sh) makes through the API what holds a secret, so that no
recording shows one: the buckets and their S3 connections (`scripts/rhoai-project.sh` with `WORKBENCH=no`), the
pipeline server of `pipelines-demo`, and the connection to the LLM.

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster
demos/openshift-ai/prepare.sh spoke03
```

The connection to the LLM uses a **connection type** of its own,
[demos/openshift-ai/connection-type.yaml](demos/openshift-ai/connection-type.yaml): a ConfigMap in the namespace
of the dashboard that describes the fields of a connection and the environment variable of each.

```yaml
  fields: |-
    [
      {"type": "short-text", "name": "Base URL", "envVar": "OPENAI_BASE_URL", "required": true, "properties": {}},
      {"type": "short-text", "name": "Model", "envVar": "OPENAI_MODEL", "required": true, "properties": {}},
      {"type": "hidden", "name": "API key", "envVar": "OPENAI_API_KEY", "required": true, "properties": {}}
    ]
```

From then on the form "Create connection" of any project offers "OpenAI-compatible API", and `CONNECTION=yes
scripts/llm-key-secret.sh spoke03 llm-coding` creates the connection `remote-llm` from the key file of the host
(the key never goes through Git nor the screen). A workbench that attaches a connection gets its fields as
environment variables: `AWS_*` for S3, `OPENAI_*` here.

### Step 65. Data exploration in JupyterLab

Create the workbench: name, image "Jupyter | Data Science | CPU | Python 3.12", the connection of the project.
Storage: the form adds a 20 GiB volume mounted on `/opt/app-root/src`.

[![Create the workbench penguins](../docs/images/openshift-ai/21-penguins-1-create-workbench.png)](../docs/videos/21-penguins-1-create-workbench.webm)

*37 s, [21-penguins-1-create-workbench.webm](../docs/videos/21-penguins-1-create-workbench.webm)*

Then the code of [demos/openshift-ai/01-data-exploration.py](demos/openshift-ai/01-data-exploration.py), cell by
cell: the dataset, the means per species, a plot, and the summary written to the bucket with boto3. The endpoint, the
bucket and the keys come from the connection: no credential in the notebook.

[![Code in JupyterLab](../docs/images/openshift-ai/21-penguins-2-code.png)](../docs/videos/21-penguins-2-code.webm)

*57 s, [21-penguins-2-code.webm](../docs/videos/21-penguins-2-code.webm)*

### Step 66. Code against the LLM in code-server

Same form, image "Code Server | Data Science | CPU | Python 3.12" and the connection "Remote LLM": its type shows
in the list of the form.

[![Create the workbench llm-dev](../docs/images/openshift-ai/21-llm-1-create-workbench.png)](../docs/videos/21-llm-1-create-workbench.webm)

*38 s, [21-llm-1-create-workbench.webm](../docs/videos/21-llm-1-create-workbench.webm)*

In VS Code, a file `chat.py` ([demos/openshift-ai/02-llm-chat.py](demos/openshift-ai/02-llm-chat.py)): one call
to `/chat/completions` of the OpenAI API of vLLM, with the three variables of the connection. Run in a terminal of
the workbench: the answer of the model.

[![Code in code-server](../docs/images/openshift-ai/21-llm-2-code.png)](../docs/videos/21-llm-2-code.webm)

*82 s, [21-llm-2-code.webm](../docs/videos/21-llm-2-code.webm)*

### Step 67. A pipeline from a notebook

The workbench `pipeline-lab` needs no connection: the pipeline server of the project has its own bucket.

[![Create the workbench pipeline-lab](../docs/images/openshift-ai/21-pipeline-1-create-workbench.png)](../docs/videos/21-pipeline-1-create-workbench.webm)

*32 s, [21-pipeline-1-create-workbench.webm](../docs/videos/21-pipeline-1-create-workbench.webm)*

[demos/openshift-ai/03-pipeline.py](demos/openshift-ai/03-pipeline.py): two components and a pipeline written with
the kfp SDK, compiled, then sent to the pipeline server of the project. The workbench authenticates with the token of
its service account (named after the workbench); `prepare.sh` gave it the role `ds-pipeline-user-access-dspa`, the
role the pipeline server gives its users. The pink `FutureWarning` is harmless.

[![Pipeline from a notebook](../docs/images/openshift-ai/21-pipeline-2-code.png)](../docs/videos/21-pipeline-2-code.webm)

*50 s, [21-pipeline-2-code.webm](../docs/videos/21-pipeline-2-code.webm)*

The run in the dashboard, **Develop & train > Pipelines > Runs**: the graph `squares` then `total`, the inputs of a
step, its logs. Each component starts from `ubi9/python-312` and installs the kfp library first: about two minutes.

[![The run in the dashboard](../docs/images/openshift-ai/21-pipeline-3-run.png)](../docs/videos/21-pipeline-3-run.webm)

*34 s, [21-pipeline-3-run.webm](../docs/videos/21-pipeline-3-run.webm)*

### Step 68. Record it yourself

[demos/openshift-ai/record.js](demos/openshift-ai/record.js) drives a headless Chromium with Playwright and records
each step as a WebM video: it clicks and types like a person, the waits (images pulled, workbench starting) stay
out of the videos.

```bash
cd demos/openshift-ai
export PLAYWRIGHT_CORE=<path of the playwright-core module> CHROME=<chromium or chrome-headless-shell binary> \
       PASSWORD_FILE=/opt/assisted-installer-deepdive/credentials/pwd-spoke03 OUT=../../../docs/videos
node record.js login                       # once: the session of kubeadmin, kept in .session.json (not in Git)
node record.js create-penguins             # then code-penguins, create-llm, code-llm, create-pipeline, code-pipeline, runs-pipelines
for v in ../../../docs/videos/21-*.webm; do   # Playwright writes VP8: VP9 halves the size at the same sharpness
  ffmpeg -i "$v" -c:v libvpx-vp9 -crf 38 -b:v 0 -row-mt 1 -an "/tmp/$(basename "$v")" && mv "/tmp/$(basename "$v")" "$v"
done
```

What the recorder does that a person does not need:

- JupyterLab opens with `?reset`: otherwise it restores the tabs of the last session and the launcher is hidden;
- the notebooks have no indented block: typed line by line, JupyterLab would keep the indentation of a `for` on the
  next lines;
- code-server gets a `settings.json` first (no automatic indentation, no closing brackets, no AI chat panel), for
  the same reason.

### Troubleshooting the workbenches

| Symptom | Cause | Fix |
| --- | --- | --- |
| ClusterInstance `ClusterInstanceValidated=False`: `Secret "pull-secret" not found` | Argo CD created the ClusterInstance before `create-spoke-secrets.sh`; SiteConfig does not look again when the Secret arrives | Any change of the ClusterInstance makes it validate again: `oc annotate clusterinstance <name> lab/revalidate=$(date +%s)` |
| DataScienceCluster `Not Ready` right after the policies, controllers of OpenShift AI in `CrashLoopBackOff` | The last policies restarted the API server of the spoke for 30 s; the controllers lost it | Nothing: they come back within minutes. `rhoai-project.sh` waits for the DataScienceCluster |
| `Connection` not found in the form, "Attach existing connections" lists another name | The form shows the display names of the connections (`Remote LLM`), not their names (`remote-llm`) | Choose by display name (`openshift.io/display-name` of the Secret) |
| The script prints `None` instead of an answer | The model reasons before it answers (field `reasoning` of the reply): with `max_tokens` 300 the reasoning used the budget, `content` stayed empty | `max_tokens` 1000 |
| The workbench cannot reach the pipeline API (`403`) | Its service account is not a user of the pipeline server | A RoleBinding to `ds-pipeline-user-access-dspa` (`prepare.sh`) |
| JupyterLab opens without its launcher | It restores the tabs of the previous session | `/lab?reset`, or File > New |

---

## 22. Workspace as a Service

Part 21 created the workbenches by hand, in the dashboard. A platform team does not: each user gets a work
environment that is ready when they log in, isolated from the others, limited by a quota, and created, stopped or
removed by automation. This part shows that OpenShift AI fits that model, Workspace as a Service (WaaS): the workspace
(project, rights, quota, storage, bucket) is the unit of the service, the workbench is what the user works in. Two
ways to automate it: **Git** (a user is a file, Argo CD of the hub deploys) and **the API** (a portal, a ticketing
workflow or a pipeline calls Kubernetes).

```mermaid
graph LR
  subgraph GIT [Git: ztp/waas]
    U1[users/alice.yaml]
    U2[users/bob.yaml]
    CH[chart: the workspace]
  end
  subgraph HUB [hub]
    AS[ApplicationSet waas<br/>a user file x a cluster]
  end
  API[portal, pipeline...<br/>ztp/waas/waas.sh] -- REST calls --> SP
  U1 & U2 & CH --> AS -- Argo CD --> SP
  subgraph SP [spoke03: OpenShift AI]
    W1[ws-alice<br/>workbench, quota, bucket]
    W2[ws-bob]
    W3[ws-carol]
  end
  A((alice)) -- login lab-users --> W1

  classDef git fill:#f3e8ff,stroke:#7e22ce,color:#3b0764
  classDef hub fill:#dbeafe,stroke:#1d4ed8,color:#0b2559
  classDef ws fill:#dcfce7,stroke:#15803d,color:#0b3d1c
  class U1,U2,CH git
  class AS,API hub
  class W1,W2,W3 ws
```

A workspace, the unit of the service ([waas/chart](waas/chart)), is the same whatever creates it:

| Object | Role |
| --- | --- |
| Namespace `ws-<user>`, label `opendatahub.io/dashboard` | The data science project of the user |
| RoleBinding `workspace-owner`, ClusterRole `admin` | The user manages their project, and nothing else |
| ResourceQuota `workspace`, LimitRange | At most 3 CPU and 6 GiB requested, 60 GiB of storage, 2 workbenches |
| PersistentVolumeClaim `workbench-storage` | The home of the workbench: kept when it stops |
| ObjectBucketClaim `workbench-bucket` | A bucket of NooBaa, its credentials in the workbench (`AWS_*`, `BUCKET_*`) |
| Notebook `workbench` | The workbench, written as the dashboard writes it (image, build, hardware profile) |

### Step 69. Users

A policy, [policies/waas.yaml](policies/waas.yaml) (label `ztp-waas=enabled` on spoke03), adds an HTPasswd
identity provider `lab-users` to the OAuth server of the spoke. The passwords never go to Git, not even hashed:
[scripts/spoke-users.sh](scripts/spoke-users.sh) generates them on the host and creates the Secret of the htpasswd
file on the spoke.

```bash
scripts/spoke-users.sh spoke03 alice bob carol      # passwords in credentials/users-spoke03 (mode 600)
```

spoke03 was installed before the policy: a ClusterGroupUpgrade of `waas-identity-provider` applies it (part 13). A
real platform plugs the identity provider of the company here (OpenID Connect, LDAP); nothing else changes.

### Step 70. The workspaces in Git

One file per user in [waas/users](waas/users), the values of the chart:

```yaml
# waas/users/bob.yaml
user: bob
displayName: Bob - LLM prototypes
workbench:
  imageStream: code-server-notebook
  imageTag: "3.6"
  imageDisplayName: "Code Server | Data Science | CPU | Python 3.12"
  imageCommit: 473b65d
```

The ApplicationSet `waas` ([deployment/waas.yaml](deployment/waas.yaml)) crosses the clusters of the Placement
`waas` with these files: one Application per user and cluster, the chart rendered with the file. Its project
`ztp-waas` allows namespaces `ws-*` and the kinds of a workspace only; its Applications carry the finalizer that
deletes the workspace when the file goes. `scripts/bootstrap-gitops.sh` applies it like the rest of `deployment/`.

| Event (2026-12-14) | Measured |
| --- | --- |
| Onboarding: commit of `users/grace.yaml` pushed | Application created after 124 s, workbench ready 24 s later: **148 s** |
| Offboarding: `users/frank.yaml` removed | Application and namespace `ws-frank` deleted after **122 s** |
| alice and bob, first sync | 26 s after the Applications (images already on the node) |

Most of the 148 s is the ApplicationSet reading Git (every 3 minutes by default). A webhook from the Git server to
Argo CD removes that wait.

The file creates the workspace, not the login: a user added in Git also needs `scripts/spoke-users.sh spoke03
<user>` (Step 69), or they find a workspace they cannot log in to. Adding a user is a pull request like any other
change of this repository: a branch with the file, the platform team merges; nothing is committed on `main`.

### Step 71. The same through the API

[waas/waas.sh](waas/waas.sh) makes the same workspace with REST calls to the API of the spoke, as a portal would.
Server-side apply (`PATCH`, `application/apply-patch+yaml`) creates or updates in one call. With `AS=<user>`, the
calls are made with the token of the user: self-service inside their workspace.

```
$ waas/waas.sh spoke03 create carol "Carol - forecasting"
13:39:04 PATCH /api/v1/namespaces/ws-carol
13:39:04 PATCH /apis/rbac.authorization.k8s.io/v1/namespaces/ws-carol/rolebindings/workspace-owner
13:39:04 PATCH /api/v1/namespaces/ws-carol/resourcequotas/workspace
13:39:04 PATCH /api/v1/namespaces/ws-carol/limitranges/workspace
13:39:04 PATCH /api/v1/namespaces/ws-carol/persistentvolumeclaims/workbench-storage
13:39:04 PATCH /apis/objectbucket.io/v1alpha1/namespaces/ws-carol/objectbucketclaims/workbench-bucket
13:39:04 PATCH /apis/kubeflow.org/v1/namespaces/ws-carol/notebooks/workbench
13:39:04 workspace ws-carol: 7 calls in 0.3 s
13:39:18 workbench ws-carol/workbench ready after 14.4 s

$ AS=carol waas/waas.sh spoke03 workbench carol experiments 1 2Gi      # carol, with her own token
13:39:41 workbench ws-carol/experiments ready after 22.4 s

$ AS=carol waas/waas.sh spoke03 workbench carol bigger 2 4Gi          # a third one
HTTP 403 ... notebooks.kubeflow.org "bigger" is forbidden: exceeded quota: workspace, requested:
count/notebooks.kubeflow.org=1, used: count/notebooks.kubeflow.org=2, limited: count/notebooks.kubeflow.org=2

$ AS=carol waas/waas.sh spoke03 stop alice                            # the workspace of someone else
HTTP 403 ... User "carol" cannot patch resource "notebooks" in API group "kubeflow.org" in the namespace "ws-alice"

$ waas/waas.sh spoke03 status
WORKSPACE      USER         WORKBENCH      STATE      QUOTA (cpu req, memory req, workbenches)
ws-alice       alice        workbench      running    1100m/3 2112Mi/6Gi 1/2
ws-bob         bob          workbench      running    1100m/3 2112Mi/6Gi 1/2
ws-carol       carol        experiments    running    2200m/3 4224Mi/6Gi 2/2
ws-carol       carol        workbench      running    2200m/3 4224Mi/6Gi 2/2
```

| Operation | API call | Measured |
| --- | --- | --- |
| Create a workspace | 7 `PATCH` | calls 0.3 s, workbench answering 14 to 18 s |
| Create a workbench (by the user) | 2 `PATCH` | 22 s |
| Stop a workbench | `PATCH` annotation `kubeflow-resource-stopped` (what the dashboard does) | pod gone after 2.1 s, storage kept |
| Start it | `PATCH` annotation removed | 12.2 s |
| Delete a workspace | `DELETE` of the namespace | 18.2 s |

The figures count from the call to a workbench that answers, with the images already on the node; the first pull of
an image adds a few minutes.

### Step 72. The user's side

alice logs in with the identity provider `lab-users`: the dashboard shows her project only, her workbench is
running, she did not create anything. In it, her bucket and her volume.

[![alice finds her workspace](../docs/images/openshift-ai/22-alice-journey.png)](../docs/videos/22-alice-journey.webm)

*59 s, [22-alice-journey.webm](../docs/videos/22-alice-journey.webm)*

bob, the same with code-server; the workbench runs as the service account of his workspace.

[![bob finds his workspace](../docs/images/openshift-ai/22-bob-journey.png)](../docs/videos/22-bob-journey.webm)

*57 s, [22-bob-journey.webm](../docs/videos/22-bob-journey.webm)*

The videos: `node demos/openshift-ai/record.js journey-alice` (Step 68, with `USERS_FILE=credentials/users-spoke03`).

### How it works: a quota per user is not the capacity of the cluster

Each workspace stays inside its quota, but the cluster has its own limit: when erin and frank joined, the workbenches
of part 21 and of the other users had requested the 28 CPU of spoke03, and frank's stayed `Pending`, `Insufficient
cpu`. A WaaS needs a policy for idle workbenches (stop them: the API call above, or the culler of OpenShift AI that
stops a workbench after a time without activity), and the sum of the quotas compared with the size of the cluster.
Stopping the three workbenches of part 21 freed 6 CPU.

### Troubleshooting Workspace as a Service

| Symptom | Cause | Fix |
| --- | --- | --- |
| Application `ws-<user>` stuck `Progressing`: `waiting for healthy state of /PersistentVolumeClaim/workbench-storage` | The StorageClass binds a volume only when a pod uses it (`WaitForFirstConsumer`); in a wave before the workbench, Argo CD waits for it forever | PVC in the wave of the Notebook (chart) |
| ApplicationSet `waas` generates nothing; log `clusterDecisionResource ... has no status` | It ran before the Placement decided; it looks again every 3 minutes | Wait, or touch the ApplicationSet |
| The dashboard shows the image of the workbench as **Deprecated**, hardware profile "No hardware profile" | The Notebook does not name the build of the image (`last-image-version-git-commit-selection`) nor the hardware profile, as the dashboard does | `imageCommit` (the `opendatahub.io/notebook-build-commit` of the ImageStream tag) and the hardware profile annotations |
| A new workbench `ImagePullBackOff` on `odh-kube-rbac-proxy`: `reading signatures ... access.redhat.com ... DeadlineExceeded` | CRI-O checks the signature of the sidecar for each new pod; the router of the LAN loses some Akamai edges of `access.redhat.com` (part 14) | dnsmasq pins `access.redhat.com` to edges that answer; the real fix is the router |
| A workbench `Pending`: `Insufficient cpu` | The quotas allow it, the cluster has no CPU left | Stop idle workbenches (How it works above) or add capacity |
| An error dialog of JupyterLab at the first start: `more information under ... kale.log` | The Kale extension of the 3.6 Early Access image | Close it; nothing to fix for the workbench |
| `waas.sh workbench` refused by the quota left a PVC | Created before the Notebook | Fixed: the script deletes it when the Notebook is refused |
| Logins fail for about a minute right after `spoke-users.sh`; ClusterOperator `authentication` `Available=False`, `oauth service endpoints are not ready` | A new htpasswd Secret rolls out the OAuth server; on a single node the new pod waits for the old one | Wait: it comes back by itself (~1 min measured) |
| A user of `waas/users/` cannot log in: `Invalid login or password` | The workspace was added in Git, the login never created | `scripts/spoke-users.sh spoke03 <user>` |

## 23. Any model, any source: serving a model of Hugging Face

The catalog of OpenShift AI lists models that Red Hat validated; a platform has to serve the others too: a model of
Hugging Face, of a partner, of the team itself. This part takes one that is not in the catalog,
[HuggingFaceTB/SmolLM2-360M-Instruct](https://huggingface.co/HuggingFaceTB/SmolLM2-360M-Instruct) (Apache 2.0,
362 M parameters, small enough for the CPUs of spoke03), and serves it from the three places a model can come from,
with the same runtime (vLLM on CPU) and the same OpenAI API at the end:

| Source | URI given to KServe | What brings the model into the pod |
| --- | --- | --- |
| Hugging Face | `hf://<org>/<model>:<revision>` | the storage initializer (init container) downloads the repository at each start |
| The bucket of the platform | an S3 connection + a path | the storage initializer downloads the copy at each start |
| An OCI registry | `oci://<registry>/<image>@<digest>` | the image (a "modelcar": the files under `/models`) is pulled by the node and cached like any image |

The same demo exists three ways, for three audiences:

| Version | Who | How | Where |
| --- | --- | --- | --- |
| Pipeline | an MLOps engineer | a pipeline of the pipeline server does the whole chain: checks, copy, image, three deployments, tests, comparison | [demos/model-serving](demos/model-serving), `run.sh` |
| WUI | a data scientist with a browser | the dashboard only: Deploy model, three times, then the Playground | `record-wui.js` (videos) |
| ZTP | the platform team | a model is a file in Git; Argo CD of the hub deploys it on the clusters labelled `ztp-model-serving=enabled` | [model-serving](model-serving), [deployment/model-serving.yaml](deployment/model-serving.yaml) |

```mermaid
graph LR
  HF[(Hugging Face<br/>SmolLM2-360M-Instruct<br/>revision a10cc151)]
  subgraph SPOKE [spoke03: OpenShift AI 3.6, project model-serving]
    CHK[inspect: licence, safetensors,<br/>no remote code, size] --> CP[copy-to-s3<br/>0.73 GB + manifest.json]
    CP --> S3[(bucket, NooBaa)]
    CP --> PKG[package-oci<br/>OpenShift Builds]
    PKG --> REG[(internal registry<br/>modelcar:smollm2-...)]
    D1[deployment hf] --> API[OpenAI API<br/>/v1/chat/completions]
    D2[deployment s3] --> API
    D3[deployment oci] --> API
  end
  HF --> CHK
  HF -- hf:// at each start --> D1
  S3 -- s3 connection --> D2
  REG -- oci:// --> D3

  classDef src fill:#fef3c7,stroke:#b45309,color:#4a2a04
  classDef step fill:#dbeafe,stroke:#1d4ed8,color:#0b2559
  classDef dep fill:#dcfce7,stroke:#15803d,color:#0b3d1c
  class HF,S3,REG src
  class CHK,CP,PKG step
  class D1,D2,D3,API dep
```

### Step 73. The pipeline: from Hugging Face to three endpoints

[demos/model-serving](demos/model-serving) holds the project (`kustomization.yaml`: bucket and S3 connection, the
vLLM CPU runtime, a pipeline server, a hardware profile, the rights of the pipeline, two images built on the spoke) and
the pipeline [serve_any_model.py](demos/model-serving/pipeline/serve_any_model.py). One command runs it all, from the
spokes host:

```bash
demos/model-serving/run.sh spoke03            # --pause: wait for Enter before each step (live demo)
demos/model-serving/run.sh spoke03 model_id=Qwen/Qwen3-0.6B   # any other model: the pipeline takes its id
```

1. the project `model-serving` (`oc kustomize | oc apply`), its connection, its images, its pipeline server;
2. the pipeline `serve-any-model`, uploaded and run on the pipeline server, followed step by step;
3. the three endpoints called from outside the cluster through their Routes (`/v1/models`, a chat completion);
4. where to look in the dashboard.

The pipeline, its graph in the dashboard (Develop & train > Pipelines > Runs):

| Step | What it does |
| --- | --- |
| `inspect-model` | Model card and files through the API of Hugging Face; pins the revision to a commit for every later step; refuses what a platform should not run: a gated or private model, weights only in pickle (it can run code), code to run (`auto_map`, `trust_remote_code`), more than `max_size_gb`. Chooses the task from the architecture (chat or embeddings). Writes a model card (Markdown) |
| `copy-to-s3` | Only the files the runtime needs (8 of 27, 0.73 of 5.02 GB: not the 4.3 GB of ONNX variants), into `models/<name>/<revision>/` of the bucket, with a `manifest.json` (source, revision, SHA-256 of each file). A file already there with the same checksum is not sent again |
| `package-oci` | The same files as an image: a binary build of OpenShift Builds (`FROM ubi9/ubi-micro`, `COPY models/ /models/`), pushed into the internal registry, tagged `modelcar:<name>-<revision>`, served by its digest |
| `deploy-from-hf`, `-s3`, `-oci` | One InferenceService per source, same runtime, same arguments, waits until Ready and measures the time |
| `test-hf`, `-s3`, `-oci` | `/v1/models`, then the same question twice (cold, warm): latency, tokens per second, the answer |
| `compare` | One table of the three (Markdown, in the dashboard) |

Measured on spoke03 (run of 2026-12-22, 5 min from start to the comparison; requests of 0.5 CPU, limits 4 CPU, OpenMP
on 4 cores of their own):

| Source | Time to Ready | Answer (warm) | Tokens/s |
| --- | --- | --- | --- |
| `hf://HuggingFaceTB/SmolLM2-360M-Instruct:a10cc151...` | 115 s | 1.14 s | 34.3 |
| S3 connection, `models/smollm2-360m-instruct/a10cc1512eab` | 105 s | 1.14 s | 34.1 |
| `oci://image-registry.../model-serving/modelcar@sha256:92cfd795...` | 105 s | 1.1 s | 35.5 |

The three answer the same words to the same question (temperature 0): the same revision, the same bytes, whatever
the source. Most of the time to Ready is vLLM itself (about 90 s on CPU: loading, compiling, warming up); the
difference is the download, the whole repository from Hugging Face against the 0.73 GB of the copy. An earlier run
measured 135 / 100 / 100 s.

[![The run of the pipeline in the dashboard](../docs/images/openshift-ai/23-pipeline-run.png)](../docs/videos/23-pipeline-run.webm)

*The run in the dashboard: the graph, the model card, the copy, the image, the comparison,
[23-pipeline-run.webm](../docs/videos/23-pipeline-run.webm)*

From outside the cluster (step 3 of `run.sh`):

```text
--- smollm2-360m-instruct-oci  https://smollm2-360m-instruct-oci-model-serving.apps.spoke03.lab.test
$ curl https://smollm2-360m-instruct-oci-model-serving.apps.spoke03.lab.test/v1/models
[{"id":"smollm2-360m-instruct-oci","max_model_len":4096,"root":"/mnt/models"}]
$ curl .../v1/chat/completions -d '{"model": "smollm2-360m-instruct-oci", "messages": [...]}'
(1.01 s, 39 tokens) Kubernetes is a container orchestration platform that automates the deployment, scaling, and
management of containers, allowing for greater flexibility, scalability, and reliability in modern application
development and deployment.
```

Free the CPU after the demo: `oc -n model-serving delete inferenceservice -l app.kubernetes.io/part-of=model-serving-demo`
(the copy, the image and the runs stay).

**Another kind of model, the same pipeline.** `run.sh spoke03 model_id=intfloat/multilingual-e5-small
"question=query: how does OpenShift AI serve a model?"`: an embedding model (MIT, 118 M parameters, BERT), not a chat
model. `inspect-model` reads the architecture (`BertModel`) and chooses the task `embeddings`; the same steps follow,
with what fits an encoder: `--dtype=float32`, 512 tokens, 0.25 CPU and 2 GiB requested, a quarter of the memory for
vLLM; the tests ask `/v1/embeddings`. Measured (2026-12-22): Ready in 80 s (hf), 75 s (s3), 90 s (oci), 0.02 s for a
vector of 384 dimensions; the three sources return the same vector (cosine 1.0, largest difference 0.0). The copy
keeps `1_Pooling/config.json`, the mean pooling of the model (Troubleshooting).

### Step 74. The same in the dashboard (WUI)

The same model, the same three sources, by clicks only: what a data scientist does in the dashboard
(`https://rh-ai.apps.spoke03.lab.test`). The copy in the bucket and the image are the ones the pipeline made (Step 73);
the project, its S3 connection and its hardware profile are the platform's (`run.sh` step 1).

**Once, the platform admin** adds a serving runtime (Settings > Model deployment settings > Serving runtime templates >
Add serving runtime: API protocol REST, model type Generative AI, Upload files
[wui-runtime-template.yaml](demos/model-serving/wui-runtime-template.yaml)). It is the template vLLM CPU (x86) of
OpenShift AI 3.6 with a `/dev/shm` of 1 GiB: with the template as shipped, vLLM 0.28 stops at startup (Troubleshooting
below). The project also has its own hardware profile, `CPU - small model` (0.5 CPU and 3 GiB requested,
[hardware-profile.yaml](demos/model-serving/hardware-profile.yaml)): the profile of the cluster starts at 2 CPU, three
of them do not fit next to the rest of spoke03. A profile in the namespace of a project is offered in that project only
("Project-scoped").

[![The admin adds the runtime](../docs/images/openshift-ai/23-wui-1-runtime.png)](../docs/videos/23-wui-1-runtime.webm)

*[23-wui-1-runtime.webm](../docs/videos/23-wui-1-runtime.webm)*

**Then Deploy model, three times**, in Projects > model-serving > Deployments:

| Page of the wizard | Hugging Face | Bucket | Registry |
| --- | --- | --- | --- |
| Model location | URI `hf://HuggingFaceTB/SmolLM2-360M-Instruct:a10cc1512eab...`, kept as the connection `huggingface-smollm2` | Existing connection `s3-model-serving`, path `models/smollm2-360m-instruct/a10cc1512eab` | URI `oci://image-registry.openshift-image-registry.svc:5000/model-serving/modelcar:smollm2-360m-instruct-a10cc1512eab` |
| Model type | Generative AI model | same | same |
| Deployment | `smollm2-ui-hf`, Inference service, profile `CPU - small model`, limits raised to 4 CPU and 6 GiB, runtime `vLLM CPU (x86) with /dev/shm` | `smollm2-ui-s3`, same | `smollm2-ui-oci`, same |
| Advanced | AI asset endpoint, external route, no token (lab), arguments `--max-model-len=4096 --dtype=bfloat16 --gpu-memory-utilization=0.5`, variable `VLLM_CPU_OMP_THREADS_BIND=16-19`, Recreate | same, cores `20-23` | same, cores `24-27` |
| Ready after | 111 s | 97 s | 98 s |

The wizard writes what the pipeline writes (`storageUri`, or `storage.key` + `path`), and a copy of the runtime in the
project. The registry source goes through the location URI: the location "OCI compliant registry" asks for a
`.dockerconfigjson` to paste, while a URI `oci://` to the internal registry is pulled with the pull secret the project
already has. The connection kept by the first deployment is offered to the next ones (Existing connection).

[![Deploy from Hugging Face](../docs/images/openshift-ai/23-wui-2-deploy-hf.png)](../docs/videos/23-wui-2-deploy-hf.webm)

*From Hugging Face, [23-wui-2-deploy-hf.webm](../docs/videos/23-wui-2-deploy-hf.webm); from the bucket,
[23-wui-2-deploy-s3.webm](../docs/videos/23-wui-2-deploy-s3.webm); from the registry,
[23-wui-2-deploy-oci.webm](../docs/videos/23-wui-2-deploy-oci.webm)*

**Last, the Playground** (Gen AI studio > AI asset endpoints, project model-serving): the three deployments are listed,
Ready; Add to playground keeps the three, the dashboard starts the playground of the project (an OGX server and its
pgvector, about a minute), the question goes to `smollm2-ui-hf`, then to `smollm2-ui-oci`: the same answer.

[![The Playground](../docs/images/openshift-ai/23-wui-3-playground.png)](../docs/videos/23-wui-3-playground.webm)

*[23-wui-3-playground.webm](../docs/videos/23-wui-3-playground.webm)*

Record it yourself, from [demos/model-serving](demos/model-serving), as in Step 68:

```bash
export PLAYWRIGHT_CORE=<path of the playwright-core module> CHROME=<chromium or chrome-headless-shell binary> \
       PASSWORD_FILE=/opt/assisted-installer-deepdive/credentials/pwd-spoke03
node record-wui.js login           # once: the session of kubeadmin, kept in .session.json (not in Git)
node record-wui.js runtime         # then deploy-hf, deploy-s3, deploy-oci, playground, pipeline
```

### Step 75. The same from Git (ZTP)

For the platform team, a model is a file in Git, like a cluster (part 7) or a workspace (part 22):

```yaml
# model-serving/models/smollm2.yaml
model: smollm2                                        # not "name": the cluster has one (Troubleshooting)
displayName: SmolLM2 360M Instruct
modelId: HuggingFaceTB/SmolLM2-360M-Instruct
revision: a10cc1512eabd3dde888204e902eca88bddb4951    # a commit, not a branch: Git says what runs
task: chat
maxModelLen: 4096
sources: [hf, s3, oci]
```

The ApplicationSet `model-serving` ([deployment/model-serving.yaml](deployment/model-serving.yaml)) crosses the
clusters of the Placement `model-serving` (label `ztp-model-serving: enabled`, in the ClusterInstance of spoke03) with
these files: one Application per model and cluster, the chart [model-serving/chart](model-serving/chart) rendered with
the file, in the project `model-<model>`. Its project `ztp-model-serving` allows namespaces `model-*` and the kinds of a
served model only. What the chart creates, by sync wave:

| Wave | Objects |
| --- | --- |
| 0 | the project `model-<name>` (label of the dashboard) |
| 1, 2 | the bucket (ObjectBucketClaim) and the Job that makes its S3 connection `s3-model`; the runtime `vllm-cpu` (with `/dev/shm`) |
| 3 | the Job `copy-model` (the files the runtime needs, from Hugging Face into the bucket, with `manifest.json`); the BuildConfig `modelcar` (a two-stage Dockerfile: `huggingface_hub` downloads the same files at the same revision, `ubi-micro` keeps them under `/models`), tagged `modelcar:<name>-<revision>` |
| 4 | the Job `wait-modelcar` (Argo CD has no health for a build: the next wave waits for the image) |
| 5 | one InferenceService per source (`<name>-hf`, `<name>-s3`, `<name>-oci`), same runtime and arguments |
| PostSync | the Job `test-endpoints`: `/v1/models` and a question to each; the sync fails if one does not answer |

There is no inspection step here: the checks of `inspect-model` become the review of the pull request. A new revision
is a pull request that changes `revision`: the copy Job and the build run again (Force/Replace, ConfigChange), the
InferenceServices roll to the new files. Removing the file removes the project (finalizer of the Application).

`scripts/bootstrap-gitops.sh` applies `deployment/` on the hub (or `oc apply -k deployment/`); the policy
`argocd-access-rhoai-demo` gives Argo CD its rights on the clusters of the Placement `model-serving` too.

Checked before the merge: the chart renders with the Helm of Argo CD of the hub (`helm lint`, `helm template`: 18
objects in the waves above), and the rendered objects pass a server-side dry run on spoke03.

Then run through Argo CD before the merge (2026-12-22): the ApplicationSet applied on the hub with `revision` and
`targetRevision` on the branch of the pull request, the label set on the ManagedCluster by hand (`oc label
managedcluster spoke03 ztp-model-serving=enabled`; the ClusterInstance sets it after the merge). The first sync, from
the creation of the Application:

| Wave | Object | Measured |
| --- | --- | --- |
| 2 | Job `s3-connection` | 5 s |
| 3 | Job `copy-model` (Hugging Face to the bucket, 8 files, `manifest.json`) | 24 s |
| 3 | Build `modelcar-1` (same files, two stages) | 39 s, in parallel with the copy |
| 4 | Job `wait-modelcar` | image there 58 s after the start |
| 5 | `smollm2-hf`, `smollm2-s3`, `smollm2-oci` Ready | 115 s, 102 s, 105 s |
| PostSync | `test-endpoints`: the three answer, 1.1 to 1.2 s, 39 tokens, the same words | sync `Succeeded` **3 min 09 s** after the Application |

The Application is `model-spoke03-smollm2`, `Synced` and `Healthy`; the endpoints are
`https://smollm2-<source>-model-smollm2.apps.spoke03.lab.test`. This first sync found three bugs that neither the
render nor the dry run could show (Troubleshooting: the key `name`, the namespace from the file name, the annotation
`RawDeployment` that KServe renames).

After the merge, `oc apply -k deployment/` puts the ApplicationSet back on `main`, but only once Argo CD has fetched
the merge commit: done 16 s after the merge (2026-12-22), the generator read `main` from the cache of the
repo-server, still without `model-serving/models/`, generated no Application and deleted `model-spoke03-smollm2` with
its project; 3 minutes later it read the merge, made the Application again, and the project was deployed again in
2 min 56 s (tests passed). Wait until `oc -n openshift-gitops get applications.argoproj.io clusters -o
jsonpath='{.status.sync.revision}'` shows the merge commit before switching.

A second model is a second file: [models/e5-small.yaml](model-serving/models/e5-small.yaml), the embedding model of
Step 73, with `task: embeddings`, its own resources and `memoryUtilization`, and one source only (`sources: [s3]`: the
governed copy, no Internet at startup, no image to build). Same chart, project `model-e5-small`.

### Step 76. A model registry, by policy

The registry is where a platform records its models, their versions and where their files are (an S3 path, an OCI
image, a Hugging Face URI); the dashboard deploys a registered version (AI hub > Models > Registry). It is a
component of OpenShift AI, enabled by policy like the rest of the profile `sno-rhoai`:
`modelregistry: Managed` in the DataScienceCluster ([datasciencecluster.yaml](policies/source-crs/rhoai/datasciencecluster.yaml),
namespace `rhoai-model-registries`), and the policy `sno-rhoai-model-registry` (wave 67) with a ModelRegistry
([model-registry.yaml](policies/source-crs/rhoai/model-registry.yaml)) whose PostgreSQL its operator provisions
(`postgres.generateDeployment`: no password in Git), checked by its condition `Available`. The profile `hci-ai`
shares the DataScienceCluster: it gets the operator of the registry, not a registry.

On a running cluster the change is a ClusterGroupUpgrade of the two policies after the merge (part 13):

```yaml
apiVersion: ran.openshift.io/v1alpha1
kind: ClusterGroupUpgrade
metadata:
  name: spoke03-model-registry
  namespace: ztp-install
spec:
  clusters: [spoke03]
  managedPolicies: [sno-rhoai-config, sno-rhoai-model-registry]
  enable: true
  remediationStrategy:
    maxConcurrency: 1
    timeout: 60
```

Measured on spoke03 (2026-12-22, after the merge): the ClusterGroupUpgrade `Succeeded` in 79 s, the two policies
`Compliant`; on the spoke, the DataScienceCluster `Ready`, the ModelRegistry `Available` (Kubeflow Model Registry
0.3.16) with its PostgreSQL, a Route `model-registry-rest.apps.spoke03.lab.test` for the REST API. The component also
brings the **model catalog** (AI hub > Models > Catalog: 142 models of three sources, the validated models of Red Hat
AI among them), with a PostgreSQL of its own that stayed `Pending` (`Insufficient cpu`): the requests of spoke03
were at 96 %. spoke03 went from 28 to 32 vCPU (`lab/terraform/spoke/spoke03.tfvars`; `virsh setvcpus --config`,
then a stop and start of the VM: the node `Ready` 1.5 minutes after the start, its models back by themselves) and
the catalog started. Neither model of this part is in the catalog: no SmolLM2, and of E5 only
`RedHatAI/multilingual-e5-large`.

**The pipeline registers what it serves.** A step `register-model` (after `copy-to-s3` and `package-oci`): a
registered model per Hugging Face model, a version per revision, the copy in the bucket as its artifact, the image
(by digest), the `hf://` URI and the manifest as properties of the version. `run.sh` passes the URL of the registry
and binds the Role `registry-user-model-registry` to the service account of the steps
([registry-access.yaml](demos/model-serving/registry-access.yaml)). The step calls the Route of the registry, not
its Service: the NetworkPolicy the operator puts in front of the registry lets in the ingress and the namespaces
of OpenShift AI, not a data science project. Measured: registered in 30 s, the run of 11 steps `SUCCEEDED`.

**The dashboard deploys a registered version.** AI hub > Models > Registry > `smollm2-360m-instruct` > version
`a10cc1512eab` (the properties written by the pipeline, the model location read from the artifact) > Deploy >
project `model-serving`: the dashboard matches the artifact with the S3 connection of the project (same endpoint,
bucket and region: the artifact URI is `s3://<bucket>/<path>?endpoint=...&defaultRegion=...`) and opens the wizard
with the connection and the path filled in. The deployment carries the labels `modelregistry.opendatahub.io/
registered-model-id` and `model-version-id`, and appears in the Deployments tab of the version. Ready in 113 s.

[![Deploy a version of the model registry](../docs/images/openshift-ai/23-wui-4-registry.png)](../docs/videos/23-wui-4-registry.webm)

*[23-wui-4-registry.webm](../docs/videos/23-wui-4-registry.webm) (`node record-wui.js registry`)*

### Step 77. An app that uses the model, on the hub

A model is served to be used by applications. [chat-app](demos/model-serving/chat-app) is a small one: a chat page
and its server in one Python file, the standard library only, that calls the deployments of SmolLM2 (the three of
Step 75, from the bucket, the registry and Hugging Face) the way any client of the platform does: the OpenAI API
(`/v1/models`, `/v1/chat/completions` with `stream`), through their Routes, over https verified with the ingress CA of
the spoke. The browser talks to the app only; the app streams the answer back as it comes, with the time to the first
token and the tokens per second; a box asks the three deployments the same question side by side.

It runs on the hub cluster, outside the spoke that serves the model, on the platform that manages it:

```bash
demos/model-serving/chat-app/run.sh spoke03      # --stop: delete the namespace model-chat of the hub
```

`run.sh` writes the CA of the Routes of the spoke into `spoke-ingress-ca.crt` (the ingress certificate, public data,
in Git) and applies the folder (kustomize: namespace `model-chat`, the code of `app.py` in a
ConfigMap, run by the image `ubi9/python-312`: nothing to build; a Deployment, a Service, a Route). The pods of the hub
resolve `*.apps.spoke03.lab.test` through the DNS of the lab (the hub host forwards `lab.test` to the spokes host).
Once ACM places the app (Step 78), Argo CD owns it: move it with `move.sh`, not `run.sh`.
Elsewhere, a laptop for example: `MODEL_CA=<the CA> python3 app.py`, then `http://localhost:8088` (or the
[Containerfile](demos/model-serving/chat-app/Containerfile) of the folder, with podman).

Measured (2026-12-22): the three deployments seen from the hub in 6 to 18 ms; an answer through the hub, first token
0.06 to 0.4 s, 30 to 43 tokens/s; the three sources give the same words.

[![The chat app on the hub](../docs/images/openshift-ai/23-chat-app.png)](../docs/videos/23-chat-app.webm)

*`https://model-chat-model-chat.apps.hub-cluster.lab.test`, [23-chat-app.webm](../docs/videos/23-chat-app.webm)
(`node record-wui.js chat-app`)*

### Step 78. Move the app from the hub to the spoke with ACM

`run.sh` deploys the app where it is told. ACM can decide instead, and move it: the app becomes an ApplicationSet
whose clusters come from a Placement ([deployment/model-chat.yaml](deployment/model-chat.yaml), applied with the
rest of `deployment/`), and the place of the app is a label on the ManagedCluster, `model-chat=active`:

```mermaid
graph LR
  L[label model-chat=active<br/>on a ManagedCluster] --> P[Placement model-chat<br/>one cluster]
  P --> D[PlacementDecision]
  D --> AS[ApplicationSet model-chat]
  G[Git: chat-app/] --> AS
  AS -- Application model-chat-&lt;cluster&gt; --> C1[hub local-cluster]
  AS -- after the move --> C2[spoke03]
  C[Placement model-chat-candidates<br/>label model-chat, any value] --> GC[GitOpsCluster + policy:<br/>registered in Argo CD, its rights]
```

| Object | Role |
| --- | --- |
| Placement `model-chat` | The cluster with `model-chat=active`, one at most: where the app runs |
| Placement `model-chat-candidates` | Every cluster with the label `model-chat` (`active` or `standby`): registered in Argo CD by the GitOpsCluster `model-chat`, the hub too (`local-cluster`), during and after a move |
| Policy `argocd-access-model-chat` | On each candidate, the ManagedServiceAccount of Argo CD and its rights: read everything (the cache of Argo CD lists every kind of a cluster, with less it stops at the first kind it may not list), write only the kinds of the app |
| ApplicationSet `model-chat` | The folder [chat-app](demos/model-serving/chat-app) on the decision of `model-chat`, an Application `model-chat-<cluster>` with the finalizer that deletes the app from a cluster the decision leaves |

Two Placements because a move must not unregister the old cluster while Argo CD still deletes the app there. The
CA of the Routes of the spoke is in Git (`spoke-ingress-ca.crt`, public certificates), so the same folder runs
anywhere. The rights on the hub were a choice: read everything, Secrets of the hub included, for the service account
that Argo CD uses through the cluster-proxy, or no Argo CD on the hub; `resource.respectRBAC: normal` of Argo CD was
not enough (it stopped on `ResourceQuota`), the mode `strict` was not tried.

```bash
demos/model-serving/chat-app/move.sh spoke03          # or local-cluster: back to the hub
```

[move.sh](demos/model-serving/chat-app/move.sh) puts `model-chat=active` on the target and `standby` on the other
candidates, then prints the timeline. Measured (2026-12-22), the app answering on each side (`/healthz`, every 2 s):

| Move | Decision | New copy answers | Old copy stops | Without an answer | Old Application gone |
| --- | --- | --- | --- | --- | --- |
| hub to spoke03 | 1 s | 14 s | 10 s | ~4 s | 42 s |
| spoke03 to hub | 0 s | 14 s | 10 s | ~4 s | 53 s |
| hub to spoke03 (first, label by hand) | 1 s | 24 s | 18 s | ~6 s | 55 s |

The ApplicationSet looks at the decisions every 30 s (`requeueAfterSeconds`), the delay of the first reaction. The
address changes with the cluster (`model-chat-model-chat.apps.<cluster domain>`): a name in front of both (a global
load balancer, a DNS record) hides it. On spoke03 the app is next to the model: its three deployments answer in 5 to
6 ms.

In the console of the hub (Fleet management > Applications > `model-chat`, Topology), the cluster under the
Placement Decision changes from `local-cluster` to `spoke03`:

[![ACM moves the app](../docs/images/openshift-ai/23-acm-move.png)](../docs/videos/23-acm-move.webm)

*[23-acm-move.webm](../docs/videos/23-acm-move.webm) (`node record-wui.js login-hub`, then `acm-move`). The resources of
spoke03 show no status: the search add-on of ACM is disabled on spoke03 (the banner of the topology).*

### How it works: one runtime, three ways to fill /mnt/models

vLLM reads the model from `/mnt/models`; KServe fills it before the runtime starts, and the runtime does not know from
where. For `hf://` and an S3 connection, the init container `storage-initializer` downloads (Hugging Face: the whole
repository at the revision after `:`, unless `STORAGE_ALLOW_PATTERNS`/`STORAGE_IGNORE_PATTERNS` are set in its
environment; S3: the path, with the keys of the connection). For `oci://`, KServe adds the image as a sidecar
(`modelcar`) and links its `/models`: the node pulls it like any image, keeps it in its cache, and the next start does
not download anything. What each source gives a platform:

| Source | For | Against |
| --- | --- | --- |
| `hf://` | Nothing to prepare | Each start downloads from the Internet (the whole repository: 5.02 GB here for 0.73 GB used); the model can be deleted or made gated upstream; no disconnected cluster |
| S3 | A copy the platform owns, checked (SHA-256) and reduced to what runs; works disconnected | A bucket per project, a download at each start |
| `oci://` | A versioned, immutable artifact (digest), signed, scanned and mirrored with the tools of images; cached by the node | A build per revision, a registry; the image size counts in the disk of the node |

The checks of `inspect-model` are the policy of the platform, written as code: what a model must be to run here.

### Troubleshooting model serving

| Symptom | Cause | Fix |
| --- | --- | --- |
| New images do not pull: `dial tcp 23.58.127.x:443: i/o timeout` on `cdn01.quay.io` (from the host and the node; `registry.redhat.io` answers) | The layers of `registry.redhat.io` come from the CDN `cdn01.quay.io`; the router of the LAN loses the Akamai edges `23.58.127.x` that resolvers return, even with Google DNS on the router (2026-12-22) | `/etc/dnsmasq.d/quay-cdn.conf` on the spokes host: `host-record=cdn01.quay.io,<ip>` for edges that answer (`curl --resolve`), `systemctl restart dnsmasq`, `resolvectl flush-caches`; spoke03 resolves through this host. Temporary, like `redhat-sigstore.conf` (part 14) |
| Node `DiskPressure` a few minutes, pods `Pending` (`untolerated taint`) | New pulls after days of old images; the kubelet removed 181 unused images in 13 s | Nothing: the taint goes 5 minutes after the pressure |
| A step of the pipeline fails on the Kubernetes API: `CERTIFICATE_VERIFY_FAILED ... self-signed certificate in certificate chain`, with `session.verify` set to the CA of the service account | The launcher of the pipeline server puts a CA bundle in the environment of the step, and `requests` prefers it to `session.verify` | `session.trust_env = False` for the calls to the API |
| Deployments `Pending`: `Insufficient cpu`; the step `package-oci` and the build `modelcar` request 2 CPU each | A request not set is the limit: `set_cpu_limit("2")` of a step, `resources.limits` of a BuildConfig | Small requests (`set_cpu_request("250m")`, `resources.requests` of the BuildConfig) |
| vLLM exits at startup: `Insufficient space in /dev/shm: 160 MiB required, 64 MiB free` | vLLM 0.28 (image of the template vLLM CPU of OpenShift AI 3.6) talks to its engine through `/dev/shm`; a container has 64 MiB, the CPU template mounts nothing | An `emptyDir` `medium: Memory` on `/dev/shm` in the ServingRuntime; in the dashboard, a runtime added by the admin (Step 74). The RAG demo (part 11) has the older vLLM 0.24 image |
| Visualization of a report of the pipeline is empty; the browser console shows a blocked `http://s3.openshift-storage.svc/...` (mixed content) | The pipeline server gives the browser a presigned URL on its object store, the in-cluster Service over http | The object store of the pipeline server is the S3 Route over https (`externalStorage.host`, `cABundle` from `kube-root-ca.crt`). A run keeps the endpoint it was made with: only new runs show their reports |
| The hardware profile cannot be chosen (one profile, 2 CPU by default); three deployments do not fit | The profile of the cluster starts at 1 CPU, 2 by default | A profile in the project (`CPU - small model`, 0.5 CPU) |
| A deployment of the dashboard is slow, its pod limited to half a CPU | The hardware profile sets the limits equal to the requests | Customize resource requests and limits: limits 4 CPU, 6 GiB |
| Location "OCI compliant registry" of the wizard asks for a `.dockerconfigjson` | It builds a pull secret from what is pasted | Location URI with `oci://`: the internal registry is pulled with the pull secret of the project |
| ApplicationSet `model-serving` generates nothing: `found duplicate key name with different value, a: spoke03 ,b: smollm2` | The git generator merges the keys of the model file with the parameters of the cluster (matrix); both had `name` | The short name of a model is `model:` (part 22 uses `user:` for the same reason) |
| The Application is `model-spoke03-smollm2.yaml`, its sync fails: `namespaces "model-smollm2.yaml" not found` | `{{path.filenameNormalized}}` keeps the extension of the file | Name and namespace from the key of the file: `model-{{model}}` |
| The InferenceServices stay `OutOfSync` (Healthy) after a successful sync | KServe of OpenShift AI 3.6 rewrites the annotation `deploymentMode: RawDeployment` to its new name `Standard`; Argo CD compares with Git | `Standard` in the chart (what the dashboard writes) |
| After a change of the names of the Applications of an ApplicationSet, the old Application stays `deleting`, and its finalizer would delete the namespace the new one uses | The old Application created the same Namespace; the ApplicationSet deletes it with its finalizer, which deletes what it created once its sync operation ends | Before the change, remove the finalizer of the old Application (`oc patch application ... --type=merge -p '{"metadata":{"finalizers":null}}'`): it goes, its objects stay for the new one |
| `test-*` of the pipeline: `ConnectTimeout` to `<name>-predictor...:8080`, the model is Ready | OpenShift AI 3.6 writes a NetworkPolicy: a model with a Route takes traffic from the router only, even from its own project | The tests call the Route (done in the pipeline, 2026-12-28, tested on hci-cluster) |
| `deploy-*`: `500 Internal Server Error` when it creates the InferenceService | The webhook of a controller that was restarting (etcd slowed by large writes on its disk) | The step tries again for some minutes (done in the pipeline) |
| Deployments on a cluster of several nodes: the cores `16-27` do not exist on a small node | The pipeline gives each deployment its own cores, for one large node | `omp_bind=nobind`, 4 threads; `run.sh` sets it when there is more than one node |
| An embedding model answers, but its vectors are not those of the model | The copy kept the files at the top of the repository only: `1_Pooling/config.json` (the pooling of a sentence-transformers model) was left out, and vLLM pools its own way | Keep `1_Pooling/config.json` (pipeline filter, chart patterns, copy Job walking the folders) |
| vLLM exits at startup: `Available memory on node 0 (1.36/4.0 GiB) on startup is less than desired CPU memory utilization (0.5, 2.0 GiB)` | On CPU, `--gpu-memory-utilization` is the share of the container memory vLLM reserves, checked against what is free once it runs | A smaller share for an embedding model (0.25 of 6 GiB): `memoryUtilization` in the model file |
| The switch of the ApplicationSet to `main` after the merge deleted the Application and its project | The repo-server still had `main` before the merge: the git generator found no model file | Wait until Argo CD shows the merge commit (Step 75); the Application came back by itself 3 minutes later |
| `register-model` fails: `ConnectTimeoutError` to `model-registry.rhoai-model-registries.svc:8443` | The NetworkPolicy of the operator lets the ingress and the namespaces of OpenShift AI (`opendatahub.io/generated-namespace`) reach the registry, not a data science project | Through the Route of the registry (as the dashboard), the token of the service account and the Role `registry-user-<registry>` |
| The model catalog shows nothing; `model-catalog-postgres` `Pending`: `Insufficient cpu` | The catalog comes with the registry, its database requests 0.25 CPU; the requests of spoke03 were at 96 % | More CPU for the node (spoke03 to 32 vCPU), or less requested elsewhere |
| The chat app does not start on the hub: `ErrImagePull` of `ubi9/python-312`, `cdn01.quay.io ... i/o timeout` | The hub host resolves through the same router: the same lost Akamai edges as the spokes host (2026-12-22) | The same `/etc/dnsmasq.d/quay-cdn.conf` on the hub host, `systemctl restart dnsmasq` |
| The Application of the hub stays `Unknown`: `failed to list resources: azureclusteridentities ... is forbidden` | The account of Argo CD on the hub could only use the kinds of the app; the cache of Argo CD lists every kind of a cluster | Read everything on the candidates, write the kinds of the app (`resource.respectRBAC: normal` stopped on `ResourceQuota`) |
| `helm` not on the hosts | Not installed (and not to be downloaded on them) | Render with the Helm of the repo-server of Argo CD of the hub (`oc exec ... helm template`), as Argo CD does |

## 24. A model on the GPU of the hub, used by the spokes

Part 23 served models on the CPU of spoke03 and called them from the hub. This part turns it around. The hub got a
GPU: a **GeForce RTX 3070** (8 GB) in an OCuLink dock of the hub host, passed to the VM `sno-hub` (deepdive
[docs/16-gpu-passthrough.md](../docs/16-gpu-passthrough.md): vfio-pci, PCIe ASPM, q35, the link at 8 GT/s). The
hub serves a model on it with **OpenShift AI**, and the OpenShift AI of the spoke uses it: a workbench, and the
playground of Gen AI Studio. The spokes keep their CPU for their own work; one GPU serves the fleet.

```
 spoke03 (OpenShift AI 3.6, no GPU)                          hub-cluster (OpenShift AI 3.6, RTX 3070)
 project hub-gpu-model                                        project gpu-models
   workbench (Jupyter) ─┐                                       Route qwen3-4b-gpu-models.apps.hub-cluster.lab.test
   Gen AI studio:       ├─ http ─> relay hub-qwen3-4b ─ https ─>  proxy (token of spoke-clients) ─> vLLM ─> GPU
     playground (OGX) ──┘          (CA of the hub)
```

Everything is OpenShift AI on both sides: KServe and the vLLM runtime of OpenShift AI on the hub, a connection, a
workbench and Gen AI Studio on the spoke. Outside OpenShift AI: Node Feature Discovery and the NVIDIA GPU Operator
on the hub (OpenShift AI needs them to see the GPU, [docs/16](../docs/16-gpu-passthrough.md)), and the relay (an
nginx, below).

| Folder | What |
| --- | --- |
| [hub/openshift-ai-operator.yaml](hub/openshift-ai-operator.yaml), [hub/openshift-ai.yaml](hub/openshift-ai.yaml) | OpenShift AI on the hub: dashboard and KServe only |
| [demos/hub-gpu-model/hub](demos/hub-gpu-model/hub) | project `gpu-models`: runtime vLLM CUDA, GPU hardware profile, InferenceService `qwen3-4b`, ServiceAccount `spoke-clients` |
| [demos/hub-gpu-model/spoke](demos/hub-gpu-model/spoke) | project `hub-gpu-model` of the spoke: relay, workbench, notebook |
| [demos/hub-gpu-model/run.sh](demos/hub-gpu-model/run.sh) | both sides, the connection with the token, a test from the workbench |
| [demos/hub-gpu-model/record-wui.js](demos/hub-gpu-model/record-wui.js) | Gen AI Studio on the spoke, the deployment on the hub, recorded |

### Step 79. OpenShift AI on the hub

The hub only serves: the dashboard (deploy, endpoints, tokens) and KServe. Workbenches, pipelines, OGX, TrustyAI,
the model registry are on the spokes (policy `sno-rhoai`); on the hub they are `Removed`.

```bash
export KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-hub-cluster
scripts/hub-openshift-ai.sh                      # does the four commands below and waits between them
oc apply -f hub/openshift-ai-operator.yaml       # channel stable-3.x: OpenShift AI 3.6.0 on OpenShift 5.0
oc get csv -n redhat-ods-operator                # Succeeded after ~50 s; the operator creates default-dsci itself
oc apply -f hub/openshift-ai.yaml                # DSCInitialization, DataScienceCluster (dashboard, kserve)
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}'    # Ready after ~100 s
```

By hand, `no endpoints available for service "rhods-operator-service"` at the second `apply` means a few seconds too early:
the CSV is `Succeeded` before the webhooks answer. The script waits for them.

Measured (2026-12-26): the CSV in 50 s, the DSC `Ready` in 100 s. The cost on the hub is CPU: its requests went from
54% to **81%** (12.6 of 15.5 CPU; the dashboard runs two replicas and a dozen UI pods), memory from 58% to 71%. What
is left (~2.9 CPU, ~13 GiB) is enough for a model server whose work is on the GPU. OpenShift AI 3.6 warns that the
`DataScienceCluster` v2 API is deprecated (v3); v2 still works, the file keeps it like the spokes.

### Step 80. A model for 8 GB

An RTX 3070 is Ampere (compute 8.6) with 8 GB: room for the weights, the KV cache (the context of the requests in
flight), CUDA graphs and the driver. FP8 needs Ada or Hopper; 4-bit weights (w4a16) run on Ampere with the Marlin
kernels of vLLM. The quantized models of Red Hat AI on Hugging Face (`RedHatAI/*-quantized.w4a16`), weights measured
from the API (`/api/models/<id>?blobs=true`, sum of the safetensors):

| Model | Weights | Verdict |
| --- | --- | --- |
| **Qwen3-4B-Instruct-2507 w4a16** | **3.43 GB** | **chosen**: text only, `Qwen3ForCausalLM`, instruct without a thinking phase (fast answers), tool calling, Apache 2.0, room for the KV cache |
| granite-3.1-8b-instruct w4a16 | 4.92 GB | fits, ~2 GB of cache left; older (2024), behind Qwen3-4B-2507 on the public benchmarks |
| Llama-3.1-8B-Instruct w4a16 | 5.74 GB | too little cache left; Llama licence |
| Qwen3-8B w4a16 | 6.10 GB | too little cache left |
| Qwen3.5-4B w4a16 | 5.52 GB | multimodal: weights of a vision tower the demo does not use |
| gemma-3-4b-it, phi-4 w4a16 | 9.36, 9.08 GB | do not fit |

The KV cache of Qwen3-4B: 36 layers x 8 KV heads x 128 x 2 (K and V) x 2 bytes = 144 KiB per token, so 2.25 GiB for
one request of 16,384 tokens. The model is pinned to its commit (`abb4f892bae5`).

### Step 81. Serve it on the GPU

```bash
oc apply -f demos/hub-gpu-model/hub/project.yaml && oc apply -k demos/hub-gpu-model/hub
oc -n gpu-models get inferenceservice qwen3-4b      # Ready, URL https://qwen3-4b-gpu-models.apps.hub-cluster.lab.test
```

[hub/](demos/hub-gpu-model/hub): the runtime `vllm-cuda` is the template `vllm-cuda-runtime-template` of OpenShift AI
3.6 (vLLM 0.31.0, same image by digest, same arguments, a 2 GiB `/dev/shm`); the hardware profile `nvidia-gpu-small`
asks for 1 GPU, 1 CPU and 6 GiB (up to 4 CPU and 12 GiB); the InferenceService runs Standard (RawDeployment),
`Recreate` (one GPU: the new pod waits for the old one), from `hf://` at the pinned commit, with
`--max-model-len=16384 --gpu-memory-utilization=0.95 --enable-auto-tool-choice --tool-call-parser=hermes`, exposed
(`networking.kserve.io/visibility: exposed`) and **behind a token** (`security.opendatahub.io/enable-auth`): a proxy
in front of vLLM lets a request through when its token may `get` this InferenceService. The ServiceAccount
`spoke-clients` has that Role only; its long-lived token is what the spokes send.

What it took, in order:

1. **A server-side dry run fails on a new project**: `namespaces "gpu-models" not found`, then
   `hardware profile "nvidia-gpu-small" not found` (the webhook of the InferenceService checks the profile, which a dry
   run does not create). Create the project first, then apply for real.
2. **vLLM stops at startup**, `CrashLoopBackOff`: the weights take 3.27 GiB (loaded in 4 s, Marlin kernels), and with
   `--gpu-memory-utilization=0.90` the KV cache gets **2.1 GiB**, less than the **2.25 GiB** of one request of 16,384
   tokens: `ValueError: To serve at least one request with the model's max seq len (16384), (2.25 GiB KV cache is
   needed ...`. My estimate (~3 GB of cache) forgot the CUDA graphs (0.4 GiB) and the activations. The GPU serves this
   model only (no display): **0.95** gives 2.49 GiB, 18,128 tokens. The other way out was a shorter context
   (`--max-model-len=12288`).
3. **The new value was not applied**: `oc apply -f inference.yaml` alone created a second InferenceService in the
   namespace of the kubeconfig (`default`), the file has no namespace (kustomize sets it). Nothing started there (no
   runtime, no profile in that namespace); deleted. Always `oc apply -k` the folder.
4. The first start took ~7 min, most of it pulling the vLLM CUDA image; the model itself downloads in 13 s.
   With the image there: **Ready 111 s** after the apply.

Tested from the spokes host, with the CA of the ingress of the hub and the token (never printed):

```bash
CA=/tmp/hub-ingress-ca.crt; U=https://qwen3-4b-gpu-models.apps.hub-cluster.lab.test
oc -n openshift-config-managed get configmap default-ingress-cert -o jsonpath='{.data.ca-bundle\.crt}' > $CA
TOKEN=$(oc -n gpu-models get secret spoke-clients-token -o jsonpath='{.data.token}' | base64 -d)
curl -s -o /dev/null -w '%{http_code}\n' --cacert $CA $U/v1/models                                  # 401
curl -s --cacert $CA -H "Authorization: Bearer $TOKEN" $U/v1/models | jq -c '[.data[] | {id, max_model_len}]'
curl -s --cacert $CA -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' $U/v1/chat/completions \
  -d '{"model": "qwen3-4b", "messages": [{"role": "user", "content": "In two sentences: what does a hub cluster do in GitOps ZTP?"}]}' \
  | jq -r '.choices[0].message.content'
unset TOKEN
```

401 without a token or with a wrong one, 200 with it; 64 tokens in 0.65 s (98 tokens/s with the prompt), 800 tokens in
6.7 s (**119 tokens/s**), the link of the GPU at 8 GT/s during the answer; a tool call comes back as
`get_cluster_nodes({"cluster": "spoke03"})` with `finish_reason: tool_calls`.

[![The deployment on the dashboard of the hub](../docs/images/openshift-ai/24-hub-deployment.png)](../docs/videos/24-hub-deployment.webm)

*The dashboard of the hub (`https://rh-ai.apps.hub-cluster.lab.test`), project gpu-models: the deployment, its
runtime, the hardware profile, token authentication, available in Gen AI Studio ([24-hub-deployment.webm](../docs/videos/24-hub-deployment.webm))*

### Step 82. The spoke: a relay, a connection, a workbench

```bash
demos/hub-gpu-model/run.sh spoke03          # --stop: delete the project hub-gpu-model of the spoke
```

`run.sh` applies the hub side (unchanged when it is there), writes the CA of the Routes of the hub into
`spoke/hub-ingress-ca.crt` (public data, written at each run, ignored by Git), creates the project
`hub-gpu-model` on the spoke, the connection, then the rest of [spoke/](demos/hub-gpu-model/spoke), and asks the model
a question from the workbench.

- **The relay.** The certificate of the hub is signed by the ingress CA of the hub, which the spoke does not trust:
  its OpenShift AI trusts the cluster CAs only (`trustedCABundle.customCABundle` is empty in the policy `sno-rhoai`).
  The workbench can load a CA itself, but the playground of Gen AI Studio calls the model from components of OpenShift
  AI. `hub-qwen3-4b` (an nginx) takes plain HTTP inside the project and calls the hub over HTTPS, verifying the
  certificate with the CA of the hub. It adds **no credential**: the client sends the token, the proxy of the hub
  checks it, end to end. (Part 11 had a relay for another reason, a port the playground could not reach.)
- **The connection** `hub-qwen3-4b`, type *OpenAI-compatible API* (the connection type of part 21): `OPENAI_BASE_URL`
  = the relay, `OPENAI_MODEL` = `qwen3-4b`, `OPENAI_API_KEY` = the token of `spoke-clients`. The token goes from the
  API of the hub to the API of the spoke through a pipe (server-side apply of a generated manifest), never in a file,
  an argument or the output.
- **The workbench** (Jupyter, Data Science 3.6) gets the connection as environment variables, the notebook
  [hub-gpu-model.ipynb](demos/hub-gpu-model/spoke/notebooks/hub-gpu-model.ipynb) read only in `hub-gpu-model/`, and
  the CA of the hub in `/etc/hub-ca`.

What it took: the first run stopped at the workbench, `admission webhook "connection-notebook.opendatahub.io" denied
the request: the following connection secret(s) are invalid`: OpenShift AI checks the connections of a Notebook when
it is created, so `run.sh` creates the connection before the workbench. The test of `run.sh` printed nothing at first:
`oc exec` without `-i` does not pass the script on stdin; it fails now when the answer is empty.

The notebook, run whole in the workbench (`jupyter nbconvert --execute`), measured on 2026-12-26:

| Cell | Result |
| --- | --- |
| Models | `qwen3-4b`, 16,384 tokens of context, through the relay |
| A question | answered in ~0.5 s |
| Streaming | first token after **0.03 s**, **125 tokens/s** |
| Tool calling | two calls of the Python function `lab_cluster` (hub-cluster, spoke03), then the right answer: the hub has the GPU, 5.0.4 and 4.22.25 |
| Direct HTTPS to the hub | works with the CA of `/etc/hub-ca`; without it `CERTIFICATE_VERIFY_FAILED`; without the token 401 |
| Several at once | 1 request 120 tokens/s; **4 at once 403 tokens/s** in total (vLLM batches them), 0.71 s instead of 0.53 s |

### Step 83. Gen AI Studio on the spoke

The playground of Gen AI Studio, on the spoke, with the model of the hub: an AI asset endpoint, then a playground.

```bash
cd demos/hub-gpu-model
export PLAYWRIGHT_CORE=<path of the playwright-core module> CHROME=<chromium binary> \
       KUBECONFIG=/opt/assisted-installer-deepdive/kube/config-spoke03 \
       PASSWORD_FILE=/opt/assisted-installer-deepdive/credentials/pwd-spoke03 OUT=../../../docs/videos
node record-wui.js login          # once: the session of kubeadmin (.session.json, not in Git)
node record-wui.js endpoint       # Gen AI studio > AI asset endpoints > Create endpoint
node record-wui.js playground     # Add to playground, Create, two questions
```

**Create endpoint** (OpenShift AI 3.6; *Add endpoint* in 3.5): model ID `qwen3-4b`, a display name, the URL of the
relay `http://hub-qwen3-4b.hub-gpu-model.svc.cluster.local:8080/v1`, the token of the hub (the script reads it from
the connection of the spoke, into a password field). The dashboard keeps the token in the Secret `endpoint-api-key-1`
and the endpoint in the ConfigMap `gen-ai-aa-custom-model-endpoints` of the project (a provider `remote::openai`).
**Verify model** answers *Verification failed*, and the status of the endpoint stays *Unknown*, but the playground
uses it: the button is not a test of the endpoint (the Gen AI module logs nothing for it; its NetworkPolicy lets it
reach every namespace). Then **Add to playground**: the dashboard creates its OGX server `lsd-genai-playground` and its
PostgreSQL `genai-pgvector` in the project (~2 min), and the answers come from the GPU of the hub: first token in
~450 ms (the path through OGX and the module of the dashboard), 113 tokens/s.

[![The endpoint in Gen AI studio](../docs/images/openshift-ai/24-genai-endpoint.png)](../docs/videos/24-genai-endpoint.webm)

*Gen AI studio of spoke03, AI asset endpoints: the model of the hub ([24-genai-endpoint.webm](../docs/videos/24-genai-endpoint.webm))*

[![The playground](../docs/images/openshift-ai/24-genai-playground.png)](../docs/videos/24-genai-playground.webm)

*The playground of spoke03 answering with Qwen3 4B on the GPU of the hub ([24-genai-playground.webm](../docs/videos/24-genai-playground.webm))*

The other side, on the dashboard of the hub: `DASHBOARD=https://rh-ai.apps.hub-cluster.lab.test`, the session and the
password file of the hub (`STATE=.session-hub.json PASSWORD_FILE=.../pwd-hub-cluster`), `node record-wui.js login`,
then `node record-wui.js hub`. Its first visit shows a *Welcome to OpenShift AI 3.6* dialog over the page: the script
closes it.

### Step 84. An app on the spoke that troubleshoots the hub

A real application on the model of the hub: [hub-troubleshooter](demos/hub-troubleshooter), a chat on spoke03 where the
operator asks for a diagnosis of the OpenShift platform of the **hub**. The model reads the hub itself, through
read-only tools on its API, and explains what it finds. One Python file, the standard library only, run by the image
`ubi9/python-312` from a ConfigMap: nothing to build.

```bash
demos/hub-gpu-model/run.sh spoke03            # once: the model of the hub and the relay of the spoke (Step 82)
demos/hub-troubleshooter/run.sh spoke03       # --stop: delete the namespace hub-troubleshooter of the spoke
```

`https://hub-troubleshooter-hub-troubleshooter.apps.spoke03.lab.test`, the OpenShift login of spoke03.

| Piece | What | Where |
| --- | --- | --- |
| Access to the hub | ServiceAccount `troubleshooter` and ClusterRole `hub-troubleshooter-read`: get/list/watch on nodes, pods, pod logs, events, workloads, ClusterVersion, ClusterOperators, MachineConfigPools, CSVs, MultiClusterHub, ManagedClusters, Policies, Argo CD Applications, InferenceServices. **No Secret, no ConfigMap, no write** (`oc auth can-i` as the ServiceAccount: secrets no, configmaps no, delete no, patch no) | [hub/access.yaml](demos/hub-troubleshooter/hub/access.yaml), on the hub |
| The app | 12 tools that summarise (a few lines each, at most 6,000 characters: the model has 16,384 tokens of context), a loop of tool calls on the streaming OpenAI API (up to 6 rounds), a health check, the chat page; `/healthz` checks the API of the hub and the model | [app/app.py](demos/hub-troubleshooter/app/app.py) |
| The model | `qwen3-4b` of the hub through the relay of the project `hub-gpu-model` (Step 82), the token of `spoke-clients` | Secret `hub-qwen3-4b` |
| The page | behind an **oauth-proxy**: the OpenShift login of the spoke, and only the users who may `get` the Secrets of `hub-troubleshooter` (its admins and editors). Without a login: 403, for the page and for `api/run`. Route reencrypt, timeout 300 s (a streamed answer with several tool calls outlasts the default 30 s) | [app/app.yaml](demos/hub-troubleshooter/app/app.yaml) |

`run.sh`: the access on the hub; the CA of the API of the hub (from its kubeconfig, public) into
`app/hub-api-ca.crt`; on the spoke the namespace and the secrets, the two tokens piped from the API of the hub to the
API of the spoke (never in a file, an argument or the output), a random cookie secret; the image of the oauth-proxy
from the ImageStream `openshift/oauth-proxy` of the spoke; the app; then `/healthz` from its pod.

**The chat.** The thread of the conversation, the questions on the right, the answers on the left as they come; the
model keeps the last ten messages, so a question can follow an answer ("why was it evicted?", "show me its logs").
Under each answer, the tools it called, each one opens on what the API of the hub returned. **Health check** collects
nine facts in code (overview, operators, problem pods, events of the last 30 min, MachineConfigPools, CSVs, ACM, Argo
CD, InferenceServices), then the model writes the report: the overall status, the problems with their evidence and
cause, the next commands. It goes into the conversation: follow it up.

What it took, the tries in order:

1. **176 of 268 pods "with a problem"**: every container had restarted 5 times or more, once per reboot of the hub
   (`ContainerStatusUnknown`, exit 137, days ago). A restart counts now when the last one is less than an hour old;
   crash loops and image pulls are caught by their waiting state. Left: the 4 pods evicted by the DiskPressure of
   part 24 ([docs/16](../docs/16-gpu-passthrough.md#5-storage-of-the-hub), section 5).
2. **The first health check said Degraded**, with a "critical" failure of the model serving: it read the events of
   one hour before (the InferenceService created by mistake in `default`, the probes of vLLM while it started) as
   current. Events now come in a window (60 min, 30 for the health check) with a note that they are history, and the
   rules of the model put the current state first. Then: **Healthy**, with the 4 leftovers to clean up.
3. **"Evicted by node resource constraints"** for pods that had been replaced long ago: `problem_pods` now looks at the
   Deployment of a Failed pod and says `leftover: its Deployment ... is 1/1 ready, the pod can be deleted`.
4. **The operator asked for a chat**: the first page put the newest answer on top, with little context. It became the
   conversation above.
5. **An eviction read as "OOM"**, and a pod name made up: `pod_details` did not show the reason of the pod
   (`Evicted: The node was low on resource: ephemeral-storage ...`) but showed `exit 137`; `model_serving` gave no pod.
   Both tools give the facts now (and that 137 is a signal, not an out-of-memory kill unless the reason says
   `OOMKilled`); the same questions then got the right answers. With a 4B model, put the facts in the tools rather than
   hoping the prompt is enough.
6. **Advice that does harm**: `oc set image deployment/nfd-master ...` on a Deployment that an operator owns, and
   `oc delete pod ns/name`. A rule now forbids editing what an operator owns and gives the syntax `oc -n <ns> ...`.
   The model is small: **read its commands before running them**; it cannot run any itself (Step 87: it can propose
   an action, that you approve).

Measured on 2026-12-26: the nine facts of the health check in ~0.7 s, the report in 5 to 6 s (~500-620 tokens); a
question with one tool call in ~2 s (first token after ~0.4 s), with three tool calls in ~6 s; the answer streams
through the oauth-proxy and the router (its length grew in 14 of 15 samples of 0.5 s).

[![The troubleshooter of the hub on the spoke](../docs/images/openshift-ai/24-troubleshooter.png)](../docs/videos/24-troubleshooter.webm)

*`https://hub-troubleshooter-hub-troubleshooter.apps.spoke03.lab.test`: a health check, then two questions in the same
conversation ([24-troubleshooter.webm](../docs/videos/24-troubleshooter.webm), `node record-wui.js login`, then `chat`;
`PASSWORD_FILE` of the spoke)*

Since 2026-12-27 it asks the model of spoke04 first and keeps the one of the hub as a backup: [Step 93](#step-93-the-troubleshooter-asks-this-model-first).

### Step 85. The troubleshooter reads the spokes through ACM, and shows the GPU

The hub runs ACM: it knows its managed clusters and can reach their APIs. The troubleshooter of Step 84 uses that to
diagnose the **fleet**, not only the hub, and its page gets a live **panel of the GPU** that serves it.

```bash
demos/hub-troubleshooter/run.sh spoke03     # the same script: it now also prepares each managed cluster
```

**The spokes, through ACM.** For each ManagedCluster but the hub, `run.sh` applies
[hub/spoke-access.yaml](demos/hub-troubleshooter/hub/spoke-access.yaml) on the hub:

| Object (on the hub) | What ACM does with it |
| --- | --- |
| ManagedServiceAccount `hub-troubleshooter` (namespace of the cluster) | creates the ServiceAccount `hub-troubleshooter` on the managed cluster (namespace `open-cluster-management-agent-addon`) and keeps its token in the Secret `hub-troubleshooter` of the namespace of the cluster on the hub, rotated every 7 days |
| ManifestWork `hub-troubleshooter-read` | applies on the managed cluster a read-only ClusterRole (the rules of the hub without ACM and Argo CD, plus `datascienceclusters`) bound to that ServiceAccount |
| Role and RoleBinding `hub-troubleshooter-token` | the ServiceAccount `troubleshooter` of the hub may read that one Secret, and nothing else in the namespace |

The app reads the token from the hub at each call (cached 5 min, read again on a 401: the rotation needs nothing) and
calls the API of the cluster through the **cluster-proxy** of ACM, the Route
`https://cluster-proxy-user.apps.hub-cluster.lab.test/<cluster>/...` (the path Argo CD of the hub takes too). Even for
spoke03, where the app runs, the call goes through the hub: one path for every managed cluster. A new spoke:
`run.sh` again. Checked (2026-12-26): the account of the hub reads `spoke03/hub-troubleshooter` (200) and not another
Secret of that namespace (403); through the cluster-proxy, the nodes, the ClusterVersion and a pod log of spoke03 are
readable, its Secrets and a delete are refused (403); a cluster name that is not a DNS label is refused by the app.

The cluster tools (`cluster_overview`, `cluster_operators`, `problem_pods`, `warning_events`, `find_pods`, `pod_details`,
`pod_logs`, `workloads`, `machine_config_pools`, `operators`, `model_serving`) take `cluster=<name>` (the hub by default); `fleet`
lists the managed clusters with a health summary of each (nodes, unhealthy ClusterOperators, pods with a problem,
evicted leftovers apart); the health check adds the fleet and the GPU and reports one line per cluster.

**The GPU panel.** On the right of the chat (button **GPU panel**), from the Prometheus of the hub through its Thanos
querier (`https://thanos-querier-openshift-monitoring.apps.hub-cluster.lab.test`, the ServiceAccount of the app has
`cluster-monitoring-view`, the read-only role of OpenShift for metrics):

| Measure | Query | Source |
| --- | --- | --- |
| GPU utilization | `avg(DCGM_FI_DEV_GPU_UTIL_RATIO) * 100` | DCGM exporter of the GPU Operator (ServiceMonitor in `nvidia-gpu-operator`, scraped by the platform Prometheus) |
| GPU memory used, capacity | `sum(DCGM_FI_DEV_FB_USED_BYTES) / 2^30`, `DCGM_FI_DEV_FB_CAPACITY_BYTES` | same |
| Board power, temperature, SM clock, PCIe replays | `DCGM_FI_DEV_BOARD_POWER_WATTS`, `..._GPU_TEMP_CELSIUS`, `..._SM_CLOCK_HERTZ`, `..._PCIE_REPLAY_TOTAL` | same |
| Generated tokens/s | `sum(rate(vllm:generation_tokens_total{namespace="gpu-models"}[1m]))` | vLLM of the model (ServiceMonitor `qwen3-4b-metrics` created by OpenShift AI, user workload monitoring of the hub) |
| KV cache, requests | `vllm:kv_cache_usage_perc`, `vllm:num_requests_running`, `vllm:num_requests_waiting` | same |

Eight tiles give the current values; six charts the change over 15 min, 1 h or 6 h (one row of buttons above), one
measure per chart with its own axis (never two scales on one plot), one series color (blue, validated on the white
surface: lightness, chroma, 3:1 contrast), the last value at the end of the line, the 8 GiB capacity as a dashed
reference line on the memory chart, a crosshair and a tooltip on hover or keyboard focus, and **Show data** for the
table of the last samples. It refreshes every 15 s and keeps the previous frame while it loads. The tool `gpu_metrics`
gives the chat the same numbers ("How busy is the GPU of the hub?").

What it took:

1. **`DCGM_FI_DEV_GPU_UTIL` returned nothing** although the DCGM exporter was scraped (target up): this DCGM exporter
   publishes the newer names, `DCGM_FI_DEV_GPU_UTIL_RATIO` (0-1), `..._FB_USED_BYTES` (bytes, not MiB),
   `..._BOARD_POWER_WATTS`: list them with `count by (__name__)({__name__=~"DCGM.*"})`.
2. **"The cluster with a problem is spoke03"** for one evicted leftover, while the hub has four: `fleet` summarised the
   spokes only and counted leftovers as problems. It summarises the hub too and counts the leftovers apart; the same
   question then got "none of the clusters has an active problem", with the leftovers to delete.
3. **"The GPU is completely idle"** next to 59 tokens/s: the samples come every 30 s and the model did not know that
   its own answers are the load. `gpu_metrics` says both now.
4. A header too long for the badges, and nested lists shown as text: a shorter subtitle (the full text on hover),
   lists with indentation.

Measured on 2026-12-26: `fleet` in ~0.2 s, a tool on spoke03 through the cluster-proxy in 0.1 to 0.25 s, the data of
the panel (6 range queries, 12 instant ones) in ~0.15 s; the GPU idle at 21-23 W and 41-50 °C, at 100 % and 190 W
while the chat answers, up to 59 tokens/s.

[![The troubleshooter with the fleet and the GPU panel](../docs/images/openshift-ai/25-troubleshooter-fleet-gpu.png)](../docs/videos/25-troubleshooter-fleet-gpu.webm)

*A health check, then "Which cluster of the fleet has a problem?", "Diagnose spoke03" and "How busy is the GPU of the
hub?", the GPU panel open ([25-troubleshooter-fleet-gpu.webm](../docs/videos/25-troubleshooter-fleet-gpu.webm),
`node record-wui.js chat`)*

### Step 86. Why the KV cache stays low, and the metrics of vLLM every 2 s

The panel of Step 85 showed the KV cache near 0 %, with rare peaks around 12 %. Measured on 2026-12-26, nothing is
wrong:

| Fact | Number | How it was measured |
| --- | --- | --- |
| Size of the KV cache | 1,133 blocks of 16 tokens = **18,128 tokens** | `vllm:cache_config_info` (`num_gpu_blocks`, `block_size`) |
| A question of the chat, first round (system prompt + 14 tools) | 1,946 prompt tokens | `usage.prompt_tokens` of a request with `max_tokens: 1` |
| A health check (system prompt + 11 facts) | 2,024 prompt tokens | same |
| One health check, 600 tokens out | peak **14.5 %** (2,626 tokens), 5.5 s | `/metrics` of vLLM read every 0.3 s during the request |
| Four health checks at once | peak **24.6 %** (4,452 tokens), not 58 % | same: prefix caching shares the 2,024 tokens of the identical prompt; each request adds its own ~600 |
| Prompt tokens served from the prefix cache | **79 %** (99,248 of 125,734) | `vllm:prefix_cache_hits_total` / `vllm:prefix_cache_queries_total` |
| Scrape of vLLM by Prometheus | every **30 s** (user workload monitoring; the ServiceMonitor `qwen3-4b-metrics` sets none) | `prometheus/user-workload` `scrapeInterval` |

A request of the troubleshooter takes a seventh of the cache for 2 to 7 s; a scrape every 30 s catches it about one
time in five and seldom at its peak; the blocks of a finished request stay cached for reuse but count as free, so the
gauge falls back to 0 between requests. The cache fills with many users at once or long contexts (a conversation sends
up to 10 messages plus tool results, ~10k tokens): four to six of those would fill 18k tokens, then requests wait.

**The metrics of vLLM every 2 s.** The interval of the ServiceMonitor belongs to OpenShift AI (a change would be put
back), so the app reads `/metrics` of vLLM itself, every 2 s, through the relay of the spoke with the token of the
model (55 KiB in 0.04 s): KV cache, requests running and waiting, and tokens/s from the difference of
`vllm:generation_tokens_total` between two samples. The last hour stays in memory; `/api/gpu/live` gives it to the page,
which polls it every 2 s. For 15 min and 1 h, **Generated tokens**, **KV cache used** and the new **Requests running**
come from these samples (titled "every 2 s, from vLLM"), with the tiles; beyond 1 h, from Prometheus (titled so); a chart
under the pointer is not redrawn, so its tooltip stays. `gpu_metrics` gives the chat the 2 s peaks too.

What it shows: every answer of the chat as its own spike, up to **111 tokens/s** (Prometheus said 59) and **23.3 %** of
KV cache for one request. The GPU utilization of the DCGM exporter stays at Prometheus every 30 s (the exporter is not
reachable from the spoke): it misses the short answers the same way, side by side with the 2 s charts.

One more try: a question ended empty, `(stopped after 6 rounds of tool calls)`: the model called one tool per round and
reached the limit before answering (two later runs of the same question needed five). After the last round (8 now)
the app asks for the answer without tools, with the facts collected: an answer always comes.

[![The live charts of vLLM](../docs/images/openshift-ai/26-troubleshooter-live-vllm.png)](../docs/videos/26-troubleshooter-live-vllm.webm)

*Tokens/s, KV cache and requests every 2 s, one spike per answer; GPU utilization from Prometheus every 30 s, flat
([26-troubleshooter-live-vllm.webm](../docs/videos/26-troubleshooter-live-vllm.webm))*

### Step 87. The troubleshooter acts, when you approve

The troubleshooter can now fix some of what it finds. It **proposes**, the operator **approves** in the page, the app
**runs** the action and **verifies** it on the cluster. Nothing changes without a click.

```bash
demos/hub-troubleshooter/run.sh spoke03               # installs the actions too
demos/hub-troubleshooter/run.sh spoke03 --read-only   # takes them away again: accounts, tokens, buttons
python3 demos/hub-troubleshooter/test_actions.py      # offline tests of the approval logic
```

| Action | What it does | Verified by |
| --- | --- | --- |
| `clean_leftover_pods` | deletes the Failed or Evicted pods whose Deployment is fully ready | the pods are gone |
| `restart_pod` | deletes one pod that a ReplicaSet, StatefulSet or DaemonSet puts back | a new pod is ready (150 s at most) |
| `refresh_argocd_app` | hard refresh of an Argo CD Application of the hub | it is Synced and Healthy |
| `reload_argocd_schema` | restarts the Argo CD controller, then refreshes the Applications `Unknown` with `parseableType` (part 14) | they are Synced and Healthy |

**Where the proposals come from.** The button **Find fixes** looks at the hub and at each available spoke for the problems
with a known fix: leftover pods, the Argo CD schema and the OpenShift AI module `ogx` stuck after a reboot (part 14). It is
code only, so it works when the model is down. The **health check** shows the same proposals under its report. In the chat,
the model calls `known_fixes` or `propose_action`. Each card gives the reason, the effect and the exact `oc` commands.

**What keeps it safe.**

| Layer | Limit |
| --- | --- |
| The model | picks an action in the list and names a target; it never runs anything. The app checks the target on the live cluster first |
| The approval | valid 15 min, once, for the user who asked; the target is checked again when it runs (the uid of the pod: a pod replaced meanwhile is not deleted) |
| A second identity | ServiceAccount `troubleshooter-actions` on the hub, ManagedServiceAccount `hub-troubleshooter-actions` on each spoke. The tools of the model keep the read-only one |
| RBAC | `delete` pods; on the hub also `get` and `patch` Applications. No Secret (but the token of each spoke), no create, no exec |
| Admission policies | on the API itself, whatever the app asks: no pod of the control plane, network or storage, no pod without a controller, on an Application only the refresh annotation ([hub/actions.yaml](demos/hub-troubleshooter/hub/actions.yaml), [hub/spoke-guard.yaml](demos/hub-troubleshooter/hub/spoke-guard.yaml)) |
| The page | admins and editors of the namespace only (viewers no longer); the app listens on 127.0.0.1, so no pod gets around the login; a request from another site is refused |
| The log | who approved what, the commands, the result: `oc -n hub-troubleshooter logs deploy/hub-troubleshooter -c app \| grep ^ACTION` on the spoke. It goes with the pod; the audit log of each API keeps the calls of the account |

**Not covered.** Starting a VM or restoring the VLANs of a host: the app reaches the APIs of the clusters, not the hosts
(`scripts/lab-health.sh`, part 12). When the spoke that runs the app is down, so is the app.

What it took:

1. **The write access without its guard.** One ManifestWork held the admission policy and the RBAC; the work agent of ACM
   may not write admission policies, so it applied the RBAC alone. `run.sh` now applies the policy first, with the
   kubeconfig of the spoke (`kube/config-<spoke>`), and checks that it refuses a pod of the control plane. Without it, the
   spoke gets no write access.
2. **"Has been successfully restarted"**, written by the model before any approval. The answer now ends as soon as a
   proposal is shown, with a sentence of the code: *Nothing has changed yet*.
3. **"Restart etcd" answered by an offer to clean pods.** A rule tells the model to refuse and to propose nothing instead.
4. **A spoke "Degraded, 17 pods with problems"** an hour after its reboot: restarts long over. A restart counts now only
   when the container is not ready, or ready for less than 15 min.

5. **"The pod openshift-gitops-repo-server does not exist"**: pod names end with a generated suffix, and the model had no
   tool to look them up. `find_pods` finds them from a part of the name, `pod_details` and `pod_logs` answer a wrong name
   with the pods it may mean, and `restart_pod` takes a part of a name when one running pod only has it (several: refused,
   with the list). The card shows the exact name: **read it before you approve**. The model may pick one of two similar
   pods (`ogx` on a spoke has two), and it sometimes miscopies the suffix in its text; the card comes from the cluster.
6. **"[Action proposed]" and no button**: the model wrote it without calling the tool, or refused to restart a healthy pod.
   A reminder in words was not enough: the code asks one more time with the call of `propose_action` forced
   (`tool_choice`). Refused by the checks, the answer ends with *No action was proposed and nothing has changed*.

Checked on 2026-12-26: a pod restart (6 s) and a leftover cleanup on spoke03, in a test namespace, proposed by the model
and approved; every protected namespace that has a pod refused to the account by a dry run (13 on the hub, 14 on spoke03);
on an Application a refresh accepted, and a change of source, sync, label, annotation, finalizer or status refused; the
buttons in a browser, with simulated clusters. `reload_argocd_schema` and the `ogx` fix were not run through the app: the
faults were already repaired by hand, with the same steps.

### How it works: who talks to whom

| From | To | How | Trust |
| --- | --- | --- | --- |
| Workbench, OGX server of the playground (spoke) | relay `hub-qwen3-4b:8080` (same project) | HTTP inside the spoke | none needed |
| Relay (spoke) | Route of the hub, 443 | HTTPS, SNI `qwen3-4b-gpu-models.apps.hub-cluster.lab.test` | CA of the ingress of the hub (ConfigMap `hub-ingress-ca`) |
| Router of the hub | proxy + vLLM (pod of `qwen3-4b`) | reencrypt | cluster CA of the hub |
| Proxy (hub) | API of the hub | TokenReview, SubjectAccessReview: may the token `get` the InferenceService? | Role `qwen3-4b-view` of `spoke-clients` |

Revoke the access of the spokes: delete the Secret `spoke-clients-token` on the hub (a new token comes on the next
apply, then `run.sh` for each spoke). The relay is not the only way: putting the CA of the hub into
`trustedCABundle.customCABundle` of the DSCInitialization of the spokes (policy `sno-rhoai`, through Git) makes every
component of their OpenShift AI trust the hub, the workbench, OGX and the dashboard included, and the relay
disappears. It needs a change of the policy and its rollout; the relay needs nothing outside the project.

### Troubleshooting the model of the hub

| Symptom | Cause | Fix |
| --- | --- | --- |
| `qwen3-4b` in `CrashLoopBackOff`: `2.25 GiB KV cache is needed, which is larger than the available KV cache memory (2.1 GiB)` | `--gpu-memory-utilization=0.90` leaves too little for 16,384 tokens on 8 GB | `0.95` (the GPU serves this model only), or a smaller `--max-model-len` |
| Dry run of `hub/`: `hardware profile "nvidia-gpu-small" not found` | The webhook of the InferenceService checks the profile; a dry run creates nothing | Apply for real, project first |
| A second `qwen3-4b` in `default` | `oc apply -f inference.yaml` alone: the file has no namespace | `oc apply -k demos/hub-gpu-model/hub` |
| Workbench refused: `connection-notebook.opendatahub.io denied the request` | The connection Secret does not exist yet | Create the connection first (`run.sh` does) |
| 401 from the hub | No token, an old one (Secret recreated), or the workbench started before the connection changed | `run.sh` again, then restart the workbench |
| `CERTIFICATE_VERIFY_FAILED` from the spoke | The spoke does not trust the ingress CA of the hub | Through the relay, or with `/etc/hub-ca/hub-ingress-ca.crt` |
| Gen AI Studio: *Verification failed*, status *Unknown* | The check of the dashboard, not the endpoint | Use the playground; the answers come |
| The pages of the hub dashboard covered by *Welcome to OpenShift AI 3.6* | First visit | Close (the script does) |
| No more than ~2.9 CPU of requests left on the hub | ACM, MCE, GitOps and OpenShift AI on 16 vCPU | Keep the requests of the model server small (the GPU does the work) |
| Troubleshooter: 403 on the page | Not logged in, or the user may not `get` the Secrets of `hub-troubleshooter` (a viewer may not, since Step 87) | Log in with OpenShift; give the user admin of the namespace |
| Troubleshooter: `hub API KO` or `model KO` at the top | Token Secret recreated on the hub, relay of `hub-gpu-model` missing, model not Ready | `demos/hub-troubleshooter/run.sh <spoke>` again (after `demos/hub-gpu-model/run.sh <spoke>`); the title of the badge gives the error |
| Troubleshooter: an answer stops after 30 s | The default timeout of the router | The Route has `haproxy.router.openshift.io/timeout: 300s` |
| Troubleshooter: a wrong diagnosis | A 4B model fills the gaps of its facts | Open the tool results under the answer; improve the tool that lacked the fact (Step 84, tries 3 and 5) |
| Troubleshooter: `no read access to the cluster <name> through ACM` | No ManagedServiceAccount `hub-troubleshooter` for that cluster yet (a new spoke) | `demos/hub-troubleshooter/run.sh <spoke>` again: it prepares every managed cluster |
| Troubleshooter: a spoke answers 403 through the cluster-proxy | The ManifestWork `hub-troubleshooter-read` is not applied on it | `oc -n <cluster> get manifestwork hub-troubleshooter-read -o yaml` (conditions Applied, Available) |
| Troubleshooter: no button **Find fixes**, *read only* in the header | Installed with `--read-only`, or no token of the actions | `demos/hub-troubleshooter/run.sh <spoke>` |
| `run.sh`: `actions OFF, the admission policy is not in force` | No `kube/config-<spoke>` for that spoke, or no admin right in it | `scripts/spoke-credentials.sh <spoke>`, then `run.sh` again |
| Troubleshooter: *this proposal has expired or is not yours* | Older than 15 min, already used, or the app restarted | Ask again: the proposal is made from the current state |
| GPU panel: `metrics unavailable`, or empty charts | No `cluster-monitoring-view` for the ServiceAccount, or the DCGM metrics under other names | `oc apply -f demos/hub-troubleshooter/hub/access.yaml`; `count by (__name__)({__name__=~"DCGM.*"})` in the console of the hub |
| GPU panel: KV cache and tokens/s near 0, rare small peaks | Short requests and a scrape every 30 s (Step 86) | The 2 s charts of the panel (15 min, 1 h); `/api/gpu/live` in the app |
| GPU panel: the 2 s charts say "Prometheus" | No sample of vLLM yet, or `/metrics` of vLLM not readable through the relay | `curl` `/api/gpu/live` in the pod: its `error` field |

---

## 25. A spoke with its own GPU, one S3 for all

Part 24 put a small model on the GPU of the hub. Here a **third host** joins the lab with a **GeForce RTX 5080** (16 GB) and
runs one spoke, **spoke04**, with its own OpenShift AI. And the object storage stops being a thing of each cluster: the
S3 of spoke03 serves the three of them. Run on 2026-12-27.

```
 192.168.8.80              192.168.8.83                      192.168.8.82
 hub-cluster (RTX 3070)    spoke03                           spoke04 (RTX 5080)
   gpu-models ───────────>   NooBaa, Route s3-openshift-  <───── gpu-models: vLLM, Qwen3 14B
   Secret s3-shared          storage.apps.spoke03.lab.test        Secret s3-shared
```

| Item | Value |
| --- | --- |
| GPU host | `192.168.8.82`, Ryzen 9 3900X (24 threads), 60 GiB, Ubuntu 26.04, netplan |
| spoke04 | SNO, `192.168.8.43`, one NIC, OpenShift 5.0.4, 22 vCPU / 50 GiB (pinned by VFIO), disks 200 + 150 GiB, q35 |
| Profile | `sno-rhoai-gpu`: LVM Storage, NFD, NVIDIA GPU Operator, OpenShift AI 3.6 (`stable-3.x`: dashboard, workbenches, KServe) |
| Not on spoke04 | ODF, pipelines, model registry, Gen AI Studio: they stay on spoke03 |

### Step 88. Prepare the host

`scripts/lab-hosts.py prepare <host> --apply --network --gpu`, a reboot, then the same command again. By hand:

The GPU goes to the VM at boot: the host keeps no display (SSH only). The method is the one of
[docs/16](../docs/16-gpu-passthrough.md); `host-pci-passthrough.sh` also handles Ubuntu (initramfs-tools, `update-grub`).
Copy `scripts/`, `terraform/network/` and `ztp/lab/` of this repository to `/opt/assisted-installer-deepdive` of the host, then there:

```bash
cat > config/local.env <<'E'
PCI_PASSTHROUGH="0000:2b:00.0 0000:2b:00.1"
PCI_PASSTHROUGH_VM=spoke04-node0
E
terraform/network/lan-bridge-netplan.sh enp42s0              # br0, rolls back by itself after 5 min unless:
terraform/network/lan-bridge-netplan.sh --confirm enp42s0    # from a new SSH session
scripts/host-pci-passthrough.sh setup && systemctl reboot
scripts/host-pci-passthrough.sh status                       # driver vfio-pci, 16GT/s x16, 0 PCIe errors
```

- `lab-net` is a libvirt network in mode `bridge` on `br0` (Step 36).
- The host must resolve `lab.test`: sushy-tools downloads the discovery ISO from a Route of the hub.
  `/etc/systemd/resolved.conf.d/lab.conf`: `DNS=192.168.8.83`, `Domains=~lab.test`.
- A direct x16 slot needs no cap of the link speed, unlike the OCuLink dock of the hub.

### Step 89. The VM, its BMC, DNS, secrets

From the spokes host. Terraform drives the libvirt of the other host over SSH (`libvirt_uri` in the tfvars):

```bash
terraform -chdir=lab/terraform/spoke workspace select -or-create spoke04
terraform -chdir=lab/terraform/spoke apply -var-file=spoke04.tfvars
cp lab/dnsmasq-spoke04.conf /etc/dnsmasq.d/ztp-spoke04.conf && systemctl restart dnsmasq
scripts/create-spoke-secrets.sh spoke04
```

On the GPU host: copy `/etc/sushy/bmc-password` of the spokes host to the same path first (the Secret of the hub is made from
that file), install `htpasswd` (`apache2-utils`), then `SUSHY_LISTEN_IP=192.168.8.82 lab/setup-sushy.sh spoke04-node0`.

### Step 90. The cluster and its profile in Git

[siteconfig/spoke04](siteconfig/spoke04) and [policies/sno-rhoai-gpu.yaml](policies/sno-rhoai-gpu.yaml), merged by a pull
request. The cluster is installed directly at 5.0.4, so its profile has no update policy.

| Time after the merge was synced | What |
| --- | --- |
| +8 min | inspection done |
| +14 min | installation started |
| +20 min | node rebooted on its disk |
| +51 min | cluster installed, ACM Available |
| +56 min | TALM finished the six policies (`ztp-done`) |
| +57 min | GPU usable, `sno-gpu-driver` really compliant |

**The driver.** On OpenShift 5.0 (RHCOS 10.2) the RHEL 9 driver pinned by the GPU Operator CSV fails:
[clusterpolicy.yaml](policies/source-crs/gpu/clusterpolicy.yaml) uses the same override as the hub
(`nvcr.io/nvidia/driver` `615.71.10`, which resolves to `-rhel10`, [docs/16](../docs/16-gpu-passthrough.md)).

**A readiness check that lies.** `sno-gpu-driver` was `Compliant` 30 s after its start, with no driver: the `ClusterPolicy`
says `ready` as long as no node has the label of NFD, that is before NFD has looked at the node. TALM went on to the next wave.
The policy now also checks the GPU itself, `nvidia.com/gpu: "1"` in the status of the node
([gpu-allocatable.yaml](policies/source-crs/gpu/gpu-allocatable.yaml)). Not yet seen at an installation: rendered and accepted
by the hub, on a cluster where the GPU was already there.

### Step 91. The shared S3

One cluster runs the object storage, the others are clients:

```bash
scripts/shared-s3.sh hub-cluster gpu-models      # a bucket on spoke03, the connection s3-shared in the project
scripts/shared-s3.sh spoke04 gpu-models
```

Each project gets its own bucket and keys (an ObjectBucketClaim in the namespace `shared-s3` of spoke03). The clients trust the
ingress CA of spoke03 through `trustedCABundle.customCABundle` of their DSCInitialization; OpenShift AI gives it to KServe
(`cabundle_configmap` in the Secret `storage-config`). It is a new one each time spoke03 is installed, so it is not in
Git: `scripts/shared-s3-ca.sh` reads it from spoke03 and gives it to the hub, and to the GPU spokes through the policy
`shared-s3-ca`. `--check` compares.

What it costs: **when spoke03 is off, no cluster has S3**, and a model read from S3 does not start again until it is back (a
model already running goes on: its weights are in the GPU). The storage is the 50 GiB volume of NooBaa on spoke03.

### Step 92. A 14B model on the GPU, from the shared S3

```bash
demos/spoke-gpu-model/run.sh spoke04
```

[demos/spoke-gpu-model](demos/spoke-gpu-model): the bucket, a Job that copies `RedHatAI/Qwen3-14B-quantized.w4a16` at a pinned
commit from Hugging Face to it, then the InferenceService `qwen3-14b` (`storage.key: s3-shared`) behind a token.
Why this one for 16 GB: 9.9 GB of 4-bit weights, and 160 KiB of KV cache per token, so 2.5 GiB for 16,384 tokens.

**Measured** (2026-12-27):

| What | Value |
| --- | --- |
| Hugging Face to the bucket, 9.9 GB | 2 min 29 s |
| Bucket to spoke04 (storage-initializer) | 39 s, ~250 MB/s over the LAN |
| First start, from the InferenceService to Ready | 8 min 53 s (the vLLM image is pulled; engine warm-up 3 min 18 s) |
| Memory of the GPU | weights 9.39 GiB, KV cache 2.59 GiB: 16,960 tokens, one request of the full context at a time |
| Speed, one request, 600 tokens | 92 tokens/s |
| GPU under load | 240 W, 51 °C, PCIe gen 4 x16, no `Xid` in the guest, no PCIe error on the host |
| Without a token | HTTP 401 |

The KV cache just holds one full context: for several long requests at once, lower `--max-model-len`.

### Step 93. The troubleshooter asks this model first

The troubleshooter of part 24 runs on spoke03 and diagnoses the hub, with a model that was **on the hub**: a problem of its
GPU took the assistant away too. It now asks `qwen3-14b` on spoke04, and `qwen3-4b` on the hub when spoke04 does not answer:

```bash
demos/hub-troubleshooter/run.sh spoke03                  # LLM_SPOKE=none: the model of the hub only, as before
```

The same questions to both models, through the app, on the live lab (9 different questions, 5 of them asked twice):

| | Qwen3 4B, hub | Qwen3 14B, spoke04, no thinking |
| --- | --- | --- |
| Typical answer | 2 to 4 s | 1 to 4 s (with thinking: up to 31 s) |
| Wrong | said that a pod that exists does not; gave a guess as the cause of a restart, twice | guessed the name of a container and gave up, twice; announced a check and stopped |

The 14B is not clearly better: the reason to use it is that it does not depend on the hub. Its two faults were corrected in the
app, not in the prompt: a wrong container name now returns the right names and the log, the overview names the pods with a
problem, and an answer that only announces a check is sent back once.

Failover, measured with an address where nothing answers: 5.6 s for the first question, 1.0 s for the next ones (a model that
failed is left alone for 30 s). An answer that has begun is never continued by the other model. The page shows which model
answered. When the **API** of the hub is down, no model helps: the tools read through it.

**The GPU panel follows the model that answers**: *GPU in use: spoke04*, RTX 5080, and *the hub (backup)*, RTX 3070, as soon as the
model of spoke04 or its metrics stop answering. The tool `gpu_metrics` gives both GPUs. The metrics of spoke04 come from its own
Thanos querier, with the token ACM keeps for the troubleshooter and the read-only role `cluster-monitoring-view`
([hub/spoke-monitoring.yaml](demos/hub-troubleshooter/hub/spoke-monitoring.yaml), on `LLM_SPOKE` only). User workload monitoring is off on
spoke04: tokens, KV cache and requests exist there only for the last hour, sampled by the app; the panel says so on 6 h.

### Step 94. Do it again, without inventing

What had to be improvised for spoke04 is now a script, and the skills ([skills/](../skills)) say when to use it:

| Script | Replaces |
| --- | --- |
| [scripts/spoke-preflight.py](scripts/spoke-preflight.py) `<spoke>` | checking by hand addresses, DNS, BMC, Secrets, memory before the merge (a MAC address of hci01 had been given to spoke04) |
| [scripts/spoke-wait.sh](scripts/spoke-wait.sh) `<spoke>` | a polling loop written each time: this one ends, 0 done, 1 failed, 2 stalled, and names the layer to look at |
| [scripts/render-policies.sh](scripts/render-policies.sh) `--check` | installing the PolicyGenerator plugin to see what Argo CD will render |
| [scripts/build-next.sh](scripts/build-next.sh) | knowing the order of the whole construction: it finds the first stage that is not done, from the hosts to the applications, and names its command |
| [scripts/clean-leftover-pods.sh](scripts/clean-leftover-pods.sh) `[--dry-run]` | deleting by hand the failed pods left by an installation or a reboot; it keeps those whose owner is not healthy, those without owner and the Jobs of users |
| [scripts/new-spoke.sh](scripts/new-spoke.sh) `<spoke> --ip ... --host ...` | copying the files of spoke04 and replacing names, addresses and PCI functions by hand |
| [scripts/apply-policies.sh](scripts/apply-policies.sh) `<spoke>` | writing a ClusterGroupUpgrade (part 13) after a change of policies |
| [../scripts/detached.sh](../scripts/detached.sh) `<log> <command>` | `nohup` typed by hand: an agent wrote `EXIT_CODE=0` in the log before the installation had begun |
| [scripts/catalog-channels.sh](scripts/catalog-channels.sh) `<5.0>` | guessing if the operators of a policy exist for another OpenShift version |
| [../skills/check-skills.sh](../skills/check-skills.sh) | skills that name files that no longer exist |

`spoke-wait.sh` was tested on an installed spoke and with a simulated hub that fails or stalls, not yet during an installation;
`apply-policies.sh` up to the server-side dry run: every policy was Compliant that day.

### Step 95. The troubleshooter reads the reports of Red Hat Insights

Every 2 hours OpenShift sends data on its configuration to Red Hat and gets back the known problems that apply to it. The tool `insights`
reads the report **that each cluster already holds** (`InsightsOperator`): the troubleshooter sends nothing to Red Hat. It is part of the
health check, or ask: *Does Red Hat Insights know a problem on a cluster?*

| Answer of the tool | Meaning |
| --- | --- |
| `report 21m old, no known problem` | analysed, nothing found |
| `2 recommendation(s)` | the worst first, with the risk (Low to Critical) and the link to the fix |
| `NO REPORT` | **not analysed**: not the same as healthy. Normal on a new cluster or without Internet access |
| `OLD` | no new report for more than 6 h: is console.redhat.com reachable? |
| `UNKNOWN` | the cluster did not answer |

It does not see an incident: a report can be 2 hours old. On 2026-12-27 the hub and spoke03 had no known problem, and spoke04 no report, its
first gathering having failed during the installation. A recommendation could therefore only be tested with an invented one.

Two faults found by asking the live app, both corrected in the tool: with a choice of cluster, the model read the hub only and
answered for all, so the tool always gives every cluster; for the missing report it invented `oc` commands, so the tool now says that
there is nothing to run.

```bash
demos/hub-troubleshooter/ask.sh spoke03 --facts insights                            # what the tool returns, without the model
demos/hub-troubleshooter/ask.sh spoke03 "Does Red Hat Insights know a problem on a cluster?"
```

### Troubleshooting spoke04

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Agent` `insufficient`: `Host couldn't synchronize with any NTP server` | chronyd of the discovery image has just started | Wait: about a minute |
| Installation at 80% for 28 min, `installer-*` pods in `Error`, API timeouts | The API answered too slowly at the start; cause not found (host idle, disk fast) | None needed: the operators retried |
| `nvidia-driver-daemonset`: `ErrImagePull ... tls: bad record MAC` | A download damaged on the way, seen once; checksums over the LAN and a short memory test found nothing | The kubelet retries. If it comes back: memtest86+ on the host (non-ECC memory) |
| `clusterpolicy` `notReady`: `failed calling webhook servicemonitor-injector.opendatahub.io` | The operator of OpenShift AI is still starting | Wait |
| `sno-gpu-driver` compliant and no GPU | See Step 90 | The check of the node |
