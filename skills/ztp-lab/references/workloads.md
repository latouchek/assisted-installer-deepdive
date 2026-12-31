# Workloads from Git (skill `ztp-lab`, procedures 6)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

```mermaid
flowchart LR
  A[Room: CPU requests of the node] -->|full| X[Say so, stop]
  A -->|room| L[Label ztp-workloads in the ClusterInstance, pull request] --> M[The user merges, 3 min] --> C{Application Synced, Healthy?}
  C -->|yes| T[Pods of the project, then an infer] --> E[Report]
  C -->|no| P[In this order: Placement, GitOpsCluster, policy argocd-access, ApplicationSet] -->|cause corrected, 2 times at most| C
```

These need a hub. On hci-cluster, Argo CD applies `ztp/hci/` directly.

### 6. Workloads from Git (README part 10)
`workloads/rhoai-demo` (project, bucket, S3 connection Job, model upload Job, workbench, pipeline server,
ServingRuntime OVMS, InferenceService `mnist` KServe RawDeployment) is deployed by Argo CD of the hub on every
spoke labelled `ztp-workloads=rhoai-demo` (label in `extraLabels` of the ClusterInstance). Chain: Placement
`rhoai-demo` (openshift-gitops) -> GitOpsCluster (cluster Secret through cluster-proxy, token of the
ManagedServiceAccount `argocd-application-manager`) + Policy `argocd-access-rhoai-demo` (creates the
ManagedServiceAccount and the ClusterPermission `argocd-workloads` per spoke) -> ApplicationSet -> Application
`rhoai-demo-<spoke>` (new spokes after up to 180 s). Check: `oc -n openshift-gitops get applications.argoproj.io`,
then on the spoke `oc -n rhoai-demo get job,notebook,dspa,isvc,pods`; test:
`curl -sk https://mnist-rhoai-demo.apps.<spoke>.lab.test/v2/models/mnist` then an `infer` (README step 21).
Single node: watch the CPU requests (`oc describe node`), one data science project at a time.

External model (README step 22): `remote-llm.yaml` = Service ExternalName `remote-llm` -> `llm-tunnel.lab.test`
(lab DNS, Tailscale address of the GPU machine, `/etc/dnsmasq.d/ztp-llm-tunnel.conf`) and ConfigMap
`OPENAI_BASE_URL=http://remote-llm.rhoai-demo.svc:8090/v1`, `OPENAI_MODEL=corpes-local`. Path: pod -> NAT of the host
-> Tailscale router of the LAN -> tailnet -> vLLM (`tailscale serve`, port 8090). Key: `/etc/ztp-lab/llm-api-key`
(written by the user only), copied by `scripts/llm-key-secret.sh <spoke>` into the Secret `remote-llm-key`; restart
the workbench to reload. **Never open SSH to the GPU machine and never read anything on it.** Its vLLM serves a
research platform first, 4 requests at a time: no lab load between 23:00 and 06:30 Paris time, no load test,
short requests only.
