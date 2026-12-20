#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""scriptdiff.py -- review what changed in community helper scripts between two commits before running them.

  scriptdiff.py OWN SHARED [OLD_DIR] < GitHub compare JSON  (GET /repos/OWNER/REPO/compare/OLD...NEW)
      OWN:     comma-separated path prefixes of the app's own script(s) (e.g. "ct/homarr.sh"): every finding holds
      SHARED:  prefixes of shared library files the update loads (e.g. "lib/,misc/"): new download hosts there are
               only reported (shared code changes weekly and serves many apps); the other findings hold
      OLD_DIR: optional; the *old* versions of the changed files at their repo paths: a host the old file already
               used is not new
  prints one JSON object: {"files": n, "added": n, "risk": "none"|"info"|"hold", "hold": [...], "info": [...]}

Only *added* lines are judged (removing something is never risky). Findings:
  new download host      a URL host in an added line that appears nowhere in the removed or unchanged lines of
                         the diff and is not a well-known host for these scripts
  pipe to a shell        curl/wget output run by sh/bash (| sh, | bash, bash <(curl ...), eval "$(curl ...)")
  hidden code            base64 / xxd decoded and run, or long base64 blobs
  remote access          /dev/tcp/, nc -e, socat exec, writing authorized_keys, new users
  destructive            rm -rf on /, chmod 777 on system paths, dd to a disk device
"""
import json, os, re, sys
from urllib.parse import urlparse

KNOWN_HOSTS = {
    "github.com", "raw.githubusercontent.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com",
    "community-scripts.github.io", "helper-scripts.com", "deb.debian.org", "security.debian.org", "archive.ubuntu.com",
    "security.ubuntu.com", "dl-cdn.alpinelinux.org", "download.docker.com", "get.docker.com", "registry.npmjs.org",
    "nodejs.org", "deb.nodesource.com", "pypi.org", "files.pythonhosted.org", "astral.sh", "ghcr.io",
}
URL = re.compile(r"https?://([A-Za-z0-9.-]+)")
OWN = re.compile(r"https://(raw\.githubusercontent\.com|github\.com)/community-scripts/[^\s\"')]*")
OTHER_URL = re.compile(r"https?://")
RULES = [
    ("pipe to a shell", re.compile(r"(curl|wget)[^|;&\n]*\|\s*(sudo\s+)?(ba|z|da)?sh\b|(ba)?sh\s+<\(\s*(curl|wget)|eval\s+\"?\$\(\s*(curl|wget)")),
    ("hidden code", re.compile(r"(base64\s+(-d|--decode)|xxd\s+-r)[^\n]*\|\s*(ba)?sh\b|[A-Za-z0-9+/]{120,}={0,2}")),
    ("remote access", re.compile(r"/dev/tcp/|\bnc\b[^\n]*\s-e\s|socat[^\n]*exec:|authorized_keys|\buseradd\b|\badduser\b")),
    ("destructive", re.compile(r"rm\s+-[a-zA-Z]*r[a-zA-Z]*f?\s+/(\s|$|\*)|chmod\s+(-R\s+)?777\s+/(etc|usr|bin|root)|\bdd\b[^\n]*of=/dev/(sd|nvme|vd)")),
]


def review(doc, own, shared, old_dir=None):
    match = lambda fn, ps: any(fn.startswith(p) for p in ps)
    files = [f for f in doc.get("files") or [] if match(f.get("filename", ""), own + shared)]
    added, seen_hosts, hold, info = [], set(), [], []
    for f in files:   # the old version of each changed file: hosts it already used
        if old_dir:
            try:
                with open(os.path.join(old_dir, f["filename"]), encoding="utf-8", errors="replace") as fh:
                    seen_hosts.update(h.lower() for h in URL.findall(fh.read()))
            except OSError:
                pass
    # GitHub leaves out the patch of large diffs and lists at most 300 files: what can't be read can't pass
    if len(doc.get("files") or []) >= 300:
        hold.append("cannot review: the change lists 300 files or more (GitHub's limit), so the list may be incomplete")
    for f in files:
        if not f.get("patch") and (f.get("changes") or 0) > 0:
            hold.append(f"cannot review {f['filename']}: GitHub sent no diff for it (too large)")
    for f in files:
        for line in (f.get("patch") or "").split("\n"):
            if line.startswith("+++") or line.startswith("---"):
                continue
            if line.startswith("+"):
                added.append((f["filename"], line[1:]))
            else:   # removed or context lines: hosts already used before
                seen_hosts.update(h.lower() for h in URL.findall(line))
    for fn, text in added:
        mine = match(fn, own)
        for host in {h.lower() for h in URL.findall(text)}:
            if host not in seen_hosts and host not in KNOWN_HOSTS and not host.endswith(".github.io"):
                (hold if mine else info).append(f"new download host {host} ({fn}: {text.strip()[:120]})")
                seen_hosts.add(host)
        for name, rx in RULES:
            if rx.search(text):
                # these scripts load their own code this way all the time: only flag fetch-and-run from elsewhere
                if name == "pipe to a shell" and OWN.search(text) and not OTHER_URL.search(OWN.sub("", text)):
                    continue
                hold.append(f"{name} ({fn}: {text.strip()[:120]})")
    risk = "hold" if hold else "info" if info else "none"
    return {"files": len(files), "added": len(added), "risk": risk, "hold": hold, "info": info}


def main(argv):
    split = lambda i: [p for p in (argv[i] if len(argv) > i else "").split(",") if p]
    own, shared, old_dir = split(1), split(2), (argv[3] if len(argv) > 3 else None)
    fail = lambda why: print(json.dumps({"files": 0, "added": 0, "risk": "hold", "hold": [why], "info": []}))
    try:
        doc = json.load(sys.stdin)
    except Exception as e:
        fail(f"could not read the comparison: {e}"); return 0
    if not isinstance(doc, dict) or "files" not in doc:
        fail("GitHub returned no file list (rate limit or unknown commit?)"); return 0
    print(json.dumps(review(doc, own, shared, old_dir)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
