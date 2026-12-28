#!/usr/bin/env python3
"""What this host is and has, as JSON: CPU, memory, file systems, LAN, KVM, libvirt, Open vSwitch, GPUs. Read only, standard
library only: scripts/lab-hosts.py sends it to each host over ssh, nothing has to be installed there.

Usage: scripts/host-facts.py [LAN]       LAN: 192.168.1.0/24, the network shared by the hosts (default: the one of the default route)
"""
import glob, ipaddress, json, os, re, shutil, subprocess, sys


def sh(cmd):
    try:
        return subprocess.run(["bash", "-c", cmd], capture_output=True, text=True, timeout=20, env={**os.environ, "LC_ALL": "C"}).stdout.strip()
    except subprocess.TimeoutExpired:
        return ""


def rd(path, default=""):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def link(path):
    return os.path.basename(os.path.realpath(path)) if os.path.exists(path) else ""


def active(*units):
    return next((u for u in units if sh(f"systemctl is-active {u}") == "active"), "")


def lan(want):
    routes = json.loads(sh("ip -j -4 route show default") or "[]")
    addrs = json.loads(sh("ip -j -4 addr") or "[]")
    net = ipaddress.ip_network(want) if want else None
    default = routes[0]["dev"] if routes else ""
    for a in addrs:
        for i in a.get("addr_info", []):
            n = ipaddress.ip_interface(f"{i['local']}/{i['prefixlen']}").network
            if (net and n == net) or (not net and a["ifname"] == default):
                dev = a["ifname"]
                bridge = dev if os.path.isdir(f"/sys/class/net/{dev}/bridge") else ""
                # the physical card: the one of the bridge, not the taps of the VMs
                nics = [p for p in (os.listdir(f"/sys/class/net/{dev}/brif") if bridge else [dev]) if os.path.exists(f"/sys/class/net/{p}/device")]
                nic = nics[0] if nics else ""
                return {"cidr": str(n), "address": i["local"], "nic": nic, "bridge": bridge,
                        "wifi": bool(nic) and os.path.isdir(f"/sys/class/net/{nic}/wireless"),
                        "gateway": next((r.get("gateway", "") for r in routes if r["dev"] == dev), ""),
                        "manager": "NetworkManager" if active("NetworkManager") and sh(f"nmcli -g GENERAL.STATE device show {dev}").startswith("100")
                                   else "networkd" if active("systemd-networkd") else ""}
    return {}


def filesystems():
    out = []
    for l in sh("df -B1 --output=source,fstype,size,avail,target -x tmpfs -x devtmpfs -x overlay -x efivarfs -x squashfs").splitlines()[1:]:
        s, t, size, free, target = l.split(None, 4)
        if t in ("xfs", "ext4", "btrfs", "zfs") and not target.startswith("/boot"):
            out.append({"mount": target, "device": s, "type": t, "size_gib": int(size) >> 30, "free_gib": int(free) >> 30,
                        "usb": "usb" in sh(f"lsblk -nso TRAN '{s}'").split()})
    seen = {}      # btrfs: one device, several mounts; the shortest is enough
    for f in sorted(out, key=lambda f: len(f["mount"])):
        seen.setdefault(f["device"], f)
    return list(seen.values())


def empty_disks():
    """Disks without partition, file system, or user: reported, never formatted by the scripts."""
    r = []
    for d in json.loads(sh("lsblk -J -b -o NAME,TYPE,SIZE,FSTYPE,MOUNTPOINT,RO") or '{"blockdevices":[]}')["blockdevices"]:
        if d["type"] == "disk" and not d.get("children") and not d["fstype"] and not d["mountpoint"] and int(d["size"]) >> 30 >= 100:
            r.append({"device": "/dev/" + d["name"], "size_gib": int(d["size"]) >> 30})
    return r


def gpus():
    r = []
    for p in sorted(glob.glob("/sys/bus/pci/devices/*")):
        if not rd(p + "/class").startswith("0x03"):
            continue
        a = os.path.basename(p)
        group = sorted(os.listdir(p + "/iommu_group/devices")) if os.path.isdir(p + "/iommu_group/devices") else []
        # bridges of the group stay with the host; everything else in it must go to the VM together
        group = [g for g in group if not rd(f"/sys/bus/pci/devices/{g}/class").startswith("0x06")]
        same = sorted(os.path.basename(f) for f in glob.glob(p.rsplit(".", 1)[0] + ".*"))
        bar = max([int(e, 16) - int(s, 16) + 1 for s, e, _ in (l.split() for l in rd(p + "/resource").splitlines()) if int(e, 16)] or [0])
        # a Radeon inside an AMD processor is not on bus 00 and can be alone in its group: functions of the processor (vendor 1022) share its slot
        in_cpu = any(rd(f"/sys/bus/pci/devices/{f}/vendor") == "0x1022" for f in same)
        r.append({"address": a, "vendor": rd(p + "/vendor")[2:], "device": rd(p + "/device")[2:], "functions": same, "group": group,
                  "alone": not set(group) - set(same), "driver": link(p + "/driver"), "boot_display": rd(p + "/boot_vga") == "1",
                  "root_bus": a.split(":")[1] == "00" or in_cpu, "bar_mib": bar >> 20,
                  "name": re.sub(r"^\S+ ", "", sh(f"command -v lspci >/dev/null && lspci -s {a}")) or f"{rd(p + '/vendor')}:{rd(p + '/device')}"})
    return r


def libvirt():
    if not shutil.which("virsh") or not sh("virsh -c qemu:///system uri"):
        return None
    v = "virsh -c qemu:///system "
    import xml.etree.ElementTree as E
    pools, nets, vms = {}, {}, {}
    on = sh(v + "pool-list --name").split()
    for n in sh(v + "pool-list --all --name").split():
        x = E.fromstring(sh(v + f"pool-dumpxml {n}"))
        path = x.findtext("target/path") or ""
        st = os.statvfs(path) if os.path.isdir(path) else None
        pools[n] = {"path": path, "active": n in on, "free_gib": st.f_bavail * st.f_frsize >> 30 if st else 0}
    on = sh(v + "net-list --name").split()
    for n in sh(v + "net-list --all --name").split():
        x = E.fromstring(sh(v + f"net-dumpxml {n}"))
        ip = x.find("ip")
        nets[n] = {"active": n in on, "mode": x.find("forward").get("mode") if x.find("forward") is not None else "", "bridge": x.find("bridge").get("name", "") if x.find("bridge") is not None else "",
                   "address": ip.get("address") if ip is not None else "", "users": []}
    on = sh(v + "list --name").split()
    for n in sh(v + "list --all --name").split():
        x = E.fromstring(sh(v + f"dumpxml {n}"))
        for s in x.findall("devices/interface/source"):
            if s.get("network") in nets:
                nets[s.get("network")]["users"].append(n)
        host = [f"{int(a.get('domain'), 16):04x}:{int(a.get('bus'), 16):02x}:{int(a.get('slot'), 16):02x}.{int(a.get('function'), 16):x}" for a in x.findall("devices/hostdev/source/address") if a.get("bus") and a.get("domain")]
        vms[n] = {"running": n in on, "memory_gib": int(x.findtext("memory")) >> 20, "vcpu": int(x.findtext("vcpu")), "pci": host}
    return {"pools": pools, "networks": nets, "vms": vms}


osr = dict(l.replace('"', "").split("=", 1) for l in rd("/etc/os-release").splitlines() if "=" in l)
cpu = rd("/proc/cpuinfo")
mem = dict(re.findall(r"^(\w+):\s+(\d+)", rd("/proc/meminfo"), re.M))
print(json.dumps({
    "id": rd("/etc/machine-id"), "hostname": os.uname().nodename, "root": os.getuid() == 0,
    "os": {"name": osr.get("PRETTY_NAME", ""), "id": osr.get("ID", ""),
           # an appliance (storage, hypervisor) manages its own packages and network: never a host of the lab
           "appliance": next((n for n, t in (("TrueNAS", "/usr/bin/midclt"), ("Proxmox", "/usr/bin/pveversion"), ("Unraid", "/etc/unraid-version"), ("Synology", "/etc/synoinfo.conf"), ("OpenShift node", "/etc/kubernetes/kubelet.conf"), ("image-based system", "/run/ostree-booted")) if os.path.exists(t)), ""),
           "family": "dnf" if shutil.which("dnf") else "apt" if shutil.which("apt-get") else ""},
    "portable": rd("/sys/class/dmi/id/chassis_type") in ("8", "9", "10", "14", "30", "31", "32"),
    "cpus": os.cpu_count(), "cpu": (re.findall(r"model name\s*: (.*)", cpu) or [""])[0],
    "virtualization": bool(re.search(r"^flags.*\b(vmx|svm)\b", cpu, re.M)), "kvm": os.path.exists("/dev/kvm"),
    "memory_gib": round(int(mem["MemTotal"]) / 2**20), "available_gib": int(mem["MemAvailable"]) >> 20,
    "lan": lan(sys.argv[1] if len(sys.argv) > 1 else ""), "filesystems": filesystems(), "empty_disks": empty_disks(),
    "iommu_groups": len(glob.glob("/sys/kernel/iommu_groups/*")), "gpus": gpus(), "libvirt": libvirt(),
    "ovs_bridge": bool(shutil.which("ovs-vsctl")) and sh("ovs-vsctl br-exists ovsbr0; echo $?") == "0",
}))
