"""A small chat app that uses a model served by OpenShift AI, from outside the cluster (README part 23, Step 77).

It runs anywhere Python 3 runs (the spokes host, a laptop, a container), with the standard library only, and talks to
the model the way any client of the platform does: the OpenAI API (/v1/models, /v1/chat/completions with streaming)
of the InferenceServices, through their Routes, over https verified with the ingress CA of the cluster.

    MODELS     endpoints, "label=url" separated by commas (default: SmolLM2 served by Git from hf, s3, oci on spoke03)
    MODEL_CA   CA bundle of the Routes (run.sh reads it from the cluster: openshift-config-managed/default-ingress-cert)
    API_KEY    a bearer token, if the deployments require token authentication (not in the lab)
    PORT       default 8088; BIND default 0.0.0.0

The browser talks to this app only; the app talks to the models. Ask one deployment, or the three sources of the same
model side by side: same revision, temperature 0, the same words.
"""
import json
import os
import ssl
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

DEFAULT_MODELS = ",".join(
    f"SmolLM2 from {label}=https://smollm2-{s}-model-smollm2.apps.spoke03.lab.test"
    for s, label in (("s3", "the bucket (S3)"), ("oci", "the registry (OCI)"), ("hf", "Hugging Face (hf://)")))
MODELS = [dict(zip(("label", "url"), item.split("=", 1))) for item in
          os.environ.get("MODELS", DEFAULT_MODELS).split(",") if "=" in item]
CA = os.environ.get("MODEL_CA") or None
API_KEY = os.environ.get("API_KEY", "")
TLS = ssl.create_default_context(cafile=CA)          # verified: the ingress CA of the cluster, or the system CAs


def call(url, body=None, timeout=300):
    """A request to a model endpoint: GET without body, POST JSON with one. Returns the open response."""
    headers = {"Content-Type": "application/json"}
    if API_KEY:
        headers["Authorization"] = f"Bearer {API_KEY}"
    data = json.dumps(body).encode() if body is not None else None
    return urllib.request.urlopen(urllib.request.Request(url, data, headers), timeout=timeout, context=TLS)


def describe(index):
    """What the endpoint serves (/v1/models): the name to ask for, the context length; or why it does not answer."""
    model = dict(MODELS[index], index=index)
    try:
        started = time.time()
        with call(model["url"].rstrip("/") + "/v1/models", timeout=10) as r:
            served = json.load(r)["data"][0]
        model.update(ok=True, model=served["id"], max_model_len=served.get("max_model_len"),
                     ms=round((time.time() - started) * 1000))
    except (OSError, urllib.error.URLError, KeyError, IndexError, ValueError) as e:
        model.update(ok=False, error=str(e)[:200])
    return model


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):                   # one line per request, without the noise of the default
        print(f"{self.address_string()} {self.command} {self.path} {args[1] if len(args) > 1 else ''}", flush=True)

    def send(self, code, body, kind="application/json"):
        data = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/":
            self.send(200, PAGE.encode(), "text/html; charset=utf-8")
        elif self.path == "/api/models":
            self.send(200, [describe(i) for i in range(len(MODELS))])
        elif self.path == "/healthz":
            self.send(200, {"ok": True})
        else:
            self.send(404, {"error": "not found"})

    def do_POST(self):
        """The question to one endpoint, the answer streamed back to the browser as it comes (Server-Sent Events)."""
        if self.path != "/api/chat":
            return self.send(404, {"error": "not found"})
        try:
            req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))))
            endpoint = MODELS[int(req["index"])]
        except (ValueError, KeyError, IndexError, TypeError):
            return self.send(400, {"error": "expected {index, model, messages}"})
        body = {"model": req["model"], "messages": req["messages"][-12:], "stream": True,
                "stream_options": {"include_usage": True},
                "max_tokens": min(int(req.get("max_tokens", 256)), 1024),
                "temperature": float(req.get("temperature", 0))}
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        started, first = time.time(), None
        try:
            with call(endpoint["url"].rstrip("/") + "/v1/chat/completions", body) as r:
                for line in r:                           # "data: {chunk}" lines of vLLM, passed on one by one
                    if not line.startswith(b"data:"):
                        continue
                    if first is None:
                        first = time.time()
                    self.wfile.write(line + b"\n")
                    self.wfile.flush()
            self.wfile.write(b"data: " + json.dumps({"timing": {
                "first_token_s": round((first or time.time()) - started, 2),
                "total_s": round(time.time() - started, 2)}}).encode() + b"\n\n")
        except (OSError, urllib.error.URLError) as e:
            self.wfile.write(b"data: " + json.dumps({"error": str(e)[:300]}).encode() + b"\n\n")
        self.wfile.flush()


PAGE = r"""<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Chat with a model of OpenShift AI</title>
<style>
  :root { --fg:#1f2328; --muted:#59636e; --line:#d1d9e0; --bg:#f6f8fa; --accent:#0969da; --ok:#1a7f37; --bad:#cf222e; }
  * { box-sizing: border-box; }
  body { margin:0; font:15px/1.5 system-ui, -apple-system, "Segoe UI", sans-serif; color:var(--fg); background:#fff; }
  header { padding:14px 24px; border-bottom:1px solid var(--line); display:flex; gap:16px; align-items:center; flex-wrap:wrap; }
  header h1 { font-size:17px; margin:0; font-weight:600; }
  header .sub { color:var(--muted); font-size:13px; }
  select, button, textarea { font:inherit; }
  select { padding:6px 8px; border:1px solid var(--line); border-radius:6px; background:#fff; }
  label.toggle { color:var(--muted); font-size:13px; display:flex; gap:6px; align-items:center; }
  main { max-width:1100px; margin:0 auto; padding:16px 24px 140px; }
  .endpoints { display:flex; gap:10px; flex-wrap:wrap; margin-bottom:12px; }
  .ep { font-size:12px; color:var(--muted); border:1px solid var(--line); border-radius:999px; padding:2px 10px; background:var(--bg); }
  .ep b { color:var(--fg); font-weight:600; } .ep .dot { display:inline-block; width:7px; height:7px; border-radius:50%; margin-right:6px; }
  .turn { margin:14px 0; } .q { font-weight:600; margin-bottom:6px; }
  .answers { display:grid; gap:10px; grid-template-columns:repeat(auto-fit, minmax(280px, 1fr)); }
  .a { border:1px solid var(--line); border-radius:8px; padding:10px 12px; background:#fff; white-space:pre-wrap; }
  .a .who { font-size:12px; color:var(--muted); margin-bottom:4px; } .a .stats { font-size:12px; color:var(--muted); margin-top:6px; }
  .a.err { border-color:var(--bad); color:var(--bad); }
  form { position:fixed; left:0; right:0; bottom:0; background:#fff; border-top:1px solid var(--line); padding:12px 24px; }
  form .row { max-width:1100px; margin:0 auto; display:flex; gap:10px; }
  textarea { flex:1; resize:none; height:54px; padding:8px 10px; border:1px solid var(--line); border-radius:8px; }
  button { padding:0 18px; border:0; border-radius:8px; background:var(--accent); color:#fff; font-weight:600; cursor:pointer; }
  button:disabled { opacity:.5; cursor:default; }
  .hint { max-width:1100px; margin:6px auto 0; font-size:12px; color:var(--muted); }
</style></head>
<body>
<header>
  <div><h1>Chat with a model of OpenShift AI</h1>
  <div class="sub">This app runs outside the cluster that serves the model, and calls the OpenAI API of its deployments through their Routes</div></div>
  <select id="endpoint" aria-label="Deployment"></select>
  <label class="toggle"><input type="checkbox" id="all"> ask every deployment</label>
</header>
<main><div class="endpoints" id="endpoints">Reading the deployments...</div><div id="log"></div></main>
<form id="form"><div class="row">
  <textarea id="q" placeholder="Ask a question (Enter to send, Shift+Enter for a new line)"></textarea>
  <button id="send">Send</button></div>
  <div class="hint">Temperature 0: the same revision from three sources gives the same words. History: the last turns of the conversation.</div>
</form>
<script>
const $ = (id) => document.getElementById(id);
let models = [], history = [];
async function load() {
  models = await (await fetch('/api/models')).json();
  $('endpoints').innerHTML = models.map(m => `<span class="ep"><span class="dot" style="background:${m.ok ? 'var(--ok)' : 'var(--bad)'}"></span>`
    + `<b>${m.label}</b> ${m.ok ? `${m.model}, ${m.max_model_len} tokens, ${m.ms} ms` : 'does not answer'}</span>`).join('');
  $('endpoint').innerHTML = models.map(m => `<option value="${m.index}" ${m.ok ? '' : 'disabled'}>${m.label}</option>`).join('');
}
function bubble(parent, who) {
  const el = document.createElement('div'); el.className = 'a';
  el.innerHTML = `<div class="who"></div><div class="text"></div><div class="stats"></div>`;
  el.querySelector('.who').textContent = who; parent.appendChild(el); return el;
}
async function ask(model, messages, el) {
  const res = await fetch('/api/chat', { method: 'POST', headers: {'Content-Type': 'application/json'},
    body: JSON.stringify({ index: model.index, model: model.model, messages }) });
  const reader = res.body.getReader(), dec = new TextDecoder(); let buf = '', text = '', usage = null;
  for (;;) {
    const { value, done } = await reader.read(); if (done) break;
    buf += dec.decode(value, { stream: true });
    let i; while ((i = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, i).trim(); buf = buf.slice(i + 1);
      if (!line.startsWith('data:')) continue;
      const data = line.slice(5).trim(); if (data === '[DONE]') continue;
      const msg = JSON.parse(data);
      if (msg.error) { el.classList.add('err'); el.querySelector('.text').textContent = msg.error; return ''; }
      if (msg.timing) { const t = msg.timing, n = usage ? usage.completion_tokens : 0;
        el.querySelector('.stats').textContent = `first token ${t.first_token_s} s, ${n} tokens in ${t.total_s} s`
          + (n && t.total_s > t.first_token_s ? `, ${(n / (t.total_s - t.first_token_s)).toFixed(1)} tokens/s` : ''); continue; }
      if (msg.usage) usage = msg.usage;
      const delta = msg.choices && msg.choices[0] && msg.choices[0].delta;
      if (delta && delta.content) { text += delta.content; el.querySelector('.text').textContent = text; window.scrollTo(0, document.body.scrollHeight); }
    }
  }
  return text;
}
$('form').addEventListener('submit', async (e) => {
  e.preventDefault(); const q = $('q').value.trim(); if (!q) return;
  $('q').value = ''; $('send').disabled = true;
  const turn = document.createElement('div'); turn.className = 'turn';
  turn.innerHTML = '<div class="q"></div><div class="answers"></div>'; turn.querySelector('.q').textContent = q;
  $('log').appendChild(turn);
  const messages = history.concat([{ role: 'user', content: q }]);
  const targets = $('all').checked ? models.filter(m => m.ok) : [models[Number($('endpoint').value)]];
  const answers = await Promise.all(targets.map(m => ask(m, messages, bubble(turn.querySelector('.answers'), `${m.label} (${m.model})`))));
  history = messages.concat([{ role: 'assistant', content: answers[0] || '' }]).slice(-12);
  $('send').disabled = false; $('q').focus();
});
$('q').addEventListener('keydown', (e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); $('form').requestSubmit(); } });
load();
</script></body></html>
"""

if __name__ == "__main__":
    port, bind = int(os.environ.get("PORT", "8088")), os.environ.get("BIND", "0.0.0.0")
    print(f"chat app on http://{bind}:{port}, {len(MODELS)} endpoints, CA {CA or 'of the system'}", flush=True)
    for m in MODELS:
        print(f"  {m['label']}: {m['url']}", flush=True)
    ThreadingHTTPServer((bind, port), Handler).serve_forever()
