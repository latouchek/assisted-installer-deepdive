#!/bin/bash
# A model has a card but no room: after the sudden stop of a node, its pods went to the two others and stay there when it comes back.
# Moves back pods without a volume that arrived on the full node during the stop, so that the pending model starts. Nothing else is touched.
# Never a pod whose twin is not ready: it is the only one that answers.
#   scripts/hci-rebalance.sh            what it would move (read only)
#   scripts/hci-rebalance.sh --apply    moves them: evictions, which respect the disruption budgets
set -uo pipefail
CREDS=${CREDS_ROOT:-/opt/assisted-installer-deepdive}; export KUBECONFIG=${KUBE_DIR:-$CREDS/kube}/config-hci-cluster
APPLY=; [ "${1:-}" = --apply ] && APPLY=yes
o() { oc --request-timeout=20s "$@"; }
die() { echo "KO   $*"; exit 1; }
[ "$(o get nodes --no-headers | awk '$2=="Ready"' | wc -l)" = 3 ] || die "not 3 nodes Ready and open: first the node (oc get nodes)"
o -n openshift-storage get cephcluster -o jsonpath='{.items[0].status.ceph.details}' | grep -qE 'PG_|MON_DOWN|OSD_|MDS_' && die "Ceph still repairs its copies: wait, then again"
T=$(mktemp -d); CORDONED=
trap 'for n in $CORDONED; do o adm uncordon "$n"; done; rm -rf "$T"' EXIT
o get pods -A -o json > "$T/pods" && o get nodes -o json > "$T/nodes" || die "the API does not answer"
python3 - "$T" > "$T/plan" <<'PY' || die "the plan failed"
import json, re, sys
from datetime import datetime, timedelta
t = sys.argv[1]; pods = json.load(open(t + "/pods"))["items"]; nodes = json.load(open(t + "/nodes"))["items"]
U = {"": 1, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40}
def q(s): x = re.fullmatch(r"([\d.]+)([A-Za-z]*)", str(s)); return float(x[1]) * U[x[2]]
def req(p, r):
    f = lambda c: q(c.get("resources", {}).get("requests", {}).get(r, 0))
    i = p["spec"].get("initContainers", []); side = sum(f(c) for c in i if c.get("restartPolicy") == "Always")
    return max(sum(f(c) for c in p["spec"]["containers"]) + side, max([f(c) for c in i] or [0]))
live = [p for p in pods if p["status"].get("phase") not in ("Succeeded", "Failed")]
when = lambda p: datetime.fromisoformat(p["metadata"]["creationTimestamp"].replace("Z", "+00:00"))
owner = lambda p: (p["metadata"].get("ownerReferences") or [{}])[0].get("uid")
ready = lambda p: any(c["type"] == "Ready" and c["status"] == "True" for c in p["status"].get("conditions", []))
broken = {owner(p) for p in live if not ready(p)}
def movable(p, since):
    s, m = p["spec"], p["metadata"]; app = m.get("labels", {}).get("app", "")
    return ((m.get("ownerReferences") or [{}])[0].get("kind") == "ReplicaSet" and not s.get("hostNetwork") and not m.get("deletionTimestamp")
        and "kubernetes.io/hostname" not in s.get("nodeSelector", {}) and not any("persistentVolumeClaim" in v for v in s.get("volumes", []))
        and when(p) >= since and owner(p) not in broken
        and app not in ("rook-ceph-mon", "rook-ceph-osd", "rook-ceph-mgr") and m["namespace"] != "gpu-models")
for w in live:
    if w["spec"].get("nodeName"): continue
    card = [r for c in w["spec"]["containers"] for r in c.get("resources", {}).get("requests", {}) if r.endswith("/gpu")]
    if not card: continue
    name = w["metadata"]["namespace"] + "/" + w["metadata"]["name"]
    for n in nodes:
        a = n["status"]["allocatable"]; node = n["metadata"]["name"]; here = [p for p in live if p["spec"].get("nodeName") == node]
        if q(a.get(card[0], 0)) - sum(req(p, card[0]) for p in here) < 1: continue
        lack = {r: req(w, r) + sum(req(p, r) for p in here) - q(a[r]) for r in ("memory", "cpu")}
        print("#", name, "->", node, "lacks %.1f Gi, %.2f CPU" % (max(0, lack["memory"]) / 2**30, max(0, lack["cpu"])))
        todo = [p for p in here if movable(p, when(w) - timedelta(minutes=10))]   # evicted 5 min after the node was lost
        for r, margin in (("memory", 2**29), ("cpu", 0.2)):
            if lack[r] <= 0: continue
            for p in sorted(todo, key=lambda p: -req(p, r)):
                if lack[r] + margin <= 0 or not req(p, r): break
                todo.remove(p)
                for k in lack: lack[k] -= req(p, k)
                print(node, p["metadata"]["namespace"], p["metadata"]["name"], "%.1fGi" % (req(p, "memory") / 2**30), "%.2fCPU" % req(p, "cpu"))
        if max(lack.values()) > 0: print("! not enough pods to move on", node)
        break
    else: print("!", name, "no free card: publish.sh --fits")
PY
[ -s "$T/plan" ] || { echo "OK   no model waits for room"; exit 0; }
cat "$T/plan"
grep -q '^!' "$T/plan" && die "moving pods is not enough"
[ -n "$APPLY" ] || { echo "NEXT scripts/hci-rebalance.sh --apply"; exit 0; }
CORDONED=$(grep -v '^#' "$T/plan" | cut -d' ' -f1 | sort -u)
for n in $CORDONED; do o adm cordon "$n" || die "$n"; done   # or the pods come back to the same node
grep -v '^#' "$T/plan" | while read -r _ ns p _; do
  printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$p" "$ns" > "$T/e"
  for i in 1 2 3 4; do
    o create --raw "/api/v1/namespaces/$ns/pods/$p/eviction" -f "$T/e" >/dev/null 2>"$T/err" && { echo "moved $ns/$p"; break; }
    [ $i = 4 ] && echo "KEPT $ns/$p: $(tail -1 "$T/err")"; sleep 4
  done
done
echo "OK   moved. A model needs 5 to 10 min to load: oc -n gpu-models get pods"
