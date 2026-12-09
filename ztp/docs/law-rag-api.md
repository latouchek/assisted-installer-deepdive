# A legal knowledge base through the API

A government agency wants its staff, and its own applications, to query the law it applies: ask a question in plain
language, get an answer built from the articles in force, with each article cited and linked to the official source.
This page shows how to build that with the RAG of Red Hat OpenShift AI, and how to drive it entirely through its
API: the OpenAI API served by OGX (the RAG and agent server of OpenShift AI, formerly Llama Stack; see
[rag-on-openshift-ai.md](rag-on-openshift-ai.md) for how it works inside).

Everything below runs on the single-node cluster of this lab (spoke03), on CPU for the embeddings, with the LLM served
outside the cluster. The outputs are those of the reference run.

| Piece | In the lab |
| --- | --- |
| Corpus | 11 French codes, 28 076 articles in force (LEGI database of Légifrance, Licence Ouverte, through the datasets of Louis Brulé-Naudet on Hugging Face) |
| Unit | one document per article, with its reference, its Légifrance id and link, its section, its date of entry into force |
| Embedding model | `BAAI/bge-m3` on KServe, vLLM CPU runtime, 1024 dimensions |
| Vector database | PostgreSQL + pgvector (one table, HNSW index) |
| RAG server | OGX server `law-ogx`, configured as in the guide of Red Hat (environment variables, metadata in PostgreSQL) |
| LLM | Gemma, vLLM on a GPU server outside the cluster |
| Ingestion | pipeline `law-ingest` (data science pipelines) |
| Demo | `scripts/law-rag-demo.sh` (curl), notebook `law-rag-api.ipynb` (Python) |

## The corpus

| Code | Articles in force | Chunks |
| --- | --- | --- |
| Code général des collectivités territoriales | 6 568 | 10 047 |
| Code de procédure pénale | 4 506 | 6 678 |
| Code de la défense | 3 414 | 4 628 |
| Code civil | 2 885 | 3 170 |
| Code de la sécurité intérieure | 2 865 | 4 774 |
| Code de l'entrée et du séjour des étrangers et du droit d'asile | 2 458 | 3 936 |
| Code pénal | 1 284 | 1 737 |
| Code de justice administrative | 1 279 | 1 602 |
| Code électoral | 1 204 | 1 741 |
| Code de la route | 1 142 | 2 012 |
| Code des relations entre le public et l'administration | 471 | 632 |
| **Total** | **28 076** | **40 957** |

The articles come from the datasets of Louis Brulé-Naudet on Hugging Face, one per code, built from the LEGI
database that the DILA publishes under the Licence Ouverte. Each row is an article with its metadata: reference
(`Code de la sécurité intérieure, art. L112-2`), number, state (`VIGUEUR`), dates, section and full path of headings,
and the Légifrance id (`LEGIARTI...`). The pipeline keeps the articles in force.

The Code général de la fonction publique was left out: its dataset is in an instruction format (question, answer),
without the state of the article, its Légifrance id or its section, so nothing to filter on or to cite. For a real
service, the source would be the LEGI database itself, refreshed with its daily updates.

## Design choices

**One document per article.** The article is the unit a lawyer cites. Most articles fit in one chunk (300 tokens),
so a search result is an article, its attributes say which one, and the answer can cite it. Long articles are cut
into several chunks that keep the attributes of their article.

**Attributes on every article.** `code`, `num`, `ref`, `legiarti`, `source` (the Légifrance link), `since` (date of
entry into force), `section`, `path`. They come back with each search result and they are filters: a question can
be restricted to one code, or to the articles in force since a date.

**A short text to embed.** The document is the reference, the title of the section and the text. The full path of
headings (part, book, title, chapter) is the same for dozens of neighbouring articles and long enough to make their
vectors alike; it stays in the attributes.

**An embedding model chosen with an evaluation set.** Ten questions on the Code des relations entre le public et
l'administration, each with the article expected; the rank of that article among the 10 results:

| Embedding model | Text embedded | First | In the first 5 | MRR@10 |
| --- | --- | --- | --- | --- |
| `intfloat/multilingual-e5-small` (384 dimensions) | full path | 5/10 | 7/10 | 0.60 |
| `intfloat/multilingual-e5-small` | short | 5/10 | 9/10 | 0.65 |
| `ibm-granite/granite-embedding-278m-multilingual` (768) | full path | 5/10 | 8/10 | 0.59 |
| `ibm-granite/granite-embedding-278m-multilingual` | short | 3/10 | 8/10 | 0.50 |
| `BAAI/bge-m3` (1024) | short | **8/10** | **9/10** | **0.85** |

Ten questions are few, but the gap is clear. E5 also expects a prefix (`query: `) on questions, which the tool
`file_search` does not add (the LLM writes the search query); bge-m3 needs none. The price: a model 5 times larger,
so a slower ingestion on CPU. The same evaluation, with more questions and on the whole corpus, should come before a
real service.

**One OGX server for this application.** `law-ogx` has its own embedding model, its own vector store and its own
metadata store (database `law_ogx`); the RAG demo of the lab has another one (`rag-ogx`). Configured with
environment variables, an OGX server takes one remote embedding model, and separate servers are also where access
rules differ (the guide of Red Hat covers authentication, attribute-based access control and multi-tenancy).

## Ingestion at scale

```bash
scripts/rag-ingest.sh spoke03 law-ingest                                   # the 11 codes
scripts/rag-ingest.sh spoke03 law-ingest 'codes=["code-electoral"]'        # one code again
```

The pipeline [`pipelines/law_ingest.py`](../workloads/rag-demo/pipelines/law_ingest.py) has two steps:

1. `fetch-codes` downloads the Parquet file of each code, copies it to the bucket of the project
   (`sources/legal/<code>/`, for provenance) and keeps the articles in force.
2. `index-articles` sends one file per article to the OGX server (`POST /v1/files`), attaches it to the vector store
   with its attributes (`POST /v1/vector_stores/{id}/files`), 16 requests in parallel. The articles of the codes
   ingested again are replaced first; the other codes stay.

Reference run (the 11 codes):

```text
code-securite-interieure: 2865 articles kept, Parquet copied to s3://rag-demo/sources/legal/code-securite-interieure/
code-entree-sejour-etrangers-droit-asile: 2458 articles kept, ...
code-collectivites-territoriales: 6576 articles kept, ...
...
28084 articles
...
20000/28084 articles, 7.1 per second, 0 failed
28084/28084 articles, 7.2 per second, 6 failed
failed: Code de la défense, art. R2335-1: 500 Server Error: Internal Server Error for url: .../v1/files
```

65 minutes for 28 084 articles, the embedding model (bge-m3 on 8 CPU cores) being the limit. The 6 failures came
from a short outage of the object storage (the OGX server could not reach `s3.openshift-storage.svc` for a few
seconds); 8 articles of the Code général des collectivités territoriales share their number with another one. In
pgvector: 28 076 articles, 40 957 chunks, a table of 1.2 GB (334 MB of indexes).

**What the API does not do at this scale, and the fix.** Listing the files of a vector store of 28 000 files
(`GET /v1/vector_stores/{id}/files`) took 255 seconds for one page of 100 files with OGX 1.4: replacing a code by
listing its files first was not possible. The pipeline keeps its own record instead, a manifest in the bucket
(`indexes/codes-juridiques/manifest.jsonl`: Légifrance id, OGX file id, code, number). The vector store is derived
from the sources; the manifest says what it holds. With it, the pipeline has two modes:

| Mode | Does | Used for |
| --- | --- | --- |
| `replace` (default) | removes the articles of the codes given (file ids from the manifest), indexes them again | a new version of a code |
| `add-missing` | indexes only the articles not in the manifest | adding texts, finishing an interrupted run |

```bash
scripts/rag-ingest.sh spoke03 law-ingest 'codes=["code-defense","code-justice-administrative"]' mode=add-missing
```

```text
manifest s3://rag-demo/indexes/codes-juridiques/manifest.jsonl: 28069 articles
7 articles of Code de justice administrative, Code de la défense not indexed yet
7/7 articles, 2.8 per second, 0 failed
manifest written: 28076 articles, 0.0 min
```

The counter of the vector store (`file_counts`) said 27 912 for 28 076 files actually indexed: on a store of this
size it is not exact. The manifest and the database are the reference.

## The API, step by step

[`scripts/law-rag-demo.sh`](../scripts/law-rag-demo.sh) runs these calls with curl (option `--pause` for a live demo);
the notebook `rag-demo/law-rag-api.ipynb` of the workbench runs them in Python. The server is reached through a
port-forward (`$OGX` is `http://localhost:18321/v1`): it is not exposed outside the cluster.

### Step 1. Models of the server: an LLM and an embedding model, both served by vLLM

```bash
curl -s $OGX/v1/models
```

```text
  vllm-embedding/embeddings-bge-m3  (embedding)
  vllm-inference/gemma-4-31b  (llm)
  vllm-inference/corpes-local  (llm)
```

### Step 2. The vector store: one file per article in force, filled by the pipeline law-ingest

```bash
curl -s $OGX/v1/vector_stores
```

```text
  codes-juridiques  vs_7ed672a0-25c0-427e-80af-c39a2aa5478e
  file counter of the store: 27918 (approximate on large stores)
  embedding model: vllm-embedding/embeddings-bge-m3
```

### Step 3. Add a document by hand: upload a file, attach it to a vector store with attributes

```bash
curl -s -F purpose=assistants -F file=@note.md;type=text/markdown $OGX/v1/files
curl -s -H Content-Type: application/json -d {"name": "demo-notes", "embedding_model": "vllm-embedding/embeddings-bge-m3"} $OGX/v1/vector_stores
curl -s -H Content-Type: application/json -d '{"file_id": "file-49c573e0ec0c4955951283d39c99e912", "attributes": {"kind": "note de service", "service": "accueil"},
```

```text
  file file-49c573e0ec0c4955951283d39c99e912
       "chunking_strategy": {"type": "static", "static": {"max_chunk_size_tokens": 300, "chunk_overlap_tokens": 50}}}' $OGX/v1/vector_stores/vs_cae54767-bd99-4e87-be00-24ea96bca8d1/files
  status: completed, 0 bytes, attributes: {"kind":"note de service","service":"accueil"}
```

### Step 4. Search the store: the nearest articles to a question, without any LLM

```bash
curl -s -H Content-Type: application/json -d '{
```

```text
  "query": "À quel âge la majorité est-elle fixée ?",
  "max_num_results": 8
}' $OGX/v1/vector_stores/vs_7ed672a0-25c0-427e-80af-c39a2aa5478e/search
  3.48  Code civil, art. 414
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000006427400
  2.98  Code général des collectivités territoriales, art. L7223-1
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000024408340
  2.51  Code général des collectivités territoriales, art. R5211-31
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000023509265
  2.44  Code de la sécurité intérieure, art. L411-6
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000043540939
  2.43  Code général des collectivités territoriales, art. L3122-1
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000027477778
```

### Step 5. Filtered search: the attributes of the articles restrict the search to one code

```bash
curl -s -H Content-Type: application/json -d '{
```

```text
  "query": "Quelle est la durée maximale de la rétention administrative ?",
  "max_num_results": 8,
  "filters": {
    "type": "eq",
    "key": "code",
    "value": "Code de l'entrée et du séjour des étrangers et du droit d'asile"
  }
}' $OGX/v1/vector_stores/vs_7ed672a0-25c0-427e-80af-c39a2aa5478e/search
  3.1  Code de l'entrée et du séjour des étrangers et du droit d'asile, art. L741-7
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000049050430
  3.07  Code de l'entrée et du séjour des étrangers et du droit d'asile, art. L742-6
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000048446911
  2.82  Code de l'entrée et du séjour des étrangers et du droit d'asile, art. L921-4
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000049050183
  2.8  Code de l'entrée et du séjour des étrangers et du droit d'asile, art. L742-7
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000048446908
  2.79  Code de l'entrée et du séjour des étrangers et du droit d'asile, art. R761-5
        https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000049988620
```

### Step 6. Ask: the Responses API with the tool file_search, one call for the whole RAG

```bash
curl -s -H Content-Type: application/json -d '{model, input, instructions, tools: [{type: file_search, vector_store_ids: [...]}]}' $OGX/v1/responses
```

```text
  search by the model: durée garde à vue prolongation
  retrieved: Code de la sécurité intérieure, art. R256-3  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000048804376
  retrieved: Code de procédure pénale, art. 63  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000038311888
  retrieved: Code de procédure pénale, art. 706-88  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000047860863
  retrieved: Code de procédure pénale, art. 706-88-1  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000023865495

La durée et les modalités de prolongation de la garde à vue varient selon la nature de l'infraction :

*   **Régime général :** La durée ne peut excéder **vingt-quatre heures** [Code de procédure pénale, art. 63]. Elle peut être prolongée pour un nouveau délai de **vingt-quatre heures au plus** sur autorisation écrite et motivée du **procureur de la République** [Code de procédure pénale, art. 63].
*   **Criminalité et délinquance organisées :** La garde à vue peut faire l'objet de **deux prolongations supplémentaires de vingt-quatre heures chacune** [Code de procédure pénale, art. 706-88]. Ces prolongations sont autorisées par décision écrite et motivée, soit par le **juge des libertés et de la détention** (à la requête du procureur de la République), soit par le **juge d'instruction** [Code de procédure pénale, art. 706-88].
*   **Cas particuliers (terrorisme/coopération internationale) :** Le **juge des libertés** peut décider d'une prolongation supplémentaire de **vingt-quatre heures, renouvelable une fois** [Code de procédure pénale, art. 706-88-1].

  articles cited: Code de procédure pénale, art. 63 ; Code de procédure pénale, art. 706-88 ; Code de procédure pénale, art. 706-88-1
  tokens: 5535 in, 416 out
```

### Step 7. Follow-up question: previous_response_id carries the conversation, the store keeps it

```bash
curl -s -H Content-Type: application/json -d '{..., previous_response_id: "resp_723b84df-3fc2-40b1-81b7-1c150237be9c"}' $OGX/v1/responses
```

```text

Oui, la personne gardée à vue peut demander l'assistance d'un avocat.

Toutefois, pour les infractions entrant dans le champ d'application de l'article 706-73 (criminalité et délinquance organisées), l'intervention de l'avocat peut être différée pour des raisons impérieuses (recueil ou conservation des preuves, prévention d'une atteinte grave à la vie, à la liberté ou à l'intégrité physique) pendant une durée maximale de **quarante-huit heures**, ou jusqu'à **soixante-douze heures** pour certaines infractions spécifiques [?].

  articles cited: 
  tokens: 5785 in, 170 out
```

### Step 8. Ask within one code: the same filter, on the tool file_search

```bash
curl -s -H Content-Type: application/json -d '{..., tools: [{type: file_search, filters: {key: code, value: Code électoral}}]}' $OGX/v1/responses
```

```text
  search by the model: âge minimum électeur
  retrieved: Code électoral, art. L11  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000032964774
  retrieved: Code électoral, art. L2  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000006353016
  retrieved: Code électoral, art. L42  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000006353080
  retrieved: Code électoral, art. L558-10  https://www.legifrance.gouv.fr/codes/article_lc/LEGIARTI000024406215

L'âge minimum pour être électeur est de dix-huit ans accomplis (Code électoral, art. L2).

  articles cited: art. L2
  tokens: 4229 in, 50 out
```

### Step 9. Clean up the demo store of step 3

```bash
curl -s -X DELETE $OGX/v1/vector_stores/vs_cae54767-bd99-4e87-be00-24ea96bca8d1
```

```text
  deleted: true
```

What the steps show:

- Steps 1 to 5 use no LLM: the retrieval half of RAG is a search API on its own, fast (median 71 ms per search on the
  40 957 chunks) and usable by any application, at night too.
- Step 6 is the whole RAG in one call: the model wrote its own search (`durée garde à vue prolongation`), OGX searched
  the store and gave the articles to the model, which answered from them; the markers it wrote are replaced by the
  reference of the article they point to.
- Step 7 continues the conversation with `previous_response_id`: the client sends only the new question. The model
  answered from the articles of the first search, without searching again.
- Step 8 restricts the tool to one code: the right article, and only that code in the context.

## What it takes, what it does not do

| | Measured |
| --- | --- |
| Corpus | 28 076 articles, 40 957 chunks, 1.2 GB in pgvector (vectors of 1024 dimensions, HNSW index) |
| Ingestion | 65 min for the 11 codes (7.2 articles per second), 16 requests in parallel; one code again: minutes |
| Search (`/v1/vector_stores/{id}/search`) | median 71 ms, max 110 ms |
| Answer (`/v1/responses` with `file_search`) | about 15 s; 4 200 to 5 800 tokens sent to the LLM (instructions, tool, 6 articles) |
| Embedding model | bge-m3 on vLLM CPU: requests 2 CPU and 4 GiB, limit 8 CPU and 8 GiB |
| OGX server `law-ogx` | requests 250m CPU and 1 GiB |

Retrieval on the whole corpus, with the evaluation set extended to 20 questions on 9 codes
([`scripts/law-rag-eval.py`](../scripts/law-rag-eval.py)):

| Search | First | In the first 5 | MRR@10 |
| --- | --- | --- | --- |
| all the codes | 11/20 | 16/20 | 0.65 |
| filtered by the code of the question (`--filter`) | 13/20 | 18/20 | 0.75 |

On 60 times more articles than the first evaluation, the typical miss is a similar article of another code (a
"délai de recours" of the Code de la sécurité intérieure for the one of the Code de justice administrative): the
filter by code removes most of them. An application that knows the domain of the question (a service, a form)
should pass it as a filter.

Limits of this demo, to keep in mind for a real service:

- **Support.** OGX is a Technology Preview in OpenShift AI 3.5 and an Early Access in 3.6 (the cluster runs 3.6.0-ea.2,
  [openshift-ai-3.6-early-access.md](openshift-ai-3.6-early-access.md)); the Responses API is listed as generally
  available, the vector store files API as a Developer Preview.
- **Not legal advice.** The assistant answers from the articles it retrieves and cites them; a wrong retrieval gives a
  wrong answer. The citations make it checkable, and the instructions tell the model to say when the texts do not
  answer.
- **Only the articles in force today.** No history of versions, no case law, no circulars: those are other sources,
  other vector stores (the tool `file_search` takes several), with their own attributes.
- **Keyword search** in pgvector uses the English stemmer of PostgreSQL: for French texts, vector search (the default)
  is the one to use.
- **Citations** come as markers in the text; OGX 1.4 also returns `file_citation` annotations. The script removes the
  markers and lists the articles retrieved by the tool.
- **The LLM** of the lab is shared: at most a few requests at a time, none at night. A service needs its own, sized
  for its users; the RAG part does not change.

## Growing the base

- **New texts**: run the pipeline for one more code; it adds or replaces only that code.
- **Updates of the law**: the same run, scheduled (a recurring run of the pipeline server), refreshes the articles of a
  code; a vector store keeps no history, the source does.
- **Other sources** (case law, internal notes, circulars): one vector store each, or the same with an attribute
  `kind`; step 3 of the script adds one document by hand, with its attributes.
- **Another embedding model** means a new vector store built from the sources: the Parquet files stay in the bucket.
