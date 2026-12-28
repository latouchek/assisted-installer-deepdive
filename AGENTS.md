# Instructions for AI agents

This repository drives a live OpenShift lab: its scripts create and destroy VMs and clusters. Before acting, read the
skill of the task: [`skills/assisted-installer-lab`](skills/assisted-installer-lab/SKILL.md) (the hub, Assisted
Installer), [`skills/ztp-lab`](skills/ztp-lab/SKILL.md) (GitOps ZTP, spokes, OpenShift AI, Workspace as a Service),
[`skills/hci-cluster`](skills/hci-cluster/SKILL.md) (three nodes on three hosts, without ZTP) or
[`skills/local-registry`](skills/local-registry/SKILL.md) (local registry: its images, its state, offline installations).
They use the scripts and the guides of the repository; do not rewrite those to get past an error. Each skill opens with a
graph (which path), a table "you are about to / use" (which script) and loops with an end (when to stop): follow them before
writing a command of your own.

Rules that always apply:

1. **Git: never commit on `main`, never push `main`, never merge.** A change goes on a branch and a pull request
   that the user merges (`git switch -c <topic> origin/main` ... `gh pr create --base main`), pushed only with the
   user's agreement. Never leave files uncommitted on `main`, never tell the user to push to `main`.
   **3 branches at most on GitHub**, `main` included: go on in the open branch rather than start one; after each merge, and before a new branch,
   `scripts/clean-branches.sh --apply` (no need to ask: it deletes only what is entirely in `main`). A branch it keeps: ask.
2. **Never print or commit a secret** (`credentials/`, `kube/`, keys and passwords of the host): say where it is.
3. **Decide alone, or ask: the table below.** Ask before destroying a VM, cluster, namespace, workspace or user. Do not ask for the rest
   of what the task needs: a question about something the table allows is an interruption for nothing.
4. **Never claim a check you did not run**: say what you could not verify, separate checked facts from assumptions.
5. **Never edit the `status` of a resource** or patch a policy to make it compliant.
6. **Delete leftover pods**: after an installation, a reboot or a repair, once the cluster is healthy, run
   `ztp/scripts/clean-leftover-pods.sh` (no need to ask). Never delete a failed pod that it keeps.
7. **Keep the graphs and loops true**: a change of a procedure, a script, an order or a test updates, in the same pull
   request, the graph, the loop and the table "you are about to / use" that describe it; a procedure with steps to
   repeat and no graph gets one. Then `skills/check-skills.sh`. Nothing to change: say so in the pull request.
8. **Read the guides by part, never whole**: `ztp/README.md` is ~68,000 tokens. `grep -n '^## \|^### Step'` to find
   the part, then `sed -n '<from>,<to>p'`.

## Decide alone, or ask

```mermaid
flowchart TD
  N[An action to do] --> K{Named by NEXT, by a fix line, by a table of the skill or by debug.md?}
  K -->|no| R[Read only: find the cause, then the line that names the fix] --> K
  K -->|nothing names it after 3 rounds| Q
  K -->|yes| L{In the column Ask, marked ask, or after STOP?}
  L -->|no| D[Do it, check the effect, say so in the report]
  L -->|yes| C{Already covered by the yes given to the plan?}
  C -->|yes| D
  C -->|no| Q[One question: what, why, what is lost, your recommendation. Do the other work meanwhile]
```

| Alone, then say so | Ask first |
| --- | --- |
| Every read; every script of the tables, for the task asked; the `NEXT` of `build-next.sh`; a `fix:` marked `[alone]` | A `fix:` marked `[ask]`, a `STOP` |
| Create what the task asked for: VM, spoke, Secrets, DNS and BMC files written by the scripts of the lab | Destroy or replace a VM, cluster, namespace, workspace, user, volume, image or bucket |
| Delete a pod that its controller creates again and whose data is in a volume; run a failed script again after its cause is corrected | Network, boot, GPU or reboot of a host; stop a service that is not of the lab |
| Logins of the users who have a file in `ztp/waas/users/`; the CA of the shared S3 | Another user, a new password chosen by a person |
| Apply a policy that is in `main`; bring one to `Compliant` when the version stays the same | An update of OpenShift, the router, anything on the Internet: push, pull request |
| Start a VM or a service of the lab that is stopped | A mirror to the registry (hours, hundreds of GB) |

- **One question for the whole task**: before a long task, read what it will need (`build-next.sh`, `lab-hosts.py prepare`), then show the
  plan with every point of the right column together. The yes covers them until the end; ask again only for what was not in it.
- **Finished = 0 KO, and each WARN explained**: `ztp/scripts/lab-health.sh` gives a `fix:` for each. An explanation without a command that shows
  it is a guess: write "cause unknown", never "transient" or "known state".
- In doubt between two actions: the one that can be undone. None can: ask.
