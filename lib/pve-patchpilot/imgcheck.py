#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""imgcheck.py -- Docker image preflight: does the new image still fit its compose file?

Run between `docker compose pull` and `docker compose up` by compose_update; all facts come from the guest, every
decision is made here. Work dir W holds the files of each step:

  imgcheck.py refs W        W/config.json (docker compose config --format json), W/containers ("service image-id"
                            per existing container) -> "service ref current-id" per service that has a container and
                            an image ref
  imgcheck.py plan W        + W/images ("@@new SVC ID" / "@@old SVC ID" headers, each followed by the image's
                            Config JSON, or nothing when the ref is gone) -> "image-id path" lines to check for
                            existence in that image (healthcheck binaries, /bin/sh, os-release)
  imgcheck.py verdict W [ACK]
                            + W/files ("Y|N image-id path" lines, "@@os image-id" + os-release text) ->
                            "HOLD svc ack-token reason" / "INFO svc reason" lines. ACK: "svc@id12 ..." holds to accept.
  imgcheck.py wait STATE GUEST DIR DAYS NOW
                            stdin: "svc new-id current-id" per service -> "svc new-id12 seen-days reason-days" for each
                            service whose new image is too young (IMAGE_MIN_AGE_DAYS); keeps STATE (when each was first seen)

What holds a service (it keeps running its current image; everything else in the project is updated):
  - its healthcheck runs a program the old image had and the new one doesn't (2026-12-01: an image went distroless
    and dropped curl; the compose healthcheck called curl and the container turned unhealthy);
  - it no longer runs as the same user and has volumes or bind mounts (files written by the old user may not be
    writable any more);
  - a path it mounts was a declared VOLUME of the old image, and the new image declares its volumes elsewhere;
  - a container port it publishes was exposed by the old image and the new image exposes other ports instead.
Reported only: another base system (os-release), no shell any more, changed entrypoint.
"""
import json, os, sys

DEFAULT_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
SH_BUILTINS = {"exit", "test", "[", "[[", "echo", "printf", "true", "false", "cd", "set", "if", "!", "{", "(", "exec"}


def read(w, name, default=""):
    try:
        with open(os.path.join(w, name), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def services(w):
    try:
        return (json.loads(read(w, "config.json", "{}")) or {}).get("services") or {}
    except ValueError:
        return {}


def refs(w):
    cur = {}
    for line in read(w, "containers").splitlines():
        p = line.split()
        if len(p) == 2 and p[0]: cur.setdefault(p[0], p[1])
    out = []
    for name, s in sorted(services(w).items()):
        if name in cur and s.get("image"):
            out.append(f"{name} {s['image']} {cur[name]}")
    return out


def images(w):
    """-> {svc: {"old": (id, cfg|None), "new": (id, cfg|None)}}"""
    res, cur = {}, None
    for line in read(w, "images").splitlines():
        if line.startswith("@@"):
            p = line[2:].split()
            kind, svc, iid = p[0], p[1] if len(p) > 1 else "", p[2] if len(p) > 2 else ""
            cur = (svc, kind)
            res.setdefault(svc, {})[kind] = (iid, None)
        elif cur and line.strip():
            svc, kind = cur
            try:
                res[svc][kind] = (res[svc][kind][0], json.loads(line) or {})
            except ValueError:
                pass
    return res


def env_path(cfg):
    for e in (cfg or {}).get("Env") or []:
        if e.startswith("PATH="): return e[5:] or DEFAULT_PATH
    return DEFAULT_PATH


def healthcheck(svc, cfg):
    """-> the effective healthcheck test list, or None"""
    hc = svc.get("healthcheck")
    if hc is not None:
        if hc.get("disable") or (hc.get("test") or [None])[0] == "NONE": return None
        if hc.get("test"): return hc["test"]
    t = ((cfg or {}).get("Healthcheck") or {}).get("Test")
    if not t or t[0] == "NONE": return None
    return t


def hc_programs(test):
    """-> programs the healthcheck needs: [(name-or-path, label)]"""
    if not test: return []
    if isinstance(test, str): test = ["CMD-SHELL", test]
    kind, rest = test[0], test[1:]
    if kind == "CMD" and rest: return [rest[0]]
    if kind == "CMD-SHELL" and rest:
        first = (rest[0].split() or [""])[0]
        need = ["/bin/sh"]
        if first and first not in SH_BUILTINS and "=" not in first and "$" not in first: need.append(first)
        return need
    return []


def candidates(prog, cfg):
    if "/" in prog:
        return [prog] if prog.startswith("/") else []
    return [d.rstrip("/") + "/" + prog for d in env_path(cfg).split(":") if d.startswith("/")]


def plan(w):
    svcs, imgs, checks = services(w), images(w), set()
    for name, i in imgs.items():
        if "old" not in i or "new" not in i or not i["new"][0] or i["old"][0] == i["new"][0]: continue
        s = svcs.get(name, {})
        for kind in ("old", "new"):
            iid, cfg = i[kind]
            if not iid: continue
            progs = set(hc_programs(healthcheck(s, i["old"][1]))) | set(hc_programs(healthcheck(s, i["new"][1])))
            for prog in progs | {"/bin/sh"}:
                for c in candidates(prog, cfg): checks.add(f"{iid} {c}")
            checks.add(f"{iid} @os")
    return sorted(checks)


def files(w):
    have, osr, cur = set(), {}, None
    for line in read(w, "files").splitlines():
        if line.startswith("@@os "):
            cur = line[5:].strip(); osr[cur] = {}
        elif line[:2] in ("Y ", "N "):
            cur = None
            p = line.split(" ", 2)
            if len(p) == 3 and p[0] == "Y": have.add((p[1], p[2]))
        elif cur is not None and "=" in line:
            k, v = line.split("=", 1)
            osr[cur][k.strip()] = v.strip().strip('"')
    return have, osr


def user(cfg):
    u = ((cfg or {}).get("User") or "").strip()
    return "root" if u in ("", "0", "root", "0:0", "root:root") else u


def short(iid):
    return (iid.split(":", 1)[-1])[:12]


def mounts(svc):
    return [v.get("target") for v in svc.get("volumes") or [] if isinstance(v, dict) and v.get("target")]


def verdict(w, ack=""):
    svcs, imgs = services(w), images(w)
    have, osr = files(w)
    acked = set(ack.split())
    out = []
    for name in sorted(imgs):
        i = imgs[name]
        if "old" not in i or "new" not in i: continue
        (oid, ocfg), (nid, ncfg) = i["old"], i["new"]
        if not nid or oid == nid or ncfg is None or ocfg is None: continue
        s, hold, info = svcs.get(name, {}), [], []
        found = lambda iid, cfg, prog: any((iid, c) in have for c in candidates(prog, cfg))
        # healthcheck program
        for prog in hc_programs(healthcheck(s, ncfg)):
            if found(oid, ocfg, prog) and not found(nid, ncfg, prog):
                hold.append(f"its healthcheck runs {prog}, which the new image no longer has")
            elif not found(nid, ncfg, prog) and not found(oid, ocfg, prog):
                info.append(f"its healthcheck runs {prog}, which neither image has (it was failing before)")
        # user
        if not s.get("user") and user(ocfg) != user(ncfg):
            msg = f"the new image runs as {user(ncfg)} instead of {user(ocfg)}"
            (hold if mounts(s) else info).append(msg + (": files in its volumes may no longer be writable" if mounts(s) else ""))
        # declared volumes
        ov, nv = set((ocfg.get("Volumes") or {})), set((ncfg.get("Volumes") or {}))
        for t in mounts(s):
            if t in ov and t not in nv:
                if nv: hold.append(f"it mounts {t}, but the new image keeps its data in {', '.join(sorted(nv))}")
                else: info.append(f"the new image no longer declares {t} as a volume")
        # published ports
        oe, ne = set((ocfg.get("ExposedPorts") or {})), set((ncfg.get("ExposedPorts") or {}))
        for p in s.get("ports") or []:
            if not isinstance(p, dict) or not p.get("target"): continue
            key = f"{p['target']}/{p.get('protocol') or 'tcp'}"
            if key in oe and key not in ne and ne:
                hold.append(f"it publishes {key}, but the new image exposes {', '.join(sorted(ne))} instead")
        # reported only
        o, n = osr.get(oid, {}), osr.get(nid, {})
        on = (o.get("ID", ""), o.get("VERSION_ID", "")); nn = (n.get("ID", ""), n.get("VERSION_ID", ""))
        if on != nn and (on[0] or nn[0]):
            info.append(f"base system {' '.join(x for x in on if x) or 'unknown'} -> {' '.join(x for x in nn if x) or 'unknown (no os-release, e.g. distroless)'}")
        if (oid, "/bin/sh") in have and (nid, "/bin/sh") not in have:
            info.append("the new image has no shell (/bin/sh)")
        if (ocfg.get("Entrypoint") or []) != (ncfg.get("Entrypoint") or []):
            info.append("entrypoint changed")
        token = f"{name}@{short(nid)}"
        if hold and token in acked:
            info += [h + " (accepted)" for h in hold]; hold = []
        for h in hold: out.append(f"HOLD {name} {token} {h}")
        for x in info: out.append(f"INFO {name} {x}")
    return out


WAIT_MAX_DAYS = 14   # a tag that changes all the time would never be old enough: after this long the newest image goes in


def wait(state, guest, folder, days, now, lines):
    """state rows: guest, dir, service, image, first seen, waiting since (epoch). The age counts from when this host first
    saw the image: the creation date inside an image is often missing or set to a fixed day."""
    rows = {}
    try:
        with open(state, encoding="utf-8") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) == 6 and p[4].isdigit() and p[5].isdigit(): rows[tuple(p[:3])] = (p[3], int(p[4]), int(p[5]))
    except OSError: pass
    old = {k: v for k, v in rows.items() if k[:2] == (guest, folder)}
    rows = {k: v for k, v in rows.items() if k[:2] != (guest, folder)}
    out = []
    for line in lines:
        p = line.split()
        if len(p) != 3 or p[1] == p[2]: continue   # no new image (or not known): nothing to wait for
        k = (guest, folder, p[0])
        img, seen, since = old.get(k, ("", now, now))
        if img != p[1]: seen = now
        if seen > now or since > now: seen = since = now   # the clock was set back
        rows[k] = (p[1], seen, since)
        age, waited = (now - seen) // 86400, (now - since) // 86400
        # an hour of slack: a nightly run that starts a little earlier than N days ago still counts as N days
        if now - seen + 3600 < days * 86400 and now - since + 3600 < max(days, WAIT_MAX_DAYS) * 86400:
            out.append(f"{p[0]} {short(p[1])} {age} {waited}")
    tmp = state + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        for k, v in sorted(rows.items()): f.write("\t".join([*k, *map(str, v)]) + "\n")
    os.replace(tmp, state)
    return out


def main(argv):
    if len(argv) == 7 and argv[1] == "wait":
        for x in wait(argv[2], argv[3], argv[4], int(argv[5]), int(argv[6]), sys.stdin): print(x)
        return 0
    if len(argv) < 3 or argv[1] not in ("refs", "plan", "verdict"):
        print(__doc__, file=sys.stderr); return 64
    w = argv[2]
    lines = {"refs": lambda: refs(w), "plan": lambda: plan(w),
             "verdict": lambda: verdict(w, argv[3] if len(argv) > 3 else "")}[argv[1]]()
    for l in lines: print(l)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
