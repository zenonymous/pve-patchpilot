#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""drill.py -- backup coverage: which guests have a backup, how old, made by which job. Pure: files in, text out.

  drill.py backups NOTES_PREFIX < pvesh storage content JSON lines ("STORAGE<TAB>json")
      -> "vmid<TAB>volid<TAB>ctime<TAB>size<TAB>storage<TAB>own|update"   (update = pve-patchpilot's own vzdump)
  drill.py jobs JOBS_CFG ALL_IDS POOLS
      JOBS_CFG: /etc/pve/jobs.cfg; ALL_IDS: comma-separated guest IDs; POOLS: "pool<TAB>id,id" lines file
      -> "job<TAB>schedule<TAB>storage<TAB>id,id,..." per enabled vzdump job
  drill.py coverage GUESTS BACKUPS JOBS NOW MAX_AGE_DAYS
      GUESTS: "id<TAB>label<TAB>name<TAB>used-bytes<TAB>storages" lines
      -> "id<TAB>state<TAB>text" per guest; state: ok | old | nojob | none
"""
import json, sys
from datetime import datetime


def backups(lines, prefix):
    out = []
    for l in lines:
        st, _, js = l.partition("\t")
        try:
            items = json.loads(js)
        except ValueError:
            continue
        for x in items if isinstance(items, list) else []:
            if x.get("content") not in (None, "backup") or not x.get("volid"): continue
            vmid = str(x.get("vmid") or "")
            if not vmid: continue
            kind = "update" if prefix and str(x.get("notes") or "").startswith(prefix) else "own"
            out.append(f"{vmid}\t{x['volid']}\t{int(x.get('ctime') or 0)}\t{int(x.get('size') or 0)}\t{st}\t{kind}")
    return sorted(out, key=lambda l: (int(l.split("\t")[0]), -int(l.split("\t")[2])))


def jobs(text, all_ids, pools):
    out, cur = [], None
    def flush():
        if not cur or cur.get("enabled", "1") == "0": return
        ids = set()
        if cur.get("all") == "1": ids = set(all_ids)
        if cur.get("vmid"): ids |= {i.strip() for i in cur["vmid"].split(",") if i.strip()}
        if cur.get("pool"): ids |= set(pools.get(cur["pool"], []))
        ids -= {i.strip() for i in cur.get("exclude", "").split(",") if i.strip()}
        out.append(f"{cur['_id']}\t{cur.get('schedule', '?')}\t{cur.get('storage', '?')}\t{','.join(sorted(ids, key=int))}")
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"): continue
        if not line[0].isspace():
            flush(); cur = None
            kind, _, name = line.partition(":")
            if kind.strip() == "vzdump": cur = {"_id": name.strip()}
        elif cur is not None:
            k, _, v = line.strip().partition(" ")
            cur[k] = v.strip()
    flush()
    return out


def gib(b):
    return f"{b / 1073741824:.1f} GiB" if b >= 1073741824 else f"{b / 1048576:.0f} MiB"


def coverage(guests, bks, jbs, now, max_age):
    by = {}
    for l in bks:
        p = l.split("\t")
        if len(p) >= 6: by.setdefault(p[0], []).append(p)
    jobs_for = {}
    for l in jbs:
        p = l.split("\t")
        if len(p) >= 4:
            for i in p[3].split(","):
                if i: jobs_for.setdefault(i, []).append(f"{p[1]} -> {p[2]}")
    out = []
    for l in guests:
        p = l.rstrip("\n").split("\t")
        if len(p) < 5: continue
        gid, label, name, used, stor = p[:5]
        used = int(used) if used.isdigit() else 0
        own = [b for b in by.get(gid, []) if b[5] == "own"]
        upd = [b for b in by.get(gid, []) if b[5] == "update"]
        job = jobs_for.get(gid)
        who = f"{label}{gid} {name}"
        if not own:
            data = f" (its data{', ' + gib(used) + ' used,' if used else ''} exists only on {stor})" if stor else ""
            extra = f"; {len(upd)} pve-patchpilot update backup(s), removed by retention" if upd else ""
            if job: out.append(f"{gid}\tnone\t{who}: no backup yet, though job(s) {', '.join(job)} cover it{extra}")
            else: out.append(f"{gid}\tnone\t{who}: no backup and no backup job{data}{extra}")
            continue
        newest = max(own, key=lambda b: int(b[2]))
        age = (now - int(newest[2])) // 86400
        when = datetime.fromtimestamp(int(newest[2])).strftime("%Y-%m-%d")
        txt = f"{who}: newest backup {when} ({age} day(s) ago, {gib(int(newest[3]))}, on {newest[4]}), {len(own)} kept"
        if not job:
            out.append(f"{gid}\tnojob\t{txt}; no backup job covers it (made by hand?)")
        elif age > max_age:
            out.append(f"{gid}\told\t{txt}; older than {max_age} days although job(s) {', '.join(job)} cover it")
        else:
            out.append(f"{gid}\tok\t{txt}; job {', '.join(job)}")
    return out


def main(argv):
    rd = lambda p: open(p, encoding="utf-8", errors="replace").read()
    if len(argv) == 3 and argv[1] == "backups":
        res = backups(sys.stdin.read().splitlines(), argv[2])
    elif len(argv) == 5 and argv[1] == "jobs":
        try: text = rd(argv[2])
        except OSError: text = ""
        pools = {}
        try:
            for l in rd(argv[4]).splitlines():
                k, _, v = l.partition("\t"); pools[k] = [i for i in v.split(",") if i]
        except OSError:
            pass
        res = jobs(text, [i for i in argv[3].split(",") if i], pools)
    elif len(argv) == 7 and argv[1] == "coverage":
        res = coverage(rd(argv[2]).splitlines(), rd(argv[3]).splitlines(), rd(argv[4]).splitlines(), int(argv[5]), int(argv[6]))
    else:
        print(__doc__, file=sys.stderr); return 64
    for l in res: print(l)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
