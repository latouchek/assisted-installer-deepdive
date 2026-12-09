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
| Corpus | 11 French codes, __ARTICLES__ articles in force (LEGI database of Légifrance, Licence Ouverte, through the datasets of Louis Brulé-Naudet on Hugging Face) |
| Unit | one document per article, with its reference, its Légifrance id and link, its section, its date of entry into force |
| Embedding model | `BAAI/bge-m3` on KServe, vLLM CPU runtime, 1024 dimensions |
| Vector database | PostgreSQL + pgvector (one table, HNSW index) |
| RAG server | OGX server `law-ogx`, configured as in the guide of Red Hat (environment variables, metadata in PostgreSQL) |
| LLM | Gemma, vLLM on a GPU server outside the cluster |
| Ingestion | pipeline `law-ingest` (data science pipelines) |
| Demo | `scripts/law-rag-demo.sh` (curl), notebook `law-rag-api.ipynb` (Python) |

## The corpus

| Code | Articles in force |
| --- | --- |
__CODES_TABLE__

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

__INGESTION_RESULT__

## The API, step by step

[`scripts/law-rag-demo.sh`](../scripts/law-rag-demo.sh) runs these calls with curl (option `--pause` for a live demo);
the notebook `rag-demo/law-rag-api.ipynb` of the workbench runs them in Python. The server is reached through a
port-forward (`$OGX` is `http://localhost:18321/v1`): it is not exposed outside the cluster.

__API_STEPS__

## What it takes, what it does not do

__NUMBERS__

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
