#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""hosthw.py -- the host's hardware before and after an update (hosthw.sh).

  hosthw.py list [ROOT] < guests               what is there now, as JSON (ROOT: in place of /, for the tests)
  hosthw.py compare BEFORE NOW [GUEST...]      "lost<TAB>text" lines: a reason to roll back; "note<TAB>text": only said.
                                               GUEST (CT101): not started yet, so what only it uses doesn't count
  hosthw.py count LIST                         "12 devices, 2 disks, 3 on USB, 1 used by guests"

guests: "CT101<TAB>line of its config" for every running guest. Devices are counted per kind, never followed by their
address or name: a new kernel may number them differently. Serial numbers are not read.
"""
import glob, json, os, re, subprocess, sys
from collections import Counter

# PCI classes: lost, these are a reason to roll back: storage, Ethernet, InfiniBand, display, USB controller, accelerator
STRONG = ("01", "0200", "0207", "03", "0c03", "12")
# ...and these are not even mentioned: memory, bridges, system parts, SMBus, signal processing, unassigned
QUIET = ("05", "06", "08", "0c05", "11", "13", "ff")
NO_DISK = re.compile(r"^(loop|ram|zram|dm-|md|zd|nbd|rbd|sr|fd|nvme\d+c\d+n|mmcblk\d+(boot|rpmb))")


def read(*path):
    try:
        with open(os.path.join(*path), encoding="utf-8", errors="replace") as f: return f.read().strip()
    except OSError:
        return ""


def clean(text):   # it ends up in kv files and messages
    return " ".join(re.sub(r"[^\w .,:/()+#@-]", " ", text, flags=re.A).split())


def maker(name):   # "Advanced Micro Devices, Inc. [AMD]" -> AMD, "Intel Corporation" -> Intel
    m = re.search(r"\[([^]]+)\]$", name)
    return m[1] if m else (name.split() or [""])[0]


def pci_names():
    try: out = subprocess.run(["lspci", "-Dmm"], capture_output=True, text=True, timeout=20).stdout
    except (OSError, subprocess.SubprocessError): return {}
    names = {}
    for line in out.splitlines():
        f = re.findall(r'"([^"]*)"', line)
        if len(f) >= 3: names[line.split()[0]] = clean(f"{f[0]} {maker(f[1])} {f[2]}")
    return names


def off_by_admin(root):   # drivers that are switched off in modprobe.d
    off = set()
    for d in ("etc", "run", "usr/lib", "lib"):
        for p in glob.glob(f"{root}/{d}/modprobe.d/*.conf"):
            for m in re.findall(r"(?m)^\s*(?:blacklist\s+(\S+)|install\s+(\S+)\s+\S*/(?:false|true)\b)", read(p)): off.add((m[0] or m[1]).replace("-", "_"))
    return sorted(off)


def list_pci(root):
    names, out = pci_names() if root == "" else {}, []
    for d in sorted(glob.glob(f"{root}/sys/bus/pci/devices/*")):
        cls = read(d, "class")[2:6]
        if not cls or os.path.exists(f"{d}/physfn"): continue   # a virtual function: made by a setting, not hardware
        ident = f"{read(d, 'vendor')[2:]}:{read(d, 'device')[2:]}"
        drv = os.path.basename(os.path.realpath(f"{d}/driver")) if os.path.exists(f"{d}/driver") else ""
        out.append({"id": ident, "class": cls, "driver": drv, "name": names.get(os.path.basename(d)) or f"PCI device {ident}",
                    "external": read(d, "removable") == "removable"})
    return out


def list_disks(root):
    out = []
    for d in sorted(glob.glob(f"{root}/sys/block/*")):
        name, real = os.path.basename(d), os.path.realpath(d)
        if NO_DISK.match(name) or not os.path.exists(f"{d}/device") or read(d, "removable") == "1": continue
        if re.search(r"/session\d|/rport-|/nvme-fabrics/", real): continue   # over the network: not this host's hardware
        t = [read(p) for p in glob.glob(f"{d}/device/transport") + glob.glob(f"{d}/device/nvme*/transport")]
        if t and "pcie" not in t: continue
        size = read(d, "size")
        if not size.isdigit() or size == "0": continue
        model = clean(read(d, "device/model") or read(d, "device/name"))
        out.append({"name": f"disk {model + ' ' if model else ''}({int(size) * 512 / 1e9:.0f} GB)", "size": int(size), "usb": "/usb" in real})
    return out


def list_usb(root):
    out = []
    for d in sorted(glob.glob(f"{root}/sys/bus/usb/devices/*")):
        port = os.path.basename(d)
        if ":" in port or port.startswith("usb") or read(d, "bDeviceClass") == "09": continue   # interfaces, controllers, hubs
        ident = f"{read(d, 'idVendor')}:{read(d, 'idProduct')}"
        out.append({"id": ident, "port": port, "name": f"USB device {clean(read(d, 'product')) or ident}"})
    return out


def list_used(root, lines):   # what the running guests use of the host: {"/dev/...", "1a86:7523" or "1-2": [guest, ...]}
    used = {}
    for line in lines:
        guest, _, cfg = line.rstrip("\n").partition("\t")
        m = (re.match(r"(?:dev|scsi|sata|ide|virtio|mp|serial)\d+: (?:.*?\bpath=)?(/dev/[^,\s]+)", cfg)
             or re.match(r"lxc\.mount\.entry: *(/dev/\S+)", cfg)
             or re.match(r"usb\d+: .*?\b(?:host=)?([0-9a-fA-F]{4}:[0-9a-fA-F]{4}|\d+-[\d.]+)(?:,|$)", cfg))
        if not m: continue
        what = m[1] if m[1].startswith("/") else m[1].lower()
        # /dev/bus/usb/001/004: the last number is another one after every boot
        if what.startswith("/") and (re.match(r"/dev/bus/usb/\d+/", what) or not os.path.exists(root + what)): continue
        if guest not in used.setdefault(what, []): used[what].append(guest)
    return used


def several(name, n): return f"{name} (x{n})" if n > 1 else name


def compare(old, new, waiting):
    lost, note = [], []
    def users(what): return [g for g in old["used"].get(what, []) if g not in waiting]
    off = set(new.get("off", []))

    now, drv = Counter(d["id"] for d in new["pci"]), Counter(d["id"] for d in new["pci"] if d["driver"])
    for ident in dict.fromkeys(d["id"] for d in old["pci"]):
        same = [d for d in old["pci"] if d["id"] == ident]
        d = same[0]
        if d["class"].startswith(QUIET): continue
        to = lost if d["class"].startswith(STRONG) and not d["external"] else note
        gone = len(same) - now[ident]
        if gone > 0: to.append(several(d["name"], gone) + " is gone")
        # one that a VM had (vfio-pci) has no driver until that VM runs
        had = [x["driver"] for x in same if x["driver"] not in ("", "vfio-pci")]
        bare = len(had) - drv[ident] - max(gone, 0)
        if bare > 0:
            if had[0].replace("-", "_") in off: note.append(f"{several(d['name'], bare)} has no driver: {had[0]} is switched off in modprobe.d")
            else: to.append(f"{several(d['name'], bare)} has no driver any more (before: {had[0]})")

    # a VM that runs now and didn't before can have taken a disk's controller with it
    taken = sum(d["driver"] == "vfio-pci" for d in new["pci"]) > sum(d["driver"] == "vfio-pci" for d in old["pci"])
    now = Counter((d["name"], d["size"]) for d in new["disks"])
    for key, n in Counter((d["name"], d["size"]) for d in old["disks"]).items():
        if n <= now[key]: continue
        d = next(d for d in old["disks"] if (d["name"], d["size"]) == key)
        (note if d["usb"] or taken else lost).append(several(("USB " if d["usb"] else "") + key[0], n - now[key]) + " is gone")

    now, ports = Counter(d["id"] for d in new["usb"]), {d["port"] for d in new["usb"]}
    for ident in dict.fromkeys(d["id"] for d in old["usb"]):
        same = [d for d in old["usb"] if d["id"] == ident]
        if len(same) <= now[ident]: continue
        by = users(ident) + [g for d in same if d["port"] not in ports for g in users(d["port"])]
        text = several(same[0]["name"], len(same) - now[ident]) + " is gone"
        if by: lost.append(f"{text} (used by {' '.join(dict.fromkeys(by))})")
        else: note.append(text)

    for path in old["used"]:
        if path.startswith("/") and path not in new["paths"] and users(path):
            lost.append(f"{clean(path)} is gone (used by {' '.join(users(path))})")
    return lost, note


def main(a):
    if a[0] == "list":
        root = a[1].rstrip("/") if len(a) > 1 else ""
        used = list_used(root, sys.stdin)
        print(json.dumps({"pci": list_pci(root), "disks": list_disks(root), "usb": list_usb(root), "off": off_by_admin(root),
                          "used": used}))
    elif a[0] == "compare":
        with open(a[1], encoding="utf-8") as f: old = json.load(f)
        with open(a[2], encoding="utf-8") as f: new = json.load(f)
        root = os.environ.get("HW_ROOT", "")
        new["paths"] = [p for p in old["used"] if p.startswith("/") and os.path.exists(root + p)]
        for kind, texts in zip(("lost", "note"), compare(old, new, a[3:])):
            for t in texts: print(f"{kind}\t{t}")
    elif a[0] == "count":
        with open(a[1], encoding="utf-8") as f: d = json.load(f)
        n = sum(1 for x in d["pci"] if not x["class"].startswith(QUIET))
        print(f"{n} devices, {len(d['disks'])} disks, {len(d['usb'])} on USB, {len(d['used'])} used by guests")
    else: sys.exit(f"hosthw.py: unknown command {a[0]}")


if __name__ == "__main__":
    main(sys.argv[1:])
