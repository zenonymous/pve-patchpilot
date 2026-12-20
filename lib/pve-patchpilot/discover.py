#!/usr/bin/python3 -I
# SPDX-License-Identifier: GPL-3.0-or-later
"""Parsing helpers for pve-patchpilot discover (host side; guests need no python).

  discover.py compose-ls            < `docker compose ls -a --format json`
      -> TSV: name, first config file, status
  discover.py pins COMPOSE_FILE ENV_FILE
      -> TSV per image whose tag comes from a variable: var, value (from .env, else the ${VAR:-default}), image repo
  discover.py ghcr-repo IMAGE
      -> owner/name for ghcr.io/<owner>/<name>[-server|-app...] images (a guess at the GitHub repo), else nothing
"""
import json
import re
import sys

SEMVER = re.compile(r"^v?\d+\.\d+\.\d+$")


def compose_ls(stream):
    try:
        projects = json.load(stream)
    except ValueError:
        return
    for p in projects or []:
        files = (p.get("ConfigFiles") or "").split(",")
        print("\t".join([p.get("Name", ""), files[0].strip(), p.get("Status", "")]))


def read_env(path):
    env = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                env[k.strip()] = v.strip().strip("'\"")
    except OSError:
        pass
    return env


# image: repo:${VAR}  |  repo:${VAR:-default}  |  repo:${VAR-default}   (quotes optional)
IMAGE_VAR = re.compile(r"""^\s*image:\s*["']?([^\s"':]+(?::\d+/[^\s"':]+)?):\$\{([A-Za-z_][A-Za-z0-9_]*)(?::?-([^}]*))?\}""")


def pins(compose_path, env_path):
    env = read_env(env_path)
    seen = set()
    try:
        with open(compose_path, encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
    except OSError:
        return
    for line in lines:
        m = IMAGE_VAR.match(line)
        if not m:
            continue
        repo, var, default = m.group(1), m.group(2), m.group(3) or ""
        if (var, repo) in seen:
            continue
        seen.add((var, repo))
        value = env.get(var, default)
        print("\t".join([var, value, repo, "semver" if SEMVER.match(value) else "floating"]))


def ghcr_repo(image):
    m = re.match(r"^ghcr\.io/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$", image)
    if not m:
        return
    owner, name = m.groups()
    name = re.sub(r"-(server|app|web|backend|frontend)$", "", name)
    print(f"{owner}/{name}")


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "compose-ls":
        compose_ls(sys.stdin)
    elif cmd == "pins" and len(sys.argv) == 4:
        pins(sys.argv[2], sys.argv[3])
    elif cmd == "ghcr-repo" and len(sys.argv) == 3:
        ghcr_repo(sys.argv[2])
    else:
        sys.exit(__doc__)
