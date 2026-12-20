#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""pinplan.py -- decide whether a pinned version (e.g. IMMICH_VERSION=v3.4.2) may be bumped.

Reads a GitHub /releases JSON array on stdin. Prints TSV lines:
  current  <cur>                      nothing newer
  beyond   <tag>  <major|minor>       newer release outside the policy (notify-only)
  waiting  <tag>  <published_at>      newest in-policy release is younger than --min-age
  notes    <tag>  <hits>              in-policy target found, but release notes match --keywords (notify-only)
  bump     <tag>                      bump to <tag> (prefix normalised to match <cur>)
  error    <message>
Policies: patch (same major.minor) | minor (same major; default) | major (anything newer).
"""
import argparse, datetime as dt, json, re, sys

DEFAULT_KW = r"docker[- ]?compose|compose\.ya?ml|\.env\b|environment variables?|breaking change"


def ver(tag):
    m = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", tag or "")
    return tuple(map(int, m.groups())) if m else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--current", required=True)
    ap.add_argument("--policy", default="minor", choices=["patch", "minor", "major"])
    ap.add_argument("--min-age", type=float, default=3.0, help="days")
    ap.add_argument("--ack", default="", help="release notes up to this version were reviewed (several: the highest)")
    ap.add_argument("--allow", default="", help="versions beyond the policy that may be taken (approved; several: up to the highest)")
    ap.add_argument("--keywords", default=DEFAULT_KW)
    ap.add_argument("--now", default="", help="ISO timestamp (tests)")
    a = ap.parse_args()

    data = json.load(sys.stdin)  # always consume stdin (avoid SIGPIPE upstream)
    cur = ver(a.current)
    if not cur:
        print("error\t%s is not an explicit X.Y.Z pin" % a.current)
        return
    now = dt.datetime.fromisoformat(a.now.replace("Z", "+00:00")) if a.now else dt.datetime.now(dt.timezone.utc)
    pub = lambda r: dt.datetime.fromisoformat(r["published_at"].replace("Z", "+00:00"))
    rel = [r for r in data if not r.get("draft") and not r.get("prerelease") and ver(r.get("tag_name"))]
    newer = sorted((r for r in rel if ver(r["tag_name"]) > cur), key=lambda r: ver(r["tag_name"]))

    allow = max((v for v in map(ver, a.allow.split()) if v), default=None)

    def in_policy(v):
        if allow and v <= allow:
            return True
        if a.policy == "patch":
            return v[:2] == cur[:2]
        if a.policy == "minor":
            return v[0] == cur[0]
        return True

    inside = [r for r in newer if in_policy(ver(r["tag_name"]))]
    outside = [r for r in newer if not in_policy(ver(r["tag_name"]))]
    if outside:
        top = outside[-1]
        level = "major" if ver(top["tag_name"])[0] > cur[0] else "minor"
        print("beyond\t%s\t%s" % (top["tag_name"], level))
    ripe = [r for r in inside if (now - pub(r)).total_seconds() >= a.min_age * 86400]
    if inside and (not ripe or ripe[-1] is not inside[-1]):
        print("waiting\t%s\t%s" % (inside[-1]["tag_name"], inside[-1]["published_at"]))
    if ripe:
        tgt = ripe[-1]
        ack = max((v for v in map(ver, a.ack.split()) if v), default=(0, 0, 0))
        kw = re.compile(a.keywords, re.I)
        hits = []
        for r in inside:
            v = ver(r["tag_name"])
            if v <= ver(tgt["tag_name"]) and v > ack and kw.search(r.get("body") or ""):
                found = sorted({m.lower() for m in kw.findall(r.get("body") or "")})
                hits.append("%s(%s)" % (r["tag_name"], ",".join(found)))
        if hits:
            print("notes\t%s\t%s" % (tgt["tag_name"], " ".join(hits)))
        else:
            t = tgt["tag_name"].lstrip("v")
            print("bump\t%s" % (("v" + t) if a.current.startswith("v") else t))
    if not newer:
        print("current\t%s" % a.current)


if __name__ == "__main__":
    main()
