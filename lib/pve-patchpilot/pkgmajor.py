#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""pkgmajor.py -- which pending package updates jump to a new major version of a package from a vendor repository
(not the distribution's own archive). Pure: text in, text out.

  pkgmajor.py apt DISTRO_ORIGINS_RE ALLOW_FILE < dump
      dump: `apt-cache policy` (all sources), a line "@@pkgs", then `apt-cache policy PKG...` for the upgradable packages
  pkgmajor.py dnf DISTRO_REPOS_RE ALLOW_FILE < dump
      dump: "@@installed" + "name epoch:version-release" lines, "@@available" + "name evr repoid" lines (repoquery)
  ALLOW_FILE: one PKG_ALLOW_MAJOR entry per line: "glob" (any major) or "glob=MAJOR" (only that major)

Output, one line per held package, then one per group (same origin and major jump: one notice):
  hold<TAB>name<TAB>installed<TAB>candidate<TAB>target-or-dash<TAB>origin<TAB>apt-pin-regex
  group<TAB>origin<TAB>names (space-separated)<TAB>installed<TAB>candidate<TAB>target-or-dash<TAB>allow suggestion
and "allowed<TAB>name<TAB>installed<TAB>candidate" for majors that PKG_ALLOW_MAJOR lets through.
A version whose upstream part doesn't start with a number has no major we can judge: never held.
"""
import fnmatch, os, re, sys


def split_epoch(v):
    m = re.match(r"^(\d+):(.*)$", v)
    return (m.group(1), m.group(2)) if m else ("", v)


def major(v):
    """(epoch, first number of the upstream version) or None; an epoch bump counts as a new major"""
    e, up = split_epoch(v)
    m = re.match(r"^[vV]?(\d+)", up)
    return (e.lstrip("0") or "0", m.group(1).lstrip("0") or "0") if m else None


def pin_regex(v):
    e, up = split_epoch(v)
    m = re.match(r"^([vV]?)(\d+)", up)
    return "/^%s%s%s([.~+:-]|$)/" % (re.escape(e + ":") if e else "", re.escape(m.group(1)), m.group(2))


def allowed(name, cand_major, allow):
    for a in allow:
        glob, _, maj = a.partition("=")
        if glob and fnmatch.fnmatchcase(name, glob) and (not maj or maj.lstrip("0") == cand_major[1]):
            return True
    return False


def suggestion(names, to_major):
    p = os.path.commonprefix(names).rstrip("-_.")
    if len(names) > 1 and len(p) >= 3:
        return '"%s*=%s"' % (p, to_major)
    return " ".join('"%s=%s"' % (n, to_major) for n in names)


# ---- apt ----
SRC = re.compile(r"^\s*(-?\d+)\s+(\S.*?)\s*$")
VER = re.compile(r"^\s+(?:\*\*\*\s+)?(\S+)\s+(-?\d+)\s*$")


def parse_apt(text):
    head, _, pk = text.partition("@@pkgs")
    sources, cur = {}, None
    for line in head.splitlines():
        if line.startswith("Pinned packages"): break
        m = SRC.match(line)
        if m and not line.strip().startswith(("release", "origin")):
            cur = m.group(2); sources.setdefault(cur, {}); continue
        s = line.strip()
        if cur and s.startswith("release "):
            for kv in s[len("release "):].split(","):
                k, _, v = kv.partition("=")
                sources[cur][k.strip()] = v.strip()
    pkgs, p = [], None
    for line in pk.splitlines():
        if line and not line[0].isspace() and line.endswith(":"):
            p = {"name": line[:-1], "installed": "", "candidate": "", "versions": []}; pkgs.append(p); continue
        if p is None: continue
        s = line.strip()
        if s.startswith("Installed:"): p["installed"] = s.split(":", 1)[1].strip(); continue
        if s.startswith("Candidate:"): p["candidate"] = s.split(":", 1)[1].strip(); continue
        if s.startswith("Version table"): continue
        # apt-cache policy indents version lines by 5 (" *** " for the installed one), their sources by 8
        indent = len(line) - len(line.lstrip(" "))
        if indent <= 5:
            m = VER.match(line)
            if m: p["versions"].append([m.group(1), []])
        else:
            m = SRC.match(line)
            if m and p["versions"]: p["versions"][-1][1].append(m.group(2))
    return sources, pkgs


def decide_apt(text, distro_re, allow):
    sources, pkgs = parse_apt(text)
    rx = re.compile(distro_re)
    out = []
    for p in pkgs:
        inst, cand = p["installed"], p["candidate"]
        if not inst or inst == "(none)" or not cand or cand in ("(none)", inst): continue
        mi, mc = major(inst), major(cand)
        if mi is None or mc is None or mi == mc: continue
        srcs = next((s for v, s in p["versions"] if v == cand), [])
        origins = [sources.get(s, {}).get("o", "") for s in srcs if not s.endswith("dpkg/status")]
        if any(rx.search(o) for o in origins if o): continue
        origin = next((o for o in origins if o), "") or next((s.split()[0] for s in srcs), "?")
        if allowed(p["name"], mc, allow):
            out.append(("allowed", p["name"], inst, cand)); continue
        target = "-"
        for v, _ in p["versions"]:   # apt lists versions newest first
            if v == inst: break
            if major(v) == mi: target = v; break
        out.append(("hold", p["name"], inst, cand, target, origin, pin_regex(inst)))
    return out


# ---- dnf ----
def rpmvercmp(a, b):
    if a == b: return 0
    sa, sb = re.findall(r"\d+|[a-zA-Z]+|~|\^", a), re.findall(r"\d+|[a-zA-Z]+|~|\^", b)
    while sa or sb:
        x = sa.pop(0) if sa else None; y = sb.pop(0) if sb else None
        if x == "~" or y == "~":
            if x != y: return -1 if x == "~" else 1
            continue
        if x == "^" or y == "^":
            if x is None: return -1
            if y is None: return 1
            if x != y: return 1 if x == "^" else -1
            continue
        if x is None: return -1
        if y is None: return 1
        if x.isdigit() != y.isdigit(): return 1 if x.isdigit() else -1
        if x.isdigit():
            xi, yi = int(x), int(y)
            if xi != yi: return 1 if xi > yi else -1
        elif x != y: return 1 if x > y else -1
    return 0


def evr_cmp(a, b):
    (ea, ra), (eb, rb) = split_epoch(a), split_epoch(b)
    if int(ea or 0) != int(eb or 0): return 1 if int(ea or 0) > int(eb or 0) else -1
    va, _, rela = ra.partition("-"); vb, _, relb = rb.partition("-")
    return rpmvercmp(va, vb) or rpmvercmp(rela, relb)


def norm_evr(v):
    return v if re.match(r"^\d+:", v) else "0:" + v


def decide_dnf(text, distro_re, allow):
    inst, avail, mode = {}, {}, None
    for line in text.splitlines():
        s = line.strip()
        if s in ("@@installed", "@@available"): mode = s; continue
        f = s.split()
        if mode == "@@installed" and len(f) >= 2: inst[f[0]] = norm_evr(f[1])
        elif mode == "@@available" and len(f) >= 3: avail.setdefault(f[0], []).append((norm_evr(f[1]), f[2]))
    rx = re.compile(distro_re)
    out = []
    for name in sorted(avail):
        if name not in inst: continue
        i = inst[name]
        newer = [(v, r) for v, r in avail[name] if evr_cmp(v, i) > 0]
        if not newer: continue
        cand, repo = max(newer, key=lambda x: __import__("functools").cmp_to_key(evr_cmp)(x[0]))
        mi, mc = major(i), major(cand)
        if mi is None or mc is None or mi == mc or rx.search(repo): continue
        if allowed(name, mc, allow):
            out.append(("allowed", name, i, cand)); continue
        same = [v for v, r in newer if major(v) == mi]
        target = max(same, key=__import__("functools").cmp_to_key(evr_cmp)) if same else "-"
        out.append(("hold", name, i, cand, target, repo, "-"))
    return out


def groups(rows):
    g = {}
    for r in rows:
        if r[0] != "hold": continue
        _, name, inst, cand, target, origin, _ = r
        g.setdefault((origin, major(inst), major(cand)), []).append(r)
    out = []
    for (origin, mi, mc), rs in g.items():
        names = [r[1] for r in rs]
        insts = sorted({r[2] for r in rs}); cands = sorted({r[3] for r in rs}); targets = sorted({r[4] for r in rs} - {"-"})
        out.append(("group", origin, " ".join(names), "/".join(insts), "/".join(cands), "/".join(targets) or "-",
                    suggestion(names, mc[1])))
    return out


def main(argv):
    if len(argv) != 4 or argv[1] not in ("apt", "dnf"):
        print(__doc__, file=sys.stderr); return 64
    try:
        allow = [l.strip() for l in open(argv[3], encoding="utf-8") if l.strip()]
    except OSError:
        allow = []
    text = sys.stdin.read()
    rows = (decide_apt if argv[1] == "apt" else decide_dnf)(text, argv[2], allow)
    for r in rows + groups(rows):
        print("\t".join(r))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
