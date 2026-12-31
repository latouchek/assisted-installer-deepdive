"""RAG chat on the documentation of the lab (README part 11), with two engines to compare:

OpenShift AI (OGX)  the RAG of OpenShift AI: one call to the Responses API of the OGX server of the project, with the
                    tool file_search on the vector store lab-guides (filled by the pipeline rag-ingest-ogx). OGX
                    searches, builds the prompt, calls the LLM and returns the passages it used.
Hand-made           the same steps written here: question -> embedding (multilingual-e5-small, served in the
                    project) -> 5 nearest chunks in pgvector (table rag_chunks, pipeline rag-ingest) -> prompt with
                    those chunks -> answer from the LLM (external vLLM, OpenAI API) with its sources.

Tab "Documents": add your own files to the knowledge base of the OGX engine (vector store lab-guides): Markdown,
text, PDF, HTML, JSON, YAML. A Swagger / OpenAPI file becomes one short document per operation and per schema
(openapi_docs.py): chunked as is, a spec gives pieces that have lost the operation they belong to.

The LLM is a server shared with a research platform: at most 2 requests at a time from this app, and none between
23:00 and 06:30, Paris time. During those hours the app answers with the passages it found, without the LLM.
"""
import datetime
import json
import os
import re
import threading
import zoneinfo

import mimetypes

import gradio as gr
import psycopg
import requests
from openai import OpenAI

from openapi_docs import load_openapi, openapi_documents

EMBEDDINGS_URL = os.environ["EMBEDDINGS_URL"]
EMBEDDINGS_MODEL = os.environ.get("EMBEDDINGS_MODEL", "embeddings")
LLM = OpenAI(base_url=os.environ["OPENAI_BASE_URL"], api_key=os.environ.get("OPENAI_API_KEY", "none"))
LLM_MODEL = os.environ.get("OPENAI_MODEL", "corpes-local")
CONNINFO = (f"host={os.environ['DB_HOST']} dbname={os.environ['DB_NAME']} "
            f"user={os.environ['DB_USER']} password={os.environ['DB_PASSWORD']}")
TOP_K = int(os.environ.get("TOP_K", "5"))
# For another LLM than the shared server of the lab: hours when it is not called ("" = always available), tokens of an answer, and a text added to the
# instructions (" /no_think" for Qwen3, whose reasoning would otherwise use up the tokens of the answer)
QUIET_HOURS = os.environ.get("LLM_QUIET_HOURS", "23:00-06:30")
MAX_TOKENS = int(os.environ.get("LLM_MAX_TOKENS", "700"))
PROMPT_SUFFIX = os.environ.get("LLM_PROMPT_SUFFIX", "")
LLM_SLOTS = threading.BoundedSemaphore(int(os.environ.get("LLM_MAX_CONCURRENT", "2")))
PARIS = zoneinfo.ZoneInfo("Europe/Paris")
OGX_URL = os.environ.get("OGX_URL", "http://rag-ogx-service.rag-demo.svc.cluster.local:8321").rstrip("/")
OGX_MODEL = os.environ.get("OGX_MODEL", "vllm-inference/corpes-local")
OGX_VECTOR_STORE = os.environ.get("OGX_VECTOR_STORE", "lab-guides")
ENGINES = ["OpenShift AI (OGX)", "Hand-made"]

SYSTEM = ("You answer questions about an OpenShift lab (Assisted Installer, GitOps ZTP, OpenShift AI) using only the "
          "context passages given. Answer in the language of the question, concisely, with commands when useful. "
          "Cite the passages you use as [1], [2]... If the context does not contain the answer, say so.")


def llm_allowed():
    if not QUIET_HOURS:
        return True
    start, end = (datetime.time.fromisoformat(t) for t in QUIET_HOURS.split("-"))
    now = datetime.datetime.now(PARIS).time()
    return not (start <= now < end if start <= end else now >= start or now < end)


def retrieve(question):
    r = requests.post(f"{EMBEDDINGS_URL}/v1/embeddings", timeout=60,
                      json={"model": EMBEDDINGS_MODEL, "input": [f"query: {question}"]})
    r.raise_for_status()
    vector = str(r.json()["data"][0]["embedding"])
    with psycopg.connect(CONNINFO) as conn:
        return conn.execute(
            "SELECT source, title, content, 1 - (embedding <=> %s::vector) AS score "
            "FROM rag_chunks ORDER BY embedding <=> %s::vector LIMIT %s", (vector, vector, TOP_K)).fetchall()


def sources_md(passages):
    lines = [f"[{i}] [{title or source}]({source}) (score {score:.2f})"
             for i, (source, title, _, score) in enumerate(passages, 1)]
    return "\n\n**Sources**\n\n" + "\n\n".join(lines)


# The model decides whether to call file_search: without this instruction it often answers from memory.
OGX_INSTRUCTIONS = ("You answer questions about an OpenShift lab (Assisted Installer, GitOps ZTP, OpenShift AI), in the "
                    "language of the question. Always search the lab documentation with the file_search tool before "
                    "answering, answer only from what it returns, concisely, with commands when useful, and cite the "
                    "sources. If the documentation does not contain the answer, say so.")
_store_id = None


def ogx_store_id():
    global _store_id
    if _store_id is None:
        stores = requests.get(f"{OGX_URL}/v1/vector_stores", timeout=30).json()["data"]
        _store_id = next((s["id"] for s in stores if s["name"] == OGX_VECTOR_STORE), None)
    return _store_id


def ogx_sources(results, order):
    """OGX cites with markers <|document id|>; the results of file_search give the file behind each id."""
    files = {}
    for r in results:
        a = r.get("attributes") or {}
        files.setdefault(r["file_id"], (doc_label(a, r.get("filename")), a.get("source")))
    keys = order or list(files)
    def line(i, k):
        label, source = files.get(k, (k, None))
        return f"[{i}] [{label}]({source})" if str(source).startswith("http") else f"[{i}] {label} (uploaded)"
    lines = [line(i, k) for i, k in enumerate(keys, 1)]
    return "\n\n**Sources** (file_search of OGX)\n\n" + "\n\n".join(lines)


# ---- Knowledge base: the files of the vector store -------------------------------------------------------------
CHUNKING = {"type": "static", "static": {"max_chunk_size_tokens": 200, "chunk_overlap_tokens": 40}}
TEXT_TYPES = {".md": "text/markdown", ".txt": "text/plain", ".json": "application/json", ".html": "text/html",
              ".csv": "text/csv", ".pdf": "application/pdf", ".yaml": "text/plain", ".yml": "text/plain"}


def doc_label(a, fallback=None):
    """Name of the document a chunk comes from: an upload (document > part) or a guide of the pipeline."""
    if a.get("document"):
        return a["document"] + (f" > {a['part']}" if a.get("part") else "")
    if a.get("path"):
        return f"{a.get('repo', '').split('/')[-1]}/{a['path']}"
    return a.get("filename") or fallback or "?"


def store_files(store):
    out, after = [], None
    while True:
        params = {"limit": 100, **({"after": after} if after else {})}
        page = requests.get(f"{OGX_URL}/v1/vector_stores/{store}/files", params=params, timeout=60).json()
        out += page.get("data", [])
        if not page.get("has_more") or not page.get("data"):
            return out
        after = page["data"][-1]["id"]


def documents_table():
    store = ogx_store_id()
    if not store:
        return [["(no vector store yet: run the pipeline rag-ingest-ogx)", "", ""]], gr.update(choices=[])
    groups = {}
    for f in store_files(store):
        a = f.get("attributes") or {}
        name = a.get("document") or doc_label(a)
        origin = "uploaded" if a.get("document") else "pipeline rag-ingest-ogx"
        g = groups.setdefault(name, [origin, 0, 0])
        g[1] += 1
        g[2] += f.get("status") == "completed"
    rows = [[n, o, f"{done}/{total}" if total > 1 else ("indexed" if done else "not indexed")]
            for n, (o, total, done) in sorted(groups.items())]
    uploaded = [n for n, (o, _, _) in groups.items() if o == "uploaded"]
    return rows, gr.update(choices=sorted(uploaded), value=None)


def add_one(store, filename, content, mime, attributes):
    f = requests.post(f"{OGX_URL}/v1/files", data={"purpose": "assistants"}, timeout=120,
                      files={"file": (filename, content, mime)}).json()
    if "id" not in f:
        return f"upload refused: {json.dumps(f)[:200]}"
    r = requests.post(f"{OGX_URL}/v1/vector_stores/{store}/files", timeout=600, json={
        "file_id": f["id"], "attributes": attributes, "chunking_strategy": CHUNKING}).json()
    return None if r.get("status") == "completed" else (r.get("last_error") or {}).get("message", str(r))[:200]


def add_documents(paths):
    """Upload files into the vector store; OGX chunks them and gets their vectors from the embedding model."""
    store = ogx_store_id()
    if not store:
        yield "No vector store lab-guides: run the pipeline rag-ingest-ogx first."
        return
    log = []
    for path in paths or []:
        name = os.path.basename(path)
        ext = os.path.splitext(name)[1].lower()
        content = open(path, "rb").read()
        spec = load_openapi(content.decode("utf-8", "replace")) if ext in (".yaml", ".yml", ".json") else None
        if spec:
            parts = openapi_documents(spec)
            log.append(f"**{name}**: OpenAPI {spec.get('swagger') or spec.get('openapi')}, "
                       f"{len(parts)} documents (one per operation and per schema)")
            failed = 0
            for i, (part, text) in enumerate(parts, 1):
                safe = "".join(c if c.isalnum() or c in "-_." else "_" for c in part)[:120]
                err = add_one(store, f"{name}/{safe}.md", text.encode(), "text/markdown",
                              {"document": name, "part": part, "source": "uploaded"})
                failed += err is not None
                if i % 20 == 0 or i == len(parts):
                    yield "\n\n".join(log + [f"{i}/{len(parts)} indexed, {failed} failed"])
            log.append(f"{len(parts) - failed}/{len(parts)} indexed")
        else:
            mime = TEXT_TYPES.get(ext) or mimetypes.guess_type(name)[0] or "text/plain"
            upload_name = name + ".txt" if ext in (".yaml", ".yml") else name  # OGX does not read YAML as text
            yield "\n\n".join(log + [f"**{name}**: indexing..."])
            err = add_one(store, upload_name, content, mime, {"document": name, "source": "uploaded"})
            log.append(f"**{name}**: " + ("indexed" if err is None else f"failed: {err}"))
        yield "\n\n".join(log)
    yield "\n\n".join(log + ["Done: ask questions about it in the tab Chat, engine OpenShift AI (OGX)."])


def remove_document(name):
    store = ogx_store_id()
    if not store or not name:
        return "Choose an uploaded document."
    count = 0
    for f in store_files(store):
        if (f.get("attributes") or {}).get("document") == name:
            requests.delete(f"{OGX_URL}/v1/vector_stores/{store}/files/{f['id']}", timeout=60)
            requests.delete(f"{OGX_URL}/v1/files/{f['id']}", timeout=60)
            count += 1
    return f"**{name}** removed ({count} files)."


def answer_ogx(question):
    store = ogx_store_id()
    if not store:
        yield f"No vector store {OGX_VECTOR_STORE} on the OGX server: run the pipeline rag-ingest-ogx first."
        return
    if not llm_allowed():
        # Retrieval only, still done by OGX: the search API of the vector store
        r = requests.post(f"{OGX_URL}/v1/vector_stores/{store}/search", timeout=60,
                          json={"query": question, "max_num_results": TOP_K}).json()
        excerpts = "\n\n".join(f"**[{i}] {(x.get('attributes') or {}).get('path', x.get('filename'))}**\n\n"
                                f"{x['content'][0]['text'][:600]}" for i, x in enumerate(r.get("data", []), 1))
        yield (f"The LLM is not used during {QUIET_HOURS} (Paris time): it serves a research platform at night. "
               "Passages found by the vector store of OGX:\n\n" + excerpts)
        return
    if not LLM_SLOTS.acquire(timeout=30):
        yield "The LLM is busy (2 requests in progress from this app): try again in a moment."
        return
    order, results, text = [], [], ""

    def cite(m):
        if m.group(1) not in order:
            order.append(m.group(1))
        return f"[{order.index(m.group(1)) + 1}]"

    try:
        yield "_Searching the documentation (file_search)..._"
        with requests.post(f"{OGX_URL}/v1/responses", stream=True, timeout=300, json={
                "model": OGX_MODEL, "input": question, "instructions": OGX_INSTRUCTIONS + PROMPT_SUFFIX, "stream": True,
                "tools": [{"type": "file_search", "vector_store_ids": [store], "max_num_results": TOP_K}],
                "max_output_tokens": MAX_TOKENS, "temperature": 0.2, "store": False}) as r:
            r.raise_for_status()
            for line in r.iter_lines(decode_unicode=True):
                if not line or not line.startswith("data: "):
                    continue
                event = json.loads(line[6:])
                kind = event.get("type", "")
                if kind == "response.output_text.delta":
                    text = (text + event.get("delta", "")).lstrip()     # Qwen3 starts with empty lines
                    yield re.sub(r"<\|([^|>]+)\|>", cite, text)
                elif kind == "response.output_item.done" and event["item"].get("type") == "file_search_call":
                    results = event["item"].get("results") or []
                elif kind in ("response.failed", "error"):
                    yield f"OGX error: {json.dumps(event)[:300]}"
                    return
        yield re.sub(r"<\|([^|>]+)\|>", cite, text) + ogx_sources(results, order)
    finally:
        LLM_SLOTS.release()


def answer(question, history, engine=ENGINES[0]):
    if engine == ENGINES[0]:
        yield from answer_ogx(question)
        return
    passages = retrieve(question)
    if not passages:
        yield "No document indexed yet: run the ingestion pipeline first."
        return
    if not llm_allowed():
        excerpts = "\n\n".join(f"**[{i}] {t}**\n\n{c[:600]}" for i, (_, t, c, _) in enumerate(passages, 1))
        yield (f"The LLM is not used during {QUIET_HOURS} (Paris time): it serves a research platform at night. "
               "Here are the passages found for your question:\n\n" + excerpts + sources_md(passages))
        return
    context = "\n\n".join(f"[{i}] {t}\n{c}" for i, (_, t, c, _) in enumerate(passages, 1))
    messages = [{"role": "system", "content": SYSTEM + PROMPT_SUFFIX},
                {"role": "user", "content": f"Context:\n{context}\n\nQuestion: {question}"}]
    if not LLM_SLOTS.acquire(timeout=30):
        yield "The LLM is busy (2 requests in progress from this app): try again in a moment."
        return
    try:
        text = ""
        stream = LLM.chat.completions.create(model=LLM_MODEL, messages=messages, max_tokens=MAX_TOKENS,
                                             temperature=0.2, stream=True)
        for chunk in stream:
            if chunk.choices and chunk.choices[0].delta.content:
                text = (text + chunk.choices[0].delta.content).lstrip()
                yield text
        yield text + sources_md(passages)
    finally:
        LLM_SLOTS.release()


chat = gr.ChatInterface(
    answer,
    type="messages",
    description=("Two engines: the RAG of OpenShift AI (OGX: Responses API + file_search, knowledge base in the tab "
                 "Documents), or the same steps written by hand (multilingual-e5-small + pgvector + prompt, the guides "
                 f"of the lab only). Generation: {LLM_MODEL}."),
    additional_inputs=[gr.Radio(ENGINES, value=ENGINES[0], label="RAG engine")],
    examples=[[q, ENGINES[0]] for q in ("How do I add a spoke cluster?", "Comment le hub joint-il le BMC des spokes ?",
                                        "Why are the policies inform and not enforce?",
                                        "Which API call starts the installation of a cluster, and what does it need?")],
)

with gr.Blocks(title="Ask the lab") as demo:
    gr.Markdown("# Ask the lab\nQuestions on the guides of this lab (Assisted Installer, GitOps ZTP, OpenShift AI) "
                "and on the documents you add.")
    with gr.Tab("Chat"):
        chat.render()
    with gr.Tab("Documents"):
        gr.Markdown(
            "The knowledge base of the engine **OpenShift AI (OGX)**: the vector store `lab-guides` of the OGX server. "
            "Add files (Markdown, text, PDF, HTML, JSON, YAML): OGX cuts them into chunks of 200 tokens, gets their "
            "vectors from the embedding model served by KServe and stores them in pgvector; the chat finds them at "
            "the next question. A **Swagger / OpenAPI** file (YAML or JSON) is first turned into one short document "
            "per operation and per schema. The engine *Hand-made* only knows the guides of its own pipeline.")
        files = gr.File(label="Files to add", file_count="multiple",
                        file_types=[".md", ".txt", ".pdf", ".html", ".json", ".yaml", ".yml", ".csv"])
        add = gr.Button("Add to the knowledge base", variant="primary")
        status = gr.Markdown()
        table = gr.Dataframe(headers=["Document", "Origin", "Indexed"], interactive=False, wrap=True)
        with gr.Row():
            choice = gr.Dropdown(label="Uploaded document", choices=[], scale=3)
            remove = gr.Button("Remove", scale=1)
            refresh = gr.Button("Refresh the list", scale=1)
        add.click(add_documents, files, status).then(documents_table, None, [table, choice])
        remove.click(remove_document, choice, status).then(documents_table, None, [table, choice])
        refresh.click(documents_table, None, [table, choice])
        demo.load(documents_table, None, [table, choice])

if __name__ == "__main__":
    demo.queue(default_concurrency_limit=4).launch(server_name="0.0.0.0", server_port=7860)
