# Retrieval-augmented generation on Red Hat OpenShift AI

How OpenShift AI 3.5 answers questions from your own documents: the components, the open source projects they
come from, and what happens at each step, from a file to a cited answer. Everything here was observed on the
cluster of this lab, where the demo of [README part 11](../README.md#11-a-rag-application-on-openshift-ai) runs,
and checked against the guide of Red Hat, [Working with OGX](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_with_ogx/overview-of-ogx_rag) (OpenShift AI Self-Managed
3.5, last updated 2026-11-27), cited below as "the guide".

| Tested with | Version |
| --- | --- |
| OpenShift | 4.22, single node (spoke03, 28 vCPU / 96 GiB, no GPU) |
| Red Hat OpenShift AI | 3.5.4 |
| OGX server (image `rhoai/odh-ogx-core-rhel9`) | `ogx` 1.2.5.1+rhaiv.0, distribution `rh` |
| OGX operator (image `rhoai/odh-ogx-k8s-operator-rhel9`) | 0.13.0, API `ogx.io/v1beta1` |
| Embedding model | `intfloat/multilingual-e5-small` on KServe, vLLM CPU runtime 0.24 |
| LLM | Gemma, served by vLLM on a GPU server outside the cluster |

The guide lists GPUs among the prerequisites of the OGX operator. This lab has no GPU in the cluster: the embedding
model runs on CPU and the LLM is served elsewhere, which OGX does not mind (it calls models over HTTP).

## Support status in OpenShift AI 3.5

The guide states: "OGX integration is currently available in Red Hat OpenShift AI 3.5 as a Technology Preview
feature" (chapter 2). Technology Preview features are not covered by production service level agreements and Red
Hat does not recommend them in production. Inside that, the guide gives a level per API and per provider, and warns
that these levels "shifted between Technology Preview and Developer Preview across OpenShift AI versions":

| What | Level in the guide (3.5) |
| --- | --- |
| Responses API (`/v1/responses`) | Generally Available (section 4.2.1.8); its provider `inline::builtin` is listed as Developer Preview (section 4.3) |
| Models, Chat Completions, Completions, Embeddings, Files, Vector Stores, Conversations APIs | Technology Preview |
| Vector Store Files API (`/v1/vector_stores/{id}/files`), File Processors API, Vector_IO API, Tool Runtime API | Developer Preview |
| Providers `remote::vllm`, `inline::sentence-transformers`, `remote::pgvector`, `remote::milvus`, `inline::milvus`, `remote::qdrant`, `inline::faiss`, files `inline::localfs` | Technology Preview |
| Providers files `remote::s3`, file processors (`inline::auto`, Docling, MarkItDown, pypdf, docling-serve), tool runtimes | Developer Preview |
| pgvector store provisioned by the playground of Gen AI Studio | Technology Preview, "intended for development and experimentation only" (section 10.3.4) |

Check the guide and the release notes of your version before planning production use.

## What RAG is

A language model only knows what it saw during training. Retrieval-augmented generation (RAG) gives it your
documents at question time instead of retraining it:

1. **Ingestion**, once per document: the text is cut into chunks, an embedding model turns each chunk into a vector
   (a list of numbers that encodes its meaning), and the vectors are stored in a vector database.
2. **Question**: the question is turned into a vector the same way, the nearest chunks are found, and the LLM
   answers from those chunks only, citing them.

The knowledge is an index, not a model: adding, replacing or removing a document is a local operation that takes
seconds, and the LLM never changes.

## The building blocks and where they come from

OpenShift AI is the product built from the community project [Open Data Hub](https://opendatahub.io). Each
capability below is an open source project, built and supported by Red Hat as part of OpenShift AI (the images
carry the label `git.url` of the Red Hat build repository).

| Capability | In OpenShift AI | Upstream project | Role in a RAG |
| --- | --- | --- | --- |
| RAG and agent API server | OGX, component `ogx` of the DataScienceCluster, resource `OGXServer` | [OGX](https://github.com/ogx-ai/ogx) (MIT), formerly **Llama Stack** ([announcement](https://ogx-ai.github.io/blog/from-llama-stack-to-ogx)); Red Hat build: `red-hat-data-services/ogx-distribution` | OpenAI-compatible APIs: files, vector stores, Responses API with the tool `file_search` |
| Operator of the server | OGX k8s operator | `red-hat-data-services/ogx-k8s-operator` | turns an `OGXServer` into a Deployment, a Service, a NetworkPolicy, a PVC |
| Model serving | single-model serving, KServe in RawDeployment mode, vLLM runtimes | [KServe](https://kserve.github.io/website/), [vLLM](https://github.com/vllm-project/vllm) | serves the embedding model (and LLMs, on GPUs) with the OpenAI API |
| Vector database | any database OGX supports; here PostgreSQL 16 of Red Hat with pgvector | [pgvector](https://github.com/pgvector/pgvector); others: [Milvus](https://milvus.io), [Qdrant](https://qdrant.tech), FAISS | stores the chunks, their vectors and a full-text index |
| Document conversion | providers of OGX: `inline::auto` (pypdf, MarkItDown) on by default; Docling, MarkItDown, pypdf alone and docling-serve "dependency only" (installed in the image, enabled by a custom configuration file) | [pypdf](https://github.com/py-pdf/pypdf), [MarkItDown](https://github.com/microsoft/markitdown), [Docling](https://github.com/docling-project/docling) | extracts text from PDF, office files, HTML, Markdown |
| Token counting | inside OGX | [tiktoken](https://github.com/openai/tiktoken) (`cl100k_base`) | measures chunk sizes in tokens |
| Embeddings inside the server (option) | provider `inline::sentence-transformers` | [Sentence Transformers](https://github.com/huggingface/sentence-transformers), IBM Granite embedding models | runs a small embedding model in the OGX pod (the playground does this) |
| Batch ingestion | data science pipelines | [Kubeflow Pipelines](https://github.com/kubeflow/pipelines) v2 on [Argo Workflows](https://github.com/argoproj/argo-workflows) | repeatable ingestion runs, with logs and artifacts in the dashboard |
| Interactive UI | Gen AI Studio of the dashboard (AI asset endpoints, playground) | [odh-dashboard](https://github.com/opendatahub-io/odh-dashboard), module `gen-ai` | try models and knowledge sources without code |
| Guardrails | TrustyAI, NeMo Guardrails | [TrustyAI](https://github.com/trustyai-explainability), [NeMo Guardrails](https://github.com/NVIDIA/NeMo-Guardrails) | filters on inputs and outputs; the playground checks for them before each answer |
| File storage | object storage | [OpenShift Data Foundation](https://www.redhat.com/en/technologies/cloud-computing/openshift-data-foundation) Multicloud Object Gateway ([NooBaa](https://github.com/noobaa)) | keeps the uploaded files |

OGX is a server, not a library: applications talk to it over HTTP with any OpenAI client, and it runs the whole
loop on the server side (search, prompt, calls to the LLM, citations). Its providers are pluggable: the same API
runs on a laptop with a local model or on OpenShift with vLLM and pgvector, and changing the vector database or
the LLM is a configuration change, not a code change.

## How a document becomes searchable

```mermaid
sequenceDiagram
  participant C as Client (pipeline, app, playground)
  participant O as OGX server
  participant S3 as Object storage
  participant E as Embedding model (KServe, vLLM)
  participant DB as PostgreSQL + pgvector
  C->>O: POST /v1/files (the document)
  O->>S3: store the file
  C->>O: POST /v1/vector_stores/{id}/files (file id, chunking, attributes)
  O->>O: extract the text (pypdf, MarkItDown or Docling)
  O->>O: cut it into chunks (sizes in tokens, tiktoken)
  O->>E: POST /v1/embeddings (the chunks)
  E-->>O: one vector per chunk
  O->>DB: INSERT chunk, metadata, vector, full-text tokens
  O-->>C: status completed
```

What is stored, as seen in the database of this lab:

- One table per vector store (`vs_vs_<id>`), one row per chunk: `content_text` (the text), `document` (JSON
  metadata: file id, file name, the `attributes` given at upload, token count), `embedding` (the vector) and
  `tokenized_content` (the words for full-text search, `to_tsvector('english', ...)`).
- Two indexes: HNSW on `embedding` with the cosine distance (`vector_cosine_ops`), GIN on `tokenized_content`.
- The registry (which stores exist, which files they hold, their status), the file records, the responses and
  conversations in the metadata store of the server. The guide makes PostgreSQL (14 or later) mandatory for it
  (section 10.3.1); this lab uses a database `ogx` on the same PostgreSQL as the vectors.

The **chunking strategy** is chosen per file: `auto`, or `static` with a size and an overlap in tokens. The
embedding model limits it: E5 reads 512 tokens of its own tokenizer, so this lab uses chunks of 200 OGX tokens.
The **attributes** (up to 16 key-value pairs) travel with each chunk and come back with the search results: they
say where a chunk comes from, and filters can use them.

A vector store is tied to one embedding model, set when it is created (`embedding_model`; the configuration of
the distribution `rh` has no default one, so it must be given). Vectors of different models cannot be compared:
changing the model means building the store again from the source files.

## How a question is answered

The Responses API takes the question and a list of tools. With the tool `file_search`, one HTTP call does the whole
RAG:

```mermaid
sequenceDiagram
  participant C as Client
  participant O as OGX server
  participant L as LLM (vLLM)
  participant E as Embedding model
  participant DB as pgvector
  C->>O: POST /v1/responses (question, instructions, tool file_search on a vector store)
  O->>L: chat completion with a function file_search(query)
  L-->>O: tool call file_search("hub start spoke without console BMC")
  O->>E: embed the query
  O->>DB: nearest chunks (vector, keyword or hybrid search)
  DB-->>O: chunks and scores
  O->>L: chat completion with the chunks and the citation instructions
  L-->>O: answer citing the chunks
  O-->>C: output: file_search_call (queries, results) + message (answer)
```

Points that matter in practice:

- **The model decides to search.** `file_search` is offered to the LLM as a function; the model writes the search
  query itself, in its own words. A model that answers from memory never calls it. The LLM must support tool
  calling (for vLLM, a tool-call parser for the model), and an instruction such as "always search the
  documentation before answering" makes the behaviour reliable. With OGX 1.2.5, forcing the tool with
  `tool_choice: "required"` had no effect.
- **Two calls to the LLM per answer**: one to write the tool call, one to answer. In this lab: 11 to 25 seconds per
  answer, against 3.5 seconds for the same RAG written by hand (one call to the LLM, search done by the app).
- **Search modes**: `vector` (similarity of meaning), `keyword` (PostgreSQL full-text search, English stemming) and
  `hybrid` (both, merged with reciprocal rank fusion or a weighted score). Vector search is the default.
- **What comes back**: the item `file_search_call` lists the queries the model wrote and the chunks found (text,
  score, attributes); the message carries the answer. The guide (section 4.4) describes the citations as OpenAI
  `file_citation` annotations, with the id and name of the source file, at the level of the document. In this lab
  (Gemma, pgvector, OGX 1.2.5) the annotations stayed empty and the text carried markers `<|id|>` with an internal
  document id; the clients map them to the files through the attributes of the results. OGX 1.4.0 (OpenShift AI 3.6
  Early Access) returns the annotations, the markers still in the text
  ([docs/openshift-ai-3.6-early-access.md](openshift-ai-3.6-early-access.md)).
- **Streaming**: with `"stream": true`, the server sends events (`response.output_text.delta`, then the completed
  items), so a chat page can show the answer as it is written.

The other APIs of the server stay available: `/v1/chat/completions` and `/v1/embeddings` to the configured models,
`/v1/vector_stores/{id}/search` for retrieval without an LLM (this lab uses it at night, when the shared LLM must
not be used).

## How it is deployed on OpenShift

```mermaid
graph LR
  DSC[DataScienceCluster: ogx Managed] --> OP[OGX operator]
  OP -- watches --> CR[OGXServer]
  CR --> DEP[Deployment: OGX server, port 8321]
  CR --> PVC[PVC: state of the server]
  CR --> NP[NetworkPolicy: project and dashboard only]
  ENV[environment variables: providers] --> DEP
  SEC[Secrets with label ogx.io/watch] --> DEP
  DEP --> META[(PostgreSQL: metadata store)]
  DEP --> ISVC[InferenceService: embeddings]
  DEP --> PG[(PostgreSQL + pgvector)]
  DEP --> LLM[LLM endpoint]
  DEP --> S3[(bucket)]
```

- **Turn it on**: component `ogx` of the DataScienceCluster (`llamastackoperator`, its name before 3.5, is
  deprecated). The playground of the dashboard also needs `trustyai`, and Gen AI Studio is a switch of
  `OdhDashboardConfig` (`genAiStudio`, `aiAssetCustomEndpoints`).
- **One server per project**: an `OGXServer` names a distribution (`rh`, the image of Red Hat; the guide still
  shows `rh-dev`, which the operator now reports as deprecated) and sets environment variables that turn the
  providers of its configuration on: `VLLM_URL` (LLM), `VLLM_EMBEDDING_URL` and `EMBEDDING_MODEL` (embedding
  model), `POSTGRES_*` (metadata store), `ENABLE_PGVECTOR` and `PGVECTOR_*` (vector store), `ENABLE_S3` (files).
  This is the method of the guide, and the one this lab uses. Two other ways exist: a whole configuration file in
  a ConfigMap (`spec.overrideConfig`, documented for the "dependency only" providers, and used by the playground),
  and declarative provider fields (`spec.providers`, not in the guide; with the operator 0.13 they produced
  configurations OGX 1.2.5 refused).
- **Secrets** (API keys, database password, S3 keys) are passed as environment variables from Kubernetes Secrets
  that carry the label `ogx.io/watch: "true"`.
- **Access**: the Service listens on port 8321; the NetworkPolicy the operator adds lets in the pods of the project
  and the dashboard. The server of this lab has no authentication of its own (the configuration of the distribution
  turns OAuth token validation on only when `AUTH_ISSUER` is set; chapters 3 and 12 of the guide): access is
  controlled by the network.
- **Gen AI Studio** builds the same thing from the dashboard: models marked as AI assets (an InferenceService with
  the label `opendatahub.io/genai-asset: "true"`, or an external endpoint with its API key), then a playground,
  which is an `OGXServer` named `lsd-genai-playground` with its own PostgreSQL + pgvector.

## What this lab deploys

| Piece | File | README |
| --- | --- | --- |
| Components `ogx`, `trustyai`, Gen AI Studio | `policies/source-crs/rhoai/datasciencecluster.yaml`, `policies/source-crs/rhoai/dashboard-genai-studio.yaml` | step 29 |
| OGX server (environment variables) | `workloads/rag-demo/ogx-server.yaml` | step 30 |
| PostgreSQL + pgvector (vectors in `rag`, metadata in `ogx`) | `workloads/rag-demo/vector-db.yaml` | step 24 |
| Embedding model | `workloads/rag-demo/embeddings.yaml` | step 24 |
| Ingestion pipeline | `workloads/rag-demo/pipelines/rag_ingest_ogx.py` | step 31 |
| Chat app (two engines, tab Documents) | `workloads/rag-demo/app/` | steps 27, 32, 34 |
| Notebook | `workloads/rag-demo/notebooks/rag-walkthrough.ipynb` | step 28 |
| Playground | created from the dashboard | step 33 |

The same demo also has a RAG written by hand (steps 24 to 28): same embedding model, same database, same LLM, but
the chunking, the search and the prompt are code of the app. Comparing the two engines on one question shows what
the platform takes over.

## Lessons from the Technology Preview

Observed with OpenShift AI 3.5.4; later versions may behave differently.

| Observation | What we did |
| --- | --- |
| The declarative fields of the `OGXServer` (operator 0.13, not described in the guide) wrote configurations OGX 1.2.5 refused: base configuration read from the image without the pull secret (HTTP 401), a removed tool provider (`inline::rag-runtime`), an S3 provider without its metadata store | environment variables, as in the guide: the server is ready in 30 seconds |
| The provider table of the guide still names the tool runtime `inline::rag-runtime`; OGX 1.2.5 calls it `inline::file-search` and refuses the old name | nothing to do with the method of the guide: the configuration of the distribution has the right name |
| A vector store cannot be created without `embedding_model`: `Model 'None' not found` | the pipeline and the app give `vllm-embedding/embeddings` |
| Citations come as markers in the text, not as the `file_citation` annotations the guide describes | the clients map the markers to the files through the results of `file_search` |
| OGX sends `dimensions` in embedding requests; vLLM refuses it for models that are not "matryoshka", even at their native size | vLLM argument `--hf-overrides={"is_matryoshka": true}` (native size only: the vectors do not change) |
| Chunk sizes are counted with the tokenizer of OpenAI, not the one of the embedding model | chunks of 200 tokens for a model that reads 512 |
| The model answers from memory unless told to search | an instruction in every request |
| YAML is not an accepted file type; a Swagger chunked by size gives pieces without their operation | the chat app turns an OpenAPI file into one document per operation and per schema |
| The playground keeps its state in the container, and a vector store created from the dashboard uses the embedding model of the playground; the guide calls its pgvector store "for development and experimentation only" | the server of the demo is declared in Git, with its metadata in PostgreSQL; the guide explains how to give the playground your own PostgreSQL (section 10.3.5) |
| The playground fails every answer without TrustyAI | component `trustyai` |

## Building and growing a knowledge base

A RAG system usually starts from a reference corpus and grows:

- **A reference corpus loaded by a pipeline** (here the guides of two Git repositories): a run is repeatable,
  logged, and can be scheduled to follow the sources.
- **Additions over time**, through the API or a page (here the tab Documents of the chat app, or the playground):
  each file is indexed in seconds and used at the next question.
- **Provenance in the attributes**: the pipeline marks its files (`origin: pipeline`) and replaces only them; the
  uploads carry their own document name. Several vector stores can also be searched by the same question (the
  tool takes a list), for example one for the reference corpus and one for contributions.
- **Structure before size**: the quality of the answers depends more on the chunks than on the amount of text.
  Cutting a document along its structure (sections, API operations) before indexing gives better results than
  letting the store cut it by size.
- **Keep the sources**: the files stay in object storage, so a store can be rebuilt, for example to move to another
  embedding model.

A worked example at scale, a legal knowledge base of 28 000 articles driven through the API:
[law-rag-api.md](law-rag-api.md).

## References

- Red Hat OpenShift AI 3.5, Working with OGX: [overview](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_with_ogx/overview-of-ogx_rag).
  The guide also covers what this lab does not use: TLS and FIPS, authentication (OAuth, gateway), attribute-based
  access control, multi-tenancy, high availability, Milvus and Qdrant, AWS Bedrock.
- Red Hat OpenShift AI 3.5:
  [Llama Stack to OGX migration](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/working_with_ogx/llama-stack-to-ogx-migration_rag),
  [release notes](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html-single/release_notes/index)
- OGX: [repository](https://github.com/ogx-ai/ogx), [documentation](https://ogx-ai.github.io/docs),
  [From Llama Stack to OGX](https://ogx-ai.github.io/blog/from-llama-stack-to-ogx)
- [KServe](https://kserve.github.io/website/), [vLLM](https://docs.vllm.ai), [pgvector](https://github.com/pgvector/pgvector),
  [Docling](https://github.com/docling-project/docling), [Kubeflow Pipelines](https://www.kubeflow.org/docs/components/pipelines/),
  [Open Data Hub](https://opendatahub.io)
- Embedding model of the lab: [intfloat/multilingual-e5-small](https://huggingface.co/intfloat/multilingual-e5-small)
