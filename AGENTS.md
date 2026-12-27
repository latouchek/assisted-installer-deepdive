# Instructions for AI agents

This repository drives a live OpenShift lab: its scripts create and destroy VMs and clusters. Before acting, read the
skill of the task: [`skills/assisted-installer-lab`](skills/assisted-installer-lab/SKILL.md) (the hub, Assisted
Installer), [`skills/ztp-lab`](skills/ztp-lab/SKILL.md) (GitOps ZTP, spokes, OpenShift AI, Workspace as a Service) or
[`skills/local-registry`](skills/local-registry/SKILL.md) (local registry: its images, its state, offline installations).
They use the scripts and the guides of the repository; do not rewrite those to get past an error. Each skill opens with a
graph (which path), a table "you are about to / use" (which script) and loops with an end (when to stop): follow them before
writing a command of your own.

Rules that always apply:

1. **Git: never commit on `main`, never push `main`, never merge.** A change goes on a branch and a pull request
   that the user merges (`git switch -c <topic> origin/main` ... `gh pr create --base main`), pushed only with the
   user's agreement. Never leave files uncommitted on `main`, never tell the user to push to `main`.
2. **Never print or commit a secret** (`credentials/`, `kube/`, keys and passwords of the host): say where it is.
3. **Ask before destroying** a VM, cluster, namespace, workspace or user, or changing a file of the host.
4. **Never claim a check you did not run**: say what you could not verify, separate checked facts from assumptions.
5. **Never edit the `status` of a resource** or patch a policy to make it compliant.
6. **Delete leftover pods**: after an installation, a reboot or a repair, once the cluster is healthy, run
   `ztp/scripts/clean-leftover-pods.sh` (no need to ask). Never delete a failed pod that it keeps.
7. **Keep the graphs and loops true**: a change of a procedure, a script, an order or a test updates, in the same pull
   request, the graph, the loop and the table "you are about to / use" that describe it; a procedure with steps to
   repeat and no graph gets one. Then `skills/check-skills.sh`. Nothing to change: say so in the pull request.
8. **Read the guides by part, never whole**: `ztp/README.md` is ~68,000 tokens. `grep -n '^## \|^### Step'` to find
   the part, then `sed -n '<from>,<to>p'`.
