#!/usr/bin/env python3
"""What is being done on hci-cluster right now, in plain words: operators being installed, components that are not ready, pods that start,
downloads, models, pipelines, and what blocks. Read only, about 3 s. detached.sh --wait and hci-next.sh print it for the person who follows.

Usage: scripts/hci-progress.py        Variables: KUBECONFIG, HCI_API (address of the Assisted Installer), HCI_LINES (12 lines at most)
"""
import concurrent.futures as cf, json, os, re, subprocess, urllib.request
from datetime import datetime, timezone

KUBE = os.environ.get("KUBECONFIG") or "/opt/assisted-installer-deepdive/kube/config-hci-cluster"
HERE = os.path.dirname(os.path.realpath(__file__))
API = os.environ.get("HCI_API") or subprocess.run(["bash", "-c", f"source '{HERE}/lib/common.sh'; load_config hci-cluster; echo \"$API\""], capture_output=True, text=True).stdout.strip()
BLOCKED = {"ImagePullBackOff", "ErrImagePull", "CrashLoopBackOff", "CreateContainerConfigError", "CreateContainerError", "InvalidImageName"}


def get(kind):
    """The items of a kind, [] when the kind does not exist yet, None when the API does not answer."""
    try:
        r = subprocess.run(["oc", "--kubeconfig", KUBE, "--request-timeout=6s", "get", kind, "-A", "-o", "json"], capture_output=True, text=True, timeout=9)
    except subprocess.TimeoutExpired:
        return None
    if r.returncode == 0:
        return json.loads(r.stdout)["items"]
    return [] if "the server doesn't have a resource type" in r.stderr else None


def seconds(stamp):
    return int((datetime.now(timezone.utc) - datetime.fromisoformat(stamp.replace("Z", "+00:00"))).total_seconds())


def age(stamp):
    s = seconds(stamp)
    return f"{s} s" if s < 90 else f"{s // 60} min"


def short(text, n=150):
    text = " ".join((text or "").split())
    return text if len(text) <= n else text[: n - 3] + "..."


def cond(o, kind):
    return next((c for c in o.get("status", {}).get("conditions") or [] if c["type"] == kind), {})


def names(items, n=6):
    items = list(items)
    return ", ".join(items[:n]) + (f" and {len(items) - n} more" if len(items) > n else "")


def installer():
    """The Assisted Installer tells what each machine does, until the cluster is installed."""
    try:
        with urllib.request.urlopen(API + "/clusters", timeout=6) as r:
            c = next((c for c in json.load(r) if c["name"] == "hci-cluster"), None)
        if not c or c["status"] == "installed":
            return []
        with urllib.request.urlopen(f"{API}/clusters/{c['id']}", timeout=6) as r:
            c = json.load(r)
    except (OSError, ValueError, KeyError):
        return []
    p = c.get("progress") or {}
    out = [f"OpenShift installation: {p.get('total_percentage', 0)}%, {short(c.get('status_info'), 110)}"]
    if p.get("finalizing_stage"):
        out.append(f"Last part: {p['finalizing_stage']}")
    for h in c.get("hosts") or []:
        hp = h.get("progress") or {}
        if hp.get("current_stage") != "Done":
            out.append(f"{h.get('requested_hostname') or h['id']}: {hp.get('current_stage') or h['status']} {hp.get('progress_info') or ''}".rstrip())
    ops = [f"{o['name']} ({short(o.get('status_info') or 'waiting', 60)})" for o in c.get("monitored_operators") or [] if o.get("status") != "available"]
    return out + ([f"Operators still to come: {names(ops)}"] if ops and p.get("finalizing_stage") else [])


def pods(items, standby):
    starting, blocked = {}, []
    for p in items:
        m, st = p["metadata"], p["status"]
        if st.get("phase") in ("Succeeded", "Failed") or m.get("deletionTimestamp"):
            continue
        sts = (st.get("initContainerStatuses") or []) + (st.get("containerStatuses") or [])
        if st.get("phase") == "Running" and all(c.get("ready") or (c.get("state") or {}).get("terminated") for c in sts):
            continue
        if standby and m["name"].startswith("noobaa-core-") and st.get("phase") == "Running":
            continue      # two cores, one works: the other one is never "ready"
        name = f"{m['namespace']}/{m['name']}"
        why = {c["state"]["waiting"].get("reason", ""): c["state"]["waiting"].get("message") for c in sts if (c.get("state") or {}).get("waiting")}
        bad = next((r for r in why if r in BLOCKED), None)
        sched = cond(p, "PodScheduled")
        if bad:
            blocked.append(f"{name}: {bad}, {short(why[bad], 130)}")
        elif sched.get("status") == "False" and seconds(sched["lastTransitionTime"]) > 120:      # before: the former pod of a restart leaves its place
            blocked.append(f"{name}: no node takes it for {age(sched['lastTransitionTime'])}, {short(sched.get('message'), 130)}")
        else:
            starting.setdefault(m["namespace"], []).append((m["name"], age(m["creationTimestamp"]), "waits for the former pod to leave" if sched.get("status") == "False" else "pulls its images or starts" if st.get("phase") == "Pending" else "started, not ready yet"))
    return starting, blocked


def main():
    out, warn = installer(), []
    if os.path.exists(KUBE):
        kinds = {"co": "clusteroperators", "csv": "clusterserviceversions.operators.coreos.com", "sub": "subscriptions.operators.coreos.com", "app": "applications.argoproj.io",
                 "dsc": "datascienceclusters.datasciencecluster.opendatahub.io", "isvc": "inferenceservices.serving.kserve.io", "llm": "llminferenceservices.serving.kserve.io", "job": "jobs.batch", "pod": "pods", "wf": "workflows.argoproj.io",
                 "sc": "storageclusters.ocs.openshift.io", "ceph": "cephclusters.ceph.rook.io", "noobaa": "noobaas.noobaa.io", "gpu": "clusterpolicies.nvidia.com", "build": "builds.build.openshift.io"}
        with cf.ThreadPoolExecutor(7) as ex:
            d = dict(zip(kinds, ex.map(get, kinds.values())))
        if d["co"] is None and d["pod"] is None:
            out.append("The API of the cluster does not answer at this moment (normal for a few seconds while its servers restart)")
        d = {k: v or [] for k, v in d.items()}

        csv = {}
        for c in d["csv"]:
            if "olm.copiedFrom" not in (c["metadata"].get("labels") or {}):
                csv[c["metadata"]["name"]] = c
        todo = [f"{c['spec'].get('displayName', n)} {c['spec'].get('version', '')} ({c.get('status', {}).get('phase', 'waiting')})" for n, c in csv.items() if c.get("status", {}).get("phase") not in ("Succeeded", "Replacing", "Deleting")]
        todo += [f"{s['spec']['name']} (requested, not started)" for s in d["sub"] if not s.get("status", {}).get("installedCSV") and s.get("status", {}).get("currentCSV") not in csv]
        if todo:
            out.append(f"Installing operator: {names(todo)}")

        for c in d["co"]:
            n = c["metadata"]["name"]
            if cond(c, "Degraded").get("status") == "True":
                warn.append(f"OpenShift component {n} is degraded: {short(cond(c, 'Degraded').get('message'))}")
            elif cond(c, "Progressing").get("status") == "True" or cond(c, "Available").get("status") == "False":
                x = cond(c, "Progressing") if cond(c, "Progressing").get("status") == "True" else cond(c, "Available")
                out.append(f"OpenShift updates {n} for {age(x['lastTransitionTime'])}: {short(x.get('message'))}")

        for s in d["sc"]:
            if s.get("status", {}).get("phase") != "Ready":
                out.append(f"Storage (ODF): {s.get('status', {}).get('phase', 'waiting')}")
        for s in d["ceph"]:
            h = s.get("status", {}).get("ceph") or {}
            if h.get("health") != "HEALTH_OK":
                out.append(f"Ceph: {h.get('health') or 'being created'}, {short('; '.join(v.get('message', '') for v in (h.get('details') or {}).values()) or s.get('status', {}).get('message'))}")
        for s in d["noobaa"]:
            if s.get("status", {}).get("phase") != "Ready":
                out.append(f"S3 (NooBaa): {s.get('status', {}).get('phase', 'waiting')}")

        for s in d["dsc"]:
            if s.get("status", {}).get("phase") == "Ready":
                continue
            comp = [c for c in s.get("status", {}).get("conditions") or [] if c["type"].endswith("Ready") and c["type"] not in ("Ready", "ComponentsReady") and c.get("reason") not in ("Removed", "NotManaged")]
            wait = [f"{c['type'][:-5]} ({short(c.get('message') or c.get('reason'), 90)})" for c in comp if c["status"] != "True"]
            out.append(f"OpenShift AI: {len(comp) - len(wait)} of {len(comp)} components ready" + (f", waits for {names(wait, 4)}" if wait else ""))
        for a in d["app"]:
            st = a.get("status", {}); sync, health = st.get("sync", {}).get("status"), st.get("health", {}).get("status")
            if (sync, health) != ("Synced", "Healthy"):
                out.append(f"Argo CD applies {a['metadata']['name']}: {sync}, {health}. {short((st.get('operationState') or {}).get('message'), 110)}")
        for g in d["gpu"]:
            if g.get("status", {}).get("state") != "ready":
                out.append("GPU: the NVIDIA operator prepares the driver and the tools of the cards")
        for i in d["isvc"] + d["llm"]:
            if cond(i, "Ready").get("status") != "True":
                out.append(f"Model {i['metadata']['name']} ({i['metadata']['namespace']}): loading for {age(i['metadata']['creationTimestamp'])}")
        for j in d["job"]:
            if j.get("status", {}).get("active"):
                out.append(f"Job {j['metadata']['namespace']}/{j['metadata']['name']}: running for {age(j['metadata']['creationTimestamp'])}")
        for b in d["build"]:
            if b.get("status", {}).get("phase") in ("New", "Pending", "Running"):
                out.append(f"Builds the image {b['metadata']['namespace']}/{b['metadata']['name']}")
        for w in d["wf"]:
            if w.get("status", {}).get("phase") == "Running":
                nodes = [n for n in (w["status"].get("nodes") or {}).values() if n.get("type") == "Pod"]
                run = {re.sub(r"\(.*", "", n.get("displayName", "")) for n in nodes if n.get("phase") in ("Running", "Pending")}
                out.append(f"Pipeline {w['metadata']['namespace']}/{w['metadata']['name']}: {sum(n.get('phase') == 'Succeeded' for n in nodes)} steps done, now {names(sorted(run)) or 'between two steps'}")

        starting, blocked = pods(d["pod"], any(s.get("status", {}).get("phase") == "Ready" for s in d["noobaa"]))
        for ns, l in sorted(starting.items(), key=lambda x: -len(x[1])):
            out.append(f"{ns}: {len(l)} pod(s) starting, {names((f'{n} ({why}, {a})' for n, a, why in l), 2)}")
        warn += blocked
    n = int(os.environ.get("HCI_LINES", "12"))
    lines = [f"  - {x}" for x in out] + [f"  - TO WATCH: {x}" for x in warn[:4]]
    if len(lines) > n:
        lines = [f"  - {x}" for x in out][: max(1, n - min(4, len(warn)))] + [f"  - TO WATCH: {x}" for x in warn[:4]]
    print("\n".join(lines) if lines else "  - Nothing is being installed and every pod is ready: the script ends its checks or goes to its next command")


main()
