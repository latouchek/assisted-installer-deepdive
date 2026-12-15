---
name: ztp-lab
description: "Install, replace, watch, debug and remove OpenShift spoke clusters, their configuration and their workloads with GitOps Zero Touch Provisioning on the local KVM lab: a SNO hub (ACM, MCE, SiteConfig, TALM, OpenShift GitOps) installs spokes described in Git (ClusterInstance) on libvirt VMs whose BMC is emulated by sushy-tools, then applies their configuration with PolicyGenerator policies in TALM waves (LVM Storage, OpenShift AI or Open Data Hub, S3 object storage), connected or disconnected (mirror registry, Gitea, no Internet for the VMs), with OpenShift or with OKD only (stolostron, Open Data Hub, NooBaa), and a hyperconverged cluster of three nodes (ODF Ceph, OpenShift Virtualization, VMs on the VLANs of the trunk). Use when asked to prepare the ZTP hub, add/replace/remove a spoke, change a spoke's version or configuration, follow or debug a ZTP installation, check policies, or create OpenShift AI projects, connections and workbenches on a spoke through the API."
version: 2.8.0
author: assisted-installer-deepdive
platforms: [linux]
prerequisites:
  commands: [oc, terraform, virsh, curl, jq, git, dig, htpasswd, podman]
metadata:
  hermes:
    tags: [OpenShift, ZTP, GitOps, ACM, MCE, SiteConfig, ClusterInstance, TALM, PolicyGenerator, ArgoCD, metal3, Redfish, sushy-tools, KVM, OpenShiftAI, RHOAI, ODF, NooBaa, S3, OKD, stolostron, OpenDataHub, HCI, ODF, Ceph, OpenShiftVirtualization, KubeVirt]
    category: devops
    related_skills: [assisted-installer-lab]
---

# GitOps ZTP lab (hub SNO + spokes on KVM)

Drives the GitOps ZTP part of the `assisted-installer-deepdive` repository, folder `ztp/`. The hub is the
SNO of the same repository (skill `assisted-installer-lab`, profile `sno-hub`); this skill starts once the
hub exists.

## Hard rules (read first; they apply to every procedure below)
1. **Git: never commit on `main`, never push `main`, never merge.** Every change of the repository goes on a branch
   and a pull request that the user merges:
   `git switch -c <topic> origin/main`, edit, `git add <files>`, `git commit`, then, with the user's agreement,
   `git push -u origin <topic>` and `gh pr create --base main`. Without agreement, leave the work committed on the
   branch and say so. Never leave files uncommitted on `main`, and never tell the user to push to `main`.
2. **Secrets: never print or commit them** (passwords, keys, tokens, kubeconfigs: `credentials/`, `kube/`,
   `/etc/ztp-lab/llm-api-key`, `/etc/sushy/bmc-password`). Say where they are.
3. **Ask before destroying** (VM, cluster, namespace, workspace, user) or changing a file of the host.
4. **Never claim a check you did not run.** If a tool is missing (`helm` is not installed on the hosts), say what
   was not verified. Report with numbers; separate what you checked (cite the command) from what you assume.
5. **Never edit the `status` of a resource**, never patch a policy to make it compliant: fix the cause or report.
6. **The remote LLM is shared**: a few requests, one after the other, no load test; never connect to its machine.

**Source of truth = the repo** (`ztp/README.md`, `ztp/scripts/`, `ztp/hub/`, `ztp/siteconfig/`, `ztp/policies/`,
`ztp/lab/`). This skill orchestrates them; do not rewrite them unless you have to. `REPO_DIR` = the directory
two levels above this file after resolving symlinks; the ZTP files are in `$REPO_DIR/ztp`:
```bash
REPO_DIR=$(cd "$(dirname "$(readlink -f <path of this SKILL.md>)")/../.." && pwd)
ZTP_DIR=$REPO_DIR/ztp
export KUBECONFIG=$REPO_DIR/kube/config-hub-cluster     # the hub
```
Run everything from `$ZTP_DIR`, as root (the paths below, `scripts/`, `siteconfig/`, `policies/`, are relative to it).

## Lab constants

| Item | Value |
| --- | --- |
| Hosts | two, on the LAN `192.168.8.0/24` (router `192.168.8.1`), `lab-net` bridged on `br0` on both (README part 16): **hub host** `192.168.8.80` (VM `sno-hub`, its Assisted Installer, `/opt/assisted-installer-deepdive` with `config/local.env`, reached with `ssh root@192.168.8.80`); **spokes host** `192.168.8.83` (spoke VMs, sushy-tools, this repo, the credentials). Run this skill on the spokes host |
| Hub | SNO `hub-cluster.lab.test`, VM `sno-hub` on the hub host, `192.168.8.41`, OpenShift 5.0.1, 16 vCPU / 48 GiB, ACM 5.0 (`release-5.0`), GitOps `gitops-1.22`, TALM `stable` |
| Spokes | one at a time. `spoke01` = `10.17.3.30`, OpenShift 5.0.1, profile `sno-odh` (removed, folder kept, line commented); `spoke02` = `10.17.3.31`, OpenShift 4.22.22, `sno-rhoai` (removed, folder kept); `spoke03` = the network of the hub: `ens3` `192.168.8.42` (lab-net bridged on the LAN, MAC `ba:bb:cc:11:92:20`, gateway the router, DNS and NTP `192.168.8.83`), `bond2` = `ens4`+`ens5` active-backup on the trunk `osp-trunk-network`/`vlan-all` with VLAN 21 `10.21.0.42` (added by policy), `ens6` `192.168.122.32` (rhoso-ctlplane); labels `ztp-profile=sno-rhoai` + `ztp-network=bond2-trunk`, OpenShift 4.22.22, OpenShift AI 3.6 Early Access (channel `beta`); workloads `rhoai-demo` and `rag-demo` in parts 10-11, none since part 21 (label `ztp-workloads` commented out; demo projects of README part 21 instead). VMs `<spoke>-node0` on the spokes host, 16 vCPU / 48 GiB (spoke03: 28 vCPU / 96 GiB), disks vda 120 GiB + vdb 100 GiB (LVM) |
| Hyperconverged cluster | `hci01` (README parts 19-20; removed in part 21, commented out in `siteconfig/kustomization.yaml`, VMs destroyed; spoke03 is back): OpenShift 4.22.22, 3 nodes `hci01-node{0,1,2}` of 16 vCPU (12 in part 19) / 40 GiB on the spokes host, `192.168.8.31-33`, API VIP `.30`, Ingress VIP `.34`; NICs `ens3` LAN, `ens4` trunk `vlan-all` (bridge `br-trunk`, OVN localnet `trunk`), `ens5` `192.168.122.31-33`; `vdb` 100 GiB = Ceph OSD. Since part 20: labels `ztp-profile=hci-ai`, `ztp-network=hci-trunk`: ODF Ceph + OpenShift AI 3.6 (dashboard `https://rh-ai.apps.hci01.lab.test`, project `demo-ai`), registry on CephFS, no OpenShift Virtualization (part 19 had `ztp-profile=hci`, `ztp-workloads=vm-demo`, VM `fedora-vlan22` on VLAN 22). Credentials `kube/config-hci01`, `credentials/pwd-hci01`. Needs KSM on the spokes host (`lab/ksm-lab.conf`) |
| BMC | sushy-tools on the spokes host (service `sushy-tools`, Quadlet), `http://192.168.8.83:8100` (`SUSHY_LISTEN_IP=192.168.8.83 lab/setup-sushy.sh <vm>`), user `admin`, password `/etc/sushy/bmc-password` (never print it). Address in Git: `redfish-virtualmedia+http://192.168.8.83:8100/redfish/v1/Systems/<vm-name>` |
| DNS | dnsmasq on each host (`lab/two-hosts/`): the hub host answers for `hub-cluster.lab.test`, the spokes host for the spokes (`/etc/dnsmasq.d/ztp-<spoke>.conf`) and forwards `hub-cluster` to the hub host. Laptop: `lab/two-hosts/dnsmasq-laptop.conf` |
| Git | Argo CD Applications `clusters` (`siteconfig/`) and `policies` (`policies/`), repo and branch shown by `oc -n openshift-gitops get applications.argoproj.io -o custom-columns=APP:.metadata.name,REV:.spec.source.targetRevision` |
| Credentials | hub: `/opt/assisted-installer-deepdive/kube/config-hub-cluster`, `.../credentials/pwd-hub-cluster`; spokes, same place and names: `kube/config-<spoke>`, `credentials/pwd-<spoke>`, written by `scripts/spoke-credentials.sh <spoke>` from the Secrets `<spoke>-admin-kubeconfig` / `<spoke>-admin-password` of the hub (run it after each install, `--remove` after a removal). Never print the passwords |
| Disconnected lab | README part 17 and deepdive `docs/14-disconnected.md`. Mode of the lab: `oc -n openshift-gitops get applications.argoproj.io clusters -o jsonpath='{.spec.source.repoURL} {.spec.source.path}'` = `http://git.lab.test:3000/... ztp/siteconfig-disconnected` means disconnected. Then: images from Quay `registry.lab.test:8443/mirror`, ISOs `http://images.lab.test`, Git = Gitea mirror of GitHub (refreshed every 10 min, `mirror-sync` to force), the VMs reach the LAN only (boundary `airgap-boundary.sh` on both hosts), spoke pull secret `/opt/airgap/auth.json`, folders `siteconfig-disconnected/` and `policies-disconnected/`, workloads not deployed (label removed). The disconnected settings (`MIRROR_*`, `ZTP_MIRROR_RESOURCES_DIRS`) are in `config/local.env` of the **hub host** only |
| Memory | the spokes host (128 GiB) runs the spokes only: **one spoke at a time** at 28 vCPU / 96 GiB; stop Ollama (`systemctl stop ollama`) before installing a spoke, after asking. The hub host (93 GiB) runs the hub | The 3 hci01 nodes take 120 GiB: they only fit with KSM on (`grep . /sys/kernel/mm/ksm/{run,pages_sharing}`, ~8.5 GiB saved per node); no other spoke at the same time; a host OOM kills a node VM (`journalctl -k | grep -i 'out of memory'`): `virsh start` it, Ceph recovers by itself |

## Long steps: detached, polled

A spoke takes ~45 min to install and ~10 min for its policies. Never `sleep` for minutes; poll with short
commands:
```bash
scripts/status.sh <spoke>                 # one block per layer: Argo CD, ClusterInstance, BMH, Agent, ACI, ManagedCluster, CGU, policies
```
Normal plateaus: BareMetalHost `inspecting` ~7 min; AgentClusterInstall `finalizing 80%` up to 25 min.

## Procedures

### 0. State of the lab (always first)
```bash
oc get clusterversion; oc get mch -A; oc get managedcluster
oc -n openshift-gitops get applications.argoproj.io
virsh list --all; systemctl is-active sushy-tools; ssh root@192.168.8.80 virsh list --all
```
If the hub is missing: deploy it on the hub host with the skill `assisted-installer-lab` (`ssh root@192.168.8.80`, `cd /opt/assisted-installer-deepdive && scripts/deploy-sno-hub.sh`, ~56 min), then copy `kube/config-hub-cluster` and `credentials/pwd-hub-cluster` to the same paths on the spokes host.

### 1. Prepare the hub (once, idempotent)
`scripts/prepare-hub.sh` (~10 min): operators, MultiClusterHub with SiteConfig, AgentServiceConfig, metal3
Provisioning, PolicyGenerator plugin in Argo CD. Then `scripts/bootstrap-gitops.sh <branch>`
(`GIT_REPO=<fork url>` for a fork). A new OpenShift minor version for spokes needs its ISO in
`hub/agentserviceconfig.yaml` (`osImages`), then `oc apply -f hub/agentserviceconfig.yaml`.

### 1b. Disconnected lab (README part 17), in this order
1. Hub from the mirror: skill `assisted-installer-lab` on the hub host (`scripts/ai-pod.sh restart configmap-disconnected.yml`,
   then `scripts/deploy-sno-hub.sh`), credentials copied to the spokes host.
2. `prepare-hub.sh` **on the hub host** (its `config/local.env` has the mirror settings):
   `ssh root@192.168.8.80 'cd /opt/assisted-installer-deepdive/ztp && KUBECONFIG=../kube/config-hub-cluster scripts/prepare-hub.sh'`.
   Expected: `disconnected: ISOs from http://images.lab.test, mirrors of 20 sources handed to the spokes` and the
   plugin image by digest (`@sha256:`). Without that line the hub would hand no mirror to the spokes: stop and report.
3. Spoke VM, BMC, DNS as in procedure 2 (steps 1-2); secrets with the mirror credentials:
   `PULL_SECRET_FILE=/opt/airgap/auth.json scripts/create-spoke-secrets.sh <spoke>`.
4. Argo CD on Gitea: `GIT_REPO=http://git.lab.test:3000/lab/assisted-installer-deepdive.git SITECONFIG_PATH=ztp/siteconfig-disconnected POLICIES_PATH=ztp/policies-disconnected scripts/bootstrap-gitops.sh <branch>`.
   The branch must exist in Gitea: `git ls-remote http://git.lab.test:3000/lab/assisted-installer-deepdive.git <branch>`;
   force a refresh with `curl -u gitadmin:$(ssh root@192.168.8.80 cat /opt/airgap/gitea-admin-password) -X POST http://git.lab.test:3000/api/v1/repos/lab/assisted-installer-deepdive/mirror-sync`.
5. Watch as usual. Plateaus seen: BMH `inspecting` ~9 min, `provisioning` to Agent `known` ~5 min, installation ~35 min,
   policies (13, one in wave 1: `sno-rhoai-mirror-catalog`). On the spoke, check that the images come from the mirror
   (README Step 45) and that `oc -n openshift-marketplace get catalogsource redhat-operators` is `READY` on the mirror.
6. Start again from nothing: `scripts/wipe-lab.sh --dry-run`, then `scripts/wipe-lab.sh -y` only if the user asked for a
   wipe. It keeps the mirror, Gitea, the network and DNS; the spoke VM must then be created again (procedure 2, step 1,
   and `lab/setup-sushy.sh` for its new UUID).

### 1c. The same lab with OKD (README part 18)
OKD only, no Red Hat product: hub OKD 5.0.0-okd-scos.10 (`scripts/deploy-sno-okd-hub.sh` with the Assisted Installer
started from `configmap-okd.yml`, or `configmap-okd-disconnected.yml`), spoke03 OKD 4.22.0-okd-scos.10.
1. Catalog of the lab: `scripts/build-okd-catalog.sh` (opm, public bundles: stolostron 0.8.2, TALM upstream,
   argocd-operator, Open Data Hub 2.35, NMState) → `registry.lab.test:8443/mirror/okd/okd-lab-operators:v1`.
2. `scripts/prepare-hub.sh`: detects OKD from the version (`*-okd-*`) and uses `hub-okd/` (catalog, CA of the
   registry, ArgoCD instance `openshift-gitops` with Dex and the OpenShift login, image overrides: image service for
   the EROFS root of SCOS, console plugins of the 5.0 line for PatternFly 6). Engine namespace `stolostron-engine`.
   Check the consoles after it: Fleet management pages styled (not raw buttons), Argo CD login page with
   LOG IN VIA OPENSHIFT. A plugin pod in CrashLoopBackOff with `TLS profile watch: Forbidden` = `hub-okd/console-rbac.yaml`
   not applied; Argo CD `has_sso_error` = `oc -n openshift-gitops get secret argocd-secret` without
   `oidc.dex.clientSecret` (Role `okd-lab-argocd-operator-dex-token`); `failed to verify the token` = ConfigMap
   `okd-lab-ingress-ca` missing (README part 18 troubleshooting).
3. Spoke pull secret `/opt/airgap/okd-auth.json` (`fake` + the registry of the lab), then
   `SITECONFIG_PATH=ztp/siteconfig-okd POLICIES_PATH=ztp/policies-okd scripts/bootstrap-gitops.sh main`
   (disconnected: `GIT_REPO=http://git.lab.test:3000/...` and `ztp/siteconfig-okd-disconnected`).
   Labels `ztp-profile=okd-odh`, `ztp-network=okd-bond2-trunk`; 10 policies (LVMS upstream, ODH 2.35, NooBaa 6.0, NMState).
4. Disconnected: `airgap/mirror-okd.sh` (releases with `oc adm release mirror --keep-manifest-list`, catalog and
   `airgap/imageset-okd.yaml`), `SCOS_ISOS=... airgap/setup-images.sh`, OKD block of `config/local.env` of the hub
   host (`MIRROR_RESOURCES_DIR=/opt/airgap/cluster-resources/okd`, `MIRROR_AUTH_FILE=/opt/airgap/okd-auth.json`).
Checks: DSC `Ready` (Open Data Hub 2.35.0), `noobaa` `Ready`, an ObjectBucketClaim on `openshift-storage.noobaa.io`
bound. Known issues and fixes: README part 18 troubleshooting table (read it before debugging an OKD spoke).

### 1d. Hyperconverged cluster hci01 (README part 19)
Three nodes, ODF Ceph on local disks, OpenShift Virtualization, VMs on the trunk. In order:
1. VMs: one terraform workspace per node (`lab/terraform/spoke/hci01-node{0,1,2}.tfvars`); BMCs:
   `SUSHY_LISTEN_IP=192.168.8.83 lab/setup-sushy.sh hci01-node0 hci01-node1 hci01-node2` **in one call** (a second
   call replaces the list: BMH `registration error ... 'NotFound'`); DNS `lab/dnsmasq-hci01.conf`; KSM `lab/ksm-lab.conf`.
2. `scripts/create-spoke-secrets.sh hci01`, line `- hci01` in `siteconfig/kustomization.yaml`, branch + PR (hard rule 1); after the merge, once:
   `scripts/bootstrap-gitops.sh <branch>` (creates the ApplicationSet `vm-demo`).
3. Watch: three BMHs, three agents, then 9 policies `hci-*` (waves 10-90). ~35 min install + ~15 min policies.
Checks on hci01: `oc -n openshift-storage get storagecluster` `Ready`; Ceph
`oc -n openshift-storage exec deploy/rook-ceph-operator -- ceph -s --conf=/var/lib/rook/openshift-storage/openshift-storage.config`
`HEALTH_OK`, 3 OSDs; `oc -n openshift-cnv get hyperconverged` Available; `oc get nncp br-trunk` Available;
`oc -n vm-demo get vm,vmi,dv`; from the spokes host `ping -I vlan22 10.22.0.50`. Live migration: a
`VirtualMachineInstanceMigration` (README Step 58), ~30 s of loss on VLAN 22 is expected.
If `vm-demo-hci01` is `Missing` (`kubevirt.io/VirtualMachine` not found): it synced before the virtualization policy;
hard refresh the Application. Known issues: README part 19 troubleshooting.

### 1e. Change the role of an installed cluster (README part 20)
The role of a cluster is its labels in `siteconfig/<cluster>/clusterinstance.yaml` (`extraLabels.ManagedCluster`).
1. A profile that also removes what must go: policies with `complianceType: mustnothave` in the first waves
   (`policies/hci-ai.yaml`: namespace of the VMs 4, `HyperConverged` 5, operator and namespace 6). Taking policies
   out of Git deletes nothing on the cluster (inform policies).
2. Change the labels in Git (branch + PR, hard rule 1); after the merge, SiteConfig updates the ManagedCluster, the Placements follow within a minute.
3. TALM enforces only at installation: apply with a ClusterGroupUpgrade listing the new policies (README Step 61).
   Check `oc -n <cluster> get policy` and the cluster itself.
Changing a node VM (vCPU, memory): the VMs are `running = false` in terraform, so `terraform apply` on a running
node powers it off abruptly: cordon, `virsh shutdown`, apply, `virsh start`, uncordon, Ceph `HEALTH_OK`, next node.
A pod `Pending` with `Insufficient cpu`: `oc describe node` (requests vs allocatable), README part 20.
Pitfalls: Applications of an ApplicationSet without `resources-finalizer.argocd.argoproj.io` leave their resources
behind when the cluster leaves the Placement; OpenShift Virtualization refuses to go while VMs exist; the CRDs of
removed operators stay. Do not do this on a cluster without asking: it deletes workloads.

### 2. Add a spoke (README parts 4, 5, 8)
1. VM: `terraform -chdir=lab/terraform/spoke workspace select -or-create <spoke>` then
   `apply -var-file=<spoke>.tfvars` (spoke01 = workspace `default`, no tfvars). Expected `shut off`.
   More NICs: `extra_nics` in the tfvars (`spoke03.tfvars`: trunk legs with `port_group = "vlan-all"`, a NIC
   on `rhoso-ctlplane`); `virsh domiflist <vm>` gives their order (= `ens3`, `ens4`... in the guest) and MACs,
   which must match `interfaces` in `siteconfig/<spoke>/network.yaml`.
2. BMC: `lab/setup-sushy.sh <vm-name>` (only the listed VMs are allowed: list every spoke VM that must stay
   drivable). DNS: `cp lab/dnsmasq-<spoke>.conf /etc/dnsmasq.d/ztp-<spoke>.conf && systemctl restart dnsmasq`
   (host file: ask first unless the user asked for the spoke).
3. Secrets: `scripts/create-spoke-secrets.sh <spoke>`.
4. Git: folder `siteconfig/<spoke>/` (namespace, ClusterInstance, network.yaml with the MACs and addresses), release in `siteconfig/clusterimagesets.yaml`,
   line in `siteconfig/kustomization.yaml`; profile label `ztp-profile` matching a generator of `policies/`.
   Render before committing: `oc kustomize siteconfig`.
5. Commit and push **only with the user's agreement** (public repo, branch + PR, the user merges; author
   from the local git config, no AI attribution). Then refresh:
   `oc -n openshift-gitops annotate applications.argoproj.io clusters policies argocd.argoproj.io/refresh=normal --overwrite`.

### 3. Remove or replace a spoke (README part 8)
1. Comment its line in `siteconfig/kustomization.yaml` on a branch, PR (hard rule 1); after the merge, refresh Argo CD.
   The hub deletes the ClusterInstance, the namespace and all its objects and detaches the cluster in ~2 min.
   Delete its stored credentials: `scripts/spoke-credentials.sh <spoke> --remove`.
2. The VM keeps running (detached BareMetalHost): `terraform -chdir=lab/terraform/spoke workspace select <ws>`
   then `destroy`; remove `/etc/dnsmasq.d/ztp-<spoke>.conf`; delete the ISO copy
   `virsh vol-list default | grep boot-` (name ends with the UUID of the VM). Ask before destroying unless asked.
3. Replacing = removal commit, then add the new spoke (procedure 2). One spoke at a time (memory).

After `ztp-done`, store the credentials: `scripts/spoke-credentials.sh <spoke>`, then check the spoke itself with
`oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-<spoke> get nodes,clusterversion,datasciencecluster`.

### 4. Configuration (policies)
- A cluster gets the policies of every generator whose label it carries; TALM orders them all by wave.
  Software labels `ztp-profile`, network label `ztp-network` (`policies/bond2-trunk.yaml`: NMState operator
  wave 70, NMState 80, VLAN 21 on bond2 wave 90, address derived on the spoke from the node address).
- Generators: `policies/sno-odh.yaml` (OpenShift 5.0: LVMS `stable-5.0`, Open Data Hub 2.35 from the 4.22
  community catalog), `policies/sno-rhoai.yaml` (OpenShift 4.22: LVMS `stable-4.22`, RHOAI `beta` = 3.6 EA, DSC v2,
  ODF MCG standalone for S3). **Each profile has `<profile>-cluster-version`, a day-2 policy without wave**: ClusterVersion with
  `upstream`, channel and target release (`stable-4.22` / `4.22.25`, `stable-5.0` / `5.0.4`), compliant when the history
  shows it `Completed`. TALM leaves policies without wave out of the installation CGU, so a new spoke is installed with
  the release of its ClusterImageSet and reports this policy NonCompliant; the update is a CGU created after ztp-done. A newer release = check it is recommended
  (`oc adm upgrade` on a spoke), change `desiredUpdate` and `status.history` in the generator, commit, then a CGU. Waves = annotation `ran.openshift.io/ztp-deploy-wave`; policies stay `inform`.
- Render locally before pushing (plugin from the ACM image, README part 6). Channels follow the catalog of the
  spoke's version: check with `oc get packagemanifest <pkg> -n openshift-marketplace` on the spoke.
- New or changed policies on a cluster that is already `ztp-done` are not enforced by themselves: create a
  `ClusterGroupUpgrade` in `ztp-install` listing them (README part 13), and watch it. Keep its name short
  (`<spoke>-update`): TALM names its Placement `<cgu>-<policy>-placement-xxxxx`, and over 63 characters no cluster is
  ever selected (policy stays `inform`). Update of a SNO: `timeout: 120`, ~1 h. The hub itself: deepdive
  `scripts/update-cluster.sh sno-hub` on the hub host (step 0 of its day 2).

### Network of a spoke (README part 9)
Install-time network = `siteconfig/<spoke>/network.yaml`, a JSON patch (`/spec/nodes/0/nodeNetwork`) that
kustomization.yaml adds to the ClusterInstance (name/MAC pairs + nmstate config; `oc kustomize siteconfig/<spoke>`
shows the merged object), rendered
into an NMStateConfig (`nmstate-label: <node>`) that the InfraEnv puts in the ISO. One default route, on the NIC
of `machineNetwork`. Day-2 network = NodeNetworkConfigurationPolicies from a policy. Check on the spoke:
`oc get nncp`, `oc get nns <node> -o json`, `/proc/net/bonding/bond2` (via `oc debug node`), ping `10.21.0.<n>`
and `192.168.122.<n>` from the host. VLAN dead after a host reboot: the host VLAN ports lost their addresses,
`/opt/assisted-installer-deepdive/terraform/network/setup-ovs.sh` (changes host networking: ask first).

### 5. Debug (README part 12): find the first layer that is not done
| Layer | Look at |
| --- | --- |
| Argo CD | `.status.sync`, `.status.conditions`, `.status.operationState.syncResult.resources` of the Application |
| SiteConfig | conditions and `manifestsRendered` of the ClusterInstance; `logs deploy/siteconfig-controller-manager -n open-cluster-management` |
| metal3 / BMC | BareMetalHost state and events; `logs deploy/metal3 -c metal3-ironic -n openshift-machine-api`; `journalctl -u sushy-tools`; `virsh domblklist`, `virsh console` |
| Assisted Installer | Agent validations (`.status.validationsInfo`, non-success only); AgentClusterInstall `.status.debugInfo` (`eventsURL`, `logsURL`: they carry a token, never paste them); `ssh core@<spoke ip>`, `journalctl -u agent` |
| ACM | ManagedCluster conditions, `oc get managedclusteraddon -n <spoke>` |
| TALM / policies | `oc -n ztp-install get cgu <spoke> -o json | jq .status`; `.status.details` of the policy in the namespace `<spoke>`; `configurationpolicies` and `config-policy-controller` logs on the spoke |
Known problems: README part 14.

### 6. Workloads from Git (README part 10)
`workloads/rhoai-demo` (project, bucket, S3 connection Job, model upload Job, workbench, pipeline server,
ServingRuntime OVMS, InferenceService `mnist` KServe RawDeployment) is deployed by Argo CD of the hub on every
spoke labelled `ztp-workloads=rhoai-demo` (label in `extraLabels` of the ClusterInstance). Chain: Placement
`rhoai-demo` (openshift-gitops) -> GitOpsCluster (cluster Secret through cluster-proxy, token of the
ManagedServiceAccount `argocd-application-manager`) + Policy `argocd-access-rhoai-demo` (creates the
ManagedServiceAccount and the ClusterPermission `argocd-workloads` per spoke) -> ApplicationSet -> Application
`rhoai-demo-<spoke>` (new spokes after up to 180 s). Check: `oc -n openshift-gitops get applications.argoproj.io`,
then on the spoke `oc -n rhoai-demo get job,notebook,dspa,isvc,pods`; test:
`curl -sk https://mnist-rhoai-demo.apps.<spoke>.lab.test/v2/models/mnist` then an `infer` (README step 21).
Single node: watch the CPU requests (`oc describe node`), one data science project at a time.

External model (README step 22): `remote-llm.yaml` = Service ExternalName `remote-llm` -> `llm-tunnel.lab.test`
(lab DNS, Tailscale address of the GPU machine, `/etc/dnsmasq.d/ztp-llm-tunnel.conf`) and ConfigMap
`OPENAI_BASE_URL=http://remote-llm.rhoai-demo.svc:8090/v1`, `OPENAI_MODEL=corpes-local`. Path: pod -> NAT of the host
-> Tailscale router of the LAN -> tailnet -> vLLM (`tailscale serve`, port 8090). Key: `/etc/ztp-lab/llm-api-key`
(written by the user only), copied by `scripts/llm-key-secret.sh <spoke>` into the Secret `remote-llm-key`; restart
the workbench to reload. **Never open SSH to the GPU machine and never read anything on it.** Its vLLM serves a
research platform first, 4 requests at a time: no lab load between 23:00 and 06:30 Paris time, no load test,
short requests only.

### 7. RAG application on OpenShift AI (README part 11)
`workloads/rag-demo` (project `rag-demo`): bucket + connection `s3-rag-demo`; PostgreSQL 16 + pgvector (Secret `rag-db`
generated on the spoke); InferenceService `embeddings` (intfloat/multilingual-e5-small, runtime vLLM CPU, 384 dims);
DSPA + pipeline `pipelines/rag_ingest.py` (compiled `rag_ingest.yaml`; run: `scripts/rag-ingest.sh <spoke>`);
BuildConfigs `rag-chat-base`, `rag-pipeline-base` (needs the internal registry: `CLUSTER_NAME=<spoke>
/opt/assisted-installer-deepdive/scripts/registry-setup.sh lvm` or policy `sno-rhoai-registry`); app `rag-chat`
(Gradio, Route `rag-chat-rag-demo.apps.<spoke>.lab.test`); workbench with `rag-demo/rag-walkthrough.ipynb`. Deployed with
`oc kustomize workloads/rag-demo | oc apply --server-side --force-conflicts -f -` (no ApplicationSet yet), then
`scripts/llm-key-secret.sh <spoke> rag-demo`. Pitfalls: headless predictor Service (use `:8080`); vLLM CPU
`--gpu-memory-utilization=0.5`; `truncate_prompt_tokens`; NooBaa backing store OOM (memory in the BackingStore);
BuildConfig ConfigChange only at creation (`oc start-build`). The app enforces the LLM rule (2 at a time, none
23:00-06:30 Paris). Needs ~8 vCPU / 12 GiB of requests: spoke03 at 28 vCPU / 96 GiB with the hub off.

RAG of OpenShift AI (steps 29-34; architecture, upstream projects and support levels in `docs/rag-on-openshift-ai.md`,
point readers there; Red Hat guide "Working with OGX" 3.5). OGX = Llama Stack renamed (upstream github.com/ogx-ai/ogx,
MIT); OGX integration is Technology Preview in RHOAI 3.5 (Responses API itself listed GA, several APIs/providers
Developer Preview). DSC component `ogx` (`llamastackoperator` deprecated = nothing) + `trustyai` (the Gen AI Studio
playground fails every answer without the TrustyAI APIs). OGXServer `rag-ogx` configured as in the guide: distribution
`rh` + env vars (VLLM_URL/VLLM_API_TOKEN/INFERENCE_MODEL -> `vllm-inference/corpes-local`; VLLM_EMBEDDING_URL/
EMBEDDING_MODEL/EMBEDDING_DIMENSION -> `vllm-embedding/embeddings`; POSTGRES_* metadata in DB `ogx` (PostgreSQL is
mandatory for metadata; DB created by the rag-db start script); ENABLE_PGVECTOR + PGVECTOR_* vectors in DB `rag`;
ENABLE_S3 files in bucket rag-demo). Do not use `spec.providers` (operator 0.13 output refused by OGX 1.2.5).
E5 needs `--hf-overrides={"is_matryoshka": true}`; chunks 200/40 tokens; `embedding_model` mandatory when creating a
vector store (no default). Secrets need label `ogx.io/watch=true`. Service `rag-ogx-service:8321`, base URL with `/v1`.
Fill: `scripts/rag-ingest.sh <spoke> rag-ingest-ogx` (vector store lab-guides; replaces only its own files). Ask:
POST /v1/responses with tool file_search + `instructions` asking to search first (tool_choice required is ignored);
citations come as markers `<|doc id|>` (guide describes file_citation annotations), real file in
results[].attributes. App: engine radio "OpenShift AI (OGX)" / "Hand-made", tab Documents (uploads; Swagger/OpenAPI
split per operation and schema by `app/openapi_docs.py`). Playground: dashboard creates `lsd-genai-playground` +
`genai-pgvector` (dev only per the guide, state in the container); fill its store with
`ogx_url=http://lsd-genai-playground-service...:8321 embedding_model=vllm-inference-2/embeddings`. Endpoint
**Verify** times out (NetworkPolicy gen-ai-allow-ports: 80/443/6443 only): register without verifying.
OpenShift AI 3.6 Early Access (spoke03 since 2026-12-09, `docs/openshift-ai-3.6-early-access.md`): no upgrade path from
3.5 (channel beta, fresh install, Manual install plans); snapshot `pre-rhoai-3.6-ea` of spoke03-node0 allows going back
(`virsh snapshot-revert`). 3.5 workloads run unchanged; OGX 1.4.0 kept its metadata. Gen AI Studio 3.6 adopts an
OGXServer labelled opendatahub.io/dashboard (rag-ogx is NOT labelled), external models go through the dashboard
(genai-bff-proxy): endpoint must point to `llm-relay` (nginx, port 8090 -> 8081), not remote-llm.

### 7b. Legal knowledge base through the API (README step 35, `docs/law-rag-api.md`)
OGX server `law-ogx` (law-ogx.yaml, env vars like rag-ogx, metadata DB `law_ogx`, embeddings `vllm-embedding/embeddings-bge-m3`
from InferenceService `embeddings-bge-m3`, 1024 dims, OMP cores 8-15, CPU limit 8). Vector store `codes-juridiques`: one file
per article in force of 11 French codes (HF datasets louisbrulenaudet/code-*, LEGI/Légifrance, Licence Ouverte), attributes
code/num/ref/legiarti/source/since/section/path/origin; short text (ref + section + text). Fill: `scripts/rag-ingest.sh
<spoke> law-ingest` (28 076 articles, ~65 min, 16 parallel requests; `'codes=["code-electoral"]'` replaces one code;
`mode=add-missing` adds only what is missing). The pipeline keeps a manifest in the bucket
(indexes/codes-juridiques/manifest.jsonl): never list the files of the store (OGX 1.4: ~4 min per page of 100 at 28k files). Demo:
`scripts/law-rag-demo.sh [--pause]` (port-forward + curl: models, store, add a note, search, filtered search
{"type":"eq","key":"code","value":...}, Responses + file_search, follow-up via previous_response_id, filtered ask).
Notebook `rag-demo/law-rag-api.ipynb`. bge-m3 chosen by evaluation (top-1 8/10 vs 5/10 E5, 3-5/10 Granite); whole corpus
`scripts/law-rag-eval.py [--filter]`: 11/20 top-1, 16/20 top-5 (13/20 and 18/20 filtered by code).

### 7c. OpenShift AI workbenches demo (README part 21)
spoke03 with profile `sno-rhoai` and no `ztp-workloads` label. `demos/openshift-ai/prepare.sh spoke03` creates the
projects `data-exploration`, `llm-coding` (connection `remote-llm`, type `openai-compatible`, from the key file through
`CONNECTION=yes scripts/llm-key-secret.sh`) and `pipelines-demo` (pipeline server, RoleBinding for the workbench
`pipeline-lab`). Workbenches are created in the dashboard (`https://rh-ai.apps.spoke03.lab.test`), or by
`demos/openshift-ai/record.js` which records each step as WebM (`docs/videos/21-*.webm`, posters in
`docs/images/openshift-ai/`). The LLM is shared: a few requests only. Never print the key or the connection Secret.

### 7d. Workspace as a Service (README part 22)
One workspace per user on clusters labelled `ztp-waas=enabled` (spoke03): namespace `ws-<user>`, user `admin`, quota
(3 CPU / 6 GiB requested, 2 workbenches), PVC, bucket, workbench. Two paths, same objects. **Both need the login of
the user**, which the workspace does not create:
`scripts/spoke-users.sh spoke03 <user>` (identity provider `lab-users`, password generated into
`credentials/users-spoke03`, never printed). It restarts the OAuth server of the spoke: logins fail for about a
minute.

**Git path** (a new user, "the GitOps way"), in this order:
1. The login: `scripts/spoke-users.sh spoke03 <user>`.
2. A branch, never `main`: `git switch -c waas-<user> origin/main`.
3. `waas/users/<user>.yaml`, the shape of `waas/users/alice.yaml` (`user`, `displayName`; optional `workbench`,
   `bucket`, `quota`: only keys of `waas/chart/values.yaml`).
4. `git add waas/users/<user>.yaml && git commit -m "waas: workspace of <user>"`; with the user's agreement
   `git push -u origin waas-<user>` and `gh pr create --base main`.
5. Tell the user: merge the PR; the ApplicationSet `waas` reads Git every 3 minutes, the workspace is ready ~2.5 min
   after the merge (README part 22: 148 s measured). Checks after the merge:
   `oc -n openshift-gitops get applications.argoproj.io ws-<user>-spoke03` (Synced, Healthy) and
   `oc --kubeconfig $REPO_DIR/kube/config-spoke03 -n ws-<user> get notebooks,pods` (the resource is `notebooks`).

Removing a Git user: delete the file on a branch + PR (the Application's finalizer deletes the namespace after the
merge), then the login: remove the user's line from `credentials/users-spoke03` without printing the file, run
`scripts/spoke-users.sh spoke03 <an existing user>` to rebuild the Secret, and
`oc delete user <user>; oc delete identity lab-users:<user>` on the spoke (ask first: hard rule 3).

**API path**: `waas/waas.sh spoke03 create|workbench|stop|start|delete|status`, `AS=<user>` to call as the user;
nothing in Git.

What you cannot check, say so: `helm` is not installed on the hosts, Argo CD renders the chart (`waas/chart`) after
the merge; compare the keys of the file with `waas/chart/values.yaml` instead. Before adding users, compare the sum
of the quotas with the CPU of the cluster (`oc describe node`): a workbench `Insufficient cpu` means the cluster is
full, stop idle workbenches. Answer "how long does onboarding take" with the measured figures of README part 22.

### 8. OpenShift AI on a spoke through the API
`scripts/rhoai-project.sh <spoke> [project]` (README part 10, step 23; works on hci01 too, workbench on the default StorageClass; `WORKBENCH=no`, `PIPELINE_SERVER=no` to leave them to the dashboard): data science project, bucket (ObjectBucketClaim)
and S3 connection, workbench (Notebook + PVC), pipeline server, with server-side apply calls to the
Kubernetes API of the spoke, then an S3 PUT/GET from the workbench. Connection annotation on a Notebook:
`<project>/<secret>`. Dashboard: `https://rh-ai.apps.<spoke>.lab.test`. Needs the profile `sno-rhoai` compliant (DSC Ready, StorageCluster Ready).

## Rules
- Ask before any destruction (VM, cluster, namespace) or host file change, unless the user asked for it.
- Never commit secrets: pull secret, BMC password, kubeconfig, kubeadmin password, S3 keys. Secrets are created
  by `scripts/create-spoke-secrets.sh`, never stored in `siteconfig/`.
- Git: hard rule 1 at the top (branch + PR, the user merges, nothing left on `main`).
- Never edit the `status` of a resource, never patch a policy to make it compliant: fix the cause or report.
- Report with numbers (versions, states, durations); separate what you checked (cite the command) from what you
  assume. A policy `Compliant` is not the end: check the spoke itself (nodes, ClusterVersion, DSC, StorageCluster).
- Do not create a second spoke while one is running unless the user agrees (memory).
- Disconnected lab: the VMs have no Internet on purpose. A pull or signature error is a missing image or mirror
  setting to report (README part 17 troubleshooting, deepdive `docs/14-disconnected.md`); never turn the boundary
  off, never point the cluster back at quay.io or GitHub, never delete images of the mirror registry.

## References (in the repo)
- deepdive `docs/15-web-consoles.md`: every web address of the lab with its login and where the password is (give
  these to a user who asks how to reach a console; never print a password)
- `docs/rag-on-openshift-ai.md`: how the RAG of OpenShift AI works (OGX, KServe/vLLM, pgvector, Docling, KFP, Gen AI
  Studio, TrustyAI; ingestion and question flows; lessons of the Technology Preview)
- `README.md` parts 1-2 (concepts, lab), 3 (hub), 4-5 (bare metal, ClusterInstance), 6 (policies, TALM),
  7 (first spoke), 8 (replace a spoke, S3 object storage), 9 (spoke with the network of the hub: bond, VLAN,
  secondary NIC), 10 (workloads from Git, external model, OpenShift AI through the API),
  11 (RAG application), 12 (monitor and debug), 13 (living with Git), 14 (troubleshooting), 15 (this skill),
  16 (two hosts, ports between hub and spoke), 17 (disconnected lab; deepdive `docs/14-disconnected.md`), 18 (the same lab with OKD), 19 (hyperconverged cluster hci01), 20 (change the role of a cluster: hci01 to OpenShift AI), 21 (OpenShift AI workbenches in action, videos), 22 (Workspace as a Service: Git and API); the table "The scenarios of this lab" at the top lists them with what each teaches;
  workloads/ = the third layer (parts 10, 11)
- `skills/ztp-lab/README.md` user guide of this skill
