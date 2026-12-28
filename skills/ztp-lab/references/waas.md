# Workspace as a Service (skill `ztp-lab`, procedures 7d)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

### 7d. Workspace as a Service (README part 22)
One workspace per user on clusters labelled `ztp-waas=enabled` (spoke03), created once every policy is applied (`ztp-done`): namespace `ws-<user>`, user `admin`, quota
(3 CPU / 6 GiB requested, 2 workbenches), PVC, bucket, workbench. Two paths, same objects. **Both need the login of
the user**, which the workspace does not create:
`scripts/spoke-users.sh spoke03 [user]`, without a name every user of `waas/users/`, `--check` compares (identity provider `lab-users`, password generated into
`credentials/users-spoke03`, never printed). It restarts the OAuth server of the spoke: logins fail for about a
minute.

**Git path** (a new user, "the GitOps way"), in this order:
1. The login: `scripts/spoke-users.sh spoke03 <user>`.
2. A branch, never `main`: `git switch -c waas-<user> origin/main`.
3. `waas/users/<user>.yaml`, the shape of `waas/users/alice.yaml` (`user`, `displayName`; optional `workbench`,
   `bucket`, `quota`: only keys of `waas/chart/values.yaml`).
4. `git add waas/users/<user>.yaml && git commit -m "waas: workspace of <user>"`; with the user's agreement
   `git push -u origin waas-<user>` and `gh pr create --base main`.
5. Tell the user: merge the PR; the ApplicationSet `waas` reads Git every 3 minutes, the workspace is ready ~2.5 min
   after the merge (README part 22: 148 s measured). Checks after the merge:
   `oc -n openshift-gitops get applications.argoproj.io ws-<user>-spoke03` (Synced, Healthy) and
   `oc --kubeconfig $REPO_DIR/kube/config-spoke03 -n ws-<user> get notebooks,pods` (the resource is `notebooks`).

Removing a Git user: delete the file on a branch + PR (the Application's finalizer deletes the namespace after the
merge), then the login: remove the user's line from `credentials/users-spoke03` without printing the file, run
`scripts/spoke-users.sh spoke03 <an existing user>` to rebuild the Secret, and
`oc delete user <user>; oc delete identity lab-users:<user>` on the spoke (ask first: hard rule 3).

**API path**: `waas/waas.sh spoke03 create|workbench|stop|start|delete|status`, `AS=<user>` to call as the user;
nothing in Git.

What you cannot check, say so: `helm` is not installed on the hosts, Argo CD renders the chart (`waas/chart`) after
the merge; compare the keys of the file with `waas/chart/values.yaml` instead. Before adding users, compare the sum
of the quotas with the CPU of the cluster (`oc describe node`): a workbench `Insufficient cpu` means the cluster is
full, stop idle workbenches. Answer "how long does onboarding take" with the measured figures of README part 22.
