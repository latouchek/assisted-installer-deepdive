"""Ingestion pipeline of the legal knowledge base (docs/law-rag-api.md): French codes, one document per article,
into a vector store of the OGX server of the project.

    fetch_codes -> index_articles

1. fetch_codes: the codes as published on Hugging Face by Louis Brulé-Naudet (one Parquet file per code, built
   from the LEGI database of Légifrance, Licence Ouverte). A copy of each file goes to the bucket of the project
   (sources/legal/), for provenance. Only the articles in force (etat = VIGUEUR) are kept.
2. index_articles: one file per article (POST /v1/files) added to the vector store of the server law-ogx (embedding
   model bge-m3) with its attributes
   (POST /v1/vector_stores/{id}/files): code, article number, reference, Légifrance id and link, date of entry into
   force, section. OGX chunks, embeds and stores. The articles of the codes ingested again are replaced first; the
   other codes of the store stay. Parallel requests: the embedding model is the limit.

Why one document per article: the article is the unit a lawyer cites. Most articles fit in one chunk, so a search
result is an article, its attributes say which one, and the answer can cite it and link to Légifrance.
Why a short document (reference, section title, text): the full path of headings (part > book > title > chapter) is
the same for dozens of neighbouring articles and long enough to weigh on their vectors, which then look alike. It
goes to the attributes instead (path). On the evaluation set, the short layout was as good or better.

Compile:  python3 law_ingest.py            -> law_ingest.yaml
Run:      scripts/rag-ingest.sh spoke03 law-ingest
          scripts/rag-ingest.sh spoke03 law-ingest 'codes=["code-electoral"]'
"""
from kfp import compiler, dsl, kubernetes

from rag_ingest import BASE_IMAGE

# Not code-general-fonction-publique: that dataset is in an instruction format (input, output), without the state of
# the article, its Légifrance id or its section; nothing to filter on or to cite.
CODES = [
    "code-securite-interieure", "code-entree-sejour-etrangers-droit-asile", "code-relations-public-administration",
    "code-collectivites-territoriales", "code-electoral", "code-penal", "code-procedure-penale", "code-route",
    "code-civil", "code-defense", "code-justice-administrative",
]


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def fetch_codes(codes: list, articles: dsl.Output[dsl.Dataset], in_force_only: bool = True) -> int:
    """Parquet files of the codes -> one JSON line per article, with the fields the index needs."""
    import datetime
    import html
    import io
    import json
    import os

    import boto3
    import pyarrow.parquet as pq
    import requests

    s3 = boto3.client("s3", endpoint_url=os.environ["AWS_S3_ENDPOINT"], region_name="us-east-1")
    bucket = os.environ["AWS_S3_BUCKET"]
    total = 0
    with open(articles.path, "w") as out:
        for code in codes:
            meta = requests.get(f"https://huggingface.co/api/datasets/louisbrulenaudet/{code}", timeout=60).json()
            files = [s["rfilename"] for s in meta.get("siblings", []) if s["rfilename"].endswith(".parquet")]
            kept = 0
            for name in files:
                url = f"https://huggingface.co/datasets/louisbrulenaudet/{code}/resolve/main/{name}"
                data = requests.get(url, timeout=300).content
                s3.put_object(Bucket=bucket, Key=f"sources/legal/{code}/{os.path.basename(name)}", Body=data)
                for row in pq.read_table(io.BytesIO(data)).to_pylist():
                    text = (row.get("texte") or "").strip()
                    if not text or row.get("nature") not in (None, "Article"):
                        continue
                    if in_force_only and row.get("etat") != "VIGUEUR":
                        continue
                    try:
                        since = datetime.datetime.fromtimestamp(int(row["dateDebut"]) / 1000, datetime.UTC).date()
                    except (TypeError, ValueError, KeyError):
                        since = None
                    out.write(json.dumps({
                        "code": row.get("title_main") or code, "slug": code, "num": row.get("num") or "",
                        "ref": row.get("ref") or "", "legiarti": row.get("id") or "",
                        "path": html.unescape(row.get("fullSectionsTitre") or ""),
                        "section": html.unescape(row.get("sectionParentTitre") or ""),
                        "since": since.isoformat() if since else "", "text": text}, ensure_ascii=False) + "\n")
                    kept += 1
            print(f"{code}: {kept} articles kept, Parquet copied to s3://{bucket}/sources/legal/{code}/")
            total += kept
    print(f"{total} articles")
    return total


@dsl.component(base_image=BASE_IMAGE, install_kfp_package=False)
def index_articles(articles: dsl.Input[dsl.Dataset], ogx_url: str, vector_store: str, embedding_model: str,
                   workers: int = 16, chunk_tokens: int = 300, overlap_tokens: int = 50) -> int:
    """One file per article in the vector store; the articles of these codes ingested before are replaced."""
    import concurrent.futures as cf
    import json
    import time

    import requests

    api = ogx_url.rstrip("/") + "/v1"
    rows = [json.loads(line) for line in open(articles.path)]
    codes = sorted({r["code"] for r in rows})

    stores = [s for s in requests.get(f"{api}/vector_stores", params={"limit": 100}, timeout=60).json()["data"]
              if s["name"] == vector_store]
    if stores:
        store = stores[0]["id"]
    else:
        store = requests.post(f"{api}/vector_stores", timeout=60, json={
            "name": vector_store, "embedding_model": embedding_model,
            "metadata": {"content": "French codes, one document per article in force"}}).json()["id"]
        print(f"vector store {vector_store} created: {store}")

    # Replace the articles of the codes ingested again
    old, after = [], None
    while True:
        page = requests.get(f"{api}/vector_stores/{store}/files", timeout=120,
                            params={"limit": 100, **({"after": after} if after else {})}).json()
        old += [f["id"] for f in page["data"] if (f.get("attributes") or {}).get("code") in codes]
        if not page.get("has_more") or not page["data"]:
            break
        after = page["data"][-1]["id"]

    def remove(file_id):
        requests.delete(f"{api}/vector_stores/{store}/files/{file_id}", timeout=120)
        requests.delete(f"{api}/files/{file_id}", timeout=120)

    with cf.ThreadPoolExecutor(workers) as ex:
        list(ex.map(remove, old))
    print(f"{len(old)} articles of {', '.join(codes)} removed before indexing")

    def one(r):
        doc = f"{r['ref']}\n{r['section']}\n\n{r['text']}"
        attributes = {
            "code": r["code"][:500], "num": r["num"], "ref": r["ref"][:500], "legiarti": r["legiarti"],
            "source": f"https://www.legifrance.gouv.fr/codes/article_lc/{r['legiarti']}",
            "since": r["since"], "section": r["section"][:500], "path": r["path"][:500], "origin": "pipeline-law",
        }
        for attempt in range(3):
            try:
                f = requests.post(f"{api}/files", data={"purpose": "assistants"}, timeout=120,
                                  files={"file": (f"{r['slug']}_{r['num']}.md", doc.encode(), "text/markdown")})
                f.raise_for_status()
                v = requests.post(f"{api}/vector_stores/{store}/files", timeout=600, json={
                    "file_id": f.json()["id"], "attributes": attributes,
                    "chunking_strategy": {"type": "static", "static": {"max_chunk_size_tokens": chunk_tokens,
                                                                       "chunk_overlap_tokens": overlap_tokens}}})
                if v.ok and v.json().get("status") == "completed":
                    return None
                error = (v.json().get("last_error") or {}).get("message", v.text)[:200]
            except requests.RequestException as e:
                error = str(e)[:200]
            time.sleep(2 * (attempt + 1))
        return f"{r['ref']}: {error}"

    start, failed, done = time.time(), [], 0
    with cf.ThreadPoolExecutor(workers) as ex:
        for err in ex.map(one, rows):
            done += 1
            if err:
                failed.append(err)
            if done % 2000 == 0 or done == len(rows):
                rate = done / (time.time() - start)
                print(f"{done}/{len(rows)} articles, {rate:.1f} per second, {len(failed)} failed")
    counts = requests.get(f"{api}/vector_stores/{store}", timeout=60).json()["file_counts"]
    print(f"vector store {vector_store} ({store}): {counts}, {(time.time() - start) / 60:.1f} min")
    for err in failed[:20]:
        print("failed:", err)
    if len(failed) > len(rows) // 200:  # more than 0.5 %
        raise RuntimeError(f"{len(failed)} articles not indexed")
    return done - len(failed)


@dsl.pipeline(name="law-ingest",
              description="French codes (Légifrance via Hugging Face) -> one document per article -> OGX vector store")
def law_ingest(codes: list = CODES,
               vector_store: str = "codes-juridiques",
               ogx_url: str = "http://law-ogx-service.rag-demo.svc.cluster.local:8321",
               embedding_model: str = "vllm-embedding/embeddings-bge-m3",
               workers: int = 16):
    fetch = fetch_codes(codes=codes)
    kubernetes.use_secret_as_env(fetch, secret_name="s3-rag-demo", secret_key_to_env={
        "AWS_ACCESS_KEY_ID": "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY": "AWS_SECRET_ACCESS_KEY",
        "AWS_S3_ENDPOINT": "AWS_S3_ENDPOINT", "AWS_S3_BUCKET": "AWS_S3_BUCKET"})
    index = index_articles(articles=fetch.outputs["articles"], ogx_url=ogx_url, vector_store=vector_store,
                           embedding_model=embedding_model, workers=workers)
    for task in (fetch, index):
        task.set_caching_options(False)


if __name__ == "__main__":
    compiler.Compiler().compile(law_ingest, package_path=__file__.replace(".py", ".yaml"))
