# OpenShift AI: RAG, legal knowledge base, workbenches demo, projects through the API (skill `ztp-lab`, procedures 7, 7b, 7c, 8)

The hard rules of `SKILL.md` apply here: Git only through a branch and a pull request (never commit or push `main`),
no secret printed, ask before destroying, never claim a check you did not run. Paths are relative to `$ZTP_DIR`,
`KUBECONFIG` is the hub (`SKILL.md`, "Source of truth").

### 7. RAG application on OpenShift AI (README part 11)
`workloads/rag-demo` (project `rag-demo`): bucket + connection `s3-rag-demo`; PostgreSQL 16 + pgvector (Secret `rag-db`
generated on the spoke); InferenceService `embeddings` (intfloat/multilingual-e5-small, runtime vLLM CPU, 384 dims);
DSPA + pipeline `pipelines/rag_ingest.py` (compiled `rag_ingest.yaml`; run: `scripts/rag-ingest.sh <spoke>`);
BuildConfigs `rag-chat-base`, `rag-pipeline-base` (needs the internal registry: `CLUSTER_NAME=<spoke>
/opt/assisted-installer-deepdive/scripts/registry-setup.sh lvm` or policy `sno-rhoai-registry`); app `rag-chat`
(Gradio, Route `rag-chat-rag-demo.apps.<spoke>.lab.test`); workbench with `rag-demo/rag-walkthrough.ipynb`. Deployed with
`oc kustomize workloads/rag-demo | oc apply --server-side --force-conflicts -f -` (no ApplicationSet yet), then
`scripts/llm-key-secret.sh <spoke> rag-demo`. Pitfalls: headless predictor Service (use `:8080`); vLLM CPU
`--gpu-memory-utilization=0.5`; `truncate_prompt_tokens`; NooBaa backing store OOM (memory in the BackingStore);
BuildConfig ConfigChange only at creation (`oc start-build`). The app enforces the LLM rule (2 at a time, none
23:00-06:30 Paris). Needs ~8 vCPU / 12 GiB of requests: spoke03 at 28 vCPU / 96 GiB with the hub off.

RAG of OpenShift AI (steps 29-34; architecture, upstream projects and support levels in `docs/rag-on-openshift-ai.md`,
point readers there; Red Hat guide "Working with OGX" 3.5). OGX = Llama Stack renamed (upstream github.com/ogx-ai/ogx,
MIT); OGX integration is Technology Preview in RHOAI 3.5 (Responses API itself listed GA, several APIs/providers
Developer Preview). DSC component `ogx` (`llamastackoperator` deprecated = nothing) + `trustyai` (the Gen AI Studio
playground fails every answer without the TrustyAI APIs). OGXServer `rag-ogx` configured as in the guide: distribution
`rh` + env vars (VLLM_URL/VLLM_API_TOKEN/INFERENCE_MODEL -> `vllm-inference/corpes-local`; VLLM_EMBEDDING_URL/
EMBEDDING_MODEL/EMBEDDING_DIMENSION -> `vllm-embedding/embeddings`; POSTGRES_* metadata in DB `ogx` (PostgreSQL is
mandatory for metadata; DB created by the rag-db start script); ENABLE_PGVECTOR + PGVECTOR_* vectors in DB `rag`;
ENABLE_S3 files in bucket rag-demo). Do not use `spec.providers` (operator 0.13 output refused by OGX 1.2.5).
E5 needs `--hf-overrides={"is_matryoshka": true}`; chunks 200/40 tokens; `embedding_model` mandatory when creating a
vector store (no default). Secrets need label `ogx.io/watch=true`. Service `rag-ogx-service:8321`, base URL with `/v1`.
Fill: `scripts/rag-ingest.sh <spoke> rag-ingest-ogx` (vector store lab-guides; replaces only its own files). Ask:
POST /v1/responses with tool file_search + `instructions` asking to search first (tool_choice required is ignored);
citations come as markers `<|doc id|>` (guide describes file_citation annotations), real file in
results[].attributes. App: engine radio "OpenShift AI (OGX)" / "Hand-made", tab Documents (uploads; Swagger/OpenAPI
split per operation and schema by `app/openapi_docs.py`). Playground: dashboard creates `lsd-genai-playground` +
`genai-pgvector` (dev only per the guide, state in the container); fill its store with
`ogx_url=http://lsd-genai-playground-service...:8321 embedding_model=vllm-inference-2/embeddings`. Endpoint
**Verify** times out (NetworkPolicy gen-ai-allow-ports: 80/443/6443 only): register without verifying.
OpenShift AI 3.6 Early Access (spoke03 since 2026-12-09, `docs/openshift-ai-3.6-early-access.md`): no upgrade path from
3.5 (channel beta, fresh install, Manual install plans); snapshot `pre-rhoai-3.6-ea` of spoke03-node0 allows going back
(`virsh snapshot-revert`). 3.5 workloads run unchanged; OGX 1.4.0 kept its metadata. Gen AI Studio 3.6 adopts an
OGXServer labelled opendatahub.io/dashboard (rag-ogx is NOT labelled), external models go through the dashboard
(genai-bff-proxy): endpoint must point to `llm-relay` (nginx, port 8090 -> 8081), not remote-llm.

### 7b. Legal knowledge base through the API (README step 35, `docs/law-rag-api.md`)
OGX server `law-ogx` (law-ogx.yaml, env vars like rag-ogx, metadata DB `law_ogx`, embeddings `vllm-embedding/embeddings-bge-m3`
from InferenceService `embeddings-bge-m3`, 1024 dims, OMP cores 8-15, CPU limit 8). Vector store `codes-juridiques`: one file
per article in force of 11 French codes (HF datasets louisbrulenaudet/code-*, LEGI/Légifrance, Licence Ouverte), attributes
code/num/ref/legiarti/source/since/section/path/origin; short text (ref + section + text). Fill: `scripts/rag-ingest.sh
<spoke> law-ingest` (28 076 articles, ~65 min, 16 parallel requests; `'codes=["code-electoral"]'` replaces one code;
`mode=add-missing` adds only what is missing). The pipeline keeps a manifest in the bucket
(indexes/codes-juridiques/manifest.jsonl): never list the files of the store (OGX 1.4: ~4 min per page of 100 at 28k files). Demo:
`scripts/law-rag-demo.sh [--pause]` (port-forward + curl: models, store, add a note, search, filtered search
{"type":"eq","key":"code","value":...}, Responses + file_search, follow-up via previous_response_id, filtered ask).
Notebook `rag-demo/law-rag-api.ipynb`. bge-m3 chosen by evaluation (top-1 8/10 vs 5/10 E5, 3-5/10 Granite); whole corpus
`scripts/law-rag-eval.py [--filter]`: 11/20 top-1, 16/20 top-5 (13/20 and 18/20 filtered by code).

### 7c. OpenShift AI workbenches demo (README part 21)
spoke03 with profile `sno-rhoai` and no `ztp-workloads` label. `demos/openshift-ai/prepare.sh spoke03` creates the
projects `data-exploration`, `llm-coding` (connection `remote-llm`, type `openai-compatible`, from the key file through
`CONNECTION=yes scripts/llm-key-secret.sh`) and `pipelines-demo` (pipeline server, RoleBinding for the workbench
`pipeline-lab`). Workbenches are created in the dashboard (`https://rh-ai.apps.spoke03.lab.test`), or by
`demos/openshift-ai/record.js` which records each step as WebM (`docs/videos/21-*.webm`, posters in
`docs/images/openshift-ai/`). The LLM is shared: a few requests only. Never print the key or the connection Secret.

### 8. OpenShift AI on a spoke through the API
`scripts/rhoai-project.sh <spoke> [project]` (README part 10, step 23; works on hci01 too, workbench on the default StorageClass; `WORKBENCH=no`, `PIPELINE_SERVER=no` to leave them to the dashboard): data science project, bucket (ObjectBucketClaim)
and S3 connection, workbench (Notebook + PVC), pipeline server, with server-side apply calls to the
Kubernetes API of the spoke, then an S3 PUT/GET from the workbench. Connection annotation on a Notebook:
`<project>/<secret>`. Dashboard: `https://rh-ai.apps.<spoke>.lab.test`. Needs the profile `sno-rhoai` compliant (DSC Ready, StorageCluster Ready).

### 7e. Any model, any source: a model of Hugging Face served three ways (README part 23)
Model `HuggingFaceTB/SmolLM2-360M-Instruct` (not in the catalog), revision `a10cc1512eab...`, served by vLLM CPU from
`hf://<model>:<revision>`, an S3 connection + path, and `oci://` (modelcar image of the internal registry). Three versions:
- **Pipeline** (`demos/model-serving`, project `model-serving`): `demos/model-serving/run.sh spoke03 [--pause]
  [model_id=... revision=... question=...]` applies the project (kustomize; `S3_ROUTE_HOST` replaced by the S3 Route),
  uploads and runs `pipeline/serve_any_model.yaml` (compile `serve_any_model.py` with kfp 2.18.3 + kfp-kubernetes in a
  UBI Python container), then curls the three Routes. Steps: inspect-model (checks, pins the commit), copy-to-s3,
  package-oci (binary build), deploy x3, test x3, compare (Markdown reports, visible in the dashboard since the pipeline
  server uses the S3 Route over https). ~5 min; ~105-115 s to Ready per source, ~35 tokens/s, same answer from the three.
- **WUI** (`demos/model-serving/record-wui.js login|runtime|deploy-hf|deploy-s3|deploy-oci|playground|pipeline`):
  admin adds `wui-runtime-template.yaml` (vLLM CPU with /dev/shm), Deploy model x3 (profile `CPU - small model`, limits
  4 CPU / 6 GiB, URI `oci://` rather than "OCI compliant registry"), Playground. Needs the copy and the image of the
  pipeline. Videos `docs/videos/23-*.webm`.
- **ZTP** (`model-serving/models/<name>.yaml` + chart `model-serving/chart`, ApplicationSet `model-serving` of
  `deployment/model-serving.yaml`, label `ztp-model-serving: enabled`): project `model-<name>`, copy Job, modelcar
  BuildConfig, 3 InferenceServices, PostSync test. Follows `main`: after a merge, wait until Argo CD shows the merge commit (`oc -n openshift-gitops get
  applications.argoproj.io clusters -o jsonpath='{.status.sync.revision}'`) before `oc apply -k deployment/`, or the
  generator reads the old `main` and deletes the Applications. A second model file: `models/e5-small.yaml` (embeddings).
- **Model registry** (README Step 76): policy `sno-rhoai-model-registry` (DSC `modelregistry: Managed`, ModelRegistry with
  `postgres.generateDeployment`), rolled out by the ClusterGroupUpgrade `spoke03-model-registry`. The pipeline step
  `register-model` registers through the Route `model-registry-rest.apps.<spoke>.lab.test` (the operator's NetworkPolicy
  blocks the Service from a project); the dashboard deploys a version (`record-wui.js registry`). The catalog comes with it.
Pitfalls: vLLM 0.28 needs /dev/shm (emptyDir Memory); `requests` prefers the CA bundle of the KFP launcher to
`session.verify` (`trust_env=False`); a request not set is the limit (steps, builds); `cdn01.quay.io` edges lost by the
router (`/etc/dnsmasq.d/quay-cdn.conf`). spoke03 fits one version at a time (~1.5 CPU each): free with
`oc -n model-serving delete inferenceservice --all` (after asking). `helm` is not on the hosts: render with the Helm
of the Argo CD repo-server of the hub.
App that uses a model (README Step 77): `demos/model-serving/chat-app/run.sh spoke03` deploys a one-file Python chat on
the hub (namespace `model-chat`, Route `model-chat-model-chat.apps.hub-cluster.lab.test`), calling the Routes of the
spoke with its ingress CA (`--stop` deletes the namespace, after asking). Placed by ACM (README Step 78):
`deployment/model-chat.yaml` (Placement on the label `model-chat=active`, candidates `model-chat` any value, GitOpsCluster,
policy `argocd-access-model-chat`), `chat-app/move.sh <cluster>` moves it (~14 s to answer, ~4 s without an answer).

### 7f. A model on the GPU of the hub, used by a spoke (README part 24)
Hub: OpenShift AI 3.6 from `hub/openshift-ai-operator.yaml` (stable-3.x) then `hub/openshift-ai.yaml` (DSC: dashboard +
kserve only; the hub is at ~81% of CPU requests with it). `demos/hub-gpu-model/hub` (project `gpu-models`): runtime
`vllm-cuda` (template vllm-cuda-runtime-template, vLLM 0.31.0), hardware profile `nvidia-gpu-small` (1 GPU, 1 CPU / 6 GiB
requested), InferenceService `qwen3-4b` = RedHatAI/Qwen3-4B-Instruct-2507-quantized.w4a16 at `abb4f892bae5` (3.43 GB),
`--max-model-len=16384 --gpu-memory-utilization=0.95` (0.90 leaves 2.1 GiB of KV cache, 2.25 GiB needed: CrashLoop),
hermes tool parser, exposed + `security.opendatahub.io/enable-auth`; ServiceAccount `spoke-clients` (Role get on the
isvc) whose token Secret `spoke-clients-token` the spokes use. Route `https://qwen3-4b-gpu-models.apps.hub-cluster.lab.test`
(CA: configmap default-ingress-cert of openshift-config-managed). Apply with `oc apply -k` only (the files have no
namespace). Spoke: `demos/hub-gpu-model/run.sh <spoke>` (`--stop` deletes the project, after asking): project
`hub-gpu-model`, connection `hub-qwen3-4b` (openai-compatible, token piped hub -> spoke, never printed; created before
the workbench or the connection webhook refuses the Notebook), relay nginx `hub-qwen3-4b:8080` (HTTP in the project ->
HTTPS to the hub with the hub CA, no credential added: the token goes end to end), workbench with
`hub-gpu-model/hub-gpu-model.ipynb`. Gen AI Studio: `record-wui.js login|endpoint|playground` (Create endpoint = the
relay URL + token; Verify fails, status Unknown, the playground works anyway; stored in ConfigMap
`gen-ai-aa-custom-model-endpoints` + Secret `endpoint-api-key-1`); `hub` step with DASHBOARD/STATE/PASSWORD_FILE of the
hub. Measured 2026-12-26: ~119 tokens/s, TTFT 0.03 s from the workbench, 4 parallel = 403 tokens/s, playground TTFT ~450 ms.
Troubleshooter app (README Step 84; the model it asks first is on spoke04, `references/gpu-spoke.md` 9c): `demos/hub-troubleshooter/run.sh <spoke>` (`--stop` deletes its namespace, after
asking; needs `demos/hub-gpu-model/run.sh` first). Hub: `demos/hub-troubleshooter/hub/access.yaml` (SA `hub-troubleshooter-access/troubleshooter`,
ClusterRole `hub-troubleshooter-read`, read only, no secrets/configmaps). Spoke: namespace `hub-troubleshooter`, `app/app.py`
(stdlib, 12 tools, streaming tool loop, health check, chat page) behind oauth-proxy (SAR get services in the namespace),
Route `https://hub-troubleshooter-hub-troubleshooter.apps.<spoke>.lab.test` timeout 300s. Wrong diagnoses come from missing
facts: fix the tool (events window, leftover evicted pods, pod status reason, pods of the InferenceServices), not only the
prompt. Record: `demos/hub-troubleshooter/record-wui.js login|chat`.
Fleet and GPU panel (README Step 85): run.sh also applies `demos/hub-troubleshooter/hub/spoke-access.yaml` per managed cluster (ManagedServiceAccount
`hub-troubleshooter`, ManifestWork with read-only RBAC on the spoke, a Role on the hub to read that one token Secret); the app
reaches a spoke through the cluster-proxy Route `https://cluster-proxy-user.apps.hub-cluster.lab.test/<cluster>` (cluster tools
take `cluster=`; tool `fleet`). GPU panel and tool `gpu_metrics`: Thanos querier of the hub (SA has cluster-monitoring-view),
DCGM metrics with the new names (`DCGM_FI_DEV_GPU_UTIL_RATIO`, `..._FB_USED_BYTES`, `..._BOARD_POWER_WATTS`) and vLLM metrics
(`vllm:generation_tokens_total`, `vllm:kv_cache_usage_perc`, `vllm:num_requests_*`, ServiceMonitor `qwen3-4b-metrics`).

Actions of the troubleshooter (README Step 87): the app proposes, the operator approves in the page, the app runs and verifies.
Actions: clean_leftover_pods, restart_pod, refresh_argocd_app, reload_argocd_schema. `run.sh <spoke> --read-only` removes
them. **An agent never approves a proposal for the user** and never calls `/api/action` on a real workload. Second identity
(`troubleshooter-actions`), limited by admission policies: `demos/hub-troubleshooter/hub/actions.yaml` (hub), `demos/hub-troubleshooter/hub/spoke-guard.yaml` (spoke, applied
first by run.sh with `kube/config-<spoke>`; the ACM work agent may not write it). To add an action: `ACTION_HELP`, `prepare`,
`execute` in `app.py`, its RBAC **and** its admission policy, `test_actions.py`; keep `PROTECTED` equal to the two policies.

Change the troubleshooter (loop 6 of SKILL.md):

```mermaid
flowchart TD
  A[Change a tool in app/app.py] --> B{Reads a new API?}
  B -->|yes| C[access.yaml and spoke-access.yaml in demos/hub-troubleshooter/hub/, read only] --> D
  B -->|no| D[test_actions.py: normal, empty, old, unreadable]
  D -->|a check fails: run.sh refuses to deploy| A
  D -->|all pass| E[run.sh spoke03]
  E --> F[ask.sh spoke03 --facts tool]
  F -->|a fact is missing or false| A
  F -->|true| G[ask.sh spoke03: questions whose answer you know, and --check]
  G -->|wrong| H{Why?}
  H -->|the tool did not say it| A
  H -->|the model chose a wrong argument| I[Remove the choice from the tool] --> A
  H -->|the facts were there| J[Prompt, last] --> D
  G -->|right| K[README Step, graph, check-skills.sh, PR]
```

Three rounds at most, then report. A case the lab does not have today is invented in the process of the test only
(`ask.sh spoke03 --with-insights "..."`), never on a cluster.

Insights (README Step 95): the tool `insights` reads the report each cluster holds (`InsightsOperator`, last `DataGather`). `NO REPORT`
is not "no problem". ACM writes "healthy" in its log for a cluster without report: do not trust that line.

The GPU panel shows the GPU of the model that answers (`in_use` in `app.py`, README Step 93), spoke04 or the hub.

Live vLLM metrics (README Step 86): the app reads vLLM /metrics every 2 s through the relay (`/api/gpu/live`, last hour in
memory): KV cache, requests, tokens/s; Prometheus scrapes every 30 s and misses requests of a few seconds. KV cache low is
normal: a request is ~2k prompt tokens of 18,128, prefix caching shares identical prompts (79 % hits). After 8 tool rounds
the app asks for an answer without tools.
