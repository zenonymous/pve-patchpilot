#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""testfirst.py -- which updates wait for a test guest (testfirst.sh). Pure file work in DIR ($PP_STATE_DIR/testguests).

  testfirst.py record DIR ID LABEL OSKEY NOW OFFERED-FILE < output of TF_PKGS_SH
        what test guest ID has now -> DIR/ID.tsv: "#os KEY", "#label LABEL", "#looked EPOCH", then name, version, installed
        at (epoch; "-" = offered to it, not installed). OFFERED-FILE: the updates it found tonight ("name version"); no
        such file = it could not look (all of them), so it says nothing about what its package sources offer
  testfirst.py wait DIR OSKEY GUEST DAYS NOW FREE-FILE WRITE(1|0) ID... < "name version" lines, pending on GUEST
        the ones that wait, one per line: name version when why label since. ID...: today's test guests. FREE-FILE: names
        that never wait (security updates). WRITE=1 keeps DIR/waiting.tsv up to date (guest, name, waiting since, version,
        this version since, not coming since, last seen). why:
          age      a test guest has it, not long enough yet (when: from then on it may go in)
          missing  the test guest doesn't have it yet, or it is held back there
          unseen   the test guest isn't looked at any more: stopped, excluded (when: the last time)
          sick     the test guest is no longer as healthy as before it got this version
  testfirst.py text < those lines
        one line for the reports: "12 package(s) for test guest CT105, until 2026-12-27"

A version is tested once a test guest with the same OS release was still healthy DAYS after it was installed there, or
after the test guest was repaired: DIR/ID.state holds "last look, last healthy look, unhealthy since (0 = healthy), well
again since (0 = never unhealthy), why". Never waiting: a package no test guest has, and a version their package sources
don't have (the same name from another source). A package that gets new versions again and again waits twice as long at
most, if a healthy test guest runs the current one.
"""
import os, sys
from datetime import datetime

DAY = 86400
SLACK = DAY // 2            # the nightly run doesn't start at the same minute: "3 days" is the third night after
UNSEEN = 2 * DAY
FORGET = 60 * DAY


def lines(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f: return f.read().splitlines()
    except OSError:
        return []


def write(path, rows):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f: f.writelines(r + "\n" for r in rows)
    os.replace(tmp, path)


def num(s): return int(s) if s.isdigit() else 0


def base(n): return n.split(":")[0]     # libc6:i386: apt keeps it on the same version as libc6


class Test:
    """One test guest as it was after its last run."""
    def __init__(self, d, ident):
        self.label, self.os, self.looked, self.pk, self.offer = ident, "", 0, {}, set()
        for l in lines(os.path.join(d, ident + ".tsv")):
            if l.startswith("#os "): self.os = l[4:]
            elif l.startswith("#label "): self.label = l[7:]
            elif l.startswith("#looked "): self.looked = num(l[8:])
            else:
                p = l.split("\t")
                if len(p) != 3: continue
                if p[2] == "-": self.offer.add((p[0], p[1]))
                elif p[2].isdigit(): self.pk.setdefault(p[0], {})[p[1]] = int(p[2])
        st = ((lines(os.path.join(d, ident + ".state")) or [""])[0] + "\t\t\t").split("\t")
        self.look, self.good, self.sick, self.well = num(st[0]), num(st[1]), num(st[2]) > 0, num(st[3])

    def has(self, n): return self.pk.get(base(n), {})
    def start(self, n, v): return max(self.has(n)[v], self.well)
    def lasted(self, n, v): return self.good - self.start(n, v)
    def offered(self, n, v): return not {(n, v), (base(n), v), (base(n), "*")}.isdisjoint(self.offer)


def record(d, ident, label, oskey, now, offerfile, raw):
    old, vers, times, held = Test(d, ident), [], {}, set()
    for l in raw:
        p = l.split()
        if len(p) == 4 and p[0] == "R" and p[1].isdigit():          # rpm: installed at, name, [epoch:]version-release
            vers.append((p[2], p[3][2:] if p[3].startswith("0:") else p[3], int(p[1])))
        elif len(p) == 4 and p[0] == "P":                            # dpkg: status ("hi": on hold), name, version
            vers.append((p[2], p[3], None))
            if p[1].startswith("h"): held.add((p[2], "*"))
        elif len(p) == 3 and p[0] == "T" and p[1].isdigit() and p[2].endswith(".list"):
            n = base(p[2][:-5])                                      # libc6:amd64.list: written when it was unpacked
            times[n] = max(times.get(n, 0), int(p[1]))
    if not vers: return 1
    rows = set()
    for n, v, t in vers:
        if t is None: t = times.get(n) or old.pk.get(n, {}).get(v, now)
        rows.add((n, v, str(t)))
    looked, offer = old.looked, {o for o in old.offer if o[1] != "*"}
    if os.path.exists(offerfile): looked, offer = now, {tuple(l.split()[:2]) for l in lines(offerfile) if len(l.split()) >= 2}
    have = {(n, v) for n, v, _ in rows}
    rows |= {(n, v, "-") for n, v in offer | held if (n, v) not in have}
    write(os.path.join(d, ident + ".tsv"),
          [f"#os {oskey}", f"#label {label}", f"#looked {looked}"] + ["\t".join(r) for r in sorted(rows)])
    return 0


def decide(pending, tests, free, old, days, now):
    """-> [(name, version, when, why, label, since, this version since, not coming since)] for what waits."""
    need, out = max(days * DAY - SLACK, 0), []
    for n, v in pending:
        have = [t for t in tests if t.has(n)]
        if n in free or not have: continue
        first, ov, vfirst, mfirst = old.get(n, (now, v, now, 0))
        if ov != v: vfirst = now
        same = [t for t in have if v in t.has(n)]
        seen = [t for t in same or have if now - t.look <= UNSEEN]
        sick = [t for t in same if t.sick and t.lasted(n, v) < need]
        if sick: when, why, t = 0, "sick", sick[0]
        elif same:
            if any(t.lasted(n, v) >= need for t in same): continue
            t = min(seen or same, key=lambda t: t.start(n, v))
            if seen and now - max(first, t.well) >= 2 * days * DAY - SLACK: continue
            when, why = (t.start(n, v) + days * DAY, "age") if seen else (t.look, "unseen")
        else:
            if not any(t.offered(n, v) for t in have) and all(t.looked > vfirst for t in have): continue
            t = (seen or have)[0]
            when, why = (0, "missing") if seen else (t.look, "unseen")
        mfirst = (mfirst or now) if why in ("missing", "unseen") else 0
        out.append((n, v, when, why, t.label, first, vfirst, mfirst))
    return out


def wait(d, oskey, guest, days, now, freefile, keep, ids, pending):
    tests = [t for t in (Test(d, i) for i in ids if i != guest) if t.pk and t.os == oskey]
    f, rows, old = os.path.join(d, "waiting.tsv"), [], {}
    for l in lines(f):
        p = l.split("\t")
        if len(p) != 7: continue
        if p[0] == guest: old[p[1]] = (num(p[2]), p[3], num(p[4]), num(p[5]))
        elif now - num(p[6]) < FORGET: rows.append(l)
    pend = [tuple(l.split()[:2]) for l in pending if len(l.split()) >= 2]
    out = decide(pend, tests, {l.strip() for l in lines(freefile)}, old, days, now)
    if keep and (out or os.path.exists(f)):
        write(f, rows + sorted({"\t".join(map(str, (guest, n, first, v, vfirst, mfirst, now)))
                                for n, v, _, _, _, first, vfirst, mfirst in out}))
    for n, v, when, why, label, first, _, mfirst in out:
        print("\t".join(map(str, (n, v, when, why, label, mfirst or first))))


def text(rows):
    r = [l.split("\t") for l in rows if l.count("\t") >= 4]
    if not r: return ""
    labels = sorted({x[4] for x in r})
    day = lambda why: sorted({datetime.fromtimestamp(num(x[2])).strftime("%Y-%m-%d") for x in r if x[3] == why})
    parts = []
    for why in ("age", "missing", "sick", "unseen"):
        n = sum(1 for x in r if x[3] == why)
        if not n: continue
        if why == "age": s = "until " + day(why)[0] + (f" (the last ones {day(why)[-1]})" if len(day(why)) > 1 else "")
        else: s = {"missing": "not installed there yet", "sick": "until healthy again"}.get(why) or "last looked at " + day(why)[0]
        parts.append((n, s))
    return (f"{len(r)} package(s) for test guest{'s' if len(labels) > 1 else ''} {', '.join(labels)}" +
            (", " + parts[0][1] if len(parts) == 1 else ": " + ", ".join(f"{n} {s}" for n, s in parts)))


def main(a):
    try:
        if len(a) == 8 and a[1] == "record": return record(a[2], a[3], a[4], a[5], int(a[6]), a[7], sys.stdin.read().splitlines())
        if len(a) >= 9 and a[1] == "wait":
            wait(a[2], a[3], a[4], int(a[5]), int(a[6]), a[7], a[8] == "1", a[9:], sys.stdin.read().splitlines()); return 0
        if len(a) == 2 and a[1] == "text": print(text(sys.stdin.read().splitlines())); return 0
    except ValueError:
        pass
    print(__doc__, file=sys.stderr); return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
