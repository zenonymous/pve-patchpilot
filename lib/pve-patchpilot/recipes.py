#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""App recipes (recipes/NAME.conf): data about one app, read by the parser of the settings; nothing in them is run here.

  recipes.py files DIR            the paths that `file:` lines ask for, one per line
  recipes.py match DIR <PROBE     PROBE = what runs in a guest (RECIPE_PROBE_SH in recipes.sh) -> for each app found
                                  "app<TAB>NAME", "health<TAB>CHECK", "data<TAB>COUNT", ready for CHECKS and CANARIES
  recipes.py preset DIR NAME      the counts of one recipe (CANARIES=(preset:NAME)); rc 1: none, or only for a compose project
  recipes.py list DIR             for people
  recipes.py check DIR            are they well-formed? (tests)

  RECIPE_NAME    the app's name
  RECIPE_FIND    one of these is enough: image:REPOSITORY (a running container), unit:NAME.service (running), file:PATH
  RECIPE_HEALTH  as CHECKS. {ip}: the guest's address; {port:N}: where the container's port N is published
  RECIPE_DATA    as CANARIES, with a name. {dir}: the folder of the container's compose project
"""
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ppconf  # noqa: E402

SAFE = re.compile(r"/[A-Za-z0-9_./-]*")     # a folder that may go into a command without quotes
HOLE = re.compile(r"\{(ip|dir|port:[0-9]+)\}")
HEALTH = re.compile(r"(https?://\{ip\}|tcp:\{ip\}:|dns:\{ip\}:|guest:).+")
DATA = re.compile(r"[a-z0-9-]+\|(pg:\{dir\}:[a-z0-9_-]+:[A-Za-z0-9_]+|files:/?\S+|cmd:.+?)(\|[0-9]+)?")
FIND = re.compile(r"image:[a-z0-9.-]+(/[a-z0-9._-]+)+|unit:[A-Za-z0-9@_.-]+\.service|file:/\S+")


def load(folder):
    """-> ({id: {"name", "find", "health", "data"}}, [what is wrong])"""
    out, errs = {}, []
    for f in sorted(os.listdir(folder)):
        rid = f[:-5]
        if not f.endswith(".conf") or not re.fullmatch(r"[a-z0-9-]+", rid):
            errs.append(f"{f}: name: only a-z, 0-9 and -, ending in .conf"); continue
        got, bad = ppconf.load("recipe", os.path.join(folder, f))
        if bad:
            errs += [f"{f}:{n}: {m}" for n, m in bad]; continue
        d = dict(got)
        out[rid] = {"name": d.get("RECIPE_NAME", ""), **{k: d.get("RECIPE_" + k.upper(), []) for k in ("find", "health", "data")}}
    return out, errs


def check(folder):
    recipes, errs = load(folder)
    seen = {}
    for rid, r in recipes.items():
        def bad(msg): errs.append(f"{rid}.conf: {msg}")
        if not r["name"]: bad("no RECIPE_NAME")
        if not r["find"]: bad("no RECIPE_FIND")
        if not r["health"] and not r["data"]: bad("neither RECIPE_HEALTH nor RECIPE_DATA")
        for kind, rx in (("find", FIND), ("health", HEALTH), ("data", DATA)):
            for v in r[kind]:
                if not rx.fullmatch(v): bad(f"RECIPE_{kind.upper()}: not understood: {v}")
        by_image = all(v.startswith("image:") for v in r["find"])
        for v in r["health"] + r["data"]:
            if not by_image and re.search(r"\{(dir|port:)", v): bad(f"{{dir}} and {{port:N}} need image: in RECIPE_FIND: {v}")
        for v in r["data"]:
            n = v.split("|")[0]
            if n in seen: bad(f"the count {n} is in {seen[n]}.conf too")
            seen[n] = rid
    return errs


def repository(image):
    """ghcr.io/a/b:v1@sha256:... -> ghcr.io/a/b; docker.io/library/x -> x"""
    image = image.split("@")[0]
    head, _, last = image.rpartition("/")
    image = (head + "/" if head else "") + last.split(":")[0]
    return re.sub(r"^(docker\.io|index\.docker\.io)/(library/)?", "", image)


def fill(text, where):
    """text with {dir} and {port:N} filled in ({ip} stays: check_spec knows it); None: not known for this guest"""
    missing = False

    def one(m):
        nonlocal missing
        k = m.group(1)
        if k == "ip": return m.group(0)
        v = where.get(k)
        if v is None: missing = True
        return v or ""
    text = HOLE.sub(one, text)
    return None if missing else text


def match(recipes, probe):
    images, things = [], set()
    for line in probe.splitlines():
        f = line.split("\t")
        if f[0] == "image" and len(f) >= 4:
            where = {}
            if SAFE.fullmatch(f[3]): where["dir"] = f[3]
            for host, port, inner in re.findall(r"([0-9.]+|\[[0-9a-f:]+\]):([0-9]+)->([0-9]+)/tcp", f[2]):
                if not host.startswith("127.") and host != "[::1]": where.setdefault("port:" + inner, port)
            images.append((repository(f[1]), where))
        elif f[0] in ("unit", "file") and len(f) == 2: things.add(line.replace("\t", ":"))
    out = []
    for r in recipes.values():
        want = {v[6:] for v in r["find"] if v.startswith("image:")}
        places = [w for repo, w in images if repo in want]
        if not places and not things & set(r["find"]): continue
        out.append(("app", r["name"]))
        if len(places) > 1: continue   # two of them in one guest: which one is meant? Named, but not checked
        for kind in ("health", "data"):
            out += [(kind, v) for v in (fill(v, places[0] if places else {}) for v in r[kind]) if v is not None]
    return out


def main(argv):
    if len(argv) < 3 or argv[1] not in ("files", "match", "preset", "list", "check"):
        print(__doc__.strip(), file=sys.stderr); return 64
    cmd, folder = argv[1], argv[2]
    if cmd == "check":
        errs = check(folder)
        for e in errs: print(e)
        return 1 if errs else 0
    recipes, _ = load(folder)
    if cmd == "files":
        for p in sorted({v[5:] for r in recipes.values() for v in r["find"] if v.startswith("file:")}): print(p)
    elif cmd == "match":
        for kind, v in match(recipes, sys.stdin.read()): print(f"{kind}\t{v}")
    elif cmd == "preset":
        r = recipes.get(argv[3]) if len(argv) > 3 else None
        data = [fill(v, {}) for v in r["data"]] if r else []
        if not data or None in data: return 1
        print("\n".join(data))
    else:
        print("Apps that pve-patchpilot recognises in a guest. Around an update it checks that they are healthy and counts their data;\n"
              "if that gets worse, the guest is rolled back. Your own CHECKS and CANARIES for a guest come first (RECIPES=0: only those).")
        for rid, r in sorted(recipes.items()):
            print(f"\n{r['name']} ({rid})\n  recognised by   " + " or ".join(r["find"]))
            if r["health"]: print("  healthy when    " + "; ".join(r["health"]))
            if r["data"]: print("  counts          " + ", ".join(v.split("|")[0] for v in r["data"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
