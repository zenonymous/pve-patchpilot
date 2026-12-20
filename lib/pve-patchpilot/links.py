#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""links.py -- find the addresses guests' configs point at, and explain the dead ones. Pure: files in, text out.

  links.py extract SKIP_NETS GUEST_NAMES < "file:line:text" lines (grep -Hn output from the guest)
      -> "file<TAB>line<TAB>key<TAB>scheme<TAB>host<TAB>port" per LAN reference (port "-": none known)
         SKIP_NETS: comma-separated CIDRs to ignore (the guest's Docker networks); GUEST_NAMES: comma-separated
         hostnames of this host's guests (single-label names only count when they are one of these)
  links.py classify REFS PROBES GUESTS HOSTNETS
      REFS:   extract output; PROBES: "host port result" lines (ok | dead | noname | unknown)
      GUESTS: "label<TAB>name<TAB>current-ip<TAB>previous-ip" lines; HOSTNETS: CIDRs the host is connected to
      -> "file<TAB>line<TAB>key<TAB>target<TAB>status<TAB>note"

Config lines can hold passwords: only the file, line number, the setting's name and scheme://host:port leave this
script, never the line itself; user:password@ in URLs is dropped.
"""
import ipaddress, re, sys

URL = re.compile(r"\b([a-zA-Z][a-zA-Z0-9+.-]{1,15})://(?:[^\s/@\"'<>]*@)?(\[[0-9a-fA-F:]+\]|[A-Za-z0-9._-]+)(?::(\d{1,5}))?")
BARE = re.compile(r"(?<![\w.:/-])((?:\d{1,3}\.){3}\d{1,3})(?::(\d{1,5}))?(?![\w.])")
KEY = re.compile(r"^\s*(?:-\s*)?(?:export\s+)?[\"']?([A-Za-z_][A-Za-z0-9_.-]{0,60})[\"']?\s*[:=]")
PORTS = {"http": 80, "https": 443, "ws": 80, "wss": 443, "postgres": 5432, "postgresql": 5432, "mysql": 3306,
         "mariadb": 3306, "redis": 6379, "rediss": 6380, "mongodb": 27017, "amqp": 5672, "mqtt": 1883, "mqtts": 8883,
         "smtp": 25, "smtps": 465, "ldap": 389, "ldaps": 636, "ftp": 21, "sftp": 22, "ssh": 22, "tcp": None, "udp": None}
LAN_SUFFIX = (".lan", ".local", ".home", ".internal", ".localdomain", ".home.arpa", ".intranet", ".private")
PRIVATE = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10")]


def nets(s):
    out = []
    for n in (s or "").replace("\n", ",").split(","):
        n = n.strip()
        if n:
            try: out.append(ipaddress.ip_network(n, strict=False))
            except ValueError: pass
    return out


def is_ip(h):
    try: ipaddress.ip_address(h); return True
    except ValueError: return False


def lan_target(host, skip, names):
    """-> True when host is something on the LAN worth checking"""
    h = host.lower().strip("[]")
    if is_ip(h):
        a = ipaddress.ip_address(h)
        if a.version != 4 or a.is_loopback or a.is_unspecified or str(a).endswith(".255") or str(a).endswith(".0"): return False
        if any(a in n for n in skip): return False
        return any(a in n for n in PRIVATE)
    if h in ("localhost",) or h.endswith(".localhost"): return False
    if h.endswith(LAN_SUFFIX): return True
    return "." not in h and h in names


def extract(lines, skip, names):
    seen, out = set(), []
    for l in lines:
        m = re.match(r"^(.*?):(\d+):(.*)$", l.rstrip("\n"))
        if not m: continue
        f, ln, text = m.group(1), m.group(2), m.group(3)
        if text.lstrip().startswith(("#", "//", ";")): continue   # commented out
        k = KEY.match(text); key = k.group(1) if k else "-"
        found = []
        for u in URL.finditer(text):
            scheme, host, port = u.group(1).lower(), u.group(2), u.group(3)
            if scheme not in PORTS and scheme not in ("git", "file"): continue
            if scheme in ("git", "file"): continue
            p = port or (str(PORTS[scheme]) if PORTS.get(scheme) else "-")
            found.append((scheme, host, p, u.span()))
        spans = [x[3] for x in found]
        for b in BARE.finditer(text):
            if any(s[0] <= b.start() < s[1] for s in spans): continue
            found.append(("", b.group(1), b.group(2) or "-", b.span()))
        for scheme, host, port, _ in found:
            if not lan_target(host, skip, names): continue
            if port != "-" and not (port.isdigit() and 0 < int(port) < 65536): continue
            t = (f, ln, host.lower(), port)
            if t in seen: continue
            seen.add(t)
            out.append(f"{f}\t{ln}\t{key}\t{scheme or '-'}\t{host.lower()}\t{port}")
    return out


def target(scheme, host, port):
    s = f"{scheme}://" if scheme != "-" else ""
    return f"{s}{host}" + (f":{port}" if port != "-" else "")


def classify(refs, probes, guests, hostnets):
    pr = {}
    for l in probes:
        p = l.split()
        if len(p) >= 3: pr[(p[0], p[1])] = p[2]
    cur, prev = {}, {}
    for l in guests:
        p = l.rstrip("\n").split("\t")
        if len(p) < 4: continue
        label, name, c, pv = p[:4]
        if c: cur[c] = f"{label} {name}"
        if pv: prev[pv] = (f"{label} {name}", c)
        if name: cur.setdefault(name.lower(), f"{label} {name}")
    hn = nets(",".join(hostnets))
    out = []
    for l in refs:
        p = l.rstrip("\n").split("\t")
        if len(p) < 6: continue
        f, ln, key, scheme, host, port = p
        st = pr.get((host, port), "unknown")
        note = ""
        who = cur.get(host)
        if st == "ok":
            note = f"-> {who}" if who else ""
        elif st == "noname":
            note = "the name does not resolve in this guest"
        elif st == "dead":
            if host in prev and host not in cur:
                g, now = prev[host]
                note = f"old address of {g} (now {now})" if now else f"old address of {g}"
            elif who:
                note = f"{who} does not answer" + (f" on port {port}" if port != "-" else "")
            elif is_ip(host) and hn and not any(ipaddress.ip_address(host) in n for n in hn):
                note = f"not on any network this host is on ({', '.join(str(n) for n in hn)}): renumbered network?"
            else:
                note = "nothing answers"
        out.append(f"{f}\t{ln}\t{key}\t{target(scheme, host, port)}\t{st}\t{note}")
    return out


def main(argv):
    if len(argv) >= 2 and argv[1] == "extract":
        skip = nets(argv[2] if len(argv) > 2 else "")
        names = {n.strip().lower() for n in (argv[3] if len(argv) > 3 else "").split(",") if n.strip()}
        res = extract(sys.stdin.read().splitlines(), skip, names)
    elif len(argv) == 6 and argv[1] == "classify":
        rd = lambda p: open(p, encoding="utf-8", errors="replace").read().splitlines()
        res = classify(rd(argv[2]), rd(argv[3]), rd(argv[4]), rd(argv[5]))
    else:
        print(__doc__, file=sys.stderr); return 64
    for l in res: print(l)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
