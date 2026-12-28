# Add, remove or replace a spoke; hci01; change the role of a cluster (skill `ztp-lab`, procedures 2, 3, 1d, 1e)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

| Item | Value |
| --- | --- |
| Hyperconverged cluster | `hci01` (README parts 19-20; removed in part 21, commented out in `siteconfig/kustomization.yaml`, VMs destroyed; spoke03 is back): OpenShift 4.22.22, 3 nodes `hci01-node{0,1,2}` of 16 vCPU (12 in part 19) / 40 GiB on the spokes host, `192.168.8.31-33`, API VIP `.30`, Ingress VIP `.34`; NICs `ens3` LAN, `ens4` trunk `vlan-all` (bridge `br-trunk`, OVN localnet `trunk`), `ens5` `192.168.122.31-33`; `vdb` 100 GiB = Ceph OSD. Since part 20: labels `ztp-profile=hci-ai`, `ztp-network=hci-trunk`: ODF Ceph + OpenShift AI 3.6 (dashboard `https://rh-ai.apps.hci01.lab.test`, project `demo-ai`), registry on CephFS, no OpenShift Virtualization (part 19 had `ztp-profile=hci`, `ztp-workloads=vm-demo`, VM `fedora-vlan22` on VLAN 22). Credentials `kube/config-hci01`, `credentials/pwd-hci01`. Needs KSM on the spokes host (`lab/ksm-lab.conf`) |

```mermaid
flowchart TD
  A{What is asked?} -->|a new cluster| B{Where does its VM run?}
  B -->|spokes host .83| M{Memory free? one spoke at a time}
  M -->|no| X[Ask: replace the running spoke, procedure 3]
  M -->|yes| P2[Procedure 2]
  B -->|another host, or a GPU| G[references/gpu-spoke.md 2b, then 2]
  A -->|three nodes, ODF Ceph, VMs| H[Procedure 1d]
  A -->|remove, replace| R[Procedure 3]
  A -->|same cluster, other role| E[Procedure 1e: no reinstallation]
```

### 2. Add a spoke (README parts 4, 5, 8)

```mermaid
flowchart LR
  F[Files on a branch] --> V[VM, BMC, DNS, Secrets] --> P[spoke-preflight.py]
  P -->|KO: do its fix| P
  P -->|0 KO| M[PR, the user merges, refresh] --> W[spoke-wait.sh in the background]
  W -->|1 or 2| D[debug.md at the layer it names] --> W
  W -->|0| C[spoke-credentials.sh, then the cluster itself]
```

1. **Files**, on a branch. One NIC: `scripts/new-spoke.sh <spoke> --ip <ip> --host <host> [--gpu <pci>,<pci>]` writes them all but
   the line of `siteconfig/kustomization.yaml`. Bond, VLAN, four NICs: copy `spoke03` by hand. The files:
   `siteconfig/<spoke>/` (namespace, ClusterInstance, network.yaml), `lab/terraform/spoke/<spoke>.tfvars`,
   `lab/dnsmasq-<spoke>.conf`, the release in `siteconfig/clusterimagesets.yaml`, the line in `siteconfig/kustomization.yaml`;
   label `ztp-profile` = a generator of `policies/`. Install at the release you want to keep: no update to run afterwards.
   NIC names: `enp1s0`... on a q35 VM (GPU), `ens3`... on the others.
2. **VM**: `terraform -chdir=lab/terraform/spoke workspace select -or-create <spoke>` then `apply -var-file=<spoke>.tfvars`
   (spoke01 = workspace `default`, no tfvars). Expected `shut off`. The Terraform state is in the main
   checkout: from a worktree, `terraform -chdir=/opt/assisted-installer-deepdive/ztp/lab/terraform/spoke ... -var-file=<absolute path>`,
   and `terraform plan` first: it must only add. More NICs: `extra_nics` (`spoke03.tfvars`); `virsh domiflist <vm>` gives their order and MACs.
3. **BMC**: `lab/setup-sushy.sh <vm-name>...` (only the listed VMs are allowed: name every spoke VM that must stay
   drivable). **DNS**, only if the preflight says KO for it (a wipe keeps this file): `cp lab/dnsmasq-<spoke>.conf /etc/dnsmasq.d/ztp-<spoke>.conf && systemctl restart dnsmasq`
   (host file: ask first unless the user asked for the spoke). **Secrets**: `scripts/create-spoke-secrets.sh <spoke>`.
4. **Preflight loop**: `scripts/spoke-preflight.py <spoke>` until 0 KO; policies changed: `scripts/render-policies.sh --check`.
5. **PR** (hard rule 1; public repo). After the merge:
   `oc -n openshift-gitops annotate applications.argoproj.io clusters policies argocd.argoproj.io/refresh=normal --overwrite`.
6. **Wait**: `scripts/spoke-wait.sh <spoke>` in the background. Exit 0: `scripts/spoke-credentials.sh <spoke>` (not before:
   the admin password does not exist until the installation is complete), then the cluster itself:
   `oc --kubeconfig $REPO_DIR/kube/config-<spoke> get nodes,clusterversion,clusteroperators,datasciencecluster`, and
   `scripts/lab-health.sh`, then `scripts/clean-leftover-pods.sh`.
7. The troubleshooter does not see a new spoke until `demos/hub-troubleshooter/run.sh spoke03` is run again.

### 3. Remove or replace a spoke (README part 8)
1. Comment its line in `siteconfig/kustomization.yaml` on a branch, PR (hard rule 1); after the merge, refresh Argo CD.
   The hub deletes the ClusterInstance, the namespace and all its objects and detaches the cluster in ~2 min.
   Delete its stored credentials: `scripts/spoke-credentials.sh <spoke> --remove`.
2. The VM keeps running (detached BareMetalHost): `terraform -chdir=lab/terraform/spoke workspace select <ws>`
   then `destroy`; remove `/etc/dnsmasq.d/ztp-<spoke>.conf`; delete the ISO copy
   `virsh vol-list default | grep boot-` (name ends with the UUID of the VM). Ask before destroying unless asked.
3. Replacing = removal commit, then add the new spoke (procedure 2). One spoke at a time (memory).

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
