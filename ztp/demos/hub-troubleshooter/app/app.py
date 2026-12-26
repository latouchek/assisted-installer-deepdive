#!/usr/bin/env python3
"""Hub troubleshooter (README part 24, Step 84): a web app on a spoke that helps troubleshoot the OpenShift platform of
the hub. The model Qwen3 4B, served by OpenShift AI on the GPU of the hub, calls read-only tools on the API of the hub
(cluster version, operators, nodes, pods, logs, events, MachineConfigPools, operators, ACM, Argo CD) and writes a
diagnosis. Python standard library only: the image ubi9/python-312 runs this file, nothing to build.

Environment:
  OPENAI_BASE_URL, OPENAI_MODEL       the model (the connection hub-qwen3-4b: the relay of the spoke, qwen3-4b)
  OPENAI_API_KEY or OPENAI_API_KEY_FILE   the token of the model on the hub
  OPENAI_CA_FILE                      optional: CA of the model endpoint when it is https (direct to the hub)
  HUB_API, HUB_TOKEN_FILE, HUB_CA_FILE    the API of the hub, the token of the ServiceAccount troubleshooter (read
                                      only, hub/access.yaml), the CA of the API of the hub
  HUB_NAME (hub-cluster), PORT (8088)
"""
import datetime
import http.server
import json
import os
import socketserver
import ssl
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request

PORT = int(os.environ.get("PORT", "8088"))
LLM_URL = os.environ.get("OPENAI_BASE_URL", "").rstrip("/")
MODEL = os.environ.get("OPENAI_MODEL", "qwen3-4b")
HUB_API = os.environ.get("HUB_API", "https://api.hub-cluster.lab.test:6443").rstrip("/")
HUB_TOKEN_FILE = os.environ.get("HUB_TOKEN_FILE", "/var/run/hub/token")
HUB_CA_FILE = os.environ.get("HUB_CA_FILE", "/etc/hub-api-ca/hub-api-ca.crt")
HUB_NAME = os.environ.get("HUB_NAME", "hub-cluster")
MAX_ROUNDS = 6            # tool rounds of one question
MAX_TOOL_CHARS = 6000     # each tool result (the model has 16,384 tokens of context)
MAX_CONTEXT_CHARS = 36000 # whole conversation sent to the model (~10k tokens), older tool results trimmed first

HUB_CTX = ssl.create_default_context(cafile=HUB_CA_FILE) if os.path.exists(HUB_CA_FILE) else ssl.create_default_context()
LLM_CTX = ssl.create_default_context(cafile=os.environ["OPENAI_CA_FILE"]) if os.environ.get("OPENAI_CA_FILE") else ssl.create_default_context()


def llm_key():
    f = os.environ.get("OPENAI_API_KEY_FILE")
    return open(f).read().strip() if f else os.environ.get("OPENAI_API_KEY", "")


# ---------------------------------------------------------------- API of the hub (read only)
def hub_get(path, params=None, raw=False, timeout=20):
    url = HUB_API + path + ("?" + urllib.parse.urlencode(params) if params else "")
    token = open(HUB_TOKEN_FILE).read().strip()      # read each time: the Secret may change
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token, "Accept": "application/json"})
    with urllib.request.urlopen(req, context=HUB_CTX, timeout=timeout) as r:
        data = r.read()
    return data.decode(errors="replace") if raw else json.loads(data)


def items(path, params=None):
    try:
        return hub_get(path, params).get("items", [])
    except urllib.error.HTTPError as e:
        if e.code == 404:                              # API not installed on this hub
            return []
        raise


def cond(obj, ctype):
    for c in (obj.get("status") or {}).get("conditions") or []:
        if c.get("type") == ctype:
            return c.get("status", "?"), (c.get("message") or c.get("reason") or "")
    return "?", ""


def age(ts):
    if not ts:
        return "?"
    t = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
    s = int((datetime.datetime.now(datetime.timezone.utc) - t).total_seconds())
    return f"{s // 86400}d" if s >= 86400 else f"{s // 3600}h" if s >= 3600 else f"{s // 60}m" if s >= 60 else f"{s}s"


def recent(ts, seconds):
    t = datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))
    return (datetime.datetime.now(datetime.timezone.utc) - t).total_seconds() < seconds


def short(text, n=220):
    text = " ".join(str(text).split())
    return text if len(text) <= n else text[:n] + "..."


def ns_path(namespace, plural, group=""):
    base = f"/apis/{group}" if group else "/api/v1"
    return f"{base}/namespaces/{namespace}/{plural}" if namespace else f"{base}/{plural}"


# ---------------------------------------------------------------- tools
def cluster_overview():
    out = []
    cv = hub_get("/apis/config.openshift.io/v1/clusterversions/version")
    st = cv.get("status") or {}
    hist = [f"{h.get('version')} {h.get('state')}" for h in (st.get("history") or [])[:2]]
    out.append(f"Cluster {HUB_NAME}: OpenShift {(st.get('desired') or {}).get('version')}, channel "
               f"{(cv.get('spec') or {}).get('channel', '-')}, history: {', '.join(hist)}")
    for t in ("Available", "Progressing", "Failing", "RetrievedUpdates"):
        s, m = cond(cv, t)
        bad = (t == "Available" and s != "True") or (t in ("Progressing", "Failing") and s == "True")
        out.append(f"  ClusterVersion {t}={s}" + (f": {short(m)}" if bad and m else ""))
    try:
        infra = hub_get("/apis/config.openshift.io/v1/infrastructures/cluster").get("status") or {}
        out.append(f"Topology: control plane {infra.get('controlPlaneTopology')}, platform {infra.get('platform')}")
    except Exception:
        pass
    for n in items("/api/v1/nodes"):
        labels = n["metadata"].get("labels") or {}
        roles = ",".join(k.split("/", 1)[1] for k in labels if k.startswith("node-role.kubernetes.io/")) or "-"
        ready, _ = cond(n, "Ready")
        pressure = [c["type"] for c in n["status"].get("conditions", []) if c["type"] != "Ready" and c["status"] == "True"]
        alloc = n["status"].get("allocatable", {})
        out.append(f"Node {n['metadata']['name']}: Ready={ready}, roles {roles}, kubelet {n['status']['nodeInfo']['kubeletVersion']}, "
                   f"allocatable cpu {alloc.get('cpu')} memory {alloc.get('memory')} gpu {alloc.get('nvidia.com/gpu', 0)}"
                   + (f", PRESSURE: {', '.join(pressure)}" if pressure else "")
                   + (", unschedulable" if n.get("spec", {}).get("unschedulable") else ""))
    cos = items("/apis/config.openshift.io/v1/clusteroperators")
    bad = [c["metadata"]["name"] for c in cos if co_unhealthy(c)]
    out.append(f"ClusterOperators: {len(cos)}, unhealthy: {', '.join(bad) if bad else 'none'}")
    pods = items("/api/v1/pods", {"limit": "1000"})
    probs = [p for p in pods if pod_problem(p)]
    out.append(f"Pods: {len(pods)}, with a problem: {len(probs)} (problem_pods for the list)")
    return "\n".join(out)


def co_unhealthy(c):
    a, _ = cond(c, "Available")
    p, _ = cond(c, "Progressing")
    d, _ = cond(c, "Degraded")
    return a != "True" or p == "True" or d == "True"


def cluster_operators(unhealthy_only=True):
    out = []
    for c in items("/apis/config.openshift.io/v1/clusteroperators"):
        if unhealthy_only and not co_unhealthy(c):
            continue
        a, am = cond(c, "Available")
        p, pm = cond(c, "Progressing")
        d, dm = cond(c, "Degraded")
        ver = next((v["version"] for v in (c.get("status") or {}).get("versions") or [] if v.get("name") == "operator"), "?")
        msg = dm if d == "True" else am if a != "True" else pm if p == "True" else ""
        out.append(f"{c['metadata']['name']} {ver}: Available={a} Progressing={p} Degraded={d}" + (f" | {short(msg, 300)}" if msg else ""))
    return "\n".join(out) or "All ClusterOperators are Available, not Progressing, not Degraded."


def pod_problem(p):
    """A reason when the pod needs attention, None otherwise."""
    name = p["metadata"]["name"]
    st = p.get("status") or {}
    phase = st.get("phase")
    if phase == "Succeeded":
        return None
    if phase == "Failed":
        if name.startswith(("installer-", "revision-pruner-")):
            return None                               # old static pod installers: normal on OpenShift
        return f"Failed {st.get('reason', '')}".strip()
    for cs in (st.get("initContainerStatuses") or []) + (st.get("containerStatuses") or []):
        w = (cs.get("state") or {}).get("waiting")
        if w and w.get("reason") not in (None, "PodInitializing", "ContainerCreating"):
            return f"{w['reason']} ({cs['name']}, restarts {cs.get('restartCount', 0)})"
    if phase == "Pending":
        s, m = cond(p, "PodScheduled")
        return f"Pending: {short(m, 160)}" if s == "False" else "Pending"
    for cs in st.get("containerStatuses") or []:
        # Restarts count only when recent: a node reboot (frequent on a lab SNO) restarts every container once
        last = ((cs.get("lastState") or {}).get("terminated") or {})
        if cs.get("restartCount", 0) >= 3 and last.get("finishedAt") and recent(last["finishedAt"], 3600):
            return (f"restarted {cs['restartCount']} times, the last {age(last['finishedAt'])} ago ({cs['name']}, "
                    f"exit {last.get('reason', '?')} {last.get('exitCode', '')})")
        if not cs.get("ready") and (cs.get("state") or {}).get("running"):
            return f"running but not ready ({cs['name']})"
    return None


def replaced(p, cache):
    """For a Failed pod of a Deployment: 'leftover ...' when the Deployment has all its replicas ready."""
    ns = p["metadata"]["namespace"]
    owner = next((o["name"] for o in p["metadata"].get("ownerReferences") or [] if o.get("kind") == "ReplicaSet"), None)
    if not owner:
        return ""
    if ns not in cache:
        cache[ns] = {d["metadata"]["name"]: d for d in items(f"/apis/apps/v1/namespaces/{ns}/deployments")}
    dep = cache[ns].get(owner.rsplit("-", 1)[0])
    if not dep:
        return ""
    want, ready = (dep.get("spec") or {}).get("replicas", 1), (dep.get("status") or {}).get("readyReplicas", 0) or 0
    return (f" -> leftover: its Deployment {dep['metadata']['name']} is {ready}/{want} ready, the pod can be deleted"
            if ready >= want else f" -> its Deployment {dep['metadata']['name']} is only {ready}/{want} ready")


def problem_pods(namespace=""):
    pods = items(ns_path(namespace, "pods"), {"limit": "1000"})
    rows, cache = [], {}
    for p in pods:
        why = pod_problem(p)
        if why and why.startswith("Failed"):
            why += replaced(p, cache)
        if why:
            rows.append(f"{p['metadata']['namespace']}/{p['metadata']['name']} on {p['spec'].get('nodeName', '-')}, "
                        f"age {age(p['metadata'].get('creationTimestamp'))}: {why}")
    head = f"{len(rows)} pod(s) with a problem out of {len(pods)}" + (f" in {namespace}" if namespace else "")
    return head + ("\n" + "\n".join(rows[:30]) if rows else "") + ("\n(first 30 shown)" if len(rows) > 30 else "")


def warning_events(namespace="", limit=20, minutes=60):
    evs = items(ns_path(namespace, "events"), {"fieldSelector": "type=Warning", "limit": "500"})
    def ts(e):
        return e.get("lastTimestamp") or e.get("eventTime") or (e.get("metadata") or {}).get("creationTimestamp") or ""
    evs.sort(key=ts, reverse=True)
    seen, rows = set(), []
    for e in evs:
        if ts(e) and not recent(ts(e), int(minutes) * 60):
            break                                     # sorted: the rest is older
        io = e.get("involvedObject") or {}
        key = (io.get("namespace"), io.get("kind"), io.get("name"), e.get("reason"))
        if key in seen:
            continue
        seen.add(key)
        rows.append(f"{age(ts(e))} ago {io.get('namespace', '-')}/{io.get('kind')}/{io.get('name')} {e.get('reason')} "
                    f"(x{e.get('count') or 1}): {short(e.get('message', ''), 200)}")
        if len(rows) >= int(limit):
            break
    return ("\n".join(rows) or "No warning event") + f" (last {minutes} min" + (f", {namespace}" if namespace else "") + \
        "; events are history: check the current state of an object before calling it a problem)"


def pod_details(namespace, pod):
    p = hub_get(f"/api/v1/namespaces/{namespace}/pods/{pod}")
    st = p.get("status") or {}
    out = [f"Pod {namespace}/{pod}: phase {st.get('phase')}, node {p['spec'].get('nodeName', '-')}, age {age(p['metadata'].get('creationTimestamp'))}, "
           f"owner {', '.join(o['kind'] + '/' + o['name'] for o in p['metadata'].get('ownerReferences') or []) or '-'}"]
    if st.get("reason") or st.get("message"):          # Evicted: the reason of the eviction is here
        out.append(f"  pod status: reason {st.get('reason', '-')}: {short(st.get('message', ''), 300)}")
    for c in st.get("conditions") or []:
        if c.get("status") != "True":
            out.append(f"  condition {c['type']}={c['status']}: {short(c.get('message') or c.get('reason') or '', 200)}")
    for kind in ("initContainerStatuses", "containerStatuses"):
        for cs in st.get(kind) or []:
            state = cs.get("state") or {}
            sname = next(iter(state), "?")
            detail = state.get(sname) or {}
            last = (cs.get("lastState") or {}).get("terminated") or {}
            out.append(f"  {'init ' if kind.startswith('init') else ''}container {cs['name']}: {sname} {detail.get('reason', '')} "
                       f"ready={cs.get('ready')} restarts={cs.get('restartCount', 0)} image {cs.get('image', '').split('@')[0]}"
                       + (f" | {short(detail.get('message', ''), 200)}" if detail.get('message') else "")
                       + (f" | last terminated {last.get('reason')} exit {last.get('exitCode')} at {last.get('finishedAt')}" if last else "")
                       + (" (exit 137 = killed by a signal; an out-of-memory kill only if the reason is OOMKilled)"
                          if last.get("exitCode") == 137 and last.get("reason") != "OOMKilled" else ""))
    for c in p["spec"].get("containers", []):
        r = c.get("resources") or {}
        out.append(f"  resources {c['name']}: requests {r.get('requests', {})} limits {r.get('limits', {})}")
    evs = items(f"/api/v1/namespaces/{namespace}/events", {"fieldSelector": f"involvedObject.name={pod}"})
    evs.sort(key=lambda e: e.get("lastTimestamp") or e.get("eventTime") or "", reverse=True)
    for e in evs[:10]:
        out.append(f"  event {e.get('type')} {e.get('reason')} (x{e.get('count') or 1}): {short(e.get('message', ''), 200)}")
    return "\n".join(out)


def pod_logs(namespace, pod, container="", previous=False, tail=60):
    if not container:
        p = hub_get(f"/api/v1/namespaces/{namespace}/pods/{pod}")
        names = [c["name"] for c in p["spec"].get("containers", [])]
        if len(names) > 1:
            notready = [cs["name"] for cs in (p.get("status") or {}).get("containerStatuses") or [] if not cs.get("ready")]
            container = notready[0] if notready else names[0]
        elif names:
            container = names[0]
    params = {"tailLines": str(min(int(tail), 200)), "container": container}
    if previous:
        params["previous"] = "true"
    try:
        text = hub_get(f"/api/v1/namespaces/{namespace}/pods/{pod}/log", params, raw=True)
    except urllib.error.HTTPError as e:
        return f"No log ({e.code}): {short(e.read().decode(errors='replace'), 300)}"
    text = text[-(MAX_TOOL_CHARS - 200):]
    return f"Last lines of {namespace}/{pod} container {container}{' (previous run)' if previous else ''}:\n{text}"


def workloads(namespace):
    out = []
    for plural in ("deployments", "statefulsets", "daemonsets"):
        for w in items(f"/apis/apps/v1/namespaces/{namespace}/{plural}"):
            st = w.get("status") or {}
            if plural == "daemonsets":
                want, ready = st.get("desiredNumberScheduled", 0), st.get("numberReady", 0)
            else:
                want, ready = (w.get("spec") or {}).get("replicas", 1), st.get("readyReplicas", 0) or 0
            flag = "" if ready >= want else "  <-- NOT READY"
            out.append(f"{plural[:-1]} {w['metadata']['name']}: {ready}/{want} ready{flag}")
    return "\n".join(out) or f"No deployment, statefulset or daemonset in {namespace}"


def machine_config_pools():
    out = []
    for m in items("/apis/machineconfiguration.openshift.io/v1/machineconfigpools"):
        st = m.get("status") or {}
        line = (f"{m['metadata']['name']}: machines {st.get('machineCount')}, ready {st.get('readyMachineCount')}, "
                f"updated {st.get('updatedMachineCount')}, degraded {st.get('degradedMachineCount')}")
        for t in ("Updated", "Updating", "Degraded"):
            s, msg = cond(m, t)
            line += f", {t}={s}"
            if (t != "Updated" and s == "True") and msg:
                line += f" ({short(msg, 200)})"
        out.append(line)
    return "\n".join(out) or "No MachineConfigPool"


def operators():
    rows, total = [], 0
    for c in items("/apis/operators.coreos.com/v1alpha1/clusterserviceversions"):
        if ((c["metadata"].get("labels") or {}).get("olm.copiedFrom")):
            continue                                  # copies of AllNamespaces operators in every namespace
        total += 1
        st = c.get("status") or {}
        line = f"{c['metadata']['namespace']}/{c['metadata']['name']}: {st.get('phase')}"
        if st.get("phase") != "Succeeded":
            line += f" {st.get('reason', '')}: {short(st.get('message', ''), 200)}  <-- PROBLEM"
        rows.append(line)
    rows.sort(key=lambda r: "PROBLEM" not in r)
    return f"{total} operators (CSV):\n" + "\n".join(rows)


def acm_status():
    out = []
    for m in items("/apis/operator.open-cluster-management.io/v1/multiclusterhubs"):
        st = m.get("status") or {}
        out.append(f"MultiClusterHub {m['metadata']['namespace']}/{m['metadata']['name']}: phase {st.get('phase')}, "
                   f"version {st.get('currentVersion')}" + (f" | {short(cond(m, 'Complete')[1], 200)}" if st.get("phase") != "Running" else ""))
    for c in items("/apis/cluster.open-cluster-management.io/v1/managedclusters"):
        a, am = cond(c, "ManagedClusterConditionAvailable")
        j, _ = cond(c, "ManagedClusterJoined")
        ver = (c["metadata"].get("labels") or {}).get("openshiftVersion", "?")
        out.append(f"ManagedCluster {c['metadata']['name']}: Available={a} Joined={j} OpenShift {ver}"
                   + (f" | {short(am, 160)}" if a != "True" and am else ""))
    pols = items("/apis/policy.open-cluster-management.io/v1/policies")
    roots = [p for p in pols if "policy.open-cluster-management.io/root-policy" not in (p["metadata"].get("labels") or {})]
    nc = []
    for p in roots:
        st = p.get("status") or {}
        if st.get("compliant") not in (None, "Compliant"):
            clusters = [s.get("clustername") for s in st.get("status") or [] if s.get("compliant") != "Compliant"]
            nc.append(f"  {p['metadata']['namespace']}/{p['metadata']['name']}: {st.get('compliant')} on {', '.join(filter(None, clusters)) or '?'}"
                      f" (remediation {p['spec'].get('remediationAction')}, disabled={p['spec'].get('disabled', False)})")
    out.append(f"Policies: {len(roots)} root policies, not compliant: {len(nc)}")
    out += nc[:25]
    return "\n".join(out) or "ACM is not installed on this hub"


def argocd_apps():
    out = []
    for a in items("/apis/argoproj.io/v1alpha1/applications"):
        st = a.get("status") or {}
        sync, health = (st.get("sync") or {}).get("status"), (st.get("health") or {}).get("status")
        line = f"{a['metadata']['namespace']}/{a['metadata']['name']}: sync {sync}, health {health}"
        if sync != "Synced" or health != "Healthy":
            msgs = [short(c.get("message", ""), 200) for c in st.get("conditions") or []]
            line += (" | " + " | ".join(msgs[:2])) if msgs else ""
        out.append(line)
    return "\n".join(out) or "No Argo CD Application"


def model_serving():
    out = []
    for s in items("/apis/serving.kserve.io/v1beta1/inferenceservices"):
        ns, name = s["metadata"]["namespace"], s["metadata"]["name"]
        r, m = cond(s, "Ready")
        out.append(f"InferenceService {ns}/{name}: Ready={r}, URL {(s.get('status') or {}).get('url', '-')}"
                   + (f" | {short(m, 200)}" if r != "True" and m else ""))
        for p in items(f"/api/v1/namespaces/{ns}/pods", {"labelSelector": f"serving.kserve.io/inferenceservice={name}"}):
            cs = (p.get("status") or {}).get("containerStatuses") or []
            gpu = sum(int((c.get("resources") or {}).get("limits", {}).get("nvidia.com/gpu", 0)) for c in p["spec"].get("containers", []))
            out.append(f"  pod {p['metadata']['name']}: {p['status'].get('phase')}, {sum(1 for c in cs if c.get('ready'))}/{len(cs)} containers ready, "
                       f"restarts {sum(c.get('restartCount', 0) for c in cs)}, GPU {gpu}, age {age(p['metadata'].get('creationTimestamp'))}"
                       + (f", problem: {pod_problem(p)}" if pod_problem(p) else ""))
    return "\n".join(out) or "No InferenceService"


def fn(name, desc, props=None, required=None):
    return {"type": "function", "function": {"name": name, "description": desc,
            "parameters": {"type": "object", "properties": props or {}, "required": required or []}}}


NS = {"type": "string", "description": "namespace; empty for all namespaces"}
TOOLS = [
    fn("cluster_overview", "Overall state of the hub: OpenShift version and update status, nodes, count of unhealthy ClusterOperators and of pods with a problem. Start here."),
    fn("cluster_operators", "ClusterOperators with their Available/Progressing/Degraded conditions and messages.",
       {"unhealthy_only": {"type": "boolean", "description": "only the unhealthy ones (default true)"}}),
    fn("problem_pods", "Pods that need attention (CrashLoopBackOff, ImagePullBackOff, Pending, Failed, restarting, not ready).", {"namespace": NS}),
    fn("warning_events", "Warning events of the last minutes (default 60), newest first, deduplicated. History, not current state.",
       {"namespace": NS, "limit": {"type": "integer"}, "minutes": {"type": "integer"}}),
    fn("pod_details", "Status, containers, restarts, last termination, resources and events of one pod.",
       {"namespace": {"type": "string"}, "pod": {"type": "string"}}, ["namespace", "pod"]),
    fn("pod_logs", "Last lines of the log of a container of a pod; previous=true for the run before the last restart.",
       {"namespace": {"type": "string"}, "pod": {"type": "string"}, "container": {"type": "string"},
        "previous": {"type": "boolean"}, "tail": {"type": "integer"}}, ["namespace", "pod"]),
    fn("workloads", "Deployments, StatefulSets and DaemonSets of a namespace with ready/desired replicas.",
       {"namespace": {"type": "string"}}, ["namespace"]),
    fn("machine_config_pools", "MachineConfigPools: updated, updating, degraded machines."),
    fn("operators", "Installed operators (ClusterServiceVersions) and their phase; problems first."),
    fn("acm_status", "Red Hat Advanced Cluster Management: MultiClusterHub, managed clusters, non-compliant policies."),
    fn("argocd_apps", "Argo CD Applications (OpenShift GitOps): sync and health status."),
    fn("model_serving", "OpenShift AI InferenceServices of the hub, whether they are Ready, and their pods."),
]
FUNCS = {"cluster_overview": cluster_overview, "cluster_operators": cluster_operators, "problem_pods": problem_pods,
         "warning_events": warning_events, "pod_details": pod_details, "pod_logs": pod_logs, "workloads": workloads,
         "machine_config_pools": machine_config_pools, "operators": operators, "acm_status": acm_status,
         "argocd_apps": argocd_apps, "model_serving": model_serving}


def run_tool(name, args):
    f = FUNCS.get(name)
    if not f:
        return f"Unknown tool {name}"
    try:
        allowed = f.__code__.co_varnames[:f.__code__.co_argcount]
        res = f(**{k: v for k, v in (args or {}).items() if k in allowed and v not in (None, "")})
    except urllib.error.HTTPError as e:
        res = f"Error {e.code} from the API of the hub: {short(e.read().decode(errors='replace'), 300)}"
    except Exception as e:  # a tool error goes back to the model, not to the user as a crash
        res = f"Error: {type(e).__name__}: {short(e, 300)}"
    return res if len(res) <= MAX_TOOL_CHARS else res[:MAX_TOOL_CHARS] + "\n...(truncated)"


# ---------------------------------------------------------------- the model
SYSTEM = f"""You are the troubleshooting assistant of the OpenShift hub cluster "{HUB_NAME}": a Single Node OpenShift 5.0 that runs
Red Hat Advanced Cluster Management (GitOps ZTP of the spokes), OpenShift GitOps (Argo CD), TALM, OpenShift AI (it serves you
on its GPU) and the NVIDIA GPU Operator. You run on a spoke and you have read-only tools on the API of the hub.
Rules:
- Call tools to get facts before you answer; never invent names, versions, numbers or messages.
- Name the resources you looked at (namespace/name).
- You cannot change anything: suggest oc commands for the administrator, read-only ones first, then the fix, and say when a fix is risky.
- Never suggest editing a resource that an operator owns (the Deployments of OpenShift and of the operators, their images):
  the operator puts it back. Fix the cause, or the custom resource of the operator. Use oc syntax: oc -n <namespace> <verb> <kind> <name>.
- Current state wins over history: conditions, Ready, phases tell what is wrong now; events only tell what happened.
  An event about an object that is now Ready, or that no longer exists, is not a current problem: say it was transient.
- Old installer-* and revision-pruner-* pods in Error or Completed are normal on OpenShift. A Failed/Evicted pod whose
  Deployment has its replicas ready is a leftover of a past eviction (it can be deleted), not an outage.
- You are in a conversation with the operator: use what was said before, and ask a short question back when the
  request is too vague to choose a tool.
- Be concise. Findings first, then the likely cause, then the next steps."""

CHECK_PROMPT = """Here are facts collected from the hub just now. Write a short health report of the hub:
1. Overall status in one line: Healthy, Degraded or Down.
2. Problems, most serious first, each with its evidence (resource and message) and its likely cause.
3. Next steps: oc commands to investigate or to fix (read-only first).
Use only these facts. Rate from the current state (ClusterVersion, ClusterOperators, nodes, pods, ACM, Argo CD,
InferenceServices); warning events are history and alone do not make the hub Degraded. If everything is healthy,
say so in two sentences, and mention the leftovers to clean up if any."""

HEALTH_CHECK = [("cluster_overview", {}), ("cluster_operators", {}), ("problem_pods", {}), ("warning_events", {"limit": 12, "minutes": 30}),
                ("machine_config_pools", {}), ("operators", {}), ("acm_status", {}), ("argocd_apps", {}), ("model_serving", {})]


def llm_stream(messages, tools=None):
    body = {"model": MODEL, "messages": messages, "stream": True, "temperature": 0.1, "max_tokens": 1500,
            "stream_options": {"include_usage": True}}
    if tools:
        body["tools"], body["tool_choice"] = tools, "auto"
    req = urllib.request.Request(LLM_URL + "/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + llm_key(), "Content-Type": "application/json"})
    with urllib.request.urlopen(req, context=LLM_CTX, timeout=300) as r:
        for line in r:
            line = line.strip()
            if not line.startswith(b"data:"):
                continue
            data = line[5:].strip()
            if data == b"[DONE]":
                break
            yield json.loads(data)


def trim(messages):
    """Keep the conversation under MAX_CONTEXT_CHARS: shorten the oldest tool results first."""
    def size():
        return sum(len(m.get("content") or "") + len(json.dumps(m.get("tool_calls") or "")) for m in messages)
    for m in messages:
        if size() <= MAX_CONTEXT_CHARS:
            break
        if m["role"] == "tool" and len(m["content"]) > 400:
            m["content"] = m["content"][:400] + "\n...(older result shortened)"


def answer(messages, emit, use_tools=True):
    """The loop of tool calls: stream the text, run the tools the model asks for, until it answers."""
    stats = {"tokens": 0, "tools": 0, "start": time.time(), "first": None}
    for _ in range(MAX_ROUNDS if use_tools else 1):
        content, calls = "", {}
        for chunk in llm_stream(messages, TOOLS if use_tools else None):
            if chunk.get("usage"):
                stats["tokens"] += chunk["usage"].get("completion_tokens", 0)
            for ch in chunk.get("choices") or []:
                d = ch.get("delta") or {}
                if d.get("content"):
                    if stats["first"] is None:
                        stats["first"] = time.time() - stats["start"]
                    content += d["content"]
                    emit({"type": "token", "text": d["content"]})
                for tc in d.get("tool_calls") or []:
                    c = calls.setdefault(tc.get("index", 0), {"id": "", "name": "", "args": ""})
                    c["id"] = tc.get("id") or c["id"]
                    f = tc.get("function") or {}
                    c["name"] += f.get("name") or ""
                    c["args"] += f.get("arguments") or ""
        if not calls:
            return stats
        tool_calls = [{"id": c["id"] or f"call_{i}", "type": "function",
                       "function": {"name": c["name"], "arguments": c["args"] or "{}"}} for i, c in sorted(calls.items())]
        messages.append({"role": "assistant", "content": content or None, "tool_calls": tool_calls})
        for tc in tool_calls:
            try:
                args = json.loads(tc["function"]["arguments"] or "{}")
            except json.JSONDecodeError:
                args = {}
            emit({"type": "step", "tool": tc["function"]["name"], "args": args})
            t = time.time()
            res = run_tool(tc["function"]["name"], args)
            stats["tools"] += 1
            emit({"type": "result", "tool": tc["function"]["name"], "text": res, "seconds": round(time.time() - t, 2)})
            messages.append({"role": "tool", "tool_call_id": tc["id"], "content": res})
        trim(messages)
    emit({"type": "token", "text": f"\n\n(stopped after {MAX_ROUNDS} rounds of tool calls)"})
    return stats


def run(req, emit):
    history = [{"role": m["role"], "content": str(m["content"])[:3000]} for m in req.get("history") or []
               if m.get("role") in ("user", "assistant") and m.get("content")][-10:]
    if req.get("mode") == "check":
        facts = []
        for name, args in HEALTH_CHECK:
            emit({"type": "step", "tool": name, "args": args})
            t = time.time()
            res = run_tool(name, args)
            emit({"type": "result", "tool": name, "text": res, "seconds": round(time.time() - t, 2)})
            facts.append(f"## {name}\n{res[:3500]}")
        messages = [{"role": "system", "content": SYSTEM},
                    {"role": "user", "content": CHECK_PROMPT + "\n\n" + "\n\n".join(facts)}]
        return answer(messages, emit, use_tools=False)
    messages = [{"role": "system", "content": SYSTEM}] + history + [{"role": "user", "content": req.get("question", "")}]
    return answer(messages, emit)


# ---------------------------------------------------------------- web
PAGE = r"""<!doctype html><html><head><meta charset="utf-8"><title>Hub troubleshooter</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
html,body{height:100%;margin:0}
body{display:flex;flex-direction:column;font-family:"Red Hat Text",system-ui,sans-serif;background:#f2f2f2;color:#151515}
header{background:#151515;color:#fff;padding:12px 24px;display:flex;align-items:center;gap:14px;flex:none}
header h1{font-size:20px;margin:0;font-weight:500} header .sub{color:#c7c7c7;font-size:13px}
.pill{font-size:12px;padding:3px 10px;border-radius:12px;background:#444} .ok{background:#3e8635} .ko{background:#c9190b}
#thread{flex:1;overflow-y:auto}
.wrap{max-width:1000px;margin:0 auto;padding:0 16px}
.row{display:flex;margin:12px 0} .row.op{justify-content:flex-end}
.bubble{max-width:86%;padding:10px 14px;border-radius:12px;background:#fff;box-shadow:0 1px 2px #0002;line-height:1.45}
.op .bubble{background:#0066cc;color:#fff;border-bottom-right-radius:3px}
.ai .bubble{border-bottom-left-radius:3px;border-left:4px solid #3e8635;min-width:40%}
.who{font-size:11px;color:#6a6e73;margin-bottom:4px} .op .who{color:#d2e6ff}
.step{font-size:12.5px;margin:2px 0} .step summary{cursor:pointer;color:#6a6e73;list-style:none} .step summary::-webkit-details-marker{display:none}
pre{white-space:pre-wrap;background:#f5f5f5;padding:8px;border-radius:4px;font-size:12px;max-height:300px;overflow:auto;margin:6px 0}
.answer pre{max-height:none;background:#f0f0f0} .answer code{background:#f0f0f0;padding:1px 4px;border-radius:3px;font-size:12.5px}
.answer ul{margin:4px 0;padding-left:20px} .note{border-left:3px solid #f0ab00;background:#fdf7e7;padding:6px 10px;margin:6px 0}
.typing:after{content:"\258D";animation:blink 1s steps(2) infinite;color:#3e8635} @keyframes blink{50%{opacity:0}}
.stats{font-size:11.5px;color:#6a6e73;margin-top:8px}
footer{background:#fff;border-top:1px solid #d2d2d2;padding:10px 0;flex:none}
.chips{margin-bottom:8px} .chips span{display:inline-block;margin:0 6px 6px 0;padding:4px 10px;border:1px solid #0066cc;color:#0066cc;border-radius:14px;font-size:13px;cursor:pointer;background:#fff}
.inputbar{display:flex;gap:8px;align-items:flex-end}
textarea{flex:1;font:inherit;padding:10px;border:1px solid #8a8d90;border-radius:6px;height:46px;resize:vertical}
button{font:inherit;border:0;border-radius:6px;padding:11px 16px;background:#0066cc;color:#fff;cursor:pointer;white-space:nowrap}
button.check{background:#3e8635} button.ghost{background:#fff;color:#0066cc;border:1px solid #0066cc} button:disabled{opacity:.5;cursor:default}
</style></head><body>
<header><div><h1>Hub troubleshooter</h1><div class="sub">Chat with Qwen3 4B, served by OpenShift AI on the GPU of the hub &middot; read-only access to the API of HUBNAME &middot; running on this spoke</div></div>
<span style="flex:1"></span><span id="api" class="pill">hub API</span><span id="llm" class="pill">model</span><span class="sub" id="user"></span></header>
<div id="thread"><div class="wrap" id="msgs"></div></div>
<footer><div class="wrap">
<div class="chips" id="chips">
<span>Diagnose the pods that have a problem</span><span>Are all ClusterOperators healthy?</span>
<span>Is ACM healthy and are the managed clusters available?</span><span>Diagnose Argo CD and the GitOps applications</span>
<span>Is the GPU model of the hub ready? Check its pod</span><span>What happened on the hub in the last hour?</span></div>
<div class="inputbar"><textarea id="q" placeholder="Ask for a diagnosis of the hub...  (Enter to send, Shift+Enter for a new line)"></textarea>
<button id="send">Send</button><button id="check" class="check">Health check</button><button id="new" class="ghost">New conversation</button></div>
</div></footer>
<script>
const msgs = document.getElementById('msgs'), thread = document.getElementById('thread'), q = document.getElementById('q');
let history = [], busy = false, me = 'Operator';
const WELCOME = 'Hello. I diagnose the OpenShift hub <b>HUBNAME</b> for you: I read its state through its API (read only) ' +
  'and explain what I find. Ask a question, follow up on my answers, or start with a <b>health check</b>.';
function esc(s) { return s.replace(/[&<>]/g, c => ({'&': '&amp;', '<': '&lt;', '>': '&gt;'}[c])); }
function md(s) {
  const blocks = [];
  s = esc(s).replace(/```[a-zA-Z]*\n?([\s\S]*?)(```|$)/g, (m, c) => { blocks.push(c); return '\u0000' + (blocks.length - 1) + '\u0000'; });
  s = s.replace(/`([^`\n]+)`/g, '<code>$1</code>').replace(/\*\*([^*\n]+)\*\*/g, '<b>$1</b>').replace(/^#{1,6} (.*)$/gm, '<b>$1</b>');
  s = s.replace(/(^|\n)((?:[-*] .*(?:\n|$))+)/g, (m, p, list) => p + '<ul>' + list.trim().split('\n').map(l => '<li>' + l.replace(/^[-*] /, '') + '</li>').join('') + '</ul>');
  s = s.replace(/^&gt; ?(.*)$/gm, '<div class="note">$1</div>');
  s = s.replace(/\n/g, '<br>').replace(/<\/(ul|div)><br>/g, '</$1>');
  s = s.replace(/(<br>)*(\u0000\d+\u0000)(<br>)*/g, '$2');
  return s.replace(/\u0000(\d+)\u0000/g, (m, i) => '<pre>' + blocks[i] + '</pre>');
}
function scroll() { thread.scrollTop = thread.scrollHeight; }
function bubble(cls, who, html) {
  const r = document.createElement('div'); r.className = 'row ' + cls;
  const b = document.createElement('div'); b.className = 'bubble';
  b.innerHTML = '<div class="who">' + esc(who) + '</div>' + (html || '');
  r.append(b); msgs.append(r); scroll(); return b;
}
function reset() { history = []; msgs.innerHTML = ''; bubble('ai', 'Assistant', WELCOME); }
function setBusy(v) { busy = v; document.querySelectorAll('button').forEach(b => b.disabled = v); }
async function go(mode, question) {
  if (busy) return; setBusy(true);
  const label = mode === 'check' ? 'Run a health check of the hub' : question;
  bubble('op', me, esc(label).replace(/\n/g, '<br>'));
  const b = bubble('ai', 'Assistant');
  const steps = document.createElement('div'), ans = document.createElement('div'), st = document.createElement('div');
  ans.className = 'answer typing'; st.className = 'stats'; b.append(steps, ans, st);
  let text = '';
  try {
    const r = await fetch('api/run', {method: 'POST', headers: {'Content-Type': 'application/json'},
                                      body: JSON.stringify({mode, question, history})});
    const rd = r.body.getReader(), dec = new TextDecoder(); let buf = '';
    for (;;) {
      const {done, value} = await rd.read(); if (done) break;
      buf += dec.decode(value, {stream: true}); let i;
      while ((i = buf.indexOf('\n\n')) >= 0) {
        const line = buf.slice(0, i); buf = buf.slice(i + 2);
        if (!line.startsWith('data:')) continue;
        const e = JSON.parse(line.slice(5));
        if (e.type === 'step') {
          const d = document.createElement('details'); d.className = 'step';
          d.dataset.label = esc(e.tool) + (Object.keys(e.args || {}).length ? ' ' + esc(JSON.stringify(e.args)) : '');
          d.innerHTML = '<summary>&#128270; checking ' + d.dataset.label + ' &hellip;</summary>'; steps.append(d);
        } else if (e.type === 'result') {
          const d = steps.lastElementChild;
          d.querySelector('summary').innerHTML = '&#10003; checked ' + d.dataset.label + ' <span style="color:#8a8d90">(' + e.seconds + ' s, click to see)</span>';
          d.insertAdjacentHTML('beforeend', '<pre>' + esc(e.text) + '</pre>');
        } else if (e.type === 'token') { text += e.text; ans.innerHTML = md(text); }
        else if (e.type === 'done') { st.textContent = e.stats; }
        else if (e.type === 'error') { ans.insertAdjacentHTML('beforeend', '<p style="color:#c9190b">' + esc(e.text) + '</p>'); }
        scroll();
      }
    }
  } catch (err) { ans.insertAdjacentHTML('beforeend', '<p style="color:#c9190b">' + esc(String(err)) + '</p>'); }
  ans.classList.remove('typing'); scroll();
  if (text) { history.push({role: 'user', content: label}, {role: 'assistant', content: text}); history = history.slice(-10); }
  setBusy(false); q.focus();
}
document.getElementById('send').onclick = () => { const v = q.value.trim(); if (v) { q.value = ''; go('ask', v); } };
document.getElementById('check').onclick = () => go('check', '');
document.getElementById('new').onclick = () => { if (!busy) reset(); };
q.addEventListener('keydown', e => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); document.getElementById('send').click(); } });
document.querySelectorAll('#chips span').forEach(c => c.onclick = () => go('ask', c.textContent));
reset(); q.focus();
fetch('healthz').then(r => r.json()).then(h => {
  for (const k of ['api', 'llm']) {
    const el = document.getElementById(k); el.classList.add(h[k].ok ? 'ok' : 'ko'); el.title = h[k].detail;
    el.textContent = (k === 'api' ? 'hub API ' : 'model ') + (h[k].ok ? 'OK' : 'KO');
  }
  if (h.user) { me = h.user; document.getElementById('user').textContent = 'logged in as ' + h.user; }
});
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *a):
        print(f"{self.address_string()} {fmt % a}", flush=True)

    def send(self, code, body, ctype):
        data = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urllib.parse.urlparse(self.path).path
        if path in ("/", "/index.html"):
            self.send(200, PAGE.replace("HUBNAME", HUB_NAME), "text/html; charset=utf-8")
        elif path == "/healthz":
            h = {"user": self.headers.get("X-Forwarded-User", "")}
            try:
                v = hub_get("/version", timeout=5)
                h["api"] = {"ok": True, "detail": f"{HUB_API} Kubernetes {v.get('gitVersion')}"}
            except Exception as e:
                h["api"] = {"ok": False, "detail": short(e, 200)}
            try:
                req = urllib.request.Request(LLM_URL + "/models", headers={"Authorization": "Bearer " + llm_key()})
                with urllib.request.urlopen(req, context=LLM_CTX, timeout=5) as r:
                    ids = [m["id"] for m in json.load(r)["data"]]
                h["llm"] = {"ok": MODEL in ids, "detail": f"{LLM_URL} models {ids}"}
            except Exception as e:
                h["llm"] = {"ok": False, "detail": short(e, 200)}
            self.send(200, json.dumps(h), "application/json")
        else:
            self.send(404, "not found", "text/plain")

    def do_POST(self):
        if urllib.parse.urlparse(self.path).path != "/api/run":
            return self.send(404, "not found", "text/plain")
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0)) or 0) or b"{}")
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        def emit(event):
            self.wfile.write(b"data: " + json.dumps(event).encode() + b"\n\n")
            self.wfile.flush()
        user = self.headers.get("X-Forwarded-User", "-")
        print(f"request from {user}: {req.get('mode')} {short(req.get('question', ''), 120)}", flush=True)
        try:
            s = run(req, emit)
            dt = time.time() - s["start"]
            emit({"type": "done", "stats": f"{s['tools']} tool call(s), {s['tokens']} tokens, first token after "
                  f"{(s['first'] or 0):.2f} s, {dt:.1f} s in total, model {MODEL} on the GPU of the hub"})
        except Exception as e:
            traceback.print_exc()
            emit({"type": "error", "text": f"{type(e).__name__}: {short(e, 300)}"})


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    print(f"hub troubleshooter on :{PORT}, hub API {HUB_API}, model {MODEL} at {LLM_URL}", flush=True)
    Server(("", PORT), Handler).serve_forever()
