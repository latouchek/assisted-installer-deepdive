---
name: hci-cluster
description: Build, check, repair or destroy hci-cluster, the three-node OpenShift cluster of the lab with one node VM on each host, without ZTP and without ACM (Assisted Installer, Ceph, Argo CD, OpenShift AI, GPUs, workspaces). Use for any task on hci-cluster, its nodes, its storage or its models.
version: 1.1.0
author: assisted-installer-deepdive
platforms: [linux]
metadata:
  hermes:
    tags: [OpenShift, HCI, Ceph, AssistedInstaller, ArgoCD, OpenShiftAI, GPU]
    category: devops
    related_skills: [assisted-installer-lab, ztp-lab]
---
# hci-cluster: one node per host

**It is the lab of today** (since 2026-12-28): no hub, no spoke, no local registry beside it. Rules: `AGENTS.md`. Plan, sizes, addresses, risks: `docs/18-compact-three-hosts.md`. Everything runs from the control host, in the main checkout
(`/opt/assisted-installer-deepdive`): the state of terraform and the credentials are there. Not `hci01`, a spoke of ZTP on one host (skill ztp-lab).

## Which path

```mermaid
flowchart TD
  T[Task on hci-cluster] --> N[scripts/hci-next.sh]
  N -->|COMPLETE| Q{What is asked?}
  Q -->|state| H[hci-stop-test.sh check, and maas/run.sh --check<br/>Report what they printed]
  Q -->|a change of what Argo CD applies| W[Branch, pull request: Argo CD follows main]
  Q -->|a model| MO[Loop: a model]
  Q -->|an application of our own| AP[Loop: an application]
  Q -->|a card is changed| CS[Loop: change a card]
  Q -->|a node or a host must stop| Z[Ask, then the loop: stop one node]
  Q -->|everything off or on| PW[Ask, then the loop: off, then on]
  Q -->|destroy| A[Ask, then scripts/destroy-cluster.sh hci-cluster]
  N -->|not 3 nodes Ready| L[Loop: a node or a host is lost]
  N -->|NEXT, no STOP| B[Loop: build or repair]
  N -->|STOP| S{Covered by the yes given to the plan?}
  S -->|yes: show the dry run, then go| B
  S -->|no| A2[One question to the user]
  W & MO & AP & CS & Z & PW & L & B --> E[End of every path: the loop: finish]
```

## Loop: finish

```mermaid
flowchart LR
  N[hci-next.sh COMPLETE<br/>hci-stop-test.sh check: whole] -->|a line| R[Its cause, its NEXT] --> N
  N -->|both| P[clean-leftover-pods.sh hci-cluster] --> G{A script, an order or a trap changed?}
  G -->|yes| D[Graph, loop, table, then skills/check-skills.sh] --> C
  G -->|no| C[Commit on the branch, push with the user's agreement]
  C --> B[backup-control-host.sh] --> E[Report: done, asked, not verified]
```

Same line twice after the same fix, or three rounds: stop, report, ask. This holds for every loop of this file.

## The stages, in this order

```mermaid
flowchart LR
  A[ai-pod.sh up<br/>preflight 0 KO] --> B[Installation<br/>storage, registry<br/>50 min] --> C[start-at-boot] --> D[gitops<br/>OpenShift AI] --> E[logins] --> F[gpu] --> G[models] --> H[workspaces] --> I[troubleshooter] --> J[rag<br/>12 min] --> K[serving<br/>8 min] --> L([COMPLETE])
  L -.->|only if asked| O[maas<br/>5 min] -.-> P[publish.sh<br/>5 min] -.->|only if asked: qwen3-4b stops| Q[two-cards.sh<br/>--check, --apply, --test<br/>4 min]
```

`hci-next.sh` knows where you are: never skip a stage, never start two at once.

## Loop: build or repair

```mermaid
flowchart LR
  X[scripts/hci-next.sh] -->|NEXT| R[That command, alone] --> G{It says: started, log ...?}
  G -->|yes| W[detached.sh --wait LOG]
  W -->|STILL RUNNING| T[Write the STATUS line to the user] --> W
  W -->|FINISHED| X
  G -->|no, it ended OK| X
  W -->|FAILED| F[tail of the log, find the cause: read only.<br/>Then the same command, 2 times at most] --> G
  F -->|3rd failure| S[Stop: cause, log, what was tried]
  X -->|COMPLETE| P[Loop: finish]
```

`--wait` lasts 160 s at most: STILL RUNNING is not a failure, run the same command again.
**Never stay silent**: each time a script prints `STATUS (tell the user)`, write that line in your message, then the lines `Right now` in plain words: which operator, component, model or pod, since when, and each `TO WATCH`. Never only "still waiting". Then what you do next, before the next command. The user sees only what you write. A build takes about 2 hours: do not end your turn while a stage runs, unless you cannot wait.

## Loop: stop one node

```mermaid
flowchart LR
  K[scripts/hci-stop-test.sh check] -->|whole| T[hci-stop-test.sh N, detached] --> E{EXIT=0?}
  K -->|a line| W[Wait 5 min, 3 times at most, then the cause of that line] --> K
  E -->|yes, another node to do| K
  E -->|yes, last one| P[Report the silences it measured]
  E -->|no| S[Stop: no other node. Which line is KO, its cause]
```

A model comes back about 5 to 10 min after its node: vLLM loads it again. That is not a failure.

## Loop: a node or a host is lost

```mermaid
flowchart TD
  X[A node NotReady] --> P{Its host: ping, then ssh?}
  P -->|both| V[hci-vms.sh status, start the VM if it is off<br/>Ready in about 5 min]
  P -->|ping, no ssh: frozen| F[Ask: photo of the screen, then a restart by the user]
  P -->|nothing| U[Ask: is it on purpose? Stop no other node meanwhile]
  F & U -->|the host is back| V
  U -->|the host is dead| D[docs/21-host-with-ansible.md, part 6 for the control host. Ask]
  V --> C[Pods in CrashLoopBackOff since the stop:<br/>read the log, delete them once] --> R[scripts/hci-rebalance.sh]
  R -->|KO, Ceph still repairs| W[Wait 1 min, 10 times at most] --> R
  R -->|NEXT --apply| A[hci-rebalance.sh --apply] --> R
  R -->|NEXT, 3rd time, or not enough| S[Stop: say which node is full]
  R -->|OK| M[Models Ready in 10 min] --> T[MODEL=qwen3-14b publish.sh --test] --> E[Loop: finish. Cause of the stop, or: cause unknown]
```

The pods of the lost node go to the two others after 5 min and never come back alone: the models then wait for memory or CPU. Seen on 2026-12-31 (host .83).
OpenShift AI may stay `Not Ready` with `degraded: ogx`: `hci-next.sh` gives the command. Never the stage `gitops` again for that.

## Loop: the whole cluster off, then on

```mermaid
flowchart LR
  A[Ask] --> D[hci-power.sh down, detached] -->|EXIT=0| O[Off. The hosts stay on]
  O -->|hosts off too: ask| H[poweroff .80 and .82, then .83 last] -->|switched on again, the three answer| U
  D -->|KO| S[Nothing is stopped, or one VM still runs: its line says which. Never virsh destroy without asking]
  O --> U[hci-power.sh up, detached] -->|EXIT=0| W[Whole]
  U -->|KO, 1st time| R[The cause of its line, then up again] --> U
  U -->|KO, 2nd time| Q[Stop: tell the user the line and the cause]
```

Certificates of the nodes: 24 h after an installation, then 30 days. `up` approves the requests of the 3 nodes, and only those.

## Loop: a model

```mermaid
flowchart TD
  Q{What is asked?} -->|it does not answer| C[maas/run.sh --check] -->|KO pods| R[hci-rebalance.sh, twice at most] --> C
  C -->|another KO| D[hci-day2.sh maas, once] --> C
  C -->|0 KO| T[publish.sh --test]
  Q -->|publish, limits| F[publish.sh --fits] -->|OK| A[Ask: minutes without the model] --> P[publish.sh] --> T
  F -->|KO: no card for it| A2[Ask: which model]
  Q -->|both cards for one model| TC[two-cards.sh, read only] --> A3[Ask: qwen3-4b stops] --> TA[two-cards.sh --apply] --> TK[two-cards.sh --check] --> T
  Q -->|a small model, on CPU| S[model-serving/run.sh] --> E
  Q -->|a model that is not an LLM| AP[Loop: an application, the row of the model]
  T -->|OK| E[Loop: finish]
  T -->|KO twice| X[Stop: report. Never --undo to get out of it: every key is lost]
```

## Loop: an application of our own

```mermaid
flowchart LR
  I[Image built here, tested here with fake data] --> G[Push to the registry of the cluster, by digest] --> M[Manifests: requests, volume, Secret, Route]
  M --> N{It calls a model of its own?}
  N -->|yes| K[ServingRuntime + InferenceService<br/>and an AdminNetworkPolicy] --> V
  N -->|no| V[Who reaches it? Try from another pod]
  V -->|open by mistake| M
  V -->|closed| T[Real use, restart of the pod, data still there] --> E[Loop: finish]
```

- OpenShift AI adds to each model a NetworkPolicy that opens port 8080 to the whole cluster and every way out; a NetworkPolicy of ours cannot close it. An
  `AdminNetworkPolicy` can (example: the one of `ztp/hci/maas/qwen3-14b.yaml`). Always try it from another pod.
- Room: node 2 has most of it, nodes 0 and 1 are full (`oc describe node`, Allocated resources). A route answers 503 for a few seconds after a restart.
- A private application has its own private repository, never this one, which is public. The chat can also deploy simple ones: table below, "from the chat".

## Loop: change a card

```mermaid
flowchart LR
  A[hci-swap.sh before N] -->|KO: ports by name| B[Ask, then --apply] --> A
  A -->|0 KO| C[Ask ONCE: stop, power off, one reboot, operator] --> D[hci-swap.sh stop N, power off] --> P[The person changes the card]
  P --> F[hci-vms.sh card N] -->|KO| G[--apply, stop of the VM, reboot] --> F
  F -->|0 KO, 2 rounds at most| H[hci-swap.sh back N] --> I[hci-day2.sh gpu] --> J{AMD?}
  J -->|yes| K[amd-card-test.sh] --> L[vllm-amd/build.sh, once] --> M
  J -->|no| M[publish.sh --fits]
  M -->|OK| T[publish.sh: starts and tests]
  M -->|KO| A2[Ask: which model]
```

Never `lab-hosts.py prepare` here: it knows the clusters of ZTP only. Details, times, failures: `docs/19-card-swap.md`.

## You are about to / use

| You are about to | Use |
| --- | --- |
| know what comes next | `scripts/hci-next.sh` |
| know if the cluster is whole, before a stop or at the end | `scripts/hci-stop-test.sh check` (read only, 10 s) |
| save what exists only on the control host, or it is lost | `scripts/backup-control-host.sh` (1 min, to the USB disk; no need to ask); graph: `docs/21-host-with-ansible.md`, part 6 |
| install a host again (new disk, fresh Ubuntu) | `cd ansible && ansible-playbook hci-host.yml`: the host only; graph and traps in `docs/21-host-with-ansible.md`. Then its VM, with terraform: `scripts/hci-vms.sh node <N>` (plan), `--apply`. `-e erase_data_disk=true`: ask |
| wipe the former clusters | `ztp/scripts/wipe-lab.sh --dry-run`, then `-y`: only sno-hub, spoke03, spoke04 |
| check hosts, memory, cards, disks | `scripts/hci-vms.sh check` (read only), `scripts/preflight.sh hci-cluster` |
| update the Assisted Installer | on the hub host, `scripts/ai-pod.sh up` |
| install | `scripts/detached.sh /var/log/hci-deploy.log $PWD/scripts/deploy-cluster.sh hci-cluster` (about 50 min) |
| create, start or list a VM | `scripts/hci-vms.sh create`, `status`, `start-at-boot` |
| stop one node, or test it | ask, then `scripts/detached.sh /var/log/hci-stop-test.log $PWD/scripts/hci-stop-test.sh <0\|1\|2>` (15 to 30 min) |
| start models that stay `Pending` after a node came back | `scripts/hci-rebalance.sh` (read only), then `--apply`: moves the pods that arrived during the stop, S3 is silent for about 1 min |
| switch the whole cluster off or on | ask, then `scripts/detached.sh /var/log/hci-power.log $PWD/scripts/hci-power.sh down` (a node already stopped on purpose: `down --without <N>`); later `up` the same way (15 to 30 min). Never `virsh shutdown` by hand on the 3 |
| change the card of a host | `scripts/hci-swap.sh before <N>`, ask, `stop <N>`; after it `scripts/hci-vms.sh card <N>`, `hci-swap.sh back <N>` (`docs/19-card-swap.md`) |
| serve a model on the AMD card | `ztp/hci/vllm-amd/build.sh` (15 min, once), then `ztp/hci/maas/publish.sh`: it takes `<model>.amd.yaml` by itself |
| know what an AMD card can run | `scripts/amd-card-test.sh` (10 min; the card must be free) |
| storage or registry not ready | `scripts/day2.sh hci-cluster` |
| Argo CD, logins, cards, models, workspaces | `scripts/hci-day2.sh gitops`, `logins`, `gpu`, `models`, `workspaces` |
| change what Argo CD applies | `ztp/hci/`, on a branch |
| install or update the troubleshooter | `scripts/hci-day2.sh troubleshooter`; ask it: `ztp/demos/hub-troubleshooter/ask.sh hci-cluster "question"` (`KUBE_DIR=/opt/assisted-installer-deepdive/kube`) |
| add or remove a user and the workspace | `skills/ztp-lab/references/waas.md`: the same, with `hci-cluster` as the name of the cluster |
| deploy, scale or delete an application from the chat | in the page, a person approves each card; project `troubleshooter-apps`, limits: `docs/18-compact-three-hosts.md`. Test after a change: `ztp/demos/hub-troubleshooter/test-apps.sh` (2 min) |
| install or test the RAG chat | `scripts/hci-day2.sh rag`; the questions only: `ztp/hci/rag/run.sh hci-cluster --test` |
| say precisely what is being installed, or what blocks | `scripts/hci-progress.py` (read only, 3 s) |
| wait for a long step | `scripts/detached.sh --wait <log>`, again while it says STILL RUNNING |
| serve a model of Hugging Face | `scripts/hci-day2.sh serving` tests three deployments, then removes them: node 0 is full. To keep them: `FREE=no`, or another model: `ztp/demos/model-serving/run.sh hci-cluster model_id=<org/model>` |
| publish models with keys and token limits (Models-as-a-Service) | only if asked: `scripts/hci-day2.sh maas`; then `ztp/hci/maas/run.sh hci-cluster --check`, `--test`; `--remove`: ask. Loop: `docs/18-compact-three-hosts.md` |
| serve `qwen3-14b` on both cards, or go back | `ztp/hci/maas/two-cards.sh` (read only), `--check` after each change of the scheduler, then ask: `--apply` (stops `qwen3-4b`), `--undo`. While it is on: never `publish.sh` for `qwen3-4b` (`docs/20-one-model-two-cards.md`) |
| publish a model behind Models-as-a-Service, change a limit, test | only if asked: `[MODEL=qwen3-14b] ztp/hci/maas/publish.sh hci-cluster` (2 min without `qwen3-4b`, 7 without `qwen3-14b`: ask), `--test`, `--keys`; back: `--undo` (ask: every key of the model is lost) |
| the chat on the guides does not find its model any more | `ztp/hci/rag/run.sh hci-cluster --relay` |
| measure if the disk of a node slows etcd | `scripts/hci-etcd-disk-test.sh <0\|1\|2>`, 3 min; it disturbs the controllers like a real pull: not during other work |
| delete leftover pods | `ztp/scripts/clean-leftover-pods.sh hci-cluster` |

## What to know

- A card is never written anywhere: `hci-vms.sh` gives the VM what its host reserved for it (`vfio-pci`), `hub-gpu.sh` finds the maker. Another card in a host:
  the loop above. AMD: `amd.com/gpu` offered does not mean that vLLM runs. The image of Red Hat knows `gfx90a`, `gfx942`, `gfx950` only, not the Radeon RX. Our image does (`ztp/hci/vllm-amd`), fast only with `--dtype=float16 --linear-backend=exllama` and its TunableOp table (`docs/19-card-swap.md`, step 6). Before a big image: 15 % of /var must stay free, or the node closes.
- Disks that write without rest: who writes to the API? `oc adm node-logs <node> --path=kube-apiserver/audit.log`, count by object. A new model with a scheduler needs an account of its own for it (`docs/18-compact-three-hosts.md`).
- KServe and Models-as-a-Service say `Ready` for a model whose pod is `Pending`: look at the pods. No card for it (`publish.sh --fits`): never `publish.sh`, never `--undo`.
- Never stop two nodes at once: two of three keep etcd and Ceph alive. Before a reboot of a host: `oc get nodes` 3 Ready, Ceph `HEALTH_OK`.
- A host that answers neither ping nor ssh: ask the user first, it may be work in progress (.80 on 2026-12-28: change to LACP). Cancel any queued stop of a node.
- .82 "stuck at boot on vfio": its card is its only display, the picture stops and the host works. Try ssh first; graph in `docs/16-gpu-passthrough.md`.
- .82 is short of memory (50 GiB for its node): nothing else on that node.
- `oc get applications` lists another kind (`app.k8s.io`) and says "No resources found": write `applications.argoproj.io`.
- The API says `bootstrap.ign was not found`: the Assisted Installer was still downloading `openshift-install` from an address of Quay that does not
  answer. `ai-pod.sh up` avoids those addresses; then `destroy-cluster.sh hci-cluster` (ask) and install again.
- Many controllers restart at once, `500` from a webhook: large writes (image pull and download together) slow etcd on node 0 for a minute or two, its SSD is saturated (`docs/18-compact-three-hosts.md`, Risks). Never two stages at once; look again after 3 min.
- `hci-next.sh` reads an annotation of the project, written when the questions of RAG or model serving were answered: never write it by hand.
- Models-as-a-Service: `--check` says KO on "enforced": requests without a key may be answered. Run `scripts/hci-day2.sh maas` again at once; still KO: tell the user, propose `--remove`.
- Models-as-a-Service: HTTP 500 when several people ask at once: the limit of 8 requests of OpenShift AI is back (an update can do it). `--check` shows it, `scripts/hci-day2.sh maas` sets 64 again.
- A model published by Models-as-a-Service is an `LLMInferenceService`: `oc get inferenceservice` does not show it. It has no key of its own: its `AdminNetworkPolicy` closes the way around the gateway, never delete it alone.
- Argo CD never deletes an operator here (`prune: false`); a workspace is deleted when its file leaves `ztp/waas/users/`.
- The troubleshooter answers wrong: correct the fact its tool gives (`app/app.py`, then `test_actions.py`), not its prompt. A project that calls a model uses its Route:
  the NetworkPolicy of OpenShift AI blocks its Service.
- The troubleshooter here is installed by `ztp/demos/hub-troubleshooter/run-single.sh` (called by `hci-day2.sh troubleshooter`), not by `run.sh`, which is for a hub.
- Another S3 service for the applications (a filer): try it first with `scripts/s3-compat-test.py`, results in `docs/18-compact-three-hosts.md`.
