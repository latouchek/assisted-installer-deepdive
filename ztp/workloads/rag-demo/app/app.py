"""RAG chat on the documentation of the lab (README part 10).

question -> embedding (multilingual-e5-small, served in the project) -> 5 nearest chunks in pgvector
         -> prompt with those chunks -> answer from the LLM (external vLLM, OpenAI API) with its sources.

The LLM is a server shared with a research platform: at most 2 requests at a time from this app, and none between
23:00 and 06:30, Paris time. During those hours the app answers with the passages it found, without the LLM.
"""
import datetime
import os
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


def answer(question, history):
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
    description=("Questions on the guides of this lab (Assisted Installer, GitOps ZTP, OpenShift AI). Retrieval: "
                 "multilingual-e5-small on OpenShift AI + pgvector. Generation: external vLLM."),
    examples=["How do I add a spoke cluster?", "Comment le hub joint-il le BMC des spokes ?",
              "Why are the policies inform and not enforce?", "How is the S3 connection of a project built?"],
)

if __name__ == "__main__":
    demo.queue(default_concurrency_limit=4).launch(server_name="0.0.0.0", server_port=7860)
