---
name: assisted-installer-lab
description: "Deploy, check and destroy OpenShift clusters on a local KVM lab with a podman Assisted Installer and its REST API: Single Node OpenShift or a compact 3-node cluster, operators at install time or day 2, OpenShift AI with S3 object storage (ODF MCG on SNO, full ODF on the compact cluster), disconnected (air-gapped) installations from a mirror registry. Use when asked to deploy/redeploy/destroy an SNO or compact cluster, install an operator, set up OpenShift AI or S3, show or run the Assisted Installer API calls by hand, or debug an installation."
version: 2.17.0
author: assisted-installer-deepdive
platforms: [linux]
prerequisites:
  commands: [podman, terraform, virsh, curl, jq, oc, openssl, python3, dig, coreos-installer]
metadata:
  hermes:
    tags: [OpenShift, SNO, AssistedInstaller, KVM, libvirt, Terraform, OLM, Operators, OpenShiftAI, RHOAI, ODF, NooBaa, S3]
    category: devops
    related_skills: [ztp-lab]
---

# Assisted Installer lab (KVM + Terraform + REST API)

Drives the `assisted-installer-deepdive` repository: a podman Assisted Installer, VMs created by
Terraform on libvirt, and scripts that call the Assisted Installer API v2.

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
7. **Read the guides by part, never whole** (`docs/` and `ztp/README.md`, ~68,000 tokens): find the part with
   `grep -n '^#'`, then read its lines with `sed -n '<from>,<to>p'`.

**Source of truth = the repo** (scripts, `config/*.env`, `docs/`). This skill orchestrates them; do
not rewrite them unless you have to. `REPO_DIR` = the directory two levels above this file after
resolving symlinks:
```bash
REPO_DIR=$(cd "$(dirname "$(readlink -f <path of this SKILL.md>)")/../.." && pwd)
```
Run everything from `$REPO_DIR`, as root.

## Lab constants (config/lab.env, config/sno.env, config/compact.env, config/compact-ai.env)

| Item | Value |
| --- | --- |
| Assisted Installer | API `http://10.17.3.1:8090/api/assisted-install/v2`, UI `:8080`, image-service `:8888` |
| Networks | libvirt `lab-net` 10.17.3.0/24, no DHCP, host = gateway/DNS/NTP `10.17.3.1` (another /24, or lab-net bridged on the LAN with `terraform/network/lan-bridge.sh`: `LAB_SUBNET_PREFIX`, `LAB_HOST_IP`, `SNO_IP` in `config/local.env`, `docs/13-lab-subnet.md`); `osp-trunk-network` (Open vSwitch `ovsbr0`, VLANs 20-25, host = `10.<vlan>.0.1`); `rhoso-ctlplane` 192.168.122.0/24 (`terraform/network`, `docs/10-ovs-vlans.md`) |
| SNO | `hub-cluster.lab.test`, VM `sno-hub` = `10.17.3.10`, 24 vCPU / ~94 GiB, 4 NICs (`ens3` lab-net, `ens4`+`ens5` = `bond2` on the trunk, `ens6` rhoso-ctlplane; single NIC: `examples/sno-1nic`), default operators `lvm,nmstate` |
| SNO AI (`sno-ai`) | same cluster and VM as SNO, `lvm,openshift-ai`, S3 on day 2 |
| SNO hub (`sno-hub`) | same cluster and VM as SNO, OpenShift 5.0 (`HUB_OCP_VERSION`), 16 vCPU / 48 GiB, `lvm` only: the hub of the GitOps ZTP guide (`ztp/` of this repository, skill `ztp-lab`, `docs/12-sno-hub.md`) |
| GPU (`docs/16-gpu-passthrough.md`) | hub host 192.168.8.80 only (OCuLink dock): GeForce RTX 3070 8 GB, `0000:01:00.0` + `.1` (IOMMU group 16) on `vfio-pci`, passed to `sno-hub` (`PCI_PASSTHROUGH` in `config/local.env` -> `terraform/sno` `pci_passthrough`); NFD + NVIDIA GPU Operator v26.7.3 on the hub, driver `615.71.10-rhel10` (`manifests/gpu/`). Host: `scripts/host-pci-passthrough.sh status`. No `libvirt-guests` on that host: `virsh shutdown sno-hub` before a reboot. `gpu-vm-start.service` starts `sno-hub` (libvirt autostart disabled): with the GPU, or without it when the dock is off (the hub never waits for the GPU). Since 2026-12-26 `sno-hub` runs machine type **q35** (NICs `enp1s0`..`enp4s0`, rollback definition `/root/sno-hub-i440fx-20261226-084225.xml` on the hub host) and vdc is 250 GiB; the GPU link runs at gen 1 x4 (~0.8 GB/s), 8 GT/s (~3.3 GB/s) with the root port target capped at 8 GT/s, set at each boot by `gpu-aspm-off.service` (`PCI_PASSTHROUGH_LINK_SPEED=8`). OpenShift AI 3.6 on the hub serves `qwen3-4b` on the GPU for the spokes (ztp README part 24) |
| Compact | `compact.lab.test`, API VIP `.20`, Ingress VIP `.21`, `compact-master0..2` = `.22-.24`, 3 × 8 vCPU / 24 GiB |
| Compact AI (`compact-ai`) | same cluster and VMs as Compact, 3 × 12 vCPU / 40 GiB (memory overcommit on this host), `odf` (+ `lso`), OpenShift AI on day 2, no CNV |
| Disconnected lab (`docs/14-disconnected.md`) | On when `MIRROR_RESOURCES_DIR` is set in `config/local.env` (hub host 192.168.8.80 today): Quay `registry.lab.test:8443/mirror`, RHCOS ISOs `http://images.lab.test`, Gitea `http://git.lab.test:3000`, CA `/opt/airgap/ca/lab-ca.pem`, credentials `/opt/airgap/auth.json` (= `PULL_SECRET_FILE`), oc-mirror resources `/opt/airgap/cluster-resources/{hub,spoke}`. The VMs reach the LAN only (`airgap/airgap-boundary.sh status`): only mirrored releases install (`skopeo list-tags docker://registry.lab.test:8443/mirror/openshift/release-images`) |
| Credentials | `$REPO_DIR/kube/config-<cluster>`, `$REPO_DIR/credentials/pwd-<cluster>` (never print the password). The same folders hold the credentials of the spoke clusters that the hub installs with GitOps ZTP (`kube/config-spoke03`...), written by `scripts/spoke-credentials.sh` of `ztp/`sitory (skill `ztp-lab`). `destroy-cluster.sh` only removes the files of its own cluster; the files of a spoke go with `ztp/scripts/spoke-credentials.sh <spoke> --remove` |

The host cannot run the SNO and the compact cluster at the same time (RAM). `compact` and `compact-ai` are
the same VMs: one or the other.

## Long steps: always detached

Deployment ~33-46 min (day 2 included; the update, ~1 h, is separate), `day2.sh` / MCG alone ~6 min: longer than an agent's command timeout. Launch detached, then
poll the log with short commands; never `sleep` for minutes, never relaunch while it runs:
```bash
nohup bash -c 'scripts/deploy-sno-ai.sh; echo EXIT=$?' > deploy.log 2>&1 &
tail -3 deploy.log                                   # every 1-2 min; done when EXIT=<code> shows up (0 = OK)
pgrep -af 'deploy-cluster|day2.sh|mcg-s3-install'    # is it still running?
```

## Start here: the graph of every task

```mermaid
flowchart TD
  A{Task} -->|spokes, ZTP, OpenShift AI on a spoke| Z[Skill ztp-lab]
  A -->|the whole lab: hub and spokes| W[ztp/scripts/build-next.sh, skill ztp-lab 0b]
  A -->|state of the lab| L[ztp/scripts/lab-health.sh, then scripts/status.sh]
  A -->|deploy| P[0: scripts/preflight.sh]
  P -->|KO: fix it, again| P
  P -->|0 KO| D[2: one scripts/deploy-*.sh, detached] --> C[3: scripts/status.sh]
  C -->|problem left| Y[scripts/day2.sh, or docs/troubleshooting.md] --> C
  A -->|operator| O[4: scripts/install-operator.sh]
  A -->|destroy| X[6: --dry-run, show, agreement, then -y]
  A -->|GPU| G[9: scripts/host-pci-passthrough.sh]
```

- **Do not write what exists**: look in `scripts/` first. A script that fails is repaired there, not replaced by hand.
- **Every loop ends**: the same failure twice after the same fix, or three rounds: stop, report, ask.
- **Leftover pods are always deleted**, once the cluster is healthy: `ztp/scripts/clean-leftover-pods.sh`. `KEPT` ones are reported.
- **Keep the lesson**: a new problem goes to `docs/troubleshooting.md`, or better into `scripts/preflight.sh` when a machine
  can see it, in the same PR; then `skills/check-skills.sh`.

## Procedures

### 0. Preflight (always, before a deployment)
`scripts/preflight.sh <sno|sno-ai|compact|compact-ai>`: tools, secrets, libvirt, DNS, NTP, free IPs, RAM, pool free space, Assisted
Installer, no leftover cluster/VM. Exit code = number of KO. **Fix every KO first** (`docs/troubleshooting.md`).
After a host reboot, the Open vSwitch VLAN ports lose their IPs: `terraform/network/setup-ovs.sh` (ask first, it
changes host networking) or `lab-ovs.service`. Missing DNS/NTP entries mean changing host files (`config/dnsmasq-ocp.conf`, `config/chrony-lab.conf`):
ask before editing `/etc`.

### 1. Assisted Installer (if `curl -s -o /dev/null -w '%{http_code}' $AI_URL/ready` ≠ 200)
```bash
scripts/ai-pod.sh restart        # = podman play kube --down / --configmap configmap.yml, SERVICE_BASE_URL from AI_URL
scripts/ai-pod.sh restart configmap-disconnected.yml   # disconnected lab (MIRROR_RESOURCES_DIR set): pod and images from the mirror
```
Disconnected lab: always `configmap-disconnected.yml` (the plain one pulls from quay.io and the VMs could not use
it); `scripts/ai-pod.sh render configmap-disconnected.yml` writes the filled-in files to `assisted-installer/rendered/`
to check them; `openshift-versions` lists only the mirrored releases (4.22.22, 5.0.1).
No persistent volume, on purpose: never switch to one. Wait for `http://127.0.0.1:8888/health` = 200.
Versions: `OS_IMAGES` / `RELEASE_IMAGES` in `configmap.yml` (short lists, one `"default": true`), rebuilt from
mirror.openshift.com by `scripts/update-ai-versions.sh [-n] [-d x.y] [minor...]`; `--restart` restarts the pod and
pulls the newest Assisted Installer images. A restart forgets every cluster in the Assisted Installer: never restart
while one is installing. Cluster version: `OCP_VERSION=x.y scripts/deploy-...` (`docs/09-openshift-versions.md`).

### 2. Deploy

```mermaid
flowchart LR
  R[ai-pod.sh up: API 200] --> P[preflight.sh topology] -->|KO: fix, again| P
  P -->|0 KO| D[deploy script, detached] --> T[tail the log every 1-2 min]
  T -->|EXIT=0| S[status.sh] --> C[ztp/scripts/clean-leftover-pods.sh] --> N{Hub of ZTP?}
  T -->|EXIT=3| Y[day2.sh topology, one time] --> S
  T -->|other EXIT| F[docs/troubleshooting.md, then stop and report]
  N -->|yes| Z[copy kubeconfig and password to the spokes host, ztp/scripts/build-next.sh]
```

| Request | Command |
| --- | --- |
| SNO, default operators | `scripts/deploy-sno.sh` (~33 min) |
| SNO for OpenShift AI | `scripts/deploy-sno-ai.sh` (`lvm,openshift-ai`; day 2: KServe RawDeployment, registry, S3 MCG; ~46 min) |
| Compact 3 nodes | `scripts/deploy-compact.sh` |
| SNO as a ZTP hub | `scripts/deploy-sno-hub.sh` (OpenShift 5.0, `lvm`, 16 vCPU / 48 GiB). ACM, GitOps and TALM come next, from `ztp/` (skill `ztp-lab`) |
| SNO with OKD | `scripts/deploy-sno-okd.sh` (OKD alone) or `deploy-sno-okd-ai.sh` (+ LVMS upstream, Open Data Hub). Needs the Assisted Installer started with `configmap-okd.yml` (`docs/11-okd-sno.md`) |
| OKD SNO as a ZTP hub | `scripts/deploy-sno-okd-hub.sh` (OKD 5.0, LVMS upstream, 16 vCPU / 48 GiB, `configmap-okd.yml` or `configmap-okd-disconnected.yml`). The hub comes next from `ztp/` (skill `ztp-lab`, README part 18) |
| Compact 3 nodes for OpenShift AI | `scripts/deploy-compact-ai.sh` (`odf`; day 2: ODF lean, registry on CephFS, `rhods-operator` + DSC KServe RawDeployment, S3 on the MCG of ODF). ~92 min; validated on 2026-12-06 (`docs/08-compact-odf-ai.md`). Host memory goes down to ~4 GiB available: stop local LLM servers first |
| Other operators | `OLM_OPERATORS=lvm,nmstate,metallb scripts/deploy-sno.sh` (any `config/*.env` variable can be overridden) |
| Extra manifests | `EXTRA_MANIFESTS="98-var-lib-containers.yaml examples/cert-manager-operator.yaml"` (files of `manifests/`) |
| Day-2 options | `DAY2_OPERATORS=pkg[:channel[:ns]],...`, `DAY2_S3=yes\|no`, `DAY2_REGISTRY=auto\|odf\|lvm\|no`, `DAY2_OPENSHIFT_AI=yes`, `DAY2_RHOAI_CHANNEL`, `DAY2_ODF_PROFILE=lean\|balanced\|performance`, `SKIP_DAY2=1` |

Every deployment ends with `scripts/day2.sh <topology>` (`docs/07-day2.md`): (update to the latest recommended version only with `DAY2_UPDATE=latest`; otherwise it is a separate day-2 operation after the deployment: `scripts/update-cluster.sh <topology> [--dry-run|--to x.y.z]`, ~1 h on a SNO), failed image-pruner cleanup,
ODF readiness and profile, internal registry on a PVC (ODF CephFS RWX, else LVM RWO + Recreate), OpenShift AI
(KServe fix, or full day-2 installation), day-2 operators, S3. It exits non-zero (deploy exit code 3) if a problem remains: report it. It can be run again alone,
**with the topology of the deployment** (`sno-ai` for `deploy-sno-ai.sh`, `compact-ai` for `deploy-compact-ai.sh`): the
profile comes from `config/<topology>.env`.

Expected: `KO ntp-synced` for ~1 min after registration is normal. With OpenShift AI, a plateau at
80% `finalizing` for up to 25 min is normal (`docs/troubleshooting.md`): do not destroy.
OpenShift and OKD need different Assisted Installer ConfigMaps (`configmap.yml` / `configmap-okd.yml`); switching
restarts the pod and forgets every cluster it holds: never switch while a cluster is installing. Never put `cnv` in the profiles unless asked; never use the `openshift-ai` **bundle**. Do not add `openshift-ai`
to `OLM_OPERATORS` on the compact cluster: the Assisted Installer refuses it without 2 workers (day 2 installs it).

### 3. Check
**Whole lab** (hosts, VLANs, services, hub, spokes): `ztp/scripts/lab-health.sh` on the spokes host (192.168.8.83), read
only. Run it for any question about the state of the lab, before a deployment or a destruction, after a reboot of a host,
and after a repair; how to read it and what to do after a reboot: skill `ztp-lab`, part 0.
**One cluster in detail**:
`scripts/status.sh <sno|sno-ai|compact|compact-ai>`. Expected: nodes Ready, ClusterVersion Available, all CO
Available/!Progressing/!Degraded, no pod outside Running/Completed (old `installer-*` in Error:
`ztp/scripts/clean-leftover-pods.sh`). OpenShift AI: CSV `rhods-operator` Succeeded, DSC `Ready`, kserve `Managed/RawDeployment`.
ODF (`compact-ai`): StorageCluster `Ready`, Ceph `HEALTH_OK`, profile `lean`.

### 4. Operators (`docs/04-operators.md`)
- **Before the installation**, operator known to the Assisted Installer (`curl -s $API/supported-operators`):
  `olm_operators` at creation, or `PATCH /v2/clusters/{id}` with the **complete** list (it replaces it).
- **Before the installation**, any other operator: Namespace + OperatorGroup + Subscription as a manifest (`EXTRA_MANIFESTS`).
- **Day 2**: `scripts/install-operator.sh <package> [-c channel] [-n namespace] [--dry-run]`.
  Find the package: `oc get packagemanifests -n openshift-marketplace | grep -i <word>`. Show the YAML
  with `--dry-run` when the user wants to review it first.

### 5. S3 object storage (OpenShift AI)
Done by day 2 with `deploy-sno-ai.sh` and `deploy-compact-ai.sh` (`DAY2_S3=yes`). Alone: `scripts/mcg-s3-install.sh [project]`
(default `demo-ai`; `CLUSTER_NAME=compact` for the compact cluster), or `DAY2_S3=yes scripts/day2.sh <topology>`.
With a full ODF (`compact-ai`) it uses its MCG; otherwise ODF MCG standalone on `lvms-vg1`. Then bucket (OBC)
+ S3 connection in the RHOAI dashboard, PUT/GET/DELETE test. Needs ODF or LVM Storage. Do not use MinIO.

### 6. Destroy
`scripts/destroy-cluster.sh <sno|sno-ai|compact|compact-ai> --dry-run` (show), then `-y`. VMs + disks, cluster and
infra-env in the Assisted Installer, ISO, kubeconfig, password. The Assisted Installer pod stays.

### 6b. Wipe the whole lab (hub and spokes)
From `ztp/` on the spokes host: `scripts/wipe-lab.sh --dry-run`, then without it (asks; `-y` only if the user asked to
wipe). Keeps the Assisted Installer, the mirror registry, Gitea, the network and DNS.

### 7. Manual mode: the user wants to see or run the API calls
`docs/02-sno.md` and `docs/03-compact.md` give every curl of a deployment in order, `docs/01-api-basics.md`
the read calls (status, validations, events), `docs/04-operators.md` the operator calls (Assisted
Installer and Kubernetes API), `docs/06-destroy.md` the deletion. When asked to do a step by hand or
to explain a step: `source config/lab.env && source config/<topology>.env`, then show and run the
curl of that step from the docs, one step at a time, and show the relevant part of the response.
Delete temporary JSON files that contain the pull secret.

### 8. Disconnected lab (`docs/14-disconnected.md`)
- Services up: `curl -s https://registry.lab.test:8443/health/instance`, `curl -s http://images.lab.test/healthz`,
  `curl -s -o /dev/null -w '%{http_code}' http://git.lab.test:3000/api/healthz`; `airgap/airgap-boundary.sh status` on each host.
- Deploy as usual (`scripts/deploy-sno-hub.sh`): `deploy-cluster.sh` adds the mirror to the install-config, the
  discovery ISO and the manifests, and logs `install-config: N mirrored sources` and `Manifest added: openshift/99-mirror-*`.
  Missing lines mean `config/local.env` does not set `MIRROR_RESOURCES_DIR`: stop and report.
- Check after the installation: `oc -n openshift-marketplace get catalogsource` (`redhat-operators`, image on the
  mirror, `READY`), `oc get operatorhub cluster -o jsonpath='{.spec}'` (`disableAllDefaultSources: true`), every pod
  image from `registry.lab.test:8443` or the release digests.
- Mirroring (`airgap/mirror.sh`), the services (`airgap/setup-*.sh`) and the boundary (`airgap-boundary.sh on|off`)
  are host operations of several hours or that change the network: only when the user asks.

### 9. GPU passthrough (`docs/16-gpu-passthrough.md`)
- Host (once, root, then reboot after `virsh shutdown <vm>`): `scripts/host-pci-passthrough.sh setup --dry-run`, then
  `setup`; `status` after the reboot: devices on `vfio-pci`, upstream port ASPM Disabled, 0 PCIe errors (with
  `PCI_PASSTHROUGH_LINK_SPEED=8`: Target Link Speed 8GT/s, the GPU link at 8 GT/s under load). It changes
  the boot settings of the host: ask first.
- VM: `PCI_PASSTHROUGH="0000:01:00.0 0000:01:00.1"` in `config/local.env` before `deploy-sno*.sh` (preflight checks
  it), or `virsh attach-device <vm> <hostdev.xml> --live --config` on a running VM.
- Cluster: `install-operator.sh nfd`, `install-operator.sh gpu-operator-certified -s certified-operators`,
  `oc apply -f manifests/gpu/nfd-instance.yaml`, then `manifests/gpu/clusterpolicy.yaml` (RHEL 10 driver image:
  the CSV default is RHEL 9 and fails on OpenShift 5.0). Expected: ClusterPolicy `ready`, node `nvidia.com/gpu: 1`.

## Rules
- Ask for confirmation before any destruction, or before editing host files, unless the user explicitly asked for it.
- Never print or commit the pull secret, kubeconfig, kubeadmin password or S3 keys.
- Report results with numbers (versions, statuses, durations) and failures as they are.
- **Separate what you verified from what you assume.** Only state as fact what you checked with a command in
  this run (cite it). Label the rest *assumed* / *not verified*. Never call an error "known" or
  "non-blocking" unless `docs/` says so or you checked its impact.
- A pod in `CrashLoopBackOff` or a CR that is not `Ready` is a problem to report, even if a script exited with 0.
  ClusterVersion `Available=False` or a Degraded ClusterOperator is never "known" by default: look it up in
  `docs/troubleshooting.md`, else diagnose it and report it as open.
- **Never edit the `status` of a resource** (ClusterVersion history, ClusterOperator, CSV...) and never forge
  timestamps to make a check or an operator pass: it hides the cause and leaves the cluster lying about its
  state. Fix the cause (`docs/troubleshooting.md`, `scripts/day2.sh`), or stop and report.
- Do not patch or restart cluster components outside the documented fixes without asking first.
- Disconnected lab: never turn the boundary off, delete images of the mirror registry or remove `/opt/airgap` without
  the user asking. A pull error is a missing image or mirror setting to report (`docs/14-disconnected.md`,
  troubleshooting), not a reason to give the VMs the Internet.

## References (in the repo)
- `docs/00-lab-setup.md` host, network, DNS, NTP, Assisted Installer pod
- `docs/01-api-basics.md` API objects, read calls, states
- `docs/02-sno.md`, `docs/03-compact.md` deployments step by step
- `docs/04-operators.md` operators at install time and day 2
- `docs/05-openshift-ai-s3.md` OpenShift AI on SNO, KServe fix, S3 storage
- `docs/06-destroy.md` destruction
- `docs/07-day2.md` day-2 steps by profile, with their manual commands
- `docs/08-compact-odf-ai.md` compact cluster with full ODF and OpenShift AI: why day 2, sizing, steps
- `docs/09-openshift-versions.md` choosing the OpenShift version, updating the versions and the Assisted Installer
- `docs/10-ovs-vlans.md` Open vSwitch trunk, simulated VLANs, VLAN networks on the SNO bond
- `docs/11-okd-sno.md` OKD: release, SCOS ISO, policy.json fix, community operators
- `docs/15-web-consoles.md` web consoles of the lab: addresses, logins, screenshots
- `docs/16-gpu-passthrough.md` a GPU for the SNO: host (vfio-pci, ASPM), VM (`pci_passthrough`), NVIDIA GPU Operator
- `docs/14-disconnected.md` disconnected lab: services, mirror, boundary, hub from the mirror, its troubleshooting
- `docs/troubleshooting.md` problems already met and their fixes
- `README.md` (this directory) user guide: install the skill, example prompts
