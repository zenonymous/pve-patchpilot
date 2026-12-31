#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""secondcheck.py -- what the second check compares and says (secondcheck.sh). Pure: files and stdin in, text out.

  secondcheck.py info RESULT-LINE START END             the update as JSON (START/END: epoch seconds)
  secondcheck.py age INFO NOW                           whole seconds since the update
  secondcheck.py get INFO KEY                           one value of it
  secondcheck.py tasks SINCE  < pvesh .../tasks         rolled-back | stopped | (nothing): what someone did since
  secondcheck.py compare INFO BEFORE AFTER NOW HISTORY DISK-PCT EPOCH
                                                        what is wrong now and wasn't: "kind<TAB>name<TAB>text" lines
  secondcheck.py message INFO EPOCH POINT-KIND POINT-EPOCH TAG < text lines    one guest's part of the notification

BEFORE, AFTER, NOW are samples (SECOND_SAMPLE_SH): before the update, right after it, now. HISTORY is Proxmox's own
memory history of a container (pvesh .../rrddata). A missing or empty file means "not known".
"""
import json, re, shlex, sys, time

RESTARTS = 3        # that many automatic restarts since the update are a crash loop...
FULL, ROOMY = 90, 80    # memory: nearly full from FULL %, if it stayed below ROOMY % before the update
GROWN = 10          # ...or growing: this many points above the busiest hour of the day before the update,
STEP = 1            # up by at least this many points in every hour,
HORIZON = 24        # and full within this many hours at that rate
DISK_GROWN_MIB, DISK_GROWN_PCT = 1024, 5


def load(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f: return f.read()
    except OSError:
        return ""


def sample(text):
    """a sample -> {"mem": % in use, swap included, "size": KiB, "swap": KiB, "oom": n, "svc": {}, "ctr": {}, "disk": {mount: (%, free MiB)}, "top": []}"""
    s = {"mem": None, "size": 0, "swap": 0, "oom": None, "svc": {}, "ctr": {}, "disk": {}, "top": []}
    for line in text.splitlines():
        if line.startswith("disk\t"):
            f = line.split("\t")
            if len(f) == 4 and f[2].isdigit() and f[3].isdigit(): s["disk"][f[1]] = (int(f[2]), int(f[3]))
            continue
        f = line.split()
        if len(f) in (3, 4) and f[0] == "mem" and all(v.isdigit() for v in f[1:]) and int(f[1]) > 0:
            # what is in swap counts: Linux moves a part there before the memory is full, and it never seems to get full
            s["size"], s["swap"] = int(f[1]), int(f[3]) if len(f) == 4 else 0
            s["mem"] = (int(f[2]) + s["swap"]) * 100 / s["size"]
        elif len(f) == 2 and f[0] == "oom" and f[1].isdigit(): s["oom"] = int(f[1])
        elif len(f) == 3 and f[0] in ("svc", "ctr") and f[2].isdigit(): s[f[0]][f[1]] = int(f[2])
        elif len(f) >= 3 and f[0] == "top" and f[1].isdigit(): s["top"].append((int(f[1]), " ".join(f[2:])))
    return s


def since(now, after):
    """a counter's rise since the update; one that is lower now started again (service or guest restarted)"""
    return now - after if now >= after else now


def times(n): return "once" if n == 1 else f"{n} times"
def hours(h): return "an hour" if h < 1.5 else f"{h:.0f} hours"
def size(mib): return f"{mib / 1024:.1f} GiB" if mib >= 1024 else f"{mib:.0f} MiB"


def history(text):
    """rrddata JSON -> [(epoch, memory in use in %)], oldest first"""
    try: rows = json.loads(text)
    except ValueError: return []
    out = []
    for r in rows if isinstance(rows, list) else []:
        try:
            if r["mem"] and r["maxmem"]: out.append((int(r["time"]), float(r["mem"]) * 100 / float(r["maxmem"])))
        except (KeyError, TypeError, ValueError): continue
    return sorted(out)


def mean(points, start, end):
    v = [p for t, p in points if start <= t < end]
    return sum(v) / len(v) if v else None


def memory(info, before, after, now, points, epoch):
    """-> a sentence, or None. Proxmox's history (containers) knows the whole day before; else the samples count."""
    biggest = ", ".join(f"{n} {size(k / 1024)}" for k, n in now["top"][:3])
    tail = f"; the largest processes: {biggest}" if biggest else ""
    if now["swap"] * 20 >= now["size"] > 0: tail += f"; {size(now['swap'] / 1024)} is in swap"
    of = f" of {size(now['size'] / 1024)}" if now["size"] else ""
    ref = before["mem"] if before["mem"] is not None else after["mem"]
    recent = mean(points, epoch - 1800, epoch + 60)
    day = [m for m in (mean(points, info["start"] - (h + 1) * 3600, info["start"] - h * 3600) for h in range(24)) if m is not None]
    if recent is not None and day:
        peak = max(day)
        # both have to agree: Proxmox counts caches the kernel would give back, the guest's own number doesn't
        if recent >= FULL and peak < ROOMY and (now["mem"] is None or now["mem"] >= ROOMY):
            return f"its memory is nearly full: {recent:.0f}%{of} (at most {peak:.0f}% in the day before the update){tail}"
        steps, h = [], 0
        while epoch - (h + 1) * 3600 >= info["end"] + 3600:       # whole hours, not counting the first one: warming up
            m = mean(points, epoch - (h + 1) * 3600, epoch - h * 3600)
            if m is None: break
            steps.append(m); h += 1
        if len(steps) >= 3 and recent > peak + GROWN and all(a - b >= STEP for a, b in zip(steps, steps[1:])):
            rate = (steps[0] - steps[-1]) / (len(steps) - 1)
            left = max(0, 100 - recent) / rate
            if left <= HORIZON and (now["mem"] is None or ref is None or now["mem"] >= ref + GROWN):
                return (f"its memory use keeps growing: at most {peak:.0f}% in the day before the update, {recent:.0f}%{of} now, "
                        f"about {rate:.0f} points more every hour: full in about {hours(left)}{tail}")
        return None
    if now["mem"] is not None and ref is not None and now["mem"] >= FULL and ref < ROOMY:
        when = "before the update" if before["mem"] is not None else "right after the update"
        return f"its memory is nearly full: {now['mem']:.0f}%{of} ({ref:.0f}% {when}){tail}"
    return None


def compare(info, before, after, now, points, disk_pct, epoch):
    out = []
    for kind, word in (("svc", "service"), ("ctr", "container")):
        for name, n in sorted(now[kind].items()):
            s = since(n, after[kind].get(name, 0))
            # one that did this with the old version too (more often than now) isn't news
            if s >= RESTARTS and s > before[kind].get(name, 0):
                out.append((kind, name, f"{word} {name} keeps crashing: restarted by itself {times(s)} since the update"))
    if now["oom"]:
        s = since(now["oom"], after["oom"] or 0)
        if s >= 1 and s > (before["oom"] or 0):
            out.append(("oom", "-", f"it ran out of memory: processes were killed {times(s)} since the update"))
    m = memory(info, before, after, now, points, epoch)
    if m: out.append(("mem", "-", m))
    passed = max(0.5, (epoch - info["end"]) / 3600)
    for mount, (pct, free) in sorted(now["disk"].items()):
        if disk_pct <= 0 or mount not in after["disk"]: continue
        pct0, free0 = after["disk"][mount]
        grown = free0 - free
        if pct >= disk_pct > pct0:
            out.append(("disk", mount, f"disk {mount} is {pct}% full, {size(free)} free ({pct0}% right after the update)"))
        elif grown >= DISK_GROWN_MIB and pct - pct0 >= DISK_GROWN_PCT and pct0 < disk_pct and free / (grown / passed) <= HORIZON:
            out.append(("disk", mount, f"disk {mount} fills up: {size(grown)} more since the update, {size(free)} free: "
                                       f"full in about {hours(free / (grown / passed))} at this rate"))
    return out


def tasks(text, begin):
    """what someone did to the guest since: a rollback or restore makes the check pointless, a stop explains a stopped guest"""
    try: rows = json.loads(text)
    except ValueError: return ""
    rows = [t for t in rows if isinstance(t, dict) and int(t.get("starttime") or 0) >= begin and t.get("status", "OK") in ("OK", "")]
    if any(re.fullmatch(r"(vz|qm)(rollback|restore)", str(t.get("type"))) for t in rows): return "rolled-back"
    life = [t for t in rows if re.fullmatch(r"(vz|qm)(start|stop|shutdown|reboot|reset|suspend|resume|pause)", str(t.get("type")))]
    last = max(life, key=lambda t: int(t["starttime"]), default=None)
    return "stopped" if last and re.search(r"(stop|shutdown|suspend|pause)$", last["type"]) else ""


def info(line, start, end):
    d = {"start": start, "end": end, "pkgs": 0, "apps": "", "name": "", "snap": ""}
    try: words = shlex.split(line)
    except ValueError: words = line.split()
    for w in words:
        k, eq, v = w.partition("=")
        if not eq: continue
        if k in ("ct", "vm"): d["id"], d["label"] = v, k.upper() + v
        elif k == "pkgs": d["pkgs"] = int(v) if v.isdigit() else 0
        elif k in ("name", "snap", "apps"): d[k] = v
    return d


def split_health(msg):
    """HEALTH_MSG (health_once) -> its parts; a check's own command may contain "; " """
    return [p for p in re.split(r"; (?=(?:new failed units:|check failed:|compose /|lost:|new:|data check ))", msg.strip()) if p]


def message(d, epoch, kind, point, tag, lines):
    clock = lambda t: time.strftime("%H:%M" if epoch - t < 20 * 3600 else "%a %d %b %H:%M", time.localtime(t))
    what = [f"{d['pkgs']} package{'' if d['pkgs'] == 1 else 's'}"] if d["pkgs"] else []
    if d["apps"]: what.append(d["apps"])
    out = [f"{d['label']} {d['name']}: updated {clock(d['end'])}{' (' + '; '.join(what) + ')' if what else ''} and fine then. "
           f"Now, {hours((epoch - d['end']) / 3600)} later:"]
    for line in lines: out += [f"- {p}" for p in split_health(line)]
    if kind in ("snapshot", "backup"):
        where = f" (or in Proxmox: {d['label']} > Snapshots > {d['snap']} > Rollback)" if kind == "snapshot" else ""
        out += [f"Nothing was changed. If the update caused it, go back to before it: pve-patchpilot rollback {d['id']} {d['snap']}{where}. "
                f"Everything written to {d['label']} since {clock(point)} is lost then, including app data. "
                f"Tag it {tag} afterwards, or the next nightly run installs the same update again."]
    else:
        out += [f"Nothing was changed. The restore point from before the update ({d['snap'] or 'none'}) is gone, so there is nothing to roll back to."]
    return "\n".join(out)


def main(a):
    cmd = a[1] if len(a) > 1 else ""
    if cmd == "info" and len(a) == 5: print(json.dumps(info(a[2], int(a[3]), int(a[4]))))
    elif cmd == "age" and len(a) == 4: print(int(a[3]) - json.loads(load(a[2]))["end"])
    elif cmd == "get" and len(a) == 4: print(json.loads(load(a[2])).get(a[3], ""))
    elif cmd == "tasks" and len(a) == 3: print(tasks(sys.stdin.read(), int(a[2])))
    elif cmd == "compare" and len(a) == 9:
        for f in compare(json.loads(load(a[2])), sample(load(a[3])), sample(load(a[4])), sample(load(a[5])), history(load(a[6])), int(a[7]), int(a[8])):
            print("\t".join(f))
    elif cmd == "message" and len(a) == 7:
        print(message(json.loads(load(a[2])), int(a[3]), a[4], int(a[5]), a[6], [l for l in sys.stdin.read().splitlines() if l.strip()]))
    else:
        print(__doc__.strip(), file=sys.stderr); return 64
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
