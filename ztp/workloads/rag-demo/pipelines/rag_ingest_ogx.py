"""Ingestion pipeline of the RAG of OpenShift AI (README part 11): the same documents as rag_ingest.py, but OGX
(Llama Stack) does the chunking, the embeddings and the storage.

    fetch_documents -> index_in_ogx

1. fetch_documents: the same step as in rag_ingest.py (GitHub -> bucket docs/ -> dataset).
2. index_in_ogx: through the OpenAI API of the OGX server of the project, each document becomes a file (POST
   /v1/files, kept in the bucket by the server) added to a vector store (POST /v1/vector_stores/{id}/files). The
   server cuts it into chunks, gets their vectors from the embedding model it is configured with (the E5 served by
   KServe) and writes them into pgvector. The files of the previous run are removed first (attribute
   origin=pipeline); the documents added in the tab Documents of the chat app stay.

Chunks of 200 tokens (counted by OGX with the tokenizer of OpenAI): E5 reads 512 tokens of its own tokenizer at most,
and Markdown or French text takes more of them.

Compile:  python3 rag_ingest_ogx.py        -> rag_ingest_ogx.yaml
Run:      scripts/rag-ingest.sh spoke03 rag-ingest-ogx
          scripts/rag-ingest.sh spoke03 rag-ingest-ogx \
            ogx_url=http://lsd-genai-playground-service.rag-demo.svc.cluster.local:8321 \
            embedding_model=vllm-inference-2/embeddings                                   (the playground)

The embedding model of a new vector store must be given: the configuration of the distribution rh has no default
one. A vector store keeps the model it was created with.
"""
from kfp import compiler, dsl, kubernetes

from rag_ingest import BASE_IMAGE, fetch_documents


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def index_in_ogx(documents: dsl.Input[dsl.Dataset], ogx_url: str, vector_store: str,
                 embedding_model: str = "vllm-embedding/embeddings",
                 chunk_tokens: int = 200, overlap_tokens: int = 40) -> int:
    """Files and a vector store on the OGX server: OGX chunks, embeds and stores."""
    import json

    import requests

    api = ogx_url.rstrip("/") + "/v1"

    def call(method, path, **kw):
        r = requests.request(method, api + path, timeout=900, **kw)
        if r.status_code >= 300:
            raise RuntimeError(f"{method} {path}: HTTP {r.status_code}: {r.text[:500]}")
        return r.json() if r.content else {}

    stores = [s for s in call("GET", "/vector_stores", params={"limit": 100})["data"] if s["name"] == vector_store]
    if stores:
        store = stores[0]
        files, after = [], None
        while True:
            page = call("GET", f"/vector_stores/{store['id']}/files",
                        params={"limit": 100, **({"after": after} if after else {})})
            files += page["data"]
            if not page.get("has_more") or not page["data"]:
                break
            after = page["data"][-1]["id"]
        removed = 0
        for f in files:
            a = f.get("attributes") or {}
            if a.get("origin") == "pipeline" or ("repo" in a and "document" not in a):
                call("DELETE", f"/vector_stores/{store['id']}/files/{f['id']}")
                requests.delete(f"{api}/files/{f['id']}", timeout=60)
                removed += 1
        print(f"vector store {vector_store} ({store['id']}): {removed} files of the previous run removed")
    else:
        body = {"name": vector_store, "metadata": {"source": "pipeline rag-ingest-ogx"}}
        if embedding_model:
            body["embedding_model"] = embedding_model
        store = call("POST", "/vector_stores", json=body)
        print(f"vector store {vector_store} ({store['id']}) created")
    print(f"embedding model: {store['metadata'].get('embedding_model')}")

    failed, count = [], 0
    for line in open(documents.path):
        doc = json.loads(line)
        name = f"{doc['repo'].split('/')[-1]}/{doc['path']}"
        f = call("POST", "/files", data={"purpose": "assistants"},
                 files={"file": (name, doc["text"].encode(), "text/markdown")})
        vsf = call("POST", f"/vector_stores/{store['id']}/files", json={
            "file_id": f["id"],
            "attributes": {"source": doc["source"], "repo": doc["repo"], "path": doc["path"], "origin": "pipeline"},
            "chunking_strategy": {"type": "static", "static": {"max_chunk_size_tokens": chunk_tokens,
                                                               "chunk_overlap_tokens": overlap_tokens}}})
        if vsf.get("status") == "failed":
            failed.append(f"{name}: {(vsf.get('last_error') or {}).get('message', '')[:200]}")
        else:
            count += 1
        print(f"{name}: {len(doc['text'])} characters, {vsf.get('status')}")
    counts = call("GET", f"/vector_stores/{store['id']}")["file_counts"]
    print(f"vector store {vector_store}: {counts}")
    if failed:
        raise RuntimeError("files not indexed:\n" + "\n".join(failed))
    return count


@dsl.pipeline(name="rag-ingest-ogx",
              description="Documentation of the lab -> files and vector store of the OGX server (Llama Stack)")
def rag_ingest_ogx(repos: list = ["latouchek/assisted-installer-deepdive", "latouchek/assisted-installer-deepdive:ztp"],
                   branch: str = "main",
                   ogx_url: str = "http://rag-ogx-service.rag-demo.svc.cluster.local:8321",
                   vector_store: str = "lab-guides",
                   embedding_model: str = "vllm-embedding/embeddings"):
    fetch = fetch_documents(repos=repos, branch=branch)
    kubernetes.use_secret_as_env(fetch, secret_name="s3-rag-demo", secret_key_to_env={
        "AWS_ACCESS_KEY_ID": "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY": "AWS_SECRET_ACCESS_KEY",
        "AWS_S3_ENDPOINT": "AWS_S3_ENDPOINT", "AWS_S3_BUCKET": "AWS_S3_BUCKET"})
    index = index_in_ogx(documents=fetch.outputs["documents"], ogx_url=ogx_url, vector_store=vector_store,
                         embedding_model=embedding_model)
    for task in (fetch, index):
        task.set_caching_options(False)


if __name__ == "__main__":
    compiler.Compiler().compile(rag_ingest_ogx, package_path=__file__.replace(".py", ".yaml"))
