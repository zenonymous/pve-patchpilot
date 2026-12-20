#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""held.py -- one list of everything that waits for you (pve-patchpilot held / approve / snooze). Pure file work.

  held.py merge STATE RUNHELD RESULTS NOW
        STATE ($PP_STATE_DIR/held.tsv): id kind guest value key first last label text
        RUNHELD ($RUN_DIR/held): what this run held: id kind guest value key label text
        A guest this run finished normally (ok, updated, notify-only, excluded) gets exactly the items it held now; a
        guest that failed, rolled back, was held by its rehearsal or was skipped (template, VM agent down) may not have
        reached every check, so it keeps its older items as well. Guests this run didn't touch keep theirs; items unseen for 60 days go.
  held.py list STATE QFILE QDAYS HOSTHOLD APPROVED SNOOZED NOW [all]
        the table `pve-patchpilot held` prints; quarantined versions (QFILE) and the host hold (HOSTHOLD) are read
        from their own state. Snoozed items are counted, listed only with "all".
  held.py get STATE QFILE QDAYS HOSTHOLD ID NOW
        the item as one line: id kind guest value key since label text (rc 1 if nothing waits under ID)
  held.py waiting STATE APPROVED SNOOZED NOW KINDS
        items of these kinds (comma-separated) that wait (not approved, not snoozed): id kind label text
  held.py brief STATE QFILE QDAYS HOSTHOLD APPROVED SNOOZED NOW
        everything that waits (not approved, not snoozed) for the weekly digest: id label first-line
"""
import hashlib, os, shlex, sys
from datetime import datetime

STALE = 60 * 86400
FULL = {"ok", "updated", "notify-only", "excluded"}   # "skipped" (template, VM agent down): not looked at


def rows(path, n):
    out = []
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) >= n: out.append(p[:n - 1] + ["\t".join(p[n - 1:])])
    except OSError:
        pass
    return out


def hid(kind, guest, value):
    return hashlib.sha1(f"{kind}|{guest}|{value}".encode()).hexdigest()[:6]


def guest_status(results):
    st = {}
    for line in open(results, encoding="utf-8", errors="replace") if os.path.exists(results) else []:
        try:
            kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
        except ValueError:
            continue
        g = kv.get("ct") or kv.get("vm")
        if g: st[g] = kv.get("status", "")
    return st


def merge(state, runheld, results, now):
    old = {r[0]: r for r in rows(state, 9)}
    st = guest_status(results)
    new = {}
    for r in rows(runheld, 7):
        i, kind, g, value, key, label, text = r
        if kind in ("quarantine", "host-hold"): continue      # listed from their own state
        first = old[i][5] if i in old else str(now)
        new[i] = [i, kind, g, value, key, first, str(now), label, text]
    for i, r in old.items():
        if i in new: continue
        g, last = r[2], int(r[6]) if r[6].isdigit() else 0
        if now - last > STALE: continue
        if g in st and st[g] in FULL: continue                 # this run saw the guest through: not held any more
        new[i] = r
    tmp = state + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for r in sorted(new.values(), key=lambda r: (r[2], r[1], r[0])):
            f.write("\t".join(r) + "\n")
    os.replace(tmp, state)


def synthesized(qfile, qdays, hosthold, now):
    out = []
    for p in rows(qfile, 6):                                   # family name version epoch guest reason
        fam, name, ver, t, guest, reason = p
        if not t.isdigit() or int(t) + qdays * 86400 < now: continue
        left = (int(t) + qdays * 86400 - now) // 86400
        out.append([hid("quarantine", "-", f"{name}={ver}"), "quarantine", "-", f"{name}={ver}", f"held:{name}={ver}", t,
                    "all guests", f"{name} {ver} ({fam}) held back: it broke {guest} ({reason}); {left} day(s) left"])
    if os.path.exists(hosthold):
        try: why = open(hosthold, encoding="utf-8", errors="replace").read().strip().splitlines()[0]
        except (OSError, IndexError): why = "after a rollback"
        out.append(["host", "host-hold", "host", "-", "host-hold", str(int(os.path.getmtime(hosthold))), "host",
                    f"host updates on hold: {why}"])
    return out


def items(state, qfile, qdays, hosthold, now):
    return [r[:5] + [r[5]] + r[7:9] for r in rows(state, 9)] + synthesized(qfile, qdays, hosthold, now)


def approvals(path):
    return {(r[1], r[2], r[3]) for r in rows(path, 5)}         # epoch kind guest value via


def snoozes(path, now):
    s = {}
    for r in rows(path, 3):                                    # id until key
        if r[1].isdigit() and int(r[1]) > now: s[r[0]] = int(r[1])
    return s


def day(t):
    return datetime.fromtimestamp(int(t)).strftime("%Y-%m-%d") if str(t).isdigit() else "?"


def gkey(r):
    return (r[2] in ("-", "host"), int(r[2]) if r[2].isdigit() else 0)


def list_(state, qfile, qdays, hosthold, approved, snoozed, now, show_all):
    its, ap, sn = items(state, qfile, qdays, hosthold, now), approvals(approved), snoozes(snoozed, now)
    if not its:
        print("Nothing waits for you."); return
    shown, hidden = [], 0
    for r in sorted(its, key=gkey):
        i, kind, g, value, key, since, label, text = r
        if (kind, g, value) in ap: state_ = "approved: goes ahead with the next run"
        elif i in sn:
            if not show_all: hidden += 1; continue
            state_ = "snoozed until " + day(sn[i])
        else: state_ = ""
        first = text.split(" // ")[0]
        if first.startswith(label + ": "): first = first[len(label) + 2:]   # the notice text names the guest already
        shown.append((i, label, day(since), first, state_))
    print("Waiting for you (pve-patchpilot approve ID: let it go ahead; snooze ID [DAYS]: no reminders):")
    w = max([len(s[1]) for s in shown] + [5])
    for i, label, since, text, state_ in shown:
        print(f"  {i:<6}  {label:<{w}}  {since}  {text}" + (f"  [{state_}]" if state_ else ""))
    if hidden: print(f"  ({hidden} snoozed; pve-patchpilot held --all shows them)")


def brief(state, qfile, qdays, hosthold, approved, snoozed, now):
    ap, sn = approvals(approved), snoozes(snoozed, now)
    for r in sorted(items(state, qfile, qdays, hosthold, now), key=gkey):
        i, kind, g, value, key, since, label, text = r
        if (kind, g, value) in ap or i in sn: continue
        first = text.split(" // ")[0]
        if first.startswith(label + ": "): first = first[len(label) + 2:]
        print("\t".join([i, label, first]))


def get(state, qfile, qdays, hosthold, ident, now):
    for r in items(state, qfile, qdays, hosthold, now):
        if r[0] == ident:
            print("\t".join(r)); return 0
    return 1


def waiting(state, approved, snoozed, now, kinds):
    ap, sn, ks = approvals(approved), snoozes(snoozed, now), set(kinds.split(","))
    for r in rows(state, 9):
        i, kind, g, value = r[:4]
        if kind in ks and (kind, g, value) not in ap and i not in sn:
            print("\t".join([i, kind, r[7], r[8]]))


def main(a):
    try:
        if len(a) == 6 and a[1] == "merge": merge(a[2], a[3], a[4], int(a[5])); return 0
        if len(a) in (9, 10) and a[1] == "list":
            list_(a[2], a[3], int(a[4]), a[5], a[6], a[7], int(a[8]), len(a) == 10 and a[9] == "all"); return 0
        if len(a) == 8 and a[1] == "get": return get(a[2], a[3], int(a[4]), a[5], a[6], int(a[7]))
        if len(a) == 7 and a[1] == "waiting": waiting(a[2], a[3], a[4], int(a[5]), a[6]); return 0
        if len(a) == 9 and a[1] == "brief": brief(a[2], a[3], int(a[4]), a[5], a[6], a[7], int(a[8])); return 0
    except ValueError:
        pass
    print(__doc__, file=sys.stderr); return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
