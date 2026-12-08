"""RAG chat on the documentation of the lab (README part 11), with two engines to compare:

OpenShift AI (OGX)  the RAG of OpenShift AI: one call to the Responses API of the OGX server of the project, with the
                    tool file_search on the vector store lab-guides (filled by the pipeline rag-ingest-ogx). OGX
                    searches, builds the prompt, calls the LLM and returns the passages it used.
Hand-made           the same steps written here: question -> embedding (multilingual-e5-small, served in the
                    project) -> 5 nearest chunks in pgvector (table rag_chunks, pipeline rag-ingest) -> prompt with
                    those chunks -> answer from the LLM (external vLLM, OpenAI API) with its sources.

The LLM is a server shared with a research platform: at most 2 requests at a time from this app, and none between
23:00 and 06:30, Paris time. During those hours the app answers with the passages it found, without the LLM.
"""
import datetime
import json
import os
import re
import threading
import zoneinfo

import gradio as gr
import psycopg
import requests
from openai import OpenAI

EMBEDDINGS_URL = os.environ["EMBEDDINGS_URL"]
EMBEDDINGS_MODEL = os.environ.get("EMBEDDINGS_MODEL", "embeddings")
LLM = OpenAI(base_url=os.environ["OPENAI_BASE_URL"], api_key=os.environ.get("OPENAI_API_KEY", "none"))
LLM_MODEL = os.environ.get("OPENAI_MODEL", "corpes-local")
CONNINFO = (f"host={os.environ['DB_HOST']} dbname={os.environ['DB_NAME']} "
            f"user={os.environ['DB_USER']} password={os.environ['DB_PASSWORD']}")
TOP_K = int(os.environ.get("TOP_K", "5"))
LLM_SLOTS = threading.BoundedSemaphore(int(os.environ.get("LLM_MAX_CONCURRENT", "2")))
PARIS = zoneinfo.ZoneInfo("Europe/Paris")
OGX_URL = os.environ.get("OGX_URL", "http://rag-ogx-service.rag-demo.svc.cluster.local:8321").rstrip("/")
OGX_MODEL = os.environ.get("OGX_MODEL", "gemma/corpes-local")
OGX_VECTOR_STORE = os.environ.get("OGX_VECTOR_STORE", "lab-guides")
ENGINES = ["OpenShift AI (OGX)", "Hand-made"]

SYSTEM = ("You answer questions about an OpenShift lab (Assisted Installer, GitOps ZTP, OpenShift AI) using only the "
          "context passages given. Answer in the language of the question, concisely, with commands when useful. "
          "Cite the passages you use as [1], [2]... If the context does not contain the answer, say so.")


def llm_allowed():
    now = datetime.datetime.now(PARIS).time()
    return not (now >= datetime.time(23, 0) or now < datetime.time(6, 30))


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
        files.setdefault(r["file_id"], (a.get("path") and f"{a.get('repo', '').split('/')[-1]}/{a['path']}"
                                        or a.get("filename") or r.get("filename"), a.get("source")))
    keys = order or list(files)
    lines = [f"[{i}] [{files.get(k, (k, ''))[0]}]({files.get(k, ('', '#'))[1] or '#'})" for i, k in enumerate(keys, 1)]
    return "\n\n**Sources** (file_search of OGX)\n\n" + "\n\n".join(lines)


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
        yield ("The LLM is not used between 23:00 and 06:30 (Paris time): it serves a research platform at night. "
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
                "model": OGX_MODEL, "input": question, "instructions": OGX_INSTRUCTIONS, "stream": True,
                "tools": [{"type": "file_search", "vector_store_ids": [store], "max_num_results": TOP_K}],
                "max_output_tokens": 700, "temperature": 0.2, "store": False}) as r:
            r.raise_for_status()
            for line in r.iter_lines(decode_unicode=True):
                if not line or not line.startswith("data: "):
                    continue
                event = json.loads(line[6:])
                kind = event.get("type", "")
                if kind == "response.output_text.delta":
                    text += event.get("delta", "")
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
        yield ("The LLM is not used between 23:00 and 06:30 (Paris time): it serves a research platform at night. "
               "Here are the passages found for your question:\n\n" + excerpts + sources_md(passages))
        return
    context = "\n\n".join(f"[{i}] {t}\n{c}" for i, (_, t, c, _) in enumerate(passages, 1))
    messages = [{"role": "system", "content": SYSTEM},
                {"role": "user", "content": f"Context:\n{context}\n\nQuestion: {question}"}]
    if not LLM_SLOTS.acquire(timeout=30):
        yield "The LLM is busy (2 requests in progress from this app): try again in a moment."
        return
    try:
        text = ""
        stream = LLM.chat.completions.create(model=LLM_MODEL, messages=messages, max_tokens=700,
                                             temperature=0.2, stream=True)
        for chunk in stream:
            if chunk.choices and chunk.choices[0].delta.content:
                text += chunk.choices[0].delta.content
                yield text
        yield text + sources_md(passages)
    finally:
        LLM_SLOTS.release()


demo = gr.ChatInterface(
    answer,
    type="messages",
    title="Ask the lab",
    description=("Questions on the guides of this lab (Assisted Installer, GitOps ZTP, OpenShift AI). Two engines: "
                 "the RAG of OpenShift AI (OGX: Responses API + file_search), or the same steps written by hand "
                 "(multilingual-e5-small + pgvector + prompt). Generation: external vLLM."),
    additional_inputs=[gr.Radio(ENGINES, value=ENGINES[0], label="RAG engine")],
    examples=[[q, ENGINES[0]] for q in ("How do I add a spoke cluster?", "Comment le hub joint-il le BMC des spokes ?",
                                        "Why are the policies inform and not enforce?",
                                        "How is the S3 connection of a project built?")],
)

if __name__ == "__main__":
    demo.queue(default_concurrency_limit=4).launch(server_name="0.0.0.0", server_port=7860)
