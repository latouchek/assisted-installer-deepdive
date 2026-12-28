---
name: hci-cluster
description: Build, check, repair or destroy hci-cluster, the three-node OpenShift cluster of the lab with one node VM on each host, without ZTP and without ACM (Assisted Installer, Ceph, Argo CD, OpenShift AI, GPUs, workspaces). Use for any task on hci-cluster, its nodes, its storage or its models.
version: 1.0.0
author: assisted-installer-deepdive
platforms: [linux]
metadata:
  hermes:
    tags: [OpenShift, HCI, Ceph, AssistedInstaller, ArgoCD, OpenShiftAI, GPU]
    category: devops
    related_skills: [assisted-installer-lab, ztp-lab]
---
# hci-cluster: one node per host

Rules: `AGENTS.md`. Plan, sizes, addresses, risks: `docs/18-compact-three-hosts.md`. Everything runs from the control host, in the main checkout
(`/opt/assisted-installer-deepdive`): the state of terraform and the credentials are there. Not `hci01`, a spoke of ZTP on one host (skill ztp-lab).

## Which path

```mermaid
flowchart TD
  T[Task on hci-cluster] --> N[scripts/hci-next.sh]
  N -->|COMPLETE| Q{What is asked?}
  Q -->|state| H[Report what it printed]
  Q -->|a change| W[Branch, pull request: Argo CD follows main]
  Q -->|destroy| A[Ask, then scripts/destroy-cluster.sh hci-cluster]
  N -->|NEXT, no STOP| B[Loop: build or repair]
  N -->|STOP| S{Covered by the yes given to the plan?}
  S -->|yes: show the dry run, then go| B
  S -->|no| A2[One question to the user]
```

## Loop: build or repair

```mermaid
flowchart LR
  X[scripts/hci-next.sh] -->|NEXT| R[That command, alone. Long: detached.sh, look every 5 min] --> C{Its log ends OK?}
  C -->|yes| X
  C -->|KO, 1st or 2nd time| F[Find the cause: read only, then the same command] --> C
  C -->|KO, 3rd time| S[Stop: cause, log, what was tried]
  X -->|COMPLETE| P[Delete leftover pods, report]
```

A long command that is lost with the session: `scripts/detached.sh`, then its `--status`. Order that matters: wipe, DNS, `ai-pod.sh up` (always the latest), `preflight.sh` at 0 KO, installation, storage, Argo CD, logins, cards, models, workspaces.

## You are about to / use

| You are about to | Use |
| --- | --- |
| know what comes next | `scripts/hci-next.sh` |
| wipe the former clusters | `ztp/scripts/wipe-lab.sh --dry-run`, then `-y`: only sno-hub, spoke03, spoke04 |
| check hosts, memory, cards, disks | `scripts/hci-vms.sh check` (read only), `scripts/preflight.sh hci-cluster` |
| update the Assisted Installer | on the hub host, `scripts/ai-pod.sh up` |
| install | `scripts/detached.sh /var/log/hci-deploy.log $PWD/scripts/deploy-cluster.sh hci-cluster` (50 to 90 min) |
| create, start or list a VM | `scripts/hci-vms.sh create`, `status`, `start-at-boot` |
| storage or registry not ready | `scripts/day2.sh hci-cluster` |
| Argo CD, logins, cards, models, workspaces | `scripts/hci-day2.sh gitops`, `logins`, `gpu`, `models`, `workspaces` |
| change what Argo CD applies | `ztp/hci/`, on a branch |
| delete leftover pods | `ztp/scripts/clean-leftover-pods.sh hci-cluster` |

## What to know

- A card is never written anywhere: `hci-vms.sh` gives the VM what its host reserved for it (`vfio-pci`), `hub-gpu.sh` finds the maker. Another card in a host:
  graph of `docs/16-gpu-passthrough.md`. AMD: the models of `ztp/hci/models` are for NVIDIA.
- Never stop two nodes at once: two of three keep etcd and Ceph alive. Before a reboot of a host: `oc get nodes` 3 Ready, Ceph `HEALTH_OK`.
- .82 is short of memory (50 GiB for its node): nothing else on that node.
- Argo CD never deletes an operator here (`prune: false`); a workspace is deleted when its file leaves `ztp/waas/users/`.
- Not ready yet: the troubleshooter (it needs ACM), RAG and model serving on this cluster. Do not improvise them: say so.
