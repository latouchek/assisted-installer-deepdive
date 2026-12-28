#!/usr/bin/env python3
"""Which hosts are there, what each one can do, and what is missing on it. Nothing about a host is written in the repository:
its address, network card, storage and GPU are read on it (scripts/host-facts.py), its role is computed from them.

Usage: scripts/lab-hosts.py discover [host ...]     finds the hosts, reads them, computes the plan, writes config/lab-hosts.{json,env}
       scripts/lab-hosts.py plan                    shows the plan again
       scripts/lab-hosts.py prepare [role|host ...] [--apply [--network] [--gpu]]
                                                    what is missing on each host (default: all); --apply does it, except what cuts the
                                                    network (--network) or takes the GPU from the host at its next boot (--gpu)
       scripts/lab-hosts.py git [--write]           do the files of the spokes in Git match the plan? --write changes them (then a pull request)
Exit code: 0 nothing to do, 1 something to do, 2 a problem only a person can solve.

Hosts looked at: this one, LAB_HOSTS or the arguments, and otherwise the neighbours of the LAN whose SSH key this host already
trusts (known_hosts) and that accept its key. Nothing is scanned, no unknown host is contacted.
What must run: the hub (terraform/sno/hub.tfvars) and the spokes in service (siteconfig/kustomization.yaml, their .tfvars).
Forced choices, in config/local.env: LAB_HOSTS="a b", LAB_EXCLUDE="c", LAB_PLACE="sno-hub=a spoke03=b", LAB_GPU_VENDORS="10de 1002".
"""
import base64, concurrent.futures as cf, glob, hashlib, hmac, ipaddress, itertools, json, os, re, shlex, socket, subprocess, sys

REPO = os.path.realpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), ".."))
OUT = os.environ.get("LAB_HOSTS_FILE", f"{REPO}/config/lab-hosts.json")
SSH = ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=5"] + shlex.split(os.environ.get("LAB_SSH_OPTIONS", ""))
DEST = os.environ.get("LAB_REPO", "/opt/assisted-installer-deepdive")     # the repository, on every host


def local_env():
    r = {}
    if os.path.exists(f"{REPO}/config/local.env"):
        for l in open(f"{REPO}/config/local.env"):
            if m := re.match(r"\s*(\w+)=(.*)", l):
                r[m[1]] = " ".join(shlex.split(m[2], comments=True))
    return r


ENV = {**local_env(), **os.environ}
VENDORS = ENV.get("LAB_GPU_VENDORS", "10de 1002").split()     # NVIDIA, AMD: scripts/hub-gpu.sh installs the operator of the card it finds
POLICY_VENDOR = "10de"                                        # the policies of the spokes (ztp/policies/sno-rhoai-gpu.yaml) are for NVIDIA only


def run(cmd, data=None, timeout=60):
    try:
        r = subprocess.run(cmd, input=data, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"


# ---- 1. discovery
def trusted(ips):
    """The addresses that known_hosts holds, hashed names included."""
    r = set()
    for f in ("~/.ssh/known_hosts", "/etc/ssh/ssh_known_hosts"):
        if not os.path.exists(os.path.expanduser(f)):
            continue
        for l in open(os.path.expanduser(f)):
            names = l.split(" ", 1)[0]
            if names.startswith("|1|"):
                _, _, salt, h = names.split("|")
                r |= {i for i in ips - r if hmac.new(base64.b64decode(salt), i.encode(), hashlib.sha1).digest() == base64.b64decode(h)}
            else:
                r |= set(names.split(",")) & ips
    return r


def read_host(h, lan):
    code = open(f"{REPO}/scripts/host-facts.py").read()
    rc, o, e = run((SSH + [f"root@{h}"] if h else []) + ["python3", "-I", "-"] + ([lan] if lan else []), code)
    try:
        return {**json.loads(o), "ssh": h}
    except ValueError:
        return {"ssh": h, "error": (e.strip().splitlines() or [f"exit {rc}"])[-1]}


def discover(names):
    me = read_host("", ENV.get("LAB_LAN", ""))
    if "error" in me or not me["lan"]:
        sys.exit(f"this host cannot be read, or has no LAN address: {me.get('error', '')}")
    lan = me["lan"]["cidr"]
    names = names or ENV.get("LAB_HOSTS", "").split()
    if names:
        cand = names
    else:
        net = ipaddress.ip_network(lan)
        near = {n["dst"] for n in json.loads(run(["ip", "-j", "-4", "neigh"])[1] or "[]") if ipaddress.ip_address(n["dst"]) in net}
        known = trusted({str(i) for i in net.hosts()} if net.num_addresses <= 4096 else near)
        cand = sorted(known - {me["lan"]["address"], me["lan"]["gateway"]}, key=ipaddress.ip_address)
        if other := near - known - {me["lan"]["address"], me["lan"]["gateway"]}:
            print(f"      {len(other)} more devices on {lan}, not trusted by SSH, not contacted. One of them is a host for the lab? ssh-copy-id root@<address> first")
    # the nodes of the clusters answer on the LAN too
    out = ENV.get("LAB_EXCLUDE", "").split() + [i for c in clusters() if c != "sno-hub" for i in old_ips(c)]

    def one(h):
        try:
            socket.create_connection((h, 22), 2).close()
        except OSError:
            return {"ssh": h, "error": "off, or no SSH"}
        return read_host(h, lan)
    with cf.ThreadPoolExecutor(16) as ex:
        found = [me] + list(ex.map(one, [c for c in cand if c not in out]))
    hosts, seen = {}, set()
    for f in found:
        if "error" in f:
            print(f"      {f['ssh']}: not used, {f['error']}")
        elif f["id"] not in seen and f["lan"]:
            seen.add(f["id"])
            hosts[f["lan"]["address"]] = f
    return {"lan": me["lan"], "control": me["lan"]["address"], "hosts": hosts}


# ---- 2. what must run
def tfvars(path):
    t = "\n".join(l.split("#", 1)[0] for l in open(path))
    num = lambda k, d: int((re.findall(rf"^\s*{k}\s*=\s*(\d+)", t, re.M) or [d])[0])
    return {"memory_gib": num("memory_mib", 49152) >> 10, "vcpu": num("vcpu", 16),
            "gpu": bool(re.search(r"^\s*pci_passthrough\s*=\s*\[\s*\"", t, re.M)),
            "disk_gib": num("os_disk_gib", 120) + num("data_disk_gib", 100)}


def clusters():
    r = {"sno-hub": {**tfvars(f"{REPO}/terraform/sno/hub.tfvars"), "gpu": False, "gpu_wish": True, "vms": ["sno-hub"]}}
    for l in open(f"{REPO}/ztp/siteconfig/kustomization.yaml"):
        if m := re.match(r"^\s*- ([a-z0-9-]+)\s*(#.*)?$", l):
            fs = sorted(glob.glob(f"{REPO}/ztp/lab/terraform/spoke/{m[1]}-node*.tfvars") or glob.glob(f"{REPO}/ztp/lab/terraform/spoke/{m[1]}.tfvars"))
            if not fs:
                sys.exit(f"{m[1]}: no .tfvars in ztp/lab/terraform/spoke")
            vs = [tfvars(f) for f in fs]
            r[m[1]] = {k: sum(v[k] for v in vs) for k in ("memory_gib", "disk_gib")} | {"vcpu": max(v["vcpu"] for v in vs), "gpu": any(v["gpu"] for v in vs), "gpu_wish": False,
                       "vms": [re.search(r'^\s*name\s*=\s*"(.*?)"', open(f).read(), re.M)[1] for f in fs]}
    return r


def cards(h):
    """GPUs that can go to a VM: the supported vendor, not a part of the processor, alone in the IOMMU group (or IOMMU off: not known yet)."""
    return sorted([g for g in h["gpus"] if g["vendor"] in VENDORS and not g["root_bus"] and g["alone"]], key=lambda g: (g["bar_mib"], int(g["device"], 16)), reverse=True)


def usable(h):
    if h["os"]["appliance"] or not re.fullmatch(r"fedora|rhel|centos|rocky|almalinux|ubuntu|debian", h["os"]["id"]) or not h["os"]["name"].lower().startswith(("fedora", "red hat", "centos", "rocky", "alma", "ubuntu", "debian")):
        return f"{h['os']['appliance'] or h['os']['name']}: an appliance or an unknown system, nothing is ever installed on it"
    if not h["root"]: return "no root access"
    if not h["virtualization"]: return "no hardware virtualization: enable VT-x / AMD-V (SVM) in the BIOS"
    if h["portable"]: return "a laptop: it leaves, or sleeps"
    if h["lan"]["wifi"]: return "on Wi-Fi: a Wi-Fi card cannot be the port of a bridge"
    return ""


def storage(h):
    """The pool of the VM disks: the one in service, else the roomiest internal file system (the system one unless another has twice its space)."""
    pools = (h["libvirt"] or {}).get("pools", {})
    if (p := pools.get(ENV.get("LIBVIRT_POOL", "images"))) and p["path"]:
        return {"path": p["path"], "free_gib": p["free_gib"] or max((f["free_gib"] for f in h["filesystems"] if p["path"].startswith(f["mount"])), default=0)}
    fs = [f for f in h["filesystems"] if not f["usb"]]
    default = max((f for f in fs if "/var/lib/libvirt/images".startswith(f["mount"])), key=lambda f: len(f["mount"]))
    best = max(fs, key=lambda f: f["free_gib"])
    used = {p["path"] for p in pools.values()}
    if best["free_gib"] < 2 * default["free_gib"]:
        path = "/var/lib/libvirt/images"
        best = default
        if path in used:                          # the pool "default" of a stock libvirt is there: left alone
            path = "/var/lib/libvirt/lab-images"
    else:
        path = best["mount"].rstrip("/") + "/libvirt/images"
    return {"path": path, "free_gib": best["free_gib"]}


def reserve(h):
    return max(6, round(h["memory_gib"] * .08))       # what the host keeps for itself


def plan(d):
    need = clusters()
    lab_vms = {v for c in need.values() for v in c["vms"]}
    hosts = {}
    for a, h in d["hosts"].items():
        if why := usable(h):
            print(f"      {a} {h['hostname']}: not used, {why}")
            h["unused"] = why
        else:
            others = sum(v["memory_gib"] for n, v in ((h["libvirt"] or {}).get("vms") or {}).items() if v["running"] and n not in lab_vms)
            hosts[a] = {"free": h["memory_gib"] - reserve(h) - others, "h": h, "cards": cards(h), "disk": storage(h)["free_gib"]}
    force = dict(p.split("=") for p in ENV.get("LAB_PLACE", "").split())
    best, why = None, set()
    for combo in itertools.product(hosts, repeat=len(need)):
        put = dict(zip(need, combo))
        if any(put.get(c, "") != a for c, a in force.items() if c in need):
            continue
        score, gpu, bad = 0, {}, ""
        for a, x in hosts.items():
            here = [c for c in need if put[c] == a]
            if (m := sum(need[c]["memory_gib"] for c in here)) > x["free"]:
                bad = bad or f"{a}: {' + '.join(here)} need {m} GiB of memory, {x['free']} can be given"
            pool = list(x["cards"])
            for c in sorted(here, key=lambda c: not need[c]["gpu"]):       # the ones that cannot do without are served first
                fit = [g for g in pool if need[c]["gpu_wish"] or g["vendor"] == POLICY_VENDOR]
                if (need[c]["gpu"] or need[c]["gpu_wish"]) and fit:
                    gpu[c] = fit[0]
                    pool.remove(fit[0])
                    score += 40 if need[c]["gpu_wish"] else 0
                elif need[c]["gpu"]:
                    bad = bad or f"{a}: {c} needs an NVIDIA GPU (its policies), none is free there"
            score -= 30 * max(0, len(here) - 1)                             # one host each when possible
            score -= 20 * sum(need[c]["vcpu"] > x["h"]["cpus"] for c in here)
            score -= 25 * (sum(need[c]["disk_gib"] for c in here) / 2 > x["disk"])
            score -= 15 * ("sno-hub" in here and x["h"]["os"]["family"] == "apt")   # its installer needs coreos-installer, packaged for Fedora and RHEL
            for c in here:
                score += 1000 * any(v in ((x["h"]["libvirt"] or {}).get("vms") or {}) for v in need[c]["vms"])     # it is already there
                score += 10 * (c != "sno-hub" and a == d["control"])        # a spoke next to the scripts
        if bad:
            why.add(bad)
            continue
        # the best card for the spoke that serves the big model
        score += sum(min(9, gpu[c]["bar_mib"] >> 11) for c in gpu if need[c]["gpu"])
        if best is None or score > best[0]:
            best = (score, put, gpu)
    if not best:
        print("KO    no placement fits:")
        for w in sorted(why)[:8]:
            print(f"        {w}")
        print("      add a host, lower memory_mib in the .tfvars, or take a spoke out of ztp/siteconfig/kustomization.yaml")
        return None
    _, put, gpu = best
    return {"place": put, "gpu": {c: {"address": g["address"], "devices": g["group"] or g["functions"], "name": g["name"], "boot_display": g["boot_display"]} for c, g in gpu.items()},
            "need": need, "storage": {a: storage(d["hosts"][a]) for a in {*put.values(), d["control"]}}}


# ---- 3. addresses of the nodes: the ones of the repository when they are on this LAN, else free ones
def node_files(c):
    return [f"{REPO}/ztp/siteconfig/{c}/{f}" for f in ("clusterinstance.yaml", "network.yaml")]


def old_net(c):
    return re.search(r"machineNetwork:\s*\n(?:\s*#.*\n)*\s*- cidr: (\S+)", open(node_files(c)[0]).read())[1]


def old_ips(c):
    net = ipaddress.ip_network(old_net(c))
    t = "\n".join(l.split("#", 1)[0] for f in node_files(c) for l in open(f))
    return [i for i in dict.fromkeys(re.findall(r"- ip: *\"?(\d+\.\d+\.\d+\.\d+)", t)) if ipaddress.ip_address(i) in net]


def addresses(d, p):
    net = ipaddress.ip_network(d["lan"]["cidr"])
    hub_host = d["hosts"][p["place"]["sno-hub"]]
    rc, o, _ = run((SSH + [f"root@{hub_host['ssh']}"] if hub_host["ssh"] else ["bash", "-c"]) + [f"grep -hoP '^SNO_IP=\\K[0-9.]+' {DEST}/config/local.env"], timeout=15)
    want = {"sno-hub": [ENV.get("HUB_IP") or o.strip() or str(net.network_address + 41)]}
    want |= {c: old_ips(c) for c in p["place"] if c != "sno-hub"}
    taken = {i for l in want.values() for i in l if ipaddress.ip_address(i) in net} | set(d["hosts"]) | {d["lan"]["gateway"]}
    ours = any(v in ((h["libvirt"] or {}).get("vms") or {}) for h in d["hosts"].values() for c in p["need"].values() for v in c["vms"])

    def free(i):
        return i not in taken and run(["ping", "-c1", "-W1", i])[0] != 0
    r = {}
    for c, ips in want.items():
        r[c] = []
        for i in ips:
            if ipaddress.ip_address(i) not in net:
                first = str(net.network_address + (int(ipaddress.ip_address(i)) & 255))
                i = next(a for a in itertools.chain([first], (str(net.network_address + n) for n in range(40, min(250, net.num_addresses - 2)))) if free(a))
                print(f"      {c}: address {i} chosen (it does not answer; keep it out of the DHCP range of the router)")
            elif not ours and run(["ping", "-c1", "-W1", i])[0] == 0:
                print(f"KO    {c}: {i} is already used by another device")
            taken.add(i)
            r[c].append(i)
    return r


def settings(d, p, a):
    """The variables host-prepare.sh and the deployment scripts need on host a."""
    h, net = d["hosts"][a], ipaddress.ip_network(d["lan"]["cidr"])
    here = [c for c in p["place"] if p["place"][c] == a]
    dns = {p["place"]["sno-hub"], d["control"]}
    s = {"LAB_SUBNET_PREFIX": str(net.network_address).rsplit(".", 1)[0], "LAB_HOST_IP": a, "GATEWAY": d["lan"]["gateway"], "LAB_LAN": str(net),
         "LAB_NIC": h["lan"]["nic"], "LAB_BRIDGE": h["lan"]["bridge"] or "br0", "LAB_NET_MANAGER": h["lan"]["manager"],
         "LAB_POOL_PATH": p["storage"][a]["path"], "ISO_DIR": p["storage"][a]["path"],
         "LAB_ROLES": " ".join(["hub"] * ("sno-hub" in here) + ["spoke"] * any(c != "sno-hub" for c in here) + ["control"] * (a == d["control"])),
         "LAB_DNS": a if a in dns else d["control"],
         "LAB_RECORDS": " ".join(f"{c if c != 'sno-hub' else 'hub-cluster'}={','.join(i)}" for c, i in p["ip"].items() if len(i) == 1), "SNO_IP": p["ip"]["sno-hub"][0]}
    if g := next((c for c in here if c in p["gpu"]), None):
        s["PCI_PASSTHROUGH"] = " ".join(p["gpu"][g]["devices"])
        s["PCI_PASSTHROUGH_VM"] = p["need"][g]["vms"][0]
    return s


def save(d, p):
    gpu_spoke = next((c for c in p["gpu"] if c != "sno-hub"), "")
    json.dump({**d, "plan": p, "settings": {a: settings(d, p, a) for a in p["storage"]}}, open(OUT, "w"), indent=1)
    first = next((c for c in p["place"] if c not in ("sno-hub", gpu_spoke)), "")
    with open(OUT[:-5] + ".env", "w") as f:
        f.write("# Written by scripts/lab-hosts.py discover: the hosts of this lab. Not in Git. Run it again after a change of a host.\n")
        for k, v in {"HUB_HOST": p["place"]["sno-hub"], "SPOKES_HOST": p["place"].get(first) or d["control"], "GPU_HOST": p["place"].get(gpu_spoke, ""),
                     "CONTROL_HOST": d["control"], "LAB_HOSTS_ALL": " ".join(sorted(p["storage"])), "LAB_DNS": d["control"]}.items():
            f.write(f': "${{{k}:={v}}}"\n')


def show(d, p):
    for c, a in p["place"].items():
        if old := [h for h, x in d["hosts"].items() if h != a and any(v in ((x["libvirt"] or {}).get("vms") or {}) for v in p["need"][c]["vms"])]:
            print(f"KO    {c} exists on {old[0]} and the plan puts it on {a}: installing it again there loses its data. To keep it: LAB_PLACE")
    print(f"LAN {d['lan']['cidr']}, router {d['lan']['gateway']}; scripts run on {d['control']}")
    for a, h in d["hosts"].items():
        if h.get("unused"):
            continue
        cs = [c for c in p["place"] if p["place"][c] == a]
        print(f"{a:<15} {h['hostname']}: {h['os']['name']}, {h['cpus']} threads, {h['memory_gib']} GiB")
        for g in h["gpus"]:
            to = next((c for c in cs if c in p["gpu"] and p["gpu"][c]["address"] == g["address"]), "")
            print(f"                GPU {g['address']} {re.sub(r'^.*?: ', '', g['name'])}: " + (f"to {to} ({' '.join(p['gpu'][to]['devices'])})" + (", the display of the host: SSH only afterwards" if g["boot_display"] else "") if to
                  else "stays with the host" + (", a part of the processor" if g["root_bus"] else "" if g["vendor"] in VENDORS else ", not a GPU the lab supports") + ("" if g["alone"] else ", shares its IOMMU group")))
        for c in cs:
            n = p["need"][c]
            print(f"                -> {c}: {n['memory_gib']} GiB, {n['vcpu']} vCPU, {' '.join(p['ip'][c])}" + (", WITHOUT GPU: no model on it" if n["gpu_wish"] and c not in p["gpu"] else ""))
        if a in p["storage"]:
            s = p["storage"][a]
            print(f"                disks in {s['path']}, {s['free_gib']} GiB free")
        for e in h["empty_disks"]:
            print(f"                empty disk {e['device']} ({e['size_gib']} GiB): not used, the scripts never format a disk (docs/00-lab-setup.md)")


def load():
    if not os.path.exists(OUT):
        sys.exit("no plan yet: scripts/lab-hosts.py discover")
    j = json.load(open(OUT))
    return j, j["plan"], j["settings"]


# ---- 4. preparation
def prepare(args):
    flags = [a for a in args if a.startswith("--")]
    if bad := set(flags) - {"--apply", "--network", "--gpu"}:
        sys.exit(f"unknown option {' '.join(bad)}")
    d, p, st = load()
    names = [a for a in args if not a.startswith("--")] or sorted(st)
    want = [a for a in st if a in names or set(st[a]["LAB_ROLES"].split()) & set(names) or any(p["place"].get(c) == a for c in names)]
    if not want:
        sys.exit(f"no such host or role: {' '.join(names)}")
    worst = 0
    for a in want:
        ssh, apply = d["hosts"][a]["ssh"], "--apply" in flags
        print(f"\n== {a} {d['hosts'][a]['hostname']} ({st[a]['LAB_ROLES']})", flush=True)
        if apply and ssh and run(SSH + [f"root@{ssh}", f"test -e {DEST}/scripts/host-prepare.sh"])[0]:
            if run(SSH + [f"root@{ssh}", f"test -e {DEST}"])[0] == 0:
                print(f"KO    {DEST} exists there without scripts/host-prepare.sh: an old copy. Bring it to the commit of this host first")
                worst = 2
                continue
            url = run(["git", "-C", REPO, "remote", "get-url", "origin"])[1].strip()
            url = re.sub(r"//[^/@]*@", "//", url)              # never a token to another host
            branch = run(["git", "-C", REPO, "rev-parse", "--abbrev-ref", "HEAD"])[1].strip()
            b = subprocess.run(["git", "-C", REPO, "bundle", "create", "-q", "-", branch], capture_output=True).stdout
            r = subprocess.run(SSH + [f"root@{ssh}", f"set -e; command -v git >/dev/null || {{ command -v dnf >/dev/null && dnf -qy install git || {{ apt-get -qq update; apt-get -qqy install git; }}; }} >/dev/null 2>&1; "
                                f"t=$(mktemp); cat > $t; git clone -q -b {shlex.quote(branch)} $t {DEST}; rm -f $t; git -C {DEST} remote set-url origin {shlex.quote(url)}"], input=b, capture_output=True)
            print("done  repository copied (same commit as here)" if r.returncode == 0 else f"KO    copy of the repository: {r.stderr.decode()[-300:]}", flush=True)
        env = [f"{k}={v}" for k, v in st[a].items()] + [f"LAB_REPO={DEST if ssh else REPO}"]
        cmd = "env " + " ".join(map(shlex.quote, env)) + " bash -s -- " + " ".join(flags)
        # between braces: bash reads all of it before the first command, none of them can swallow the rest on stdin
        script = "{\n" + open(f"{REPO}/scripts/host-prepare.sh").read() + "\n}\n"
        rc = subprocess.run((SSH + ["-o", "ServerAliveInterval=5", f"root@{ssh}", cmd]) if ssh else ["bash", "-c", cmd], input=script, text=True).returncode
        if rc == 255:
            print("KO    the SSH session was cut: run the same command again (every step can be repeated)")
        if "--network" in flags and apply and rc != 255:
            # a new session through the bridge: the proof that lan-bridge asks for before it keeps the bridge
            c = f"f={DEST if ssh else REPO}/terraform/network/lan-bridge; systemctl is-active -q lan-bridge-deadman-{st[a]['LAB_BRIDGE']}.timer || exit 0; command -v nmcli >/dev/null && f=$f.sh || f=$f-netplan.sh; $f --confirm {st[a]['LAB_NIC']} {st[a]['LAB_BRIDGE']}"
            print(run(SSH + [f"root@{ssh}", c] if ssh else ["bash", "-c", c])[1], end="")
        worst = max(worst, 2 if rc not in (0, 1) else rc)
    return worst


# ---- 5. the files of the spokes in Git
def git(write):
    d, p, _ = load()
    dns, gw, lan, todo = d["control"], d["lan"]["gateway"], d["lan"]["cidr"], 0
    for c, a in p["place"].items():
        if c == "sno-hub":
            continue
        onet, ips = ipaddress.ip_network(old_net(c)), dict(zip(old_ips(c), p["ip"][c]))
        edits = {}
        for f in node_files(c) + [f"{REPO}/ztp/lab/dnsmasq-{c}.conf"]:
            sec, new = "", []
            for l in open(f):
                code, sep, com = l.partition("#")
                if m := re.match(r"\s*(?:- )?([A-Za-z-]+):\s*$", code):
                    sec = m[1]
                ip = r"\d+\.\d+\.\d+\.\d+"
                if f.endswith(".conf"):
                    code = re.sub(ip, lambda m: ips.get(m[0], m[0]), code)
                elif "bmcAddress:" in code:
                    code = re.sub(rf"//{ip}", f"//{a}", code)
                elif sec == "machineNetwork":
                    code = re.sub(r"(- cidr: )\S+", rf"\g<1>{lan}", code)
                elif sec in ("additionalNTPSources", "server"):
                    code = re.sub(rf"^(\s*- ){ip}", rf"\g<1>{dns}", code)
                elif "next-hop-address:" in code and ipaddress.ip_address(re.search(ip, code)[0]) in onet:
                    code = re.sub(ip, gw, code)
                elif "- ip:" in code:
                    code = re.sub(ip, lambda m: ips.get(m[0], m[0]), code)
                new.append(code + sep + com)
            edits[f] = "".join(new)
        for f in sorted(glob.glob(f"{REPO}/ztp/lab/terraform/spoke/{c}.tfvars") + glob.glob(f"{REPO}/ztp/lab/terraform/spoke/{c}-node*.tfvars")):
            t = open(f).read()
            uri = f"qemu+ssh://root@{a}/system"
            t = re.sub(r"^libvirt_uri(\s*)=.*\n", (lambda m: "" if a == d["control"] else f'libvirt_uri{m[1]}= "{uri}"\n'), t, flags=re.M)
            if a != d["control"] and "libvirt_uri" not in t:
                t = re.sub(r"^(name\s*=)", f'libvirt_uri = "{uri}"\n\\1', t, count=1, flags=re.M)
            if c in p["gpu"]:
                t = re.sub(r"^(pci_passthrough\s*= )\[.*?\]", lambda m: m[1] + "[" + ", ".join(f'"{x}"' for x in p["gpu"][c]["devices"]) + "]", t, flags=re.M)
            edits[f] = t
        for f, t in edits.items():
            old = open(f).read()
            if t != old:
                todo = 1
                n = sum(x != y for x, y in zip(old.splitlines(), t.splitlines())) or 1
                print(f"{'done ' if write else 'TODO '} {os.path.relpath(f, REPO)}: {n} line(s) for {a}")
                if write:
                    open(f, "w").write(t)
    print("OK    the files of the spokes match the plan" if not todo else "      comments that name the former hosts are not changed. Then: spoke-preflight.py, a pull request" if write else "      scripts/lab-hosts.py git --write, on a branch")
    return 0 if write else todo


def main():
    a = sys.argv[1:]
    if not a or a[0] not in ("discover", "plan", "prepare", "git"):
        sys.exit(__doc__)
    if a[0] == "prepare":
        return prepare(a[1:])
    if a[0] == "git":
        return git("--write" in a)
    if a[0] == "plan":
        d, p, _ = load()
        show(d, p)
        return 0
    d = discover(a[1:])
    if ipaddress.ip_network(d["lan"]["cidr"]).prefixlen != 24:
        print(f"KO    the LAN is {d['lan']['cidr']}: the scripts of the hub need a /24 (LAB_SUBNET_PREFIX)")
        return 2
    p = plan(d)
    if not p:
        return 2
    p["ip"] = addresses(d, p)
    save(d, p)
    show(d, p)
    print(f"written: {os.path.relpath(OUT, REPO)}, not in Git. Next: scripts/lab-hosts.py prepare")
    return 0


sys.exit(main())
