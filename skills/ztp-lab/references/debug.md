# Debug an installation (skill `ztp-lab`, procedures 5)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

### 5. Debug (README part 12): find the first layer that is not done
| Layer | Look at |
| --- | --- |
| Argo CD | `.status.sync`, `.status.conditions`, `.status.operationState.syncResult.resources` of the Application |
| SiteConfig | conditions and `manifestsRendered` of the ClusterInstance; `logs deploy/siteconfig-controller-manager -n open-cluster-management` |
| metal3 / BMC | BareMetalHost state and events; `logs deploy/metal3 -c metal3-ironic -n openshift-machine-api`; `journalctl -u sushy-tools`; `virsh domblklist`, `virsh console` |
| Assisted Installer | Agent validations (`.status.validationsInfo`, non-success only); AgentClusterInstall `.status.debugInfo` (`eventsURL`, `logsURL`: they carry a token, never paste them); `ssh core@<spoke ip>`, `journalctl -u agent` |
| ACM | ManagedCluster conditions, `oc get managedclusteraddon -n <spoke>` |
| TALM / policies | `oc -n ztp-install get cgu <spoke> -o json | jq .status`; `.status.details` of the policy in the namespace `<spoke>`; `configurationpolicies` and `config-policy-controller` logs on the spoke |
Known problems: README part 14.
