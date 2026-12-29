#!/usr/bin/env bash
# Asks the deployed troubleshooter, in its own pod: the tools it called, the model that answered, the answer (README Step 95).
# It only asks: a proposal is never approved here. The model is shared: a few questions, no load test.
#
#   ask.sh <spoke> "question" ["question" ...]     --check  the health check     --facts <tool>  what a read-only tool returns, no model
#   ask.sh <spoke> --with-insights "question"      the same, with an invented Insights recommendation on <spoke>, in this process only
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
[ $# -ge 2 ] || { sed -n '2,7p' "$0"; exit 2; }
SPOKE=$1; shift
S="oc --kubeconfig ${KUBE_DIR:-../../../kube}/config-$SPOKE -n hub-troubleshooter"
[ -n "$($S get deploy hub-troubleshooter -o name)" ]
timeout 180 $S exec -i deploy/hub-troubleshooter -c app -- python3 - "$SPOKE" "$@" <<'PY'
import datetime, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, "/app")
import app

spoke, args = sys.argv[1], sys.argv[2:]
real_text = app.insights_text


def invented(name):
    if name != spoke:
        return real_text(name)
    kget, now = app.kget, datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    app.kget = lambda *a, **k: {"status": {"insightsReport": {"downloadedAt": now, "healthChecks": [
        {"description": "INVENTED FOR A TEST: etcd is on a slow disk and may lose its leader", "totalRisk": 3, "state": "Enabled",
         "advisorURI": "https://console.redhat.com/openshift/insights/advisor/"}]}}}
    try:
        return real_text(name)
    finally:
        app.kget = kget


def ask(req, title):
    events = []
    print(f"\n### {title}")
    try:
        s = app.run(dict(req, conv=f"ask{len(args)}"), events.append, "ask.sh")
    except Exception as e:
        print(f"  ERROR: {type(e).__name__}: {app.short(e, 300)}")
        return True
    for e in events:
        if e["type"] == "step":
            print("  tool:", e["tool"], e["args"] or "")
    print(f"  {' then '.join(app.CTX.models)}, {time.time() - s['start']:.1f} s\n")
    print("".join(e["text"] for e in events if e["type"] == "token"))
    return False


bad = False
while args:
    a = args.pop(0)
    if a == "--with-insights":
        app.insights_text = invented
    elif a == "--facts":
        print(app.run_tool(args.pop(0), {}))
    elif a == "--check":
        bad |= ask({"mode": "check"}, "health check")
    else:
        bad |= ask({"mode": "ask", "question": a}, a)
sys.exit(bad)
PY
