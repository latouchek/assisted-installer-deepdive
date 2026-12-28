# Debug an installation (skill `ztp-lab`, procedures 5)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

### 5. Debug (README part 12): find the first layer that is not done
```mermaid
flowchart TD
  S0[lab-health.sh: a KO or WARN with its fix] -->|alone: do it, ask: ask| S1{Gone?} -->|no| S
  S[spoke-wait.sh or status.sh names the first layer that is not done] --> A{Already in README part 14, or in the table of its part?}
  A -->|yes| F[Its fix] --> C[status.sh]
  A -->|no| L[Read that layer only, table below: conditions, then events, then logs]
  L --> H[One hypothesis, one check that can prove it wrong]
  H -->|wrong| L
  H -->|holds| F
  C -->|this layer done| N[Next layer, or the end]
  C -->|same error twice, or 3 rounds| X[Stop: report, ask]
```

Do not look at a layer below while the one above is not done. An error that repairs itself (an image pull, an API timeout
at boot, a webhook of an operator that starts) is not a round: wait for the limit of `scripts/spoke-wait.sh`.

| Layer | Look at |
| --- | --- |
| Argo CD | `.status.sync`, `.status.conditions`, `.status.operationState.syncResult.resources` of the Application |
| SiteConfig | conditions and `manifestsRendered` of the ClusterInstance; `logs deploy/siteconfig-controller-manager -n open-cluster-management` |
| metal3 / BMC | BareMetalHost state and events; `logs deploy/metal3 -c metal3-ironic -n openshift-machine-api`; `journalctl -u sushy-tools`; `virsh domblklist`, `virsh console` |
| Assisted Installer | Agent validations (`.status.validationsInfo`, non-success only); AgentClusterInstall `.status.debugInfo` (`eventsURL`, `logsURL`: they carry a token, never paste them); `ssh core@<spoke ip>`, `journalctl -u agent` |
| ACM | ManagedCluster conditions, `oc get managedclusteraddon -n <spoke>` |
| TALM / policies | `oc -n ztp-install get cgu <spoke> -o json | jq .status`; `.status.details` of the policy in the namespace `<spoke>`; `configurationpolicies` and `config-policy-controller` logs on the spoke |
Known problems: README part 14.

| Seen before | Meaning |
| --- | --- |
| Policy `Compliant` and nothing works | The policy checks the object, not its effect. Add the effect to the policy (`policies/source-crs/gpu/gpu-allocatable.yaml`: the GPU in the status of the node) |
| New single-node spoke at 80% `finalizing`, pods `Pending` with no `FailedScheduling` event, `installer-*` pods in `Error` | The control plane restarts piece by piece and the scheduler waits for the lock of the former one (137 s). spoke03, 2026-12-27: ~12 min, over by itself. `oc -n openshift-kube-scheduler get lease kube-scheduler -o yaml`: an old `renewTime` and a scheduler younger than 4 min = wait. Older: a real fault |
| `<profile>-cluster-version` `NonCompliant` on a spoke already at the right version | Left out of the installation on purpose, `desiredUpdate` is just empty. Nothing is broken, nothing will be updated: `scripts/apply-policies.sh <spoke> --yes <policy>`, no need to ask |
| `package ... not found in catalog` within minutes of a start of the cluster | The catalog is still loading (`oc get catalogsource -n openshift-marketplace -o yaml`: `lastObservedState`). `scripts/install-operator.sh` waits for it; run it again |
| `noobaa-core-0` or `-1` stays `1/2`, readiness probe refused on 8080 | The standby: the other one holds the lease `noobaa-core-lease` and is `2/2`. Nothing to do; both at `1/2` = a real failure |
| Workbench in `ImagePullBackOff`, `authentication required` on the internal registry, after an installation | Its pod was created before the registry (policy `sno-rhoai-registry`), so without a pull secret, and it never gets one: `oc -n <ws> get pod workbench-0 -o jsonpath='{.spec.imagePullSecrets}'` empty = `scripts/clean-leftover-pods.sh <spoke>` deletes the pod, no need to ask (its storage is a PVC), and it comes back with it. Since 2026-12-28 the workspaces wait for `ztp-done`: seen again = another cause |
| `oc get app` or `oc get application` on the hub shows nothing of Argo CD | ACM has a resource of the same name: `oc -n openshift-gitops get applications.argoproj.io` |
| A VM of a GPU spoke `paused` for a few seconds at each start | All its memory is pinned and the GPU attached first: normal. Longer: `virsh domstate <vm> --reason` |
| `Host couldn't synchronize with any NTP server` | One minute after the boot of the discovery ISO: normal |
| `ErrImagePull ... tls: bad record MAC` | One damaged download: the kubelet retries. Again and again on one host: its memory |
| BMH `registration error`, `NotFound` | `lab/setup-sushy.sh` was run with a shorter list of VMs: it replaces the list |
| The new policy of an installed spoke stays `NonCompliant` | TALM enforces at the installation only: a ClusterGroupUpgrade (`references/configuration.md`) |
