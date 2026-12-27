# Build the whole lab: hosts, hub, spokes, applications (skill `ztp-lab`, procedure 0b)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`;
`export KUBECONFIG=$REPO_DIR/kube/config-hub-cluster` once the hub exists. From nothing, or to resume a construction that stopped.

## The loop

```mermaid
flowchart LR
  N[scripts/build-next.sh] -->|NEXT| A{Changes a host, wipes, or merges?}
  A -->|yes| Q[Ask the user] --> D[Do NEXT, that one only]
  A -->|no| D
  D --> N
  N -->|same NEXT, 3rd time| X[Stop: report, ask]
  N -->|COMPLETE| C[scripts/clean-leftover-pods.sh] --> H[scripts/lab-health.sh: 0 KO] --> R[Report]
```

`scripts/build-next.sh` is read only: it looks at the lab, not at a memory of what was done. Never skip a stage, never redo a
stage it calls `done`. A long step (hub, spoke) runs detached: the same NEXT while it runs is not a failed round.

## The graph: order, and what each stage waits for

```mermaid
flowchart TD
  subgraph H [1 Hosts]
    B[br0 and lab-net on each host] --> DNS[DNS of the lab on both hosts]
    G1[GPU on vfio-pci, reboot] -.-> B
  end
  subgraph HUB [2 and 3 Hub]
    AI[Assisted Installer pod] --> PF[preflight.sh sno-hub: 0 KO] --> DEP[deploy-sno-hub.sh, ~56 min] --> CR[kubeconfig copied to the spokes host] --> PH[prepare-hub.sh, ~10 min]
  end
  subgraph M [4 Machines, before Argo CD]
    VM[terraform, setup-sushy.sh, dnsmasq] --> SEC[create-spoke-secrets.sh] --> SP[spoke-preflight.py: 0 KO for each spoke]
  end
  subgraph Z [5 and 6 ZTP]
    BG[bootstrap-gitops.sh main] --> W3[spoke-wait.sh spoke03, ~55 min] & W4[spoke-wait.sh spoke04, ~56 min] --> SC[spoke-credentials.sh]
  end
  subgraph APP [7 Applications]
    GH[GPU Operator and OpenShift AI of the hub] --> M4[qwen3-4b]
    S3[S3 of spoke03 Ready] --> M14[demos/spoke-gpu-model/run.sh spoke04]
    M4 --> RL[demos/hub-gpu-model/run.sh spoke03] --> TR[demos/hub-troubleshooter/run.sh spoke03]
    M14 --> TR
  end
  DNS --> AI
  PH --> VM
  SP --> BG
  PH --> GH
  SC --> S3
  PH -.-> LA[login of the lab: applied by prepare-hub.sh if credentials/lab-admin exists, else the user runs lab-admin.sh set]
```

| Order that matters | Why |
| --- | --- |
| Machines and Secrets (4) before Argo CD (5) | `bootstrap-gitops.sh` starts every cluster of `siteconfig/kustomization.yaml` at once; a missing VM or Secret becomes a BMC error |
| spoke03 and spoke04 at the same time | Two hosts: no competition for memory. Never two spokes on the spokes host |
| S3 of spoke03 before the model of spoke04 | The model is read from it. spoke03 installed again = new CA: `references/gpu-spoke.md`, 9 |
| Both models before the troubleshooter | Its `run.sh` reads their URL and token |
| GPU of the hub after `prepare-hub.sh` | It is not needed to install the spokes |

## Which lab

```mermaid
flowchart TD
  A{What did the user ask?} -->|the lab as it was| B[This file]
  A -->|no Internet| C[references/hub-variants.md 1b, then stages 4 to 6 here]
  A -->|no Red Hat product| D[references/hub-variants.md 1c]
  A -->|start again| E[scripts/wipe-lab.sh --dry-run, show it, wait for the agreement] --> B
  A -->|only one more spoke| F[references/spokes.md]
```

`scripts/build-next.sh` knows the connected OpenShift lab only. `scripts/wipe-lab.sh` destroys the spokes and the hub, with the
buckets of the shared S3 and the models in them, `spoke04` included (on `192.168.8.82`). Run it from the main checkout: the
Terraform state is there, from a worktree it finds no spoke. One spoke only: `--keep-hub --spokes <spoke>`.

Details of each stage: README parts 3 and 16 (hub, two hosts), 4 and 5 (machine, cluster), 24 (hub GPU), 25 (spoke04).
