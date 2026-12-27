#!/usr/bin/env python3
"""Checks everything a spoke needs BEFORE its pull request is merged: a mistake found here costs a second, found by the
installation it costs an hour. Read only. Each check comes from a problem already met on this lab.

Usage: scripts/spoke-preflight.py <spoke>       (on the spokes host; exit code = number of KO)
Checks: the rendered ClusterInstance, its release, its labels (a generator for each), MAC and IP addresses (the VM, no
double in the lab), DNS, the BMC with its password, the Secrets, the memory of the host of the VM.
Variables: KUBE_DIR (/opt/assisted-installer-deepdive/kube), BMC_PASSWORD_FILE (/etc/sushy/bmc-password)
"""
import collections, json, os, re, socket, subprocess, sys
import yaml

if len(sys.argv) != 2 or sys.argv[1].startswith("-"):
    sys.exit(__doc__)
S = sys.argv[1]
ZTP = os.path.realpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
os.chdir(ZTP)
KUBE = os.environ.get("KUBE_DIR", "/opt/assisted-installer-deepdive/kube")
PWFILE = os.environ.get("BMC_PASSWORD_FILE", "/etc/sushy/bmc-password")
MAC = re.compile(r"(?:[0-9a-f]{2}:){5}[0-9a-f]{2}", re.I)
ko = 0


def out(level, text, fix=""):
    global ko
    ko += level == "KO"
    print(f"  {level:<5} {text}" + (f"; fix: {fix}" if fix else ""), flush=True)


def check(good, text, bad, fix=""):
    out("OK", text) if good else out("KO", bad, fix)
    return good


def sh(*cmd, data=None, timeout=20):
    try:
        r = subprocess.run(cmd, input=data, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout.strip(), r.stderr.strip()
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"


def hub(*a):
    return sh("oc", "--kubeconfig", f"{KUBE}/config-hub-cluster", "--request-timeout=10s", *a)


def render(path):
    rc, o, e = sh("oc", "kustomize", path)
    if rc:
        return None, e
    return [d for d in yaml.safe_load_all(o) if d], ""


def active_lines(path):
    with open(path) as f:
        return [l.split("#", 1)[0].rstrip() for l in f if l.split("#", 1)[0].strip()]


print(f"== Git: siteconfig/{S}")
if not os.path.isdir(f"siteconfig/{S}"):
    out("KO", f"no folder siteconfig/{S}", "copy the closest spoke (spoke04: one NIC, GPU; spoke03: bond, VLAN; hci01: three nodes)")
    sys.exit(1)
docs, err = render(f"siteconfig/{S}")
ci = next((d for d in docs or [] if d.get("kind") == "ClusterInstance"), None)
if not check(ci, "renders, with a ClusterInstance", f"does not render a ClusterInstance {err[:300]}"):
    sys.exit(1)
spec = ci["spec"]
nodes = spec["nodes"]
check(spec["clusterName"] == S == ci["metadata"]["namespace"], f"name and namespace {S}", "clusterName or namespace is not the name of the folder")
listed = any(l.strip() == f"- {S}" for l in active_lines("siteconfig/kustomization.yaml"))
out("OK" if listed else "WARN", f"{'listed' if listed else 'not listed'} in siteconfig/kustomization.yaml", "" if listed else f"add '- {S}': without it Argo CD ignores the folder")
sets = [d["metadata"]["name"] for d in yaml.safe_load_all(open("siteconfig/clusterimagesets.yaml")) if d]
check(spec["clusterImageSetNameRef"] in sets, f"release {spec['clusterImageSetNameRef']}", f"release {spec['clusterImageSetNameRef']} not in siteconfig/clusterimagesets.yaml ({', '.join(sets)})")
used = [m.group(1) for l in active_lines("policies/kustomization.yaml") if (m := re.match(r"\s*- (\S+\.yaml)$", l))]
text = "\n".join("\n".join(active_lines(f"policies/{f}")) for f in used if os.path.exists(f"policies/{f}"))
# Labels read by the Placements of the workloads (Argo CD), not by the policies
rest = "\n".join("\n".join(active_lines(os.path.join(d, f))) for d, _, fs in os.walk("deployment") for f in fs if f.endswith(".yaml"))
rest += "\n".join("\n".join(active_lines(os.path.join(d, f))) for top in ("workloads", "demos", "waas") for d, _, fs in os.walk(top) for f in fs if f.endswith(".yaml"))
for k, v in ((spec.get("extraLabels") or {}).get("ManagedCluster") or {}).items():
    if k.startswith("ztp-"):
        if k in rest and k not in text:
            out("OK", f"label {k}={v}: read by a Placement of the workloads")
            continue
        check(re.search(rf"^\s*{re.escape(k)}: *[\"']?{re.escape(str(v))}[\"']?$", text, re.M), f"label {k}={v}: a generator of policies/ selects it",
              f"label {k}={v}: no active generator of policies/ selects it, the spoke would get no policy", "policies/kustomization.yaml")

rc, o, _ = hub("get", "managedcluster", S, "-o", "json")
joined = rc == 0 and any(c["type"] == "ManagedClusterJoined" and c["status"] == "True" for c in json.loads(o)["status"].get("conditions", []))
if joined:
    out("INFO", "this spoke is already installed: VM state, free address and memory are not checked")

print("== Addresses: no double in the lab")
macs, ips = collections.defaultdict(set), collections.defaultdict(set)
for c in sorted(os.listdir("siteconfig")):
    f = f"siteconfig/{c}/network.yaml"
    for f in [x for x in (f, f"siteconfig/{c}/clusterinstance.yaml") if os.path.exists(x)]:
        t = "\n".join(active_lines(f))
        for m in MAC.findall(t):
            macs[m.lower()].add(c)
        for m in re.findall(r"\bip: *[\"']?(\d+\.\d+\.\d+\.\d+)", t):
            ips[m].add(c)
for f in os.listdir("lab/terraform/spoke"):
    if f.endswith(".tfvars"):
        for m in MAC.findall("\n".join(active_lines(f"lab/terraform/spoke/{f}"))):
            macs[m.lower()].add(re.sub(r"-node\d+$", "", f[:-7]))
active = {l.strip()[2:] for l in active_lines("siteconfig/kustomization.yaml") if l.strip().startswith("- ")}
double = [(a, c - {S}) for d in (macs, ips) for a, c in d.items() if S in c and len(c) > 1]
now = [f"{a} ({', '.join(sorted(c))})" for a, c in double if c & active]
later = [f"{a} ({', '.join(sorted(c))})" for a, c in double if not c & active]
check(not now, f"{sum(S in c for c in macs.values())} MAC and {sum(S in c for c in ips.values())} IP addresses, none of a cluster that is in service", f"already used: {'; '.join(now)}", "choose others")
if later:
    out("WARN", f"shared with a cluster that is not in service: {'; '.join(later)}", "never run both at the same time, or choose others")


def node_ip(n):
    for i in (((n.get("nodeNetwork") or {}).get("config") or {}).get("interfaces") or []):
        for a in ((i.get("ipv4") or {}).get("address") or []):
            if any(in_net(a["ip"], m["cidr"]) for m in spec.get("machineNetwork") or []):
                return a["ip"]
    return ""


def in_net(ip, cidr):
    import ipaddress
    return ipaddress.ip_address(ip) in ipaddress.ip_network(cidr, strict=False)


def first(v, default):
    v = v[0] if v else default
    return v.get("ip", "") if isinstance(v, dict) else v


print("== DNS")
base = f"{S}.{spec['baseDomain']}"
ip0 = node_ip(nodes[0])
check(ip0, f"address of {nodes[0]['hostName']} on the machine network: {ip0}", "no address of the first node on machineNetwork", f"siteconfig/{S}/network.yaml")
for name, want in ((f"api.{base}", first(spec.get("apiVIPs"), ip0)), (f"api-int.{base}", first(spec.get("apiVIPs"), ip0)), (f"test.apps.{base}", first(spec.get("ingressVIPs"), ip0))):
    try:
        got = socket.gethostbyname(name)
    except OSError:
        got = "nothing"
    check(got == want, f"{name} = {want}", f"{name} = {got}, not {want}", f"cp lab/dnsmasq-{S}.conf /etc/dnsmasq.d/ztp-{S}.conf && systemctl restart dnsmasq (host file: ask first)")

print("== Secrets on the hub (scripts/create-spoke-secrets.sh)")
for n in {"pull-secret"} | {n["bmcCredentialsName"]["name"] for n in nodes}:
    check(hub("-n", S, "get", "secret", n, "-o", "name")[0] == 0, f"Secret {n}", f"no Secret {n} in the namespace {S}", f"scripts/create-spoke-secrets.sh {S}")

local = sh("hostname", "-I")[1].split()
need = collections.Counter()
for n in nodes:
    print(f"== Machine {n['hostName']}")
    m = re.match(r"redfish-virtualmedia\+(https?://([\d.]+):\d+)(/\S+/([^/]+))$", n["bmcAddress"])
    if not check(m, f"BMC {n['bmcAddress'].split('+')[-1]}", f"BMC address not understood: {n['bmcAddress']}"):
        continue
    url, host, path, vm = m.groups()
    try:
        with open(PWFILE) as f:
            cfg = f'user = "admin:{f.read().strip()}"\n'          # on stdin: never in the arguments
        code = sh("curl", "-sL", "-m", "10", "-o", "/dev/null", "-w", "%{http_code}", "-K", "-", url + path, data=cfg)[1]
        check(code == "200", "the BMC answers, with the password of the Secret file", f"the BMC answers HTTP {code}",
              "401: another password in /etc/sushy/bmc-password of its host; 404 or 500: create the VM, then list it in lab/setup-sushy.sh (all the VMs in one call)")
    except OSError as e:
        out("KO", f"password of the BMC not readable: {e.strerror}", PWFILE)
    uri = "qemu:///system" if host in local or host == "10.17.3.1" else f"qemu+ssh://root@{host}/system"
    rc, o, e = sh("virsh", "-c", uri, "domiflist", vm)
    if not check(rc == 0, f"VM {vm} exists on {host}", f"no VM {vm} on {host}: {e[:120]}", "terraform -chdir=lab/terraform/spoke (workspace of the spoke)"):
        continue
    have = {x.lower() for x in MAC.findall(o)}
    want = {i["macAddress"].lower() for i in (n.get("nodeNetwork") or {}).get("interfaces") or []} | {n["bootMACAddress"].lower()}
    check(want <= have, f"its {len(want)} MAC addresses are those of Git", f"MAC addresses of Git not on the VM: {', '.join(sorted(want - have))}", "tfvars and network.yaml must agree")
    run = (lambda c: sh("bash", "-c", c)) if uri == "qemu:///system" else (lambda c: sh("ssh", "-n", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", f"root@{host}", c))
    iso = "assisted-image-service-multicluster-engine.apps.hub-cluster.lab.test"
    check(run(f"getent hosts {iso}")[0] == 0, f"{host} resolves the image service of the hub", f"{host} does not resolve {iso}: the BMC cannot download the discovery ISO", "README Step 88, resolved.conf.d/lab.conf")
    if joined:
        continue
    state = sh("virsh", "-c", uri, "domstate", vm)[1]
    check(state == "shut off", "VM shut off, ready for metal3", f"VM is '{state}'", f"virsh shutdown {vm}")
    kib = re.search(r"Max memory: *(\d+)", sh("virsh", "-c", uri, "dominfo", vm)[1])
    need[host] += int(kib.group(1)) // 1048576 if kib else 0
    free = run("awk '/^MemAvailable/{print int($2/1048576)}' /proc/meminfo")[1]
    if free.isdigit():
        check(int(free) >= need[host], f"memory: {free} GiB available on {host}, {need[host]} needed", f"memory: {free} GiB available on {host}, {need[host]} needed", "stop another VM or a local LLM server, after asking")
    ip = node_ip(n)
    if ip:
        check(sh("ping", "-c1", "-W1", ip)[0] != 0, f"address {ip} free", f"address {ip} already answers", "another machine has it")

print(f"== Result: {ko} KO" + ("" if ko else f": ready. Merge the pull request, refresh Argo CD, then scripts/spoke-wait.sh {S}"))
sys.exit(min(ko, 100))
