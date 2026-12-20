#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""away.py -- the welcome-back digest for away mode. Pure: reads the away log, prints text.

  away.py digest LOG FROM TO     LOG: "epoch<TAB>kind<TAB>key<TAB>text" lines written during away mode:
                                   result    key=-         text = a RESULT line (ct=ID name=N status=S pkgs=P sec=S ...)
                                   deferred  key=guest     text = what waits (the last one per key counts)
                                   notice    key=-         text = a notice (repeats dropped)
                                   host      key=-         text = host run skipped
"""
import shlex, sys
from datetime import datetime


def parse_result(text):
    try:
        kv = dict(p.split("=", 1) for p in shlex.split(text) if "=" in p)
    except ValueError:
        return None
    gid = kv.get("ct") or kv.get("vm")
    if not gid: return None
    return ("VM" if "vm" in kv else "CT") + gid, kv


def digest(lines, frm, to):
    runs, upd, probs, deferred, notices, host = set(), {}, [], {}, [], 0
    for l in lines:
        p = l.rstrip("\n").split("\t", 3)
        if len(p) < 4 or not p[0].isdigit(): continue
        t, kind, key, text = int(p[0]), p[1], p[2], p[3]
        day = datetime.fromtimestamp(t).strftime("%Y-%m-%d")
        if kind == "result":
            r = parse_result(text)
            if not r: continue
            label, kv = r
            runs.add(t // 3600)
            st, name = kv.get("status", ""), kv.get("name", "")
            if st == "updated":
                u = upd.setdefault(label, [name, 0, 0])
                pk = kv.get("pkgs", "0")
                u[1] += 1; u[2] += int(pk) if pk.isdigit() else 0
            elif st in ("rolled-back", "failed", "rehearsal-failed"):
                why = kv.get("reason") or kv.get("detail") or ""
                probs.append(f"{label} {name}: {st} on {day}{': ' + why if why else ''}")
        elif kind == "deferred":
            deferred[key] = text.strip().rstrip(";").strip()
        elif kind == "notice":
            if text not in notices: notices.append(text)
        elif kind == "host":
            host += 1
    out = [f"While you were away ({frm} -> {to}), pve-patchpilot ran in away mode: security updates only, "
           "app and host updates waited, only problems were reported."]
    out.append("")
    if upd:
        out.append("Security updates installed:")
        for label in sorted(upd, key=lambda x: (x[:2], int(x[2:]))):
            name, n, pk = upd[label]
            out.append(f"- {label} {name}: {pk} package(s) in {n} run(s)")
    else:
        out.append("No security updates were needed.")
    if probs:
        out.append(""); out.append("Problems (each was reported when it happened):")
        out += [f"- {x}" for x in probs]
    out.append("")
    if deferred or host:
        out.append("Waiting for you (they go out with the next runs as usual, or now: pve-patchpilot guests):")
        out += [f"- {deferred[k]}" for k in sorted(deferred)]
        if host: out.append("- host updates (paused for %d weekly run(s)); now: pve-patchpilot host --dry-run, then pve-patchpilot host" % host)
    else:
        out.append("Nothing is waiting.")
    if notices:
        out.append(""); out.append("Notices while you were away:")
        out += [f"- {n}" for n in notices]
    return out


def main(argv):
    if len(argv) != 5 or argv[1] != "digest":
        print(__doc__, file=sys.stderr); return 64
    try:
        with open(argv[2], encoding="utf-8", errors="replace") as f: lines = f.read().splitlines()
    except OSError:
        lines = []
    print("\n".join(digest(lines, argv[3], argv[4])))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
