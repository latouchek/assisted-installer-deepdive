# assisted-installer-lab — user guide

An agent skill ([agentskills.io](https://agentskills.io) format) that lets an AI agent (Hermes, or
any agent that loads `SKILL.md` files) drive this repository: deploy, check and
destroy OpenShift clusters on the KVM lab, install operators, set up OpenShift AI with S3 storage,
or walk you through the Assisted Installer API calls by hand.

`SKILL.md` is written for the agent. This file is written for **you**.

The skill does nothing the repo cannot do without it: every task below also has a script
(`scripts/`) and a step-by-step guide with the curl commands (`docs/`). Use the agent when you want
it to run, watch and report; use the docs when you want to do or learn it yourself.

## What the agent can do

| Task | Script it runs | Manual guide | Duration |
| --- | --- | --- | --- |
| Preflight | `scripts/preflight.sh <sno\|sno-ai\|compact\|compact-ai>` | [00-lab-setup](../../docs/00-lab-setup.md) | < 1 min |
| SNO, default operators (`lvm,nmstate`) | `scripts/deploy-sno.sh` | [02-sno](../../docs/02-sno.md) | ~33 min |
| SNO for OpenShift AI (`lvm,openshift-ai`, then KServe fix, registry, S3) | `scripts/deploy-sno-ai.sh` | [05-openshift-ai-s3](../../docs/05-openshift-ai-s3.md) | ~46 min |
| Compact cluster, 3 nodes, VIPs, bonds | `scripts/deploy-compact.sh` | [03-compact](../../docs/03-compact.md) | ~45 min (day 2 waits ~10 min for the API servers to roll out) |
| Compact cluster for OpenShift AI: full ODF (block, file, S3), RHOAI on day 2, no CNV | `scripts/deploy-compact-ai.sh` | [08-compact-odf-ai](../../docs/08-compact-odf-ai.md) | ~92 min |
| Operators with the cluster | `OLM_OPERATORS=...`, `EXTRA_MANIFESTS=...` | [04-operators](../../docs/04-operators.md) | - |
| Operators on a running cluster | `scripts/install-operator.sh <package>` | [04-operators](../../docs/04-operators.md) | 1-5 min |
| Day 2 by profile (ODF, registry on PVC, OpenShift AI, operators, S3) | `scripts/day2.sh <sno\|sno-ai\|compact\|compact-ai>`, run by every deploy | [07-day2](../../docs/07-day2.md) | 2-8 min |
| Internal image registry alone | `scripts/registry-setup.sh [auto\|odf\|lvm]` | [07-day2](../../docs/07-day2.md) | 1-3 min |
| S3 storage alone (ODF MCG) | `scripts/mcg-s3-install.sh [project]` | [05-openshift-ai-s3](../../docs/05-openshift-ai-s3.md) | ~6 min |
| Status | `scripts/status.sh <sno\|sno-ai\|compact\|compact-ai>` | [01-api-basics](../../docs/01-api-basics.md) | < 1 min |
| Destroy | `scripts/destroy-cluster.sh <sno\|sno-ai\|compact\|compact-ai>` | [06-destroy](../../docs/06-destroy.md) | ~1 min |

## Installation

Link the skill from your clone, so that a `git pull` updates the agent too.

**Hermes:**
```bash
mkdir -p ~/.hermes/skills/devops
ln -sfn "$PWD/skills/assisted-installer-lab" ~/.hermes/skills/devops/assisted-installer-lab
hermes skills list | grep assisted-installer-lab
```

**Other agents:** link or copy `skills/assisted-installer-lab` into the skills directory your agent reads.

The host must be prepared first ([docs/00-lab-setup.md](../../docs/00-lab-setup.md)): libvirt network,
DNS, NTP, `pull-secret.json` at the repo root, an SSH key.

## Running it

### Hermes, one-shot (recommended for long runs)

`-z` sends one prompt and runs until the agent is done; `--skills` preloads the skill. Keep a log
and give a generous timeout (OpenShift AI + S3 ≈ 50 min):

```bash
cd assisted-installer-deepdive
timeout 7200 hermes --skills assisted-installer-lab -z "<prompt>" > hermes-run.log 2>&1
echo "HERMES_EXIT=$?" >> hermes-run.log
```

Another model for one run, without touching the configuration:
```bash
timeout 7200 hermes --provider <provider> -m <model> --reasoning xhigh \
  --skills assisted-installer-lab -z "<prompt>" > hermes-run.log 2>&1
```
`hermes model` changes the default model.

### Hermes, interactive

```bash
hermes --skills assisted-installer-lab
```
Better when you want to approve each step, or for the manual mode.

### Other agents

Start a session in the repo with the skill installed and ask: agents that support skills load it
when the request matches its description.

## Example prompts

Prompts work in any language; the agent answers in the language of the prompt.

**Read-only check** (safe during an installation):
```text
Use the assisted-installer-lab skill. READ-ONLY: do not deploy, destroy or modify anything.
Run preflight and status for the SNO and summarise: Assisted Installer state, cluster status and
percentage, operators, and what the next step would be.
```

**OpenShift AI on SNO with S3 storage, end to end:**
```text
Use the assisted-installer-lab skill to deploy the SNO with the OpenShift AI profile (S3 storage
included in the day-2 step). Follow the skill end to end: preflight, deployment, day 2, final status.
Do not destroy anything and do not modify the repo scripts. Report versions, operator states,
DataScienceCluster and KServe, pods in error, S3 test result, duration of each step and problems met.
Mark each claim as verified or assumed.
```

**OpenShift AI on the compact cluster with full ODF** (the SNO must be destroyed first: RAM):
```text
Use the assisted-installer-lab skill to deploy the compact-ai profile: 3 nodes, full ODF, OpenShift AI
and S3 on day 2, no CNV. Run preflight first and stop on any KO. Do not destroy anything. Report ODF
(StorageCluster, Ceph health, profile), DataScienceCluster and KServe, S3 test, pods in error and the
duration of each step. This profile has not been validated yet: list every deviation from
docs/08-compact-odf-ai.md. Mark each claim as verified or assumed.
```

**Compact cluster with extra operators:**
```text
Use the assisted-installer-lab skill to deploy the compact 3-node cluster with the operators
lvm, nmstate and metallb, and cert-manager installed with the cluster as an extra manifest.
```

**Change the operators of a cluster that is not installed yet:**
```text
Using the Assisted Installer API, add metallb to the operators of the cluster hub-cluster, which
is not installed yet. Show me the curl you run and the resulting operator list.
```

**Day-2 operator:**
```text
Use the assisted-installer-lab skill to install the Web Terminal operator on the SNO. Show me the
YAML first (dry run) and wait for my OK before applying it.
```

**Manual mode, to learn the API:**
```text
Walk me through deploying the SNO by hand with the Assisted Installer API, one step at a time.
For each step, explain it, show the curl from the docs, run it after my OK, and show the relevant
part of the response.
```

**Destroy and redeploy:**
```text
Use the assisted-installer-lab skill. Show me what destroying the SNO would remove (dry run), then
wait for my confirmation before destroying it and deploying the compact cluster instead.
```
For an unattended run, say it: *"I confirm the destruction, do not ask again."*

**Troubleshooting:**
```text
The SNO installation looks stuck at 80%. Use the assisted-installer-lab skill to diagnose it from
the Assisted Installer API and from the cluster, without destroying anything.
```

**Disconnected lab** (mirror registry already filled, `docs/14-disconnected.md`):
```text
Use the assisted-installer-lab skill. The lab is disconnected: check the mirror registry, the image server and
the boundary, start the Assisted Installer from the mirror, deploy the hub (sno-hub) and show me that every
image of the hub comes from registry.lab.test.
```

## Following a run from another terminal

```bash
tail -f deploy.log                                         # if the agent used nohup ... > deploy.log
scripts/status.sh sno                                      # or sno-ai, compact, compact-ai
curl -s http://10.17.3.1:8090/api/assisted-install/v2/clusters | jq -r '.[] | "\(.name) \(.status) \(.progress.total_percentage)%"'
```
Some models start the scripts with their own background tool instead of `nohup`: the run works,
but there is no log file. Follow it with `status.sh` and the API.

## What to check yourself

- With OpenShift AI on SNO, a **plateau at 80% for up to 25 min** is normal (docs/troubleshooting.md).
- **Read the final report critically.** In a test, a local model presented a guess ("known,
  non-blocking issue") as a fact; it was a crash-looping controller. The skill asks the agent to
  label verified and assumed claims: check the assumed ones with `scripts/status.sh`.
- Never start a second run while one is alive: `pgrep -af 'hermes|deploy-cluster|mcg-s3-install'`.

## Stopping a run

```bash
pgrep -af 'hermes|deploy-cluster|mcg-s3-install|terraform apply'
kill <pid> ...
```
Not `pkill -f <pattern>` from a shell whose command line contains the pattern: it kills that
shell too. Then clean up the partial cluster: `scripts/destroy-cluster.sh <sno|compact> -y`.
