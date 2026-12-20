#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""space.py -- what snapshots really cost, and when a thin pool fills up. Pure: all input comes from files/stdin.

  space.py snaps LVS THINLS     LVS: "lv_name|thin_id|lv_time" lines (lvs of one thin pool); THINLS: "dev mapped
                                exclusive" lines (thin_ls --no-headers -o DEV,MAPPED_BYTES,EXCLUSIVE_BYTES)
                                -> "id<TAB>snapshot<TAB>exclusive<TAB>mapped<TAB>created" per guest snapshot (all its
                                disks and a VM's RAM state together), most expensive first
  space.py forecast HIST POOL NOW WARN MAX
                                HIST: "epoch<TAB>pool<TAB>data%<TAB>meta%" lines (one per nightly run)
                                -> "rate-per-day<TAB>current<TAB>days-to-WARN<TAB>days-to-MAX" ("-" = not rising),
                                nothing when there is too little history (5 points over 5 days in the last 30 days)

"exclusive" = blocks no other volume shares: exactly what deleting that snapshot frees. Blocks shared only between
several snapshots of the same disk count for none of them, so deleting several together can free more.
"""
import re, sys
from datetime import datetime

SNAP = re.compile(r"^snap_(?:vm|base)-(\d+)-disk-\d+_(.+)$")
STATE = re.compile(r"^vm-(\d+)-state-(.+)$")


def snaps(lvs_lines, thin_lines):
    by_dev = {}
    for l in thin_lines:
        p = l.split()
        if len(p) >= 3 and p[0].isdigit() and p[1].isdigit() and p[2].isdigit():
            by_dev[p[0]] = (int(p[1]), int(p[2]))
    agg = {}
    for l in lvs_lines:
        p = [x.strip() for x in l.split("|")]
        if len(p) < 3: continue
        name, tid, created = p[0], p[1], p[2]
        m = SNAP.match(name) or STATE.match(name)
        if not m or tid not in by_dev: continue
        key = (m.group(1), m.group(2))
        mapped, excl = by_dev[tid]
        a = agg.setdefault(key, [0, 0, created[:10]])
        a[0] += excl; a[1] += mapped
        if created[:10] and (not a[2] or created[:10] < a[2]): a[2] = created[:10]
    rows = sorted(agg.items(), key=lambda kv: (-kv[1][0], int(kv[0][0]), kv[0][1]))
    return [f"{k[0]}\t{k[1]}\t{v[0]}\t{v[1]}\t{v[2]}" for k, v in rows]


def forecast(lines, pool, now, warn, mx):
    pts = []
    for l in lines:
        p = l.rstrip("\n").split("\t")
        if len(p) >= 3 and p[1] == pool and p[0].isdigit():
            try:
                t, d = int(p[0]), float(p[2])
            except ValueError:
                continue
            if now - 30 * 86400 <= t <= now: pts.append((t / 86400.0, d))
    if len(pts) < 5 or pts[-1][0] - pts[0][0] < 5 or max(x for x, _ in pts) - min(x for x, _ in pts) < 5: return []
    n = len(pts); mx_ = sum(x for x, _ in pts) / n; my = sum(y for _, y in pts) / n
    sxx = sum((x - mx_) ** 2 for x, _ in pts)
    rate = sum((x - mx_) * (y - my) for x, y in pts) / sxx if sxx else 0.0
    cur = max(pts)[1]   # the latest measurement
    def days(th):
        if rate <= 0.01: return "-"
        return str(max(0, int((th - cur) / rate))) if cur < th else "0"
    return [f"{rate:.2f}\t{cur:.1f}\t{days(warn)}\t{days(mx)}"]


def main(argv):
    if len(argv) >= 4 and argv[1] == "snaps":
        with open(argv[2]) as a, open(argv[3]) as b:
            out = snaps(a.read().splitlines(), b.read().splitlines())
    elif len(argv) >= 7 and argv[1] == "forecast":
        try:
            with open(argv[2]) as f: lines = f.read().splitlines()
        except OSError:
            lines = []
        out = forecast(lines, argv[3], int(argv[4]), float(argv[5]), float(argv[6]))
    else:
        print(__doc__, file=sys.stderr); return 64
    for l in out: print(l)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
