# Build the whole lab: hosts, hub, spokes, applications (skill `ztp-lab`, procedure 0b)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`;
`export KUBECONFIG=$REPO_DIR/kube/config-hub-cluster` once the hub exists. From nothing, or to resume a construction that stopped.

## The loop

```mermaid
flowchart LR
  P0[Once: lab-hosts.py prepare and build-next.sh, then one plan with every point to ask] --> N
  N[scripts/build-next.sh] -->|NEXT| D[Do it, that one only, no question]
  N -->|STOP, not in the plan| Q[Ask the user] -->|yes| D
  D --> N
  N -->|same NEXT, 3rd time| X[Stop: report, ask]
  D -->|a long step| W[scripts/detached.sh, then --status every few minutes] -->|exit 0| N
  W -->|exit 1| F[Loop 1: repair] --> N
  N -->|COMPLETE: it ran lab-health.sh, 0 KO| C[scripts/clean-leftover-pods.sh] --> H[Each WARN: its fix] --> R[Report: done alone, asked, not verified]
```

`scripts/build-next.sh` is read only: it looks at the lab, not at a memory of what was done. Never skip a stage, never redo a
stage it calls `done`. A long step (hub, spoke) runs detached: the same NEXT while it runs is not a failed round.

## The graph: order, and what each stage waits for

```mermaid
flowchart TD
  subgraph H [1 Hosts: the graph below]
    LD[lab-hosts.py discover: who is there, who does what] --> LP[lab-hosts.py prepare: 0 KO, 0 to do on each host] --> DNS[lab-hosts.py git: the files of the spokes match]
  end
  subgraph HUB [2 and 3 Hub]
    CM[Same commit of the repository on both hosts] --> AI[ai-pod.sh up: always the latest, 4.22+ and 5.x only] --> PF[preflight.sh sno-hub: 0 KO] --> DEP[deploy-sno-hub.sh by detached.sh, ~56 min] --> CR[kubeconfig copied to the spokes host] --> PH[prepare-hub.sh, ~10 min]
  end
  subgraph M [4 Machines, before Argo CD]
    VM[terraform, setup-sushy.sh, dnsmasq] --> SEC[create-spoke-secrets.sh] --> SP[spoke-preflight.py: 0 KO for each spoke]
  end
  subgraph Z [5 and 6 ZTP]
    RP[render-policies.sh --check: 0 KO] --> BG[bootstrap-gitops.sh main] --> W3[spoke-wait.sh spoke03, ~55 min] & W4[spoke-wait.sh spoke04, ~56 min] --> SC[spoke-credentials.sh]
  end
  subgraph APP [7 Applications]
    US[spoke-users.sh spoke03, first: names from Git, without it spoke03 refuses every login]
    GH[scripts/hub-gpu.sh: finds NVIDIA or AMD, then hub-openshift-ai.sh] --> M4[qwen3-4b]
    S3[S3 of spoke03 Ready] --> CA[scripts/shared-s3-ca.sh: its CA on the hub and spoke04, nobody to ask] --> M14[demos/spoke-gpu-model/run.sh spoke04]
    M4 --> RL[demos/hub-gpu-model/run.sh spoke03] --> TR[demos/hub-troubleshooter/run.sh spoke03]
    M14 --> TR
    TR --> LH[8 lab-health.sh: 0 KO] -->|KO: its fix, alone or ask| LH
  end
  DNS --> CM
  SC --> US
  PH --> VM
  SP --> RP
  PH --> GH
  SC --> S3
  PH -.-> LA[login of the lab: applied by prepare-hub.sh if credentials/lab-admin exists, else the user runs lab-admin.sh set]
```

## Hosts: discovered, then prepared

No address, card or disk is written anywhere: `scripts/lab-hosts.py` (repository root) reads each host, computes who does what from the
sizes of `terraform/sno/hub.tfvars` and of the `.tfvars` of the spokes in service, and `config/lab-hosts.env` gives the result to
the other scripts.

```mermaid
flowchart TD
  D[scripts/lab-hosts.py discover, read only] --> P{A placement fits?}
  P -->|a host is missing| K[The user: ssh-copy-id, or LAB_HOSTS] --> D
  P -->|KO: memory, GPU| U[The user: another host, smaller .tfvars, or one spoke less] --> D
  P -->|KO: a cluster would move| M[LAB_PLACE keeps it; never move it without agreement] --> D
  P -->|yes| S[Show the plan and the output of: lab-hosts.py prepare] --> A{Agreement?}
  A -->|no| X[Stop]
  A -->|yes| R[lab-hosts.py prepare --apply: packages, KVM, libvirt, pool, Open vSwitch, time, DNS, firewall]
  R -->|TODO: bridge| N[Agreement, then --apply --network: one host at a time, rolls back by itself] --> R
  R -->|TODO: reserve the GPU| G[Agreement, then --apply --gpu] --> B[Agreement, then reboot that host] --> R
  R -->|KO: BIOS, disk space, pull secret| H[Only a person can: say exactly what] --> R
  R -->|same line, 3rd time| L[Stop: /var/log/lab-host-prepare.log of the host]
  R -->|0 KO, 0 to do on every host| T{lab-hosts.py git}
  T -->|TODO| W[git --write on a branch, spoke-preflight.py, pull request] --> E
  T -->|OK| E[build-next.sh]
```

- A host is used only if it is Fedora, RHEL or its rebuilds, Debian or Ubuntu, not an appliance (TrueNAS, Proxmox), not a laptop,
  not on Wi-Fi, and trusted by SSH already. An unknown device is never contacted.
- The GPU: NVIDIA or AMD, alone in its IOMMU group, not a part of the processor. An AMD card goes to the hub only: the policies of the spokes are for NVIDIA. Two cards of the same model both leave the host.
- It never formats a disk (an empty one is only reported), reboots, moves a VM, or replaces a line of `config/local.env`.
- Tested from blank on Fedora 44 and Ubuntu 26.04, reboot included. Not on RHEL, nor with a real card on a blank host.

| Order that matters | Why |
| --- | --- |
| Machines and Secrets (4) before Argo CD (5) | `bootstrap-gitops.sh` starts every cluster of `siteconfig/kustomization.yaml` at once; a missing VM or Secret becomes a BMC error |
| `setup-sushy.sh` after every creation of a VM, on the host of that VM | A new VM has a new UUID, the BMC answers HTTP 500 with the old one. `SUSHY_LISTEN_IP=<address of that host> lab/setup-sushy.sh <vm>`; it writes `/etc/sushy` and restarts sushy-tools: ask for it together with the go of stage 4, not in the middle |
| spoke03 and spoke04 at the same time | Two hosts: no competition for memory. Never two spokes on the spokes host |
| S3 of spoke03 before the model of spoke04 | The model is read from it. spoke03 installed again = new CA: `scripts/shared-s3-ca.sh` |
| Both models before the troubleshooter | Its `run.sh` reads their URL and token |
| Hosts at 0 to do before the hub | On 2026-12-27 two hosts had lost the addresses of their VLANs at a reboot, and the hub was created without its GPU: nothing had said so |
| Same commit on both hosts before the hub | The hub is deployed with the copy of its own host: on 2026-12-27 it was 23 pull requests behind |
| `render-policies.sh --check` before `bootstrap-gitops.sh` | It needs the Argo CD of the hub, so not earlier; after, a wrong policy is found an hour later |
| CA of the new spoke03 before the model of spoke04 | `scripts/shared-s3-ca.sh`, never a file of Git: without it the bucket is refused |
| `spoke-users.sh` after `spoke-credentials.sh` | The policy names the Secret `htpass-secret`, which no Git file holds: without it `authentication` is Degraded. Without a name, it takes the users of `waas/users/`. A wipe keeps the passwords (`credentials/users-spoke03`) |
| `git status` after the `run.sh` of the demos | The CA files of the hub that they write are ignored by Git. `demos/model-serving/chat-app/run.sh` rewrites one that Git tracks (`spoke-ingress-ca.crt`), when it is used: `git checkout` it, or a pull request |
| GPU of the hub after `prepare-hub.sh` | It is not needed to install the spokes |

## Which lab

```mermaid
flowchart TD
  A{What did the user ask?} -->|the lab as it was| B[This file]
  A -->|no Internet| C[references/hub-variants.md 1b, then stages 4 to 6 here]
  A -->|no Red Hat product| D[references/hub-variants.md 1c]
  A -->|start again| E[Wipe: the graph below] --> B
  A -->|another OpenShift version| V[references/configuration.md, loop 7, before stage 5] --> B
  A -->|only one more spoke| F[references/spokes.md]
```

## Wipe, to start again

```mermaid
flowchart TD
  I[Inventory: workspaces, workbenches also the stopped ones, buckets] --> D[scripts/wipe-lab.sh --dry-run]
  D --> Q[Show the user what is lost and what could not be read] -->|agreement| W[scripts/wipe-lab.sh -y]
  Q -->|no| X[Stop]
  W -->|KO: still in the Assisted Installer| P[scripts/ai-pod.sh up, then destroy-cluster.sh sno-hub] --> C
  W -->|Done| C{Nothing left?}
  C -->|VM, disk or cluster of the lab still there| W
  C -->|clean| B[scripts/build-next.sh says: no hub]
```

"Nothing left" = no VM and no disk of the lab on the three hosts, and no `hub-cluster` in the Assisted Installer. Twice at most, then report.

`scripts/build-next.sh` knows the connected OpenShift lab only. `scripts/wipe-lab.sh` destroys the spokes and the hub, with the
buckets of the shared S3 and the models in them, `spoke04` included (on the GPU host). Run it from the main checkout: the
Terraform state is there, from a worktree it finds no spoke. One spoke only: `--keep-hub --spokes <spoke>`.

Details of each stage: README parts 3 and 16 (hub, two hosts), 4 and 5 (machine, cluster), 24 (hub GPU), 25 (spoke04).
