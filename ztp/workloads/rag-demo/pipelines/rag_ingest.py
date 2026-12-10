"""Ingestion pipeline of the RAG demo (README part 10), for the pipeline server of OpenShift AI (Kubeflow
Pipelines v2).

    fetch_documents -> chunk_documents -> embed_and_store

1. fetch_documents: the README and the Markdown guides of public GitHub repositories (the documentation of this
   lab), copied into the bucket of the project (docs/), and passed on as a dataset.
2. chunk_documents: split by Markdown headings, then into pieces of about 1200 characters that overlap, each
   one keeping the path of its headings as a title.
3. embed_and_store: one vector per chunk from the embedding model served in the project (OpenAI API
   /v1/embeddings, prefix "passage: " for E5), written into PostgreSQL + pgvector with an HNSW index.
   The Service of a RawDeployment InferenceService is headless on OpenShift AI 3.x: its name resolves to the pod,
   so the URL uses the port of the container (8080), not the port 80 the Service announces.

Compile:  python3 rag_ingest.py            -> rag_ingest.yaml (import it in the dashboard, or upload it with the
          kfp client, see scripts/rag-ingest.sh)
Needs:    pip install kfp kfp-kubernetes
"""
from kfp import compiler, dsl, kubernetes

# Built on the spoke by builds.yaml (Python 3.12 + kfp, requests, boto3, psycopg), pulled from the internal
# registry: the steps start without installing anything (install_kfp_package=False).
BASE_IMAGE = "image-registry.openshift-image-registry.svc:5000/rag-demo/rag-pipeline-base:latest"


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def fetch_documents(repos: list, branch: str, documents: dsl.Output[dsl.Dataset]) -> int:
    """README.md and docs/*.md of each source, through the GitHub API (public repositories, no token).
    A source is "owner/repo" (files at the root) or "owner/repo:folder" (folder/README.md, folder/docs/*.md)."""
    import json
    import os

    import boto3
    import requests

    s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name="us-east-1")
    bucket = os.environ["AWS_S3_BUCKET"]
    count = 0
    with open(documents.path, "w") as out:
        for source in repos:
            repo, _, folder = source.partition(":")
            base = f"{folder.strip('/')}/" if folder else ""
            paths = [f"{base}README.md"]
            listing = requests.get(f"https://api.github.com/repos/{repo}/contents/{base}docs?ref={branch}", timeout=30)
            if listing.status_code == 200:
                paths += [f["path"] for f in listing.json() if f["name"].endswith(".md")]
            for path in paths:
                url = f"https://raw.githubusercontent.com/{repo}/{branch}/{path}"
                r = requests.get(url, timeout=30)
                if r.status_code != 200:
                    print(f"skip {url}: HTTP {r.status_code}")
                    continue
                key = f"docs/{repo}/{path}"
                s3.put_object(Bucket=bucket, Key=key, Body=r.content)
                link = f"https://github.com/{repo}/blob/{branch}/{path}"
                out.write(json.dumps({"source": link, "repo": repo, "path": path, "text": r.text}) + "\n")
                count += 1
                print(f"{link}: {len(r.text)} characters -> s3://{bucket}/{key}")
    return count


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def chunk_documents(documents: dsl.Input[dsl.Dataset], chunks: dsl.Output[dsl.Dataset],
                    max_chars: int = 1200, overlap: int = 200) -> int:
    """Sections by Markdown heading (code blocks kept whole), then pieces of max_chars with an overlap."""
    import json
    import re

    def sections(text):
        path, buf, in_code = [], [], False
        for line in text.splitlines():
            if line.startswith("```"):
                in_code = not in_code
            m = None if in_code else re.match(r"^(#{1,4})\s+(.*)", line)
            if m:
                if buf:
                    yield " > ".join(path), "\n".join(buf).strip()
                level = len(m.group(1))
                path = path[: level - 1] + [m.group(2).strip()]
                buf = []
            else:
                buf.append(line)
        if buf:
            yield " > ".join(path), "\n".join(buf).strip()

    count = 0
    with open(documents.path) as src, open(chunks.path, "w") as out:
        for line in src:
            doc = json.loads(line)
            for title, body in sections(doc["text"]):
                if len(body) < 80:
                    continue
                start = 0
                while start < len(body):
                    piece = body[start:start + max_chars]
                    out.write(json.dumps({"source": doc["source"], "title": title or doc["path"],
                                          "content": piece}) + "\n")
                    count += 1
                    if start + max_chars >= len(body):
                        break
                    start += max_chars - overlap
    print(f"{count} chunks")
    return count


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def embed_and_store(chunks: dsl.Input[dsl.Dataset], embeddings_url: str, model: str, batch_size: int = 32) -> int:
    """Vectors from the served model, then a fresh table rag_chunks in pgvector (the run replaces the index)."""
    import json
    import os

    import psycopg
    import requests

    rows = [json.loads(line) for line in open(chunks.path)]
    vectors = []
    for i in range(0, len(rows), batch_size):
        batch = rows[i:i + batch_size]
        # E5 reads 512 tokens at most: vLLM refuses a longer input (HTTP 400) unless asked to truncate it
        r = requests.post(f"{embeddings_url}/v1/embeddings", timeout=300,
                          json={"model": model, "truncate_prompt_tokens": 510,
                                "input": [f"passage: {c['title']}\n{c['content']}" for c in batch]})
        if r.status_code != 200:
            raise RuntimeError(f"embeddings: HTTP {r.status_code}: {r.text[:500]}")
        vectors += [d["embedding"] for d in sorted(r.json()["data"], key=lambda d: d["index"])]
        print(f"{len(vectors)}/{len(rows)} embedded")
    dim = len(vectors[0])
    conninfo = (f"host={os.environ['DB_HOST']} dbname={os.environ['DB_NAME']} "
                f"user={os.environ['DB_USER']} password={os.environ['DB_PASSWORD']}")
    with psycopg.connect(conninfo) as conn:
        conn.execute("DROP TABLE IF EXISTS rag_chunks")
        conn.execute(f"CREATE TABLE rag_chunks (id serial PRIMARY KEY, source text, title text, content text, "
                     f"embedding vector({dim}))")
        with conn.cursor() as cur:
            cur.executemany("INSERT INTO rag_chunks (source, title, content, embedding) VALUES (%s, %s, %s, %s::vector)",
                            [(c["source"], c["title"], c["content"], str(v)) for c, v in zip(rows, vectors)])
        conn.execute("CREATE INDEX ON rag_chunks USING hnsw (embedding vector_cosine_ops)")
    print(f"{len(rows)} chunks stored in rag_chunks, vectors of {dim} dimensions")
    return len(rows)


@dsl.pipeline(name="rag-ingest", description="Documentation of the lab -> chunks -> embeddings -> pgvector")
def rag_ingest(repos: list = ["latouchek/assisted-installer-deepdive", "latouchek/assisted-installer-deepdive:ztp"],
               branch: str = "main",
               embeddings_url: str = "http://embeddings-predictor.rag-demo.svc.cluster.local:8080",
               model: str = "embeddings"):
    fetch = fetch_documents(repos=repos, branch=branch)
    kubernetes.use_secret_as_env(fetch, secret_name="s3-rag-demo", secret_key_to_env={
        "AWS_ACCESS_KEY_ID": "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY": "AWS_SECRET_ACCESS_KEY",
        "AWS_S3_ENDPOINT": "AWS_S3_ENDPOINT", "AWS_S3_BUCKET": "AWS_S3_BUCKET"})
    chunk = chunk_documents(documents=fetch.outputs["documents"])
    store = embed_and_store(chunks=chunk.outputs["chunks"], embeddings_url=embeddings_url, model=model)
    kubernetes.use_secret_as_env(store, secret_name="rag-db", secret_key_to_env={
        "database": "DB_NAME", "user": "DB_USER", "password": "DB_PASSWORD"})
    store.set_env_variable("DB_HOST", "rag-db.rag-demo.svc")
    for task in (fetch, chunk, store):
        task.set_caching_options(False)


if __name__ == "__main__":
    compiler.Compiler().compile(rag_ingest, package_path=__file__.replace(".py", ".yaml"))
