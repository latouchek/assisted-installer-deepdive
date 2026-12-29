#!/usr/bin/env bash
# The whole life of an application on the real cluster, by the code that the page runs after an approval: deploy, open its address, scale, delete, with
# and without a disk; then what the API must refuse to the account of the actions. Only its own applications selftest-*, deleted at the end. 1 to 2 min.
# Usage: demos/hub-troubleshooter/test-apps.sh [cluster]             default hci-cluster, after run-single.sh
#        demos/hub-troubleshooter/test-apps.sh [cluster] --catalog   every image of the catalog instead, after a change of CATALOG in app.py
set -euo pipefail
C=${1:-hci-cluster}; MODE=${2:-}; export KUBECONFIG=${CREDS_ROOT:-/opt/assisted-installer-deepdive}/kube/config-$C
NS=troubleshooter-apps; AS=--as=system:serviceaccount:hub-troubleshooter-access:troubleshooter-actions; KO=0
timeout 400 oc -n hub-troubleshooter exec -i deploy/hub-troubleshooter -c app -- python3 - "$MODE" <<'PY' || KO=1
import sys, threading
sys.dont_write_bytecode = True; sys.path.insert(0, "/app"); import app
bad = []

def step(user, **a):
    ev = []; app.CTX.user, app.CTX.offers, app.CTX.emit = user, [], ev.append
    t = app.run_tool("propose_app", a)
    if not ev:
        print("KO", a, t); bad.append(t); return
    out = []; app.run_action(ev[0]["proposal"]["id"], user, out.append)
    print("ok" if out[-1]["ok"] else "KO", out[-1]["summary"], flush=True); out[-1]["ok"] or bad.append(1)

def catalog(image):
    step("selftest", operation="deploy", name="selftest-" + image, image=image, reason="self test"); step("selftest", operation="delete", name="selftest-" + image)

def life(name, image, scale, **more):
    step("selftest", operation="deploy", name=name, image=image, reason="self test", **more)
    print(next((l for l in app.run_tool("apps", {}).splitlines() if l.startswith(name)), "KO not in the list"), flush=True)
    step("selftest", operation="scale", name=name, replicas=scale); step("selftest", operation="delete", name=name)
ts = [threading.Thread(target=life, args=a, kwargs=k) for a, k in ((("selftest-web", "nginx", 2), {}), (("selftest-db", "postgresql", 0), {"storage_gib": 1}))]
if sys.argv[1] == "--catalog":
    ts = [threading.Thread(target=catalog, args=(i,)) for i in app.CATALOG]
[t.start() for t in ts]; [t.join() for t in ts]
sys.exit(bool(bad))
PY
left=$(oc -n $NS get deploy,svc,route,secret,pvc -o name | grep selftest || true); [ -z "$left" ] && echo "ok nothing left" || { echo "KO left: $left"; KO=1; }
no() { local r; r=$(eval "$2" 2>&1 || true); grep -qiE 'forbidden|denied' <<<"$r" && echo "ok refused: $1" || { echo "KO NOT refused: $1: $r"; KO=1; }; }
dep() { oc -n $NS create deployment selftest-no --image=x.y/z --dry-run=client -o json | jq "$1"; }
L='.metadata.labels["app.kubernetes.io/managed-by"]="hub-troubleshooter"|.spec.template.spec.automountServiceAccountToken=false'
no "a Deployment without the label" "dep . | oc create --dry-run=server $AS -f -"
no "another account" "dep '$L|.spec.template.spec.serviceAccountName=\"builder\"' | oc create --dry-run=server $AS -f -"
no "a folder of the host" "dep '$L|.spec.template.spec.volumes=[{name:\"h\",hostPath:{path:\"/\"}}]' | oc create --dry-run=server $AS -f -"
no "a Deployment in another project" "dep '$L|.metadata.namespace=\"default\"' | oc create -n default --dry-run=server $AS -f -"
no "reading the Secrets of the project" "oc -n $NS get secrets $AS"
no "deleting an object that it did not make" "oc -n openshift-console delete deploy console --dry-run=server $AS"
exit $KO
