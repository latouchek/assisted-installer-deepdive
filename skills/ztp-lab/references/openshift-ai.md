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
