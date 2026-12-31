#!/usr/bin/env python3
"""Load on qwen3-14b through the gateway of Models-as-a-Service: speed for each user, total, first token.
KEY_FILE=<file with a key> CA=<file> two-cards-load.py <https://maas...> <users> [seconds, 20] [words of the question, 10]
Each user asks again as soon as it is answered, 120 tokens each time. Another question each time: nothing comes from the prefix cache.
total_tok_s counts what is written during the seconds asked, after the first 3: the last answers of a slow card, alone at the end, do not count.
One card without the gateway: in its pod, URL=https://localhost:8000, INSECURE=1, KEY_FILE=/dev/null"""
import json, os, ssl, statistics as st, sys, threading, time, urllib.request as u
url, users = sys.argv[1], int(sys.argv[2]); secs = float(sys.argv[3]) if len(sys.argv) > 3 else 20; words = int(sys.argv[4]) if len(sys.argv) > 4 else 10
key = open(os.environ["KEY_FILE"]).read().strip(); ctx = ssl._create_unverified_context() if os.environ.get("INSECURE") else ssl.create_default_context(cafile=os.environ["CA"]); model = "publishers/gpu-models/models/qwen3-14b"
res, bad, lock, t0 = [], [], threading.Lock(), time.monotonic()
def one(i, j):
    q = f"[{i}-{j}-{time.time_ns()}] " + " ".join(f"item{(i*j+n)*7%9973}" for n in range(words)) + " Write a long story about a robot."
    d = dict(model=model, stream=True, stream_options={"include_usage": True}, max_tokens=120, temperature=0, ignore_eos=True, chat_template_kwargs={"enable_thinking": False}, messages=[dict(role="user", content=q)])
    s = time.monotonic(); first = None; n = 0; at = []
    with u.urlopen(u.Request(url + "/v1/chat/completions", json.dumps(d).encode(), {"Content-Type": "application/json", "Authorization": "Bearer " + key}), timeout=120, context=ctx) as r:
        for l in r:
            if not l.startswith(b"data: {"): continue
            o = json.loads(l[6:]); n = (o.get("usage") or {}).get("completion_tokens", n)
            if o.get("choices") and o["choices"][0]["delta"].get("content"): at.append(time.monotonic()); first = first or at[0]
    e = time.monotonic(); return first - s, (n - 1) / (e - first), n * sum(3 <= t - t0 <= secs for t in at) / len(at)
def user(i):
    j = 0
    while time.monotonic() - t0 < secs:
        try: r = one(i, j)
        except Exception as x:
            with lock: bad.append(str(getattr(x, "code", x)))
            if len(bad) > 20: return
            time.sleep(1); continue
        with lock: res.append(r)
        j += 1
T = [threading.Thread(target=user, args=(i,)) for i in range(users)]; [t.start() for t in T]; [t.join() for t in T]
f = sorted(r[0] for r in res); d = sorted(r[1] for r in res)
if not res: sys.exit(f"no answer: {set(bad)}")
print(json.dumps(dict(users=users, answers=len(res), errors={b: bad.count(b) for b in set(bad)}, total_tok_s=round(sum(r[2] for r in res) / (secs - 3)), first_token_s=[round(f[0], 2), round(st.median(f), 2), round(f[-1], 2)], tok_s_each=[round(d[0]), round(st.median(d)), round(d[-1])])))
