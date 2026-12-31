---
name: ztp-lab
description: "GitOps ZTP lab: install, configure, debug and remove OpenShift spokes from a SNO hub (ACM, SiteConfig, TALM, Argo CD), and use OpenShift AI on them."
version: 4.2.0
author: assisted-installer-deepdive
platforms: [linux]
prerequisites:
  commands: [oc, terraform, virsh, curl, jq, git, dig, htpasswd, podman]
metadata:
  hermes:
    tags: [OpenShift, ZTP, GitOps, ACM, MCE, SiteConfig, ClusterInstance, TALM, PolicyGenerator, ArgoCD, metal3, Redfish, sushy-tools, KVM, OpenShiftAI, RHOAI, ODF, NooBaa, S3, OKD, stolostron, OpenDataHub, HCI, ODF, Ceph, OpenShiftVirtualization, KubeVirt]
    category: devops
    related_skills: [hci-cluster, assisted-installer-lab, local-registry]
---

# GitOps ZTP lab (hub SNO + spokes on KVM)

Drives the GitOps ZTP part of the `assisted-installer-deepdive` repository, folder `ztp/`. The hub is the
SNO of the same repository (skill `assisted-installer-lab`, profile `sno-hub`); this skill starts once the
hub exists.

**Today (since 2026-12-28) there is no hub and no spoke**: the three hosts hold `hci-cluster` (skill `hci-cluster`). `scripts/lab-health.sh` then checks that cluster, and
`scripts/build-next.sh` stops with a question. Everything below is for building the hub again, or for the parts hci-cluster shares (demos, workspaces, waas).

## When to Use
Load this skill when the user asks to:
- know the state of the ZTP lab (hub, spokes, Argo CD, policies, workspaces);
- prepare the ZTP hub, add, replace or remove a spoke (single node, with its own GPU, or the three-node hci01),
  connected or disconnected, with OpenShift or OKD;
- change a spoke's version, configuration (policies, TALM waves) or network (bond, VLAN), or its role;
- follow or debug a ZTP installation;
- deploy workloads from Git, or use OpenShift AI on a spoke: projects, connections, workbenches, RAG, the
  workbenches demo, Workspace as a Service (a user's workspace by Git or by the API), serving a model of Hugging Face
  from any source (hf://, S3, oci://) by a pipeline, the dashboard or Git.
The hub itself (deploying the SNO) is the skill `assisted-installer-lab`.

## Hard rules (read first; they apply to every procedure below)
1. **Git: never commit on `main`, never push `main`, never merge.** Every change of the repository goes on a branch
   and a pull request that the user merges:
   `git switch -c <topic> origin/main`, edit, `git add <files>`, `git commit`, then, with the user's agreement,
   `git push -u origin <topic>` and `gh pr create --base main`. Without agreement, leave the work committed on the
   branch and say so. Never leave files uncommitted on `main`, and never tell the user to push to `main`.
2. **Secrets: never print or commit them** (passwords, keys, tokens, kubeconfigs: `credentials/`, `kube/`,
   `/etc/ztp-lab/llm-api-key`, `/etc/sushy/bmc-password`). Say where they are.
3. **Decide alone or ask**: the table of `../../AGENTS.md`. Destroying (VM, cluster, namespace, workspace, user) = ask; one question for a whole plan.
4. **Never claim a check you did not run.** If a tool is missing (`helm` is not installed on the hosts), say what
   was not verified. Report with numbers; separate what you checked (cite the command) from what you assume.
5. **Never edit the `status` of a resource**, never patch a policy to make it compliant: fix the cause or report.
6. **The remote LLM is shared**: a few requests, one after the other, no load test; never connect to its machine.

7. **Read the guides by part, never whole.** `ztp/README.md` is ~68,000 tokens, more than the context of some
   models: find the part with `grep -n '^## \|^### Step' $ZTP_DIR/README.md`, then read its lines with
   `sed -n '<from>,<to>p' $ZTP_DIR/README.md`. The same for the long files of `docs/`.

**Source of truth = the repo** (`ztp/README.md`, `ztp/scripts/`, `ztp/hub/`, `ztp/siteconfig/`, `ztp/policies/`,
`ztp/lab/`). This skill orchestrates them; do not rewrite them unless you have to. `REPO_DIR` = the directory
two levels above this file after resolving symlinks; the ZTP files are in `$REPO_DIR/ztp`:
```bash
REPO_DIR=$(cd "$(dirname "$(readlink -f <path of this SKILL.md>)")/../.." && pwd)
ZTP_DIR=$REPO_DIR/ztp
export KUBECONFIG=$REPO_DIR/kube/config-hub-cluster     # the hub
```
Run everything from `$ZTP_DIR`, as root (the paths below, `scripts/`, `siteconfig/`, `policies/`, are relative to it).

## Start here: the graph of every task

```mermaid
flowchart TD
  A0[Task] --> E{kube/config-hub-cluster there?}
  E -->|no, but config-hci-cluster| HC[Skill hci-cluster<br/>a hub is asked: ask, hci-cluster goes first]
  E -->|no cluster at all| BN[Loop 5: build]
  E -->|yes| B
  B[scripts/lab-health.sh]
  B -->|KO| R[Loop 1: repair] --> B
  B -->|0 KO| C{In the table below?}
  C -->|yes| D[Open that one reference, run its scripts]
  C -->|no| E[grep the parts of ztp/README.md, then ls scripts demos]
  E -->|found| D
  E -->|not found| F[Say so to the user, propose a plan, wait for the agreement]
  D --> G{Changes Git?}
  G -->|yes| H[Loop 2: change] --> V
  G -->|an application with a model| M[Loop 6: application] --> V
  G -->|another OpenShift version| O[Loop 7: version] --> V
  G -->|no| V[Prove it on the cluster itself, then lab-health.sh]
  F --> G
  V -->|not proven| R
  V -->|proven| P[clean-leftover-pods.sh] --> L[Loop 4: keep the lesson, the graphs and the loops] --> Z[Report: numbers, what was not checked]
```

**Do not write what exists.** Before a command of more than a line, a polling loop or a manifest, look here:

| You are about to | Use |
| --- | --- |
| check hosts, VMs, clusters, GPUs, models one by one | `scripts/lab-health.sh`; one spoke in detail: `scripts/status.sh <spoke>` |
| prepare a host (KVM, pool, Open vSwitch, bridge, DNS, GPU on VFIO), or write the address of a host, card or GPU anywhere | `scripts/lab-hosts.py discover`, then `prepare` (repository root; it sends `scripts/host-facts.py`, `scripts/host-prepare.sh`): `references/build-lab.md`, Hosts |
| build the hub and the spokes, or find where a construction stopped | `scripts/build-next.sh`: it names the next command (`references/build-lab.md`) |
| run a step longer than a few minutes | `../scripts/detached.sh <log> <command>`, then `--status <log>`: never `nohup` by hand |
| know if an operator exists for an OpenShift version | `scripts/catalog-channels.sh <5.0> [operator]`: no cluster needed |
| install the GPU operator, NVIDIA or AMD, or a card was changed | `../scripts/hub-gpu.sh` (it finds the maker; `--check`); graph in `../docs/16-gpu-passthrough.md` |
| open a branch, or one was merged | `../scripts/clean-branches.sh --apply` (3 branches at most) |
| install OpenShift AI on the hub | `scripts/hub-openshift-ai.sh` |
| delete failed pods | `scripts/clean-leftover-pods.sh` |
| fill or check the local registry, add an image to it | `../airgap/registry-status.sh`, then the skill `local-registry` |
| write the files of a new spoke | `scripts/new-spoke.sh <spoke> --ip ... --host ... [--gpu ...]` (one NIC, copied from spoke04) |
| check the files, addresses, DNS, BMC of a new spoke | `scripts/spoke-preflight.py <spoke>` |
| poll an installation | `scripts/spoke-wait.sh <spoke>`, in the background: it always ends (0 done, 1 failed, 2 stalled) |
| install the PolicyGenerator plugin, render policies | `scripts/render-policies.sh [--check]` |
| write a ClusterGroupUpgrade | `scripts/apply-policies.sh <spoke>` (shows), `--yes` (applies, waits) |
| create a bucket, install ODF on another cluster | `scripts/shared-s3.sh <cluster> <project>` |
| read the kubeconfig or password of a new spoke | `scripts/spoke-credentials.sh <spoke>` |
| give the CA of the shared S3 to its clients (new spoke03) | `scripts/shared-s3-ca.sh`: no pull request, no approval |
| set or change the administrator login of the clusters | `scripts/lab-admin.sh`; the user types the password (`set`), never the agent |
| create the Secrets of a spoke | `scripts/create-spoke-secrets.sh <spoke>` |
| prepare a host for a GPU, put it on the LAN | `../scripts/host-pci-passthrough.sh`, `../terraform/network/lan-bridge.sh` (NetworkManager) or `../terraform/network/lan-bridge-netplan.sh` (Ubuntu) |
| write an InferenceService, a vLLM runtime, a copy job to S3 | `demos/spoke-gpu-model/run.sh <spoke>` (GPU), `demos/model-serving` (CPU, any source) |
| write an assistant for the clusters | `demos/hub-troubleshooter/run.sh <spoke>` |
| change that assistant, or ask it a question from a shell | loop 6; `demos/hub-troubleshooter/ask.sh <spoke> "question"` |
| create a project, a connection, a workbench | `scripts/rhoai-project.sh <spoke> [project]`; a user's workspace: `references/waas.md` |

A script that fails is repaired in the repository (branch, PR), not replaced by commands typed by hand.

## The loops (each one has an end)

A loop repeats only when something changed since the last round. **The same check failing twice after the same fix, or
three rounds in all: stop, report what was tried and what was seen, ask.** Never widen a fix to get out of a loop.

1. **Repair**: `scripts/lab-health.sh` → the first `KO` → its `fix:` → `[alone]`: do it; `[ask]`: ask (rule 3) →
   `scripts/lab-health.sh`, then the same for each `WARN`. A `started ... min ago` is not a round: wait, most boots settle within 15 min.
2. **Change**: edit on a branch → `scripts/render-policies.sh --check` (policies) or `scripts/spoke-preflight.py <spoke>`
   (spokes) → until 0 KO → PR, the user merges → refresh Argo CD → `scripts/apply-policies.sh <spoke>` if it was already installed → check
   on the cluster. Then the local `main`:
   `git -C $REPO_DIR pull --ff-only origin main` (from a worktree, ask the user to run it).
3. **Wait**: `scripts/spoke-wait.sh` or the `run.sh` of a demo, in the background; do something else, act on the exit code.
4. **Keep the lesson**: a problem that cost time and is not in the repository → a check in a script if a machine can see
   it, otherwise a line in the troubleshooting table of the README part → the graph,
   the loop and the table that describe what changed (a new loop gets its graph) → `../skills/check-skills.sh` → same PR.
5. **Build**: `scripts/build-next.sh` → do its NEXT → again, until COMPLETE.
6. **Application with a model** (graph: `references/openshift-ai.md`): offline tests → deploy → real questions whose answer you
   know → a wrong answer is first a missing fact: fix the tool, then the code, the prompt last → again.
7. **OpenShift version** (graph: `references/configuration.md`): catalog → boot image → every place that names the old one → 0 KO →
   PR → build or update.

**Leftover pods are deleted, always** (rule of the user, no need to ask): after an installation, a reboot, an update or a repair,
once `lab-health.sh` shows 0 KO, run `scripts/clean-leftover-pods.sh`. It deletes only failed pods whose work is done by a
healthy owner, and pods created before the registry. What it lists as `KEPT` is not a leftover: read its log and report it, never delete it to clean a report.

## Index of the procedures

This file holds what every task needs. The procedures are in `references/`: open the one of the task before acting, with
`skill_view(name="ztp-lab", file_path="references/<file>")`, or read
`$REPO_DIR/skills/ztp-lab/references/<file>` if your agent has no `skill_view`. Open only the one you need.

| Task | Procedures | File |
| --- | --- | --- |
| **Build everything**, from the hosts to the applications, or resume a construction that stopped | 0b | `references/build-lab.md` |
| Prepare the hub (once), disconnected lab, the lab with OKD | 1, 1b, 1c | `references/hub-variants.md` |
| Add, remove or replace a spoke; the hyperconverged cluster hci01; change the role of a cluster | 2, 3, 1d, 1e | `references/spokes.md` |
| A spoke with its own GPU on another host, the shared S3, a model on that GPU, which model an application should use | 2b, 9, 9b, 9c | `references/gpu-spoke.md` |
| Configuration of a spoke (policies, TALM, versions, **change of OpenShift version**), its network (bond, VLAN) | 4, network | `references/configuration.md` |
| Debug an installation: the first layer that is not done | 5 | `references/debug.md` |
| Workloads from Git (ApplicationSets, Placements) | 6 | `references/workloads.md` |
| OpenShift AI: RAG, legal knowledge base, workbenches demo, a project through the API, any model from any source (model serving: pipeline, WUI, Git), a model on the GPU of the hub used by a spoke, the troubleshooter app of the hub and its spokes with a GPU panel and actions on approval | 7, 7b, 7c, 7e, 7f, 8 | `references/openshift-ai.md` |
| Workspace as a Service: a user's workspace by Git or by the API, users, quotas | 7d | `references/waas.md` |

## Lab constants (the lab until 2026-12-28; the GPU of 192.168.8.80 is now a Radeon RX 6900 XT)

| Item | Value |
| --- | --- |
| Hosts | three (the third, **GPU host** `192.168.8.82`, Ubuntu 26.04, RTX 5080, runs only `spoke04`: README part 25), on the LAN `192.168.8.0/24` (router `192.168.8.1`), `lab-net` bridged on `br0` on both (README part 16): **hub host** `192.168.8.80` (VM `sno-hub`, its Assisted Installer, `/opt/assisted-installer-deepdive` with `config/local.env`, reached with `ssh root@192.168.8.80`); **spokes host** `192.168.8.83` (spoke VMs, sushy-tools, this repo, the credentials). Run this skill on the spokes host |
| Hub | SNO `hub-cluster.lab.test`, VM `sno-hub` on the hub host, `192.168.8.41`, OpenShift 5.0.4, 16 vCPU / 48 GiB, ACM 5.0 (`release-5.0`), GitOps `gitops-1.22`, TALM `stable`; GPU GeForce RTX 3070 8 GB passed from the hub host (OCuLink), NFD + NVIDIA GPU Operator, `nvidia.com/gpu: 1` (deepdive `docs/16-gpu-passthrough.md`); machine type q35 (NICs `enp1s0`..`enp4s0`), `/var/lib/containers` 250 GiB; OpenShift AI 3.6 (dashboard + KServe only, `ztp/hub/openshift-ai*.yaml`) serves `qwen3-4b` on the GPU in project `gpu-models` (README part 24) |
| Spokes | one at a time on the spokes host, and `spoke04` on the GPU host: `192.168.8.43`, OpenShift 5.0.4, one NIC, 22 vCPU / 50 GiB, label `ztp-profile=sno-rhoai-gpu` (LVM, NFD, NVIDIA GPU Operator, OpenShift AI 3.6 `stable-3.x`: dashboard, workbenches, KServe), `qwen3-14b` on the GPU in project `gpu-models`. **S3: one for all**, the NooBaa of spoke03; a bucket for a project of any cluster: `scripts/shared-s3.sh <cluster> <project>` (spoke03 off = no S3). `spoke01` = `10.17.3.30`, OpenShift 5.0.1, profile `sno-odh` (removed, folder kept, line commented); `spoke02` = `10.17.3.31`, OpenShift 4.22.22, `sno-rhoai` (removed, folder kept); `spoke03` = the network of the hub: `ens3` `192.168.8.42` (lab-net bridged on the LAN, MAC `ba:bb:cc:11:92:20`, gateway the router, DNS and NTP `192.168.8.83`), `bond2` = `ens4`+`ens5` active-backup on the trunk `osp-trunk-network`/`vlan-all` with VLAN 21 `10.21.0.42` (added by policy), `ens6` `192.168.122.32` (rhoso-ctlplane); labels `ztp-profile=sno-rhoai` + `ztp-network=bond2-trunk` + `ztp-waas=enabled`, OpenShift 5.0.4, OpenShift AI 3.6 (channel `stable-3.x`); workloads `rhoai-demo` and `rag-demo` in parts 10-11, none since part 21 (label `ztp-workloads` commented out; demo projects of README part 21 instead). VMs `<spoke>-node0` on the spokes host, 16 vCPU / 48 GiB (spoke03: 32 vCPU / 96 GiB since 2026-12-22), disks vda 120 GiB + vdb 100 GiB (LVM) |
| BMC | spoke04: sushy-tools of the GPU host, `http://192.168.8.82:8100`, same password file. Others: sushy-tools on the spokes host (service `sushy-tools`, Quadlet), `http://192.168.8.83:8100` (`SUSHY_LISTEN_IP=192.168.8.83 lab/setup-sushy.sh <vm>`), user `admin`, password `/etc/sushy/bmc-password` (never print it). Address in Git: `redfish-virtualmedia+http://192.168.8.83:8100/redfish/v1/Systems/<vm-name>` |
| DNS | dnsmasq on each host (`lab/two-hosts/`): the hub host answers for `hub-cluster.lab.test`, the spokes host for the spokes (`/etc/dnsmasq.d/ztp-<spoke>.conf`) and forwards `hub-cluster` to the hub host. Laptop: `lab/two-hosts/dnsmasq-laptop.conf` |
| Git | Argo CD Applications `clusters` (`siteconfig/`) and `policies` (`policies/`), repo and branch shown by `oc -n openshift-gitops get applications.argoproj.io -o custom-columns=APP:.metadata.name,REV:.spec.source.targetRevision` |
| Credentials | hub: `/opt/assisted-installer-deepdive/kube/config-hub-cluster`, `.../credentials/pwd-hub-cluster`; spokes, same place and names: `kube/config-<spoke>`, `credentials/pwd-<spoke>`, written by `scripts/spoke-credentials.sh <spoke>` from the Secrets `<spoke>-admin-kubeconfig` / `<spoke>-admin-password` of the hub (run it after each install, `--remove` after a removal). Never print the passwords |
| Memory | the spokes host (128 GiB) runs the spokes only: **one spoke at a time** at 32 vCPU / 96 GiB; stop Ollama (`systemctl stop ollama`) before installing a spoke, after asking. The hub host (93 GiB) runs the hub. The 3 hci01 nodes take 120 GiB: they only fit with KSM on (`grep . /sys/kernel/mm/ksm/{run,pages_sharing}`, ~8.5 GiB saved per node); no other spoke at the same time; a host OOM kills a node VM (`journalctl -k | grep -i 'out of memory'`): `virsh start` it, Ceph recovers by itself |

## Long steps

A spoke takes ~50 min to install and 5 to 10 min for its policies: `scripts/spoke-wait.sh <spoke>` in the background
(loop 3). Normal plateaus: BareMetalHost `inspecting` ~8 min; AgentClusterInstall `finalizing 80%` up to 28 min.

## 0. State of the lab (always first)
```bash
scripts/lab-health.sh        # read only, a few seconds: hosts, VLANs, services, VMs, hub, GPU, models, Argo CD, spokes
```
**When to run it**: a question about the state; before a change; after a reboot of a host; when something does not answer; after a repair. Then `scripts/status.sh <spoke>` for the detail of one spoke.

**How to read it**: exit code = number of `KO`; each `KO` says how to fix it when the fix is known. Report the `KO`,
then the `WARN` that matter. The script repairs nothing: do each `fix:` marked `[alone]`, ask for those marked `[ask]`.
- `STALE`: the hub keeps the last known state of a spoke that is off (`Compliant`, `Synced`, even `Available=True` for
  some minutes). Never report it as the present state.
- `booted ... min ago`, `started ... min ago`, `Ready for ... min only`: an `OK` may still be an old status. Wait and
  run it again before touching pods, models or operators; most of them recover alone (a GPU model waits for the GPU
  Operator and for the KServe webhooks).
- Applications `Unknown` for a spoke that is off are a consequence: repair the spoke, not Argo CD.
- Failed pods (`Error`, `ContainerStatusUnknown`): `scripts/clean-leftover-pods.sh`, once the cluster is healthy.

**After a reboot of the spokes host**, in this order, once the user agrees:
1. `../terraform/network/setup-ovs.sh`: the VLAN ports lose their addresses (idempotent; `lab-ovs.service` does it at
   each boot when it is enabled);
2. `virsh start <spoke>-node0` if it is off. `spoke03-node0` has autostart since 2026-12-26 (`virsh autostart`), other
   spoke VMs do not: Terraform sets `autostart = false`, and its next apply on spoke03 would put it back. Check the free
   memory first (Lab constants, Memory); `virsh autostart --disable spoke03-node0` before running another spoke instead;
3. `scripts/lab-health.sh` until 0 `KO`. A `KO` that
   no longer changes after ~15 min is a real problem. Two are known, with their fix in README part 14: Applications
   `Unknown` with `parseableType`, and DataScienceCluster `Not Ready` with `degraded: ogx`.

If the hub is missing: `scripts/build-next.sh` (`references/build-lab.md`); it is deployed on the hub host with the skill `assisted-installer-lab` (on `HUB_HOST` of `config/lab-hosts.env`, `cd /opt/assisted-installer-deepdive && scripts/deploy-sno-hub.sh`, ~56 min), then copy `kube/config-hub-cluster` and `credentials/pwd-hub-cluster` to the same paths on the spokes host.

## Other rules
- A policy `Compliant` is not the end: check the spoke itself (nodes, ClusterVersion, DSC, StorageCluster).
- No second spoke on the spokes host while one runs unless the user agrees (memory); another host is another matter.
- Secrets are created by `scripts/create-spoke-secrets.sh`, never stored in `siteconfig/`.

## References (in the repo)
- deepdive `docs/15-web-consoles.md`: every web address of the lab with its login and where the password is (give
  these to a user who asks how to reach a console; never print a password)
- `docs/rag-on-openshift-ai.md`: how the RAG of OpenShift AI works (OGX, KServe/vLLM, pgvector, Docling, KFP, Gen AI
  Studio, TrustyAI; ingestion and question flows; lessons of the Technology Preview)
- `README.md` parts 1-2 (concepts, lab), 3 (hub), 4-5 (bare metal, ClusterInstance), 6 (policies, TALM),
  7 (first spoke), 8 (replace a spoke, S3 object storage), 9 (spoke with the network of the hub: bond, VLAN,
  secondary NIC), 10 (workloads from Git, external model, OpenShift AI through the API),
  11 (RAG application), 12 (monitor and debug), 13 (living with Git), 14 (troubleshooting), 15 (this skill),
  16 (two hosts, ports between hub and spoke), 17 (disconnected lab; deepdive `docs/14-disconnected.md`), 18 (the same lab with OKD), 19 (hyperconverged cluster hci01), 20 (change the role of a cluster: hci01 to OpenShift AI), 21 (OpenShift AI workbenches in action, videos), 22 (Workspace as a Service: Git and API), 23 (any model, any
  source: model serving by a pipeline, the dashboard and Git), 24 (a model on the GPU of the hub, the troubleshooter),
  25 (spoke04: a spoke with its own GPU, one S3 for all); the table "The scenarios of this lab" at the top lists them with what each teaches;
  workloads/ = the third layer (parts 10, 11)
- `skills/ztp-lab/README.md` user guide of this skill
