# OpenShift AI 3.6 Early Access on the lab

Red Hat published OpenShift AI 3.6.0-ea.2 as an Early Access build. This page records how it was installed on
spoke03, in place of OpenShift AI 3.5.4, and what changed for the workloads of this repository (the data science
project of part 10 and the RAG demo of part 11).

Early Access builds are for evaluation: they are not supported for production, and the 3.6 Early Access release
notes are the reference
([3.6 Early Access release notes](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/3.6_early_access_release_notes/release-notes-3-6-ea2_release-notes-3-6-ea2)).
The profile `sno-rhoai` in Git stays on the channel `stable-3.x` (3.5): the Early Access was installed by hand, on a
spoke whose hub was off.

| | Before | After |
| --- | --- | --- |
| Operator `rhods-operator` | 3.5.4, channel `stable-3.x` | 3.6.0-ea.2, channel `beta`, install plans approved by hand |
| OGX server (`rhoai/odh-ogx-core-rhel9`) | `ogx` 1.2.5 | `ogx` 1.4.0 |
| OGX operator | 0.13.0 | 0.15.0 |
| OpenShift | 4.22.22 | unchanged |

## No upgrade path from 3.5

In the catalog of OpenShift 4.22, the channel `beta` holds only `rhods-operator.3.6.0-ea.2`, and its bundle declares
no upgrade edge (no `replaces`, no `olm.skipRange`): OLM cannot move an installed 3.5.4 to it. Switching the channel
of the subscription does nothing. The Early Access is a fresh install: OpenShift AI 3.5 has to be removed first.

```bash
oc get packagemanifest rhods-operator -n openshift-marketplace -o json \
  | jq -r '.status.channels[] | select(.name=="beta") | "\(.currentCSV) skipRange=\(.currentCSVDesc.annotations."olm.skipRange" // "-")"'
```

```text
rhods-operator.3.6.0-ea.2 skipRange=-
```

## Step 1. Snapshot the machine

Removing OpenShift AI deletes the served models, workbenches, pipeline servers and OGX servers of the projects. A
snapshot of the virtual machine gives a way back to 3.5. The disks are qcow2: a clean shutdown, an internal
snapshot of the stopped domain, a restart (the method of `Lab/snapshot.sh` on the host).

```bash
virsh shutdown spoke03-node0                       # 161 s until "shut off"
virsh snapshot-create-as --domain spoke03-node0 --name pre-rhoai-3.6-ea
virsh start spoke03-node0                          # API back after 58 s, workloads after 2 min
```

To go back: `virsh destroy spoke03-node0; virsh snapshot-revert spoke03-node0 pre-rhoai-3.6-ea; virsh start spoke03-node0`.

## Step 2. Remove OpenShift AI 3.5

The automatic uninstall of OpenShift AI (a ConfigMap `delete-self-managed-odh` in the operator namespace) also
removes the projects it manages, here with the bucket and the PostgreSQL of the RAG demo. A controlled removal keeps
them:

1. Delete the resources of the projects while their controllers still run, so that no finalizer is left behind:
   `OGXServer`, `Notebook`, `DataSciencePipelinesApplication`, `InferenceService`, `ServingRuntime` (32 seconds
   here). The PVCs, the Secrets, the PostgreSQL Deployment and the ObjectBucketClaim are not OpenShift AI objects:
   they stay.
2. Delete the `DataScienceCluster`, then the `DSCInitialization`, and **wait** until the operator has removed its
   components.
3. Delete the subscription and the CSV of `rhods-operator`, then the namespace `redhat-ods-applications`.

What went wrong, and the fix:

| Symptom | Cause | Fix |
| --- | --- | --- |
| `redhat-ods-applications` stays `Terminating`: `llminferenceserviceconfigs.serving.kserve.io has 38 resource instances`, finalizer `serving.kserve.io/llmisvcconfig-finalizer` | the templates of llm-d shipped by the platform keep a finalizer; their controller was already gone | remove the finalizer of these 38 objects (they are not data) |
| `dashboards`, `ogxs`, `workbenches` (`components.platform.opendatahub.io`) stay, with finalizers `...cleanup` | the operator was removed while it was still cleaning up its components | wait for the components to disappear before removing the operator; here, remove the finalizers |
| Webhook configurations `odh-notebook-controller-*`, `ogx-k8s-operator-validating-*` left | they point to Services that no longer exist | delete them, or later API calls on those kinds fail |

## Step 3. Install 3.6.0-ea.2

```yaml
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: rhods-operator
  namespace: redhat-ods-operator
spec:
  name: rhods-operator
  channel: beta
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  startingCSV: rhods-operator.3.6.0-ea.2
  installPlanApproval: Manual     # a later Early Access build is not installed without a decision
```

Approve the install plan, then apply the same `DSCInitialization` and `DataScienceCluster` as in 3.5
(`policies/source-crs/rhoai/datasciencecluster.yaml`: they validate against the 3.6 schema unchanged).

```text
rhods-operator.3.6.0-ea.2   Succeeded
DSC Ready after 121 s: AIPipelinesReady DashboardReady KserveReady OGXReady TrustyAIReady WorkbenchesReady
```

The conditions `KserveLLMInferenceServiceDependencies` stay `False` (cert-manager, Red Hat Connectivity Link and
LeaderWorkerSet are not installed): they concern llm-d, which the lab does not use.

## What changed in the platform

- **A modular operator.** The 3.6 operator owns only the platform resources (`DataScienceCluster`,
  `DSCInitialization`, `Auth`, `GatewayConfig`, `HardwareProfile`, `FeatureTracker`, and a new `Platform`); the
  component resources it owned in 3.5 (`dashboards`, `kserves`, `ogxs`... in `components.platform.opendatahub.io`) are
  no longer part of its CSV. The release notes describe the central operator becoming a "Platform Orchestrator".
- **`Platform`** (`config.opendatahub.io/v1alpha1`): one object `default`, owned by the `DSCInitialization`, with a
  list of modules. Its description says it is the trigger of the module reconciler on clusters without a
  `DataScienceCluster` (Kubernetes other than OpenShift). On OpenShift the `DataScienceCluster` stays the interface,
  with the same components as in 3.5.
- **Monitoring needs cert-manager.** The module `monitoring` is on by default and the `Platform` stays in error
  (`no matches for kind "Issuer" in version "cert-manager.io/v1"`) until the `DSCInitialization` sets
  `monitoring.managementState: Removed`, as the profile `sno-rhoai` does.
- **Workbench images** have a tag `3.6`; the tag `3.5` is still there.

## What changed for the workloads

The manifests of `workloads/rhoai-demo` and `workloads/rag-demo`, written for 3.5, were applied unchanged
(`oc kustomize ... | oc apply --server-side`) and everything came back in 2 minutes:

| Check | Result on 3.6.0-ea.2 |
| --- | --- |
| MNIST on OpenVINO Model Server (part 10, step 21) | the digit 1 recognized |
| Embedding model on the vLLM CPU runtime of 3.5 | `Ready` |
| Pipeline servers | `All components are ready`; the pipeline `rag-ingest-ogx` succeeded in 138 s |
| Workbench (image of 3.5) and its notebook | executed, no error |
| OGX server `rag-ogx`, configured with environment variables | `Ready` with OGX 1.4.0; it found its metadata in PostgreSQL: the vector store `lab-guides` and its 280 files were there, without indexing again |
| Chat app | search through OGX, answers |

The metadata store in PostgreSQL (part 11, step 30) is what made the OGX server survive the change of platform: the
server is new, its state is not.

## Gen AI Studio in 3.6

- **The project server is adopted.** With an `OGXServer` labelled `opendatahub.io/dashboard: "true"` in the project,
  the Gen AI module uses it instead of creating its own (`lsd/status` returned `rag-ogx`). It then lists the models of
  that server, but listing the vector stores fails: the module creates a vector store per user with the embedding
  model `sentence-transformers/ibm-granite/granite-embedding-125m-english`, which runs inside the server only when its
  configuration has the provider `inline::sentence-transformers`. That provider is "dependency only" in the
  configuration of the distribution `rh` (it needs a whole configuration file), so a server configured with
  environment variables, as in the guide, does not have it. The label was removed from `rag-ogx`; the playground
  then gets its own server, as in 3.5.
- **The playground server** is the same as in 3.5: `OGXServer` `lsd-genai-playground` (distribution `rh-dev`, whole
  configuration in a ConfigMap) and the PostgreSQL `genai-pgvector`. Its vector store `lab-guides` is filled by the
  pipeline with the embedding model served by KServe (`vllm-inference-2/embeddings`).
- **External models go through the dashboard.** An external endpoint (here the vLLM of the GPU server) is no longer a
  provider of the OGX server: it is a provider `remote::passthrough` named `genai-bff-proxy`, and the model is
  `genai-bff-proxy/corpes-local`. The calls to the model go through the Gen AI module of the dashboard. That module
  has a NetworkPolicy (`gen-ai-allow-ports`, managed by the operator) that lets it reach any pod of the cluster, but
  outside the cluster only the ports 80, 443 and 6443; the vLLM of the lab listens on 8090. A question in the
  playground ended in `504 Gateway Time-out` after two minutes.
- **The fix: a relay inside the cluster.** [`workloads/rag-demo/llm-relay.yaml`](../workloads/rag-demo/llm-relay.yaml)
  is an nginx that forwards to the vLLM (no buffering, so streamed answers pass); the AI asset endpoint of the
  playground points to `http://llm-relay.rag-demo.svc.cluster.local:8090/v1`. An endpoint is changed by deleting and
  registering it again (`DELETE` then `POST /gen-ai/api/v1/models/external`, or the page AI asset endpoints).
  Pitfall: the nginx image of Red Hat already has a default server on port 8080, which answered with its own 404
  until the relay moved to port 8081.

With the relay, the same question in the playground:

```text
Pourquoi les policies sont-elles en inform et pas en enforce ?          (19 s, output: file_search_call, message)
Les policies sont configurées en mode `inform` par défaut pour qu'elles se contentent de rapporter l'état de
conformité sans appliquer de modifications automatiques.
C'est l'outil TALM qui gère l'application réelle : il copie les policies en mode `enforce` une par une, selon
l'ordre des "waves", jusqu'à ce qu'elles soient conformes. [...]
annotations: [{"type": "file_citation", "filename": "ztp-blog_README.md"}]
```

## Citations

OGX 1.4.0 returns OpenAI `file_citation` annotations, which OGX 1.2.5 did not in this lab. They are not perfect yet:
in a direct call to `rag-ogx` the text still carries a marker `<|id|>`, and the annotation named another chunk of
the same Swagger than the marker. The playground hides the markers and shows the annotations; the chat app of the
lab keeps mapping the markers to the files through the results of `file_search`, which works on both versions.

## Results with the LLM (after 06:30)

| Check | Result on 3.6.0-ea.2 |
| --- | --- |
| Chat app, engine OpenShift AI (OGX) | right answer with its source in 20 s |
| Notebook, both RAGs (by hand and through OGX) | executed, no error, both answers right |
| Playground of Gen AI Studio | right answer with a `file_citation` annotation, through the relay |

To go back to OpenShift AI 3.5, revert the snapshot (step 1); to keep 3.6, the objects of this page stay as they are
until the general availability, which will bring a supported upgrade path.
