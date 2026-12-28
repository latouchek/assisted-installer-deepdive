# ztp-lab — user guide

An agent skill ([agentskills.io](https://agentskills.io) format) that lets an AI agent (Hermes, or any agent
that loads `SKILL.md` files) drive this repository: prepare the hub, add, replace and remove spoke clusters
through Git, follow and debug a ZTP installation, and use OpenShift AI on a spoke through the API.

`SKILL.md` is written for the agent. This file is written for **you**.

## How the skill is built

| File | Content | Size (Gemma tokens) |
| --- | --- | --- |
| `SKILL.md` | Hard rules, lab constants, state of the lab, index of the procedures | ~4,500, loaded in every session |
| `references/build-lab.md` | Build the whole lab, hosts to applications, or resume (0b) | ~1,200 |
| `references/hub-variants.md` | Prepare the hub, disconnected lab, OKD (procedures 1, 1b, 1c) | ~2,100 |
| `references/spokes.md` | Add, remove, replace a spoke; hci01; change the role of a cluster (2, 3, 1d, 1e) | ~2,100 |
| `references/configuration.md` | Policies, TALM, versions; network of a spoke (4) | ~1,000 |
| `references/gpu-spoke.md` | A spoke with its own GPU, the shared S3, a model on that GPU, which model for an application (2b, 9, 9b, 9c) | ~1,300 |
| `references/debug.md` | First layer that is not done (5) | ~400 |
| `references/workloads.md` | Workloads from Git (6) | ~700 |
| `references/openshift-ai.md` | RAG, legal knowledge base, workbenches demo, any model from any source, projects through the API (7, 7b, 7c, 7e, 8) | ~3,000 |
| `references/waas.md` | Workspace as a Service (7d) | ~800 |

The agent loads `SKILL.md`, then opens the procedure of its task only. Until version 2.8.0 the skill was a single
`SKILL.md` of ~11,900 tokens: with a model of 64K tokens of context (a model served on your own GPUs, for example),
a session started at ~24,000 tokens before doing anything, and the agent compressed its history early, where rules
get lost. That single-file version is kept in the history of the repository:
[`skills/ztp-lab/SKILL.md` at commit 315490b](https://github.com/latouchek/assisted-installer-deepdive/blob/315490b/skills/ztp-lab/SKILL.md).
Same procedures, word for word: version 3.0.0 only moves them.

Version 4.0.0 adds three things, so that an agent repeats what was done here instead of designing it again:
**graphs** (Mermaid, one for all the tasks in `SKILL.md`, one per procedure: which path), a table **"you are about to / use"**
(which script) and **loops with an end** (repair, change, wait, keep the lesson: when to repeat, when to stop and ask).
After a change of the skills or of a script they name: `skills/check-skills.sh`.

The skill does nothing the repository cannot do without it: every task has a script and a section of the
[README](../../README.md). Use the agent when you want it to run, watch and report; use the README when you
want to do or learn it yourself.

It works with the skill of the hub,
[assisted-installer-lab](https://github.com/latouchek/assisted-installer-deepdive/tree/main/skills/assisted-installer-lab),
which deploys the SNO used as the hub (`scripts/deploy-sno-hub.sh`).

## What the agent can do

| Task | What it runs | README | Duration |
| --- | --- | --- | --- |
| Prepare the hub (ACM, GitOps, TALM, SiteConfig, metal3, PolicyGenerator plugin) | `scripts/prepare-hub.sh` | part 3 | ~10 min |
| Point Argo CD at the repository or a branch | `scripts/bootstrap-gitops.sh <branch>` | part 7 | < 1 min |
| Add a spoke: VM, BMC, DNS, secrets, ClusterInstance | terraform, `lab/setup-sushy.sh`, `scripts/create-spoke-secrets.sh`, a commit | parts 4, 5, 8 | ~45 min install + ~10 min policies |
| Remove or replace a spoke | a commit, then terraform and host cleanup | part 8 | ~2 min on the hub |
| A spoke with several NICs: bond, VLANs on a trunk, secondary network; check it | terraform `extra_nics`, `siteconfig/<spoke>/network.yaml`, policies `bond2-trunk` | part 9 | as a spoke |
| Health of the whole lab | `scripts/lab-health.sh` | part 12 | a few seconds |
| Check a spoke before its merge; wait for its installation | `scripts/spoke-preflight.py <spoke>`, `scripts/spoke-wait.sh <spoke>` | part 25 | seconds; ~55 min |
| Follow an installation | `scripts/status.sh <spoke>` | parts 7, 12 | - |
| Store the credentials of a spoke next to those of the hub (`kube/config-<spoke>`, `credentials/pwd-<spoke>`) | `scripts/spoke-credentials.sh <spoke>` | parts 7, 8 | < 1 min |
| Debug a stalled installation, layer by layer | `oc`, `journalctl`, `virsh`, the Assisted Installer events and logs | parts 12, 14 | - |
| Apply a policy change to an installed spoke | a `ClusterGroupUpgrade` | part 13 | minutes |
| Workloads from Git: data science project and inference service on the spokes labelled `ztp-workloads` | a label in the ClusterInstance, then Argo CD (ApplicationSet) | part 10 | ~5 min |
| RAG application on OpenShift AI: embeddings model, pgvector, ingestion pipelines, chat app, notebook, OGX (Llama Stack) server and Gen AI Studio playground | `workloads/rag-demo`, `scripts/rag-ingest.sh <spoke> [rag-ingest-ogx]` | part 11 | ~20 min |
| OpenShift AI on a spoke: project, S3 connection, workbench, pipeline server | `scripts/rhoai-project.sh <spoke> [project]` | part 10, step 22 | ~1 min |
| The same lab with OKD only: catalog of the lab, OKD hub (stolostron, argocd-operator with OpenShift login, Fleet management console), spoke with Open Data Hub and NooBaa, connected or disconnected | `scripts/build-okd-catalog.sh`, `scripts/prepare-hub.sh`, `siteconfig-okd*/`, `policies-okd/`, `airgap/mirror-okd.sh` | part 18 | hub ~35 min, spoke ~40 min + policies |
| A hyperconverged cluster: three nodes with ODF Ceph and OpenShift Virtualization, a VM on a VLAN of the trunk, live migration | `lab/terraform/spoke/hci01-node*.tfvars`, `siteconfig/hci01`, `policies/hci*.yaml`, `workloads/vm-demo` | part 19 | ~35 min install + ~15 min policies |
| Change the role of an installed cluster through Git: a profile with `mustnothave` policies, new labels, a ClusterGroupUpgrade (hci01 from OpenShift Virtualization to OpenShift AI) | `policies/hci-ai.yaml`, `siteconfig/hci01`, a ClusterGroupUpgrade | part 20 | ~6 min |
| OpenShift AI workbenches demo: three projects (data exploration, LLM from code-server, pipeline from a notebook), recorded as videos | `demos/openshift-ai/prepare.sh`, `demos/openshift-ai/record.js` | part 21 | ~15 min after the spoke |
| Workspace as a Service: a workspace per user (project, quota, storage, bucket, workbench) from Git or the API, users of an identity provider | `ztp/waas/users/*.yaml` + ApplicationSet `waas`, `ztp/waas/waas.sh`, `scripts/spoke-users.sh` | part 22 | ~2.5 min by Git, ~15 s by the API |

## Installation

Link the skill from your clone, so that a `git pull` updates the agent too.

**Hermes:**
```bash
mkdir -p ~/.hermes/skills/devops
ln -sfn "$PWD/skills/ztp-lab" ~/.hermes/skills/devops/ztp-lab
hermes skills list | grep ztp-lab
```

or, with the three skills and a list of blocked commands: `scripts/hermes-lab.sh setup` (guide: [docs/17-hermes.md](../../docs/17-hermes.md)).

**Claude Code:** nothing to do, `.claude/skills/` of the repository links both skills.

**Other agents:** copy or link the `skills/ztp-lab` directory where the agent looks for skills.

The agent runs commands as root on the lab host, with `KUBECONFIG` pointing at the hub
(`/opt/assisted-installer-deepdive/kube/config-hub-cluster`).

## Example prompts

- "What is the state of the ZTP lab? Hub, spokes, Argo CD, policies."
- "Follow the installation of spoke03 and tell me when its policies are compliant."
- "spoke03 has been stuck for 20 minutes: find the layer that is blocking and explain why."
- "Prepare a spoke03 on OpenShift 5.0 with the sno-rhoai profile, show me the diff, and wait for my go
  before pushing."
- "Remove spoke03 through Git and clean up the host."
- "Show me the network of spoke03: bond, active leg, VLANs, and test the VLAN 21 from the host."
- "Give spoke03 the workload rhoai-demo and test its inference service."
- "Run the ingestion pipeline of the RAG demo again and ask the chatbot how to add a spoke."
- "Fill the OGX vector store again and compare the two RAG engines of the chat on one question."
- "Create a data science project with a workbench and an S3 connection on spoke03 through the API."
- "Show me the policies of spoke03 that are not compliant and the message of each."
- "The lab is disconnected: install spoke03 from the mirror registry through Gitea and check that every image of the spoke comes from the mirror."
- "Wipe the hub and the spokes, keep the mirror, and show me first what would be removed."
- "The hub runs OKD: check that the Fleet management pages are styled and that Argo CD offers the OpenShift login."
- "Check hci01: Ceph health, OpenShift AI, the registry on CephFS, and create a data science project with a workbench."
- "Explain how hci01 went from OpenShift Virtualization to OpenShift AI without reinstalling, and what would bring the virtualization back."
- "Prepare the OpenShift AI demo projects on spoke03 and tell me what each workbench will be able to reach."
- "Give dave a workspace through Git, then stop the idle workbenches of the cluster through the API and show the status."

## What the agent will not do without asking

- Commit or push: the repository is public, changes go through a branch and a pull request, you merge.
- Destroy a VM or a cluster, or change files of the host (DNS records), unless you asked for it.
- Start a second spoke while one is running: the host has memory for the hub and one spoke.

It never commits secrets (pull secret, BMC password, kubeconfig, S3 keys), and never edits the status of a
resource to make a check pass.

## Checking what the agent reports

The agent is told to separate what it checked from what it assumes. For a spoke, the result to look for is
on the spoke itself, not only on the hub:

```bash
scripts/spoke-credentials.sh <spoke>      # kube/config-<spoke> and credentials/pwd-<spoke>, next to those of the hub
oc --kubeconfig /opt/assisted-installer-deepdive/kube/config-<spoke> get nodes,clusterversion,datasciencecluster
```
