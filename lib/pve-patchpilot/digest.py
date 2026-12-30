#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""digest.py -- the weekly digest (NOTIFY_STYLE=digest). Pure: reads the digest log, prints title + text.

  digest.py render LOG FROM TO [HELD]
                                    LOG: "epoch<TAB>kind<TAB>key<TAB>text" lines collected since the last digest:
                                       result  key=-        text = a RESULT line (ct=ID name=N status=S pkgs=P ...)
                                       notice  key=notice   text = a notice (the newest per key counts)
                                       host    key=-        text = the host run's summary title
  HELD (held.py brief: id<TAB>label<TAB>text): what waits for you now, listed with its ID instead of the majors and
  held rehearsals seen in the results.
  Output: first line = notification title, then the body.
"""
import re, shlex, sys
from datetime import datetime


def parse_result(text):
    try:
        kv = dict(p.split("=", 1) for p in shlex.split(text) if "=" in p)
    except ValueError:
        return None
    gid = kv.get("ct") or kv.get("vm")
    if not gid: return None
    return ("VM" if "vm" in kv else "CT") + gid, kv


def sortkey(label):
    return (label[:2], int(label[2:]) if label[2:].isdigit() else 0)


def render(lines, frm, to, held=None):
    upd, apps, probs, restarted, last, notices, host, fixes, runs = {}, {}, [], {}, {}, {}, [], 0, set()
    for l in lines:
        p = l.rstrip("\n").split("\t", 3)
        if len(p) < 4 or not p[0].isdigit(): continue
        t, kind, key, text = int(p[0]), p[1], p[2], p[3]
        day = datetime.fromtimestamp(t).strftime("%a %d")
        if kind == "result":
            r = parse_result(text)
            if not r: continue
            label, kv = r
            runs.add(t // 3600)
            st, name = kv.get("status", ""), kv.get("name", "")
            last[label] = (name, kv)
            if st == "updated":
                u = upd.setdefault(label, [name, 0, 0])
                pk = kv.get("pkgs", "0")
                u[1] += 1; u[2] += int(pk) if pk.isdigit() else 0
                # app changes worth naming: version moves and compose services on new images (not "current", "0 ...")
                for a in (kv.get("apps") or "").split(";"):
                    a = a.strip()
                    if "->" in a or re.search(r"\b[1-9]\d* container\(s\) on new image", a):
                        apps.setdefault(label, [name, []])[1].append(a)
            if st in ("rolled-back", "failed", "rehearsal-failed"):
                why = kv.get("reason") or kv.get("detail") or ""
                probs.append(f"{label} {name}: {st} ({day}){': ' + why if why else ''}")
            if kv.get("restarted"):
                restarted.setdefault(label, [name, set()])[1].add(kv["restarted"])
            f = kv.get("fixes", "")
            if f.split(" ")[0].isdigit(): fixes += int(f.split(" ")[0])
        elif kind == "notice":
            notices[key] = text
        elif kind == "host":
            host.append(f"{day}: {text}")
    nup = sum(u[1] for u in upd.values()); npk = sum(u[2] for u in upd.values())
    title = f"pve weekly: {len(upd)} guest(s) updated" + (f", {len(probs)} problem(s)" if probs else "")
    waits = [(label, n, kv) for label, (n, kv) in last.items() if kv.get("majors") or kv.get("status") == "rehearsal-failed"]
    nwait = len(held) if held is not None else len(waits)
    if nwait: title += f", {nwait} waiting for you"
    out = [title, f"Week {frm} -> {to}: {len(runs)} run(s), {npk} package update(s) on {len(upd)} guest(s)"
                  + (f", fixing {fixes} CVE(s)" if fixes else "") + "."]
    if probs:
        out += ["", "Problems (each was reported when it happened):"] + [f"- {x}" for x in probs]
    if held:
        out += ["", "Waiting for you (to let one through: pve-patchpilot approve ID):"]
        out += [f"- {label}: {text} [{i}]" for i, label, text in held]
    elif waits and held is None:
        out += ["", "Waiting for you:"]
        for label, n, kv in sorted(waits, key=lambda x: sortkey(x[0])):
            if kv.get("majors"): out.append(f"- {label} {n}: new major version: {kv['majors']}")
            if kv.get("status") == "rehearsal-failed": out.append(f"- {label} {n}: held, its update failed the rehearsal")
    if upd:
        out += ["", "Updated:"]
        for label in sorted(upd, key=sortkey):
            name, n, pk = upd[label]
            parts = [f"{pk} package(s) in {n} run(s)"] if pk else []
            if label in apps: parts += list(dict.fromkeys(apps[label][1]))
            line = f"- {label} {name}: " + ("; ".join(parts) or f"updated in {n} run(s)")
            out.append(line)
    if restarted:
        out += ["", "Restarted to load updated code:"]
        out += [f"- {label} {n}: {'; '.join(sorted(r))}" for label, (n, r) in sorted(restarted.items(), key=lambda x: sortkey(x[0]))]
    adv = [(label, n, kv["advisories"]) for label, (n, kv) in last.items() if kv.get("advisories")]
    eol = [(label, n, kv["eol"]) for label, (n, kv) in last.items() if kv.get("eol")]
    if adv:
        out += ["", "Open security advisories:"] + [f"- {l} {n}: {a}" for l, n, a in sorted(adv, key=lambda x: sortkey(x[0]))]
    rep = [(label, n, kv["secrepo"]) for label, (n, kv) in last.items() if kv.get("secrepo")]
    if rep:
        out += ["", "No security fixes:"] + [f"- {l} {n}: {a}" for l, n, a in sorted(rep, key=lambda x: sortkey(x[0]))]
    if eol:
        out += ["", "End of life:"] + [f"- {l} {n}: {a}" for l, n, a in sorted(eol, key=lambda x: sortkey(x[0]))]
    if host:
        out += ["", "Host:"] + [f"- {h}" for h in host]
    if notices:
        out += ["", "Notices:"] + [f"- {n}" for n in notices.values()]
    if len(out) == 2 and not upd:
        out.append("Nothing needed doing.")
    return out


def main(argv):
    if len(argv) not in (5, 6) or argv[1] != "render":
        print(__doc__, file=sys.stderr); return 64
    try:
        with open(argv[2], encoding="utf-8", errors="replace") as f: lines = f.read().splitlines()
    except OSError:
        lines = []
    held = None
    if len(argv) == 6:
        try:
            with open(argv[5], encoding="utf-8", errors="replace") as f:
                held = [tuple(l.split("\t", 2)) for l in f.read().splitlines() if l.count("\t") >= 2]
        except OSError:
            held = None
    print("\n".join(render(lines, argv[3], argv[4], held)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
