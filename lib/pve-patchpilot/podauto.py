#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""podauto.py -- the `podman-auto` app: reads what `podman auto-update --format json` said, per user. Pure: text in,
text out.

  podauto.py plan|apply < lines "USER<TAB>RC<TAB>TIMER<TAB>JSON<TAB>STDERR"
      USER: root or a rootless user; RC: podman's exit code; TIMER: enabled | disabled (podman-auto-update.timer);
      JSON: podman's output on one line (may be empty: no container with an io.containers.autoupdate label)
      -> line 1: "STATE<TAB>N"   STATE: none (no auto-update container anywhere) | current | pending (plan) |
                                 updated (apply) | failed (apply: a unit that didn't come back, rolled back by Podman,
                                 or podman itself failed); N: containers pending / updated / failed
         line 2: the text for the run log and the result line
         then "timer<TAB>USER" for each user whose podman-auto-update.timer is enabled (it updates outside the snapshot)
         "nopull<TAB>USER<TAB>CONTAINERS" for those whose new image could not be checked or downloaded (nothing changed)
         and "err<TAB>USER<TAB>TEXT" for each user podman couldn't be asked (a notice, never a failed update)
"""
import json
import re
import sys


def parse(lines):
    users = []
    for l in lines:
        p = l.rstrip("\n").split("\t")
        if len(p) < 3 or not p[0]:
            continue
        user, rc, timer = p[0], p[1], p[2]
        raw = p[3] if len(p) > 3 else ""
        err = p[4] if len(p) > 4 else ""
        items = []
        if raw.strip() and raw.strip() != "null":
            try:
                items = json.loads(raw)
            except ValueError:
                err = err or "unreadable output: " + raw[:120]
                items = []
        if not isinstance(items, list):
            items = []
        users.append((user, rc, timer, items, err.strip()))
    return users


def who(user, it):
    name = it.get("ContainerName") or it.get("Container") or it.get("Unit") or "?"
    return name if user == "root" else f"{user}/{name}"


def not_downloaded(it, err):
    """A "failed" container whose only error is that its new image could not be checked or downloaded (registry error,
    rate limit, network): Podman changed nothing and it still runs, so there is nothing to roll back."""
    cid = str(it.get("ContainerID") or str(it.get("Container") or "").split(" ")[0])
    unit = str(it.get("Unit") or "")
    if len(cid) < 12 or re.search(r"rolling back image for container " + re.escape(cid), err):
        return False
    if unit and f"restarting unit {unit} during" in err:
        return False
    return bool(re.search(r"(checking image updates|updating image) for container " + re.escape(cid), err))


def summarize(mode, users):
    out, extra = [], []
    pend, upd, bad, cur, errs, nopull = [], [], [], 0, [], []
    for user, rc, timer, items, err in users:
        if timer == "enabled":
            extra.append(f"timer\t{user}")
        if not items and (rc not in ("0", "") or err.startswith("unreadable output")):
            errs.append((user, err or f"podman auto-update exited {rc}"))
            continue
        for it in items:
            u = str(it.get("Updated", "")).lower()
            img = it.get("Image") or "?"
            if u == "pending":
                pend.append(f"{who(user, it)} ({img})")
            elif u == "true":
                upd.append(f"{who(user, it)} ({img})")
            elif u == "failed" and not_downloaded(it, err):
                nopull.append((user, f"{who(user, it)} ({img})"))
            elif u in ("failed", "rolled back", "rolled-back"):
                bad.append(f"{who(user, it)} ({img}, {u})")
            else:
                cur += 1
        if rc not in ("0", "") and items and not bad and not any(n[0] == user for n in nopull):
            bad.append(f"{user}: podman auto-update exited {rc}{': ' + err if err else ''}")
    for user, e in errs:
        extra.append(f"err\t{user}\t{e}")
    for u in dict.fromkeys(n[0] for n in nopull):
        extra.append(f"nopull\t{u}\t{', '.join(t for x, t in nopull if x == u)}")
    total = len(pend) + len(upd) + len(bad) + len(nopull) + cur
    if bad:
        state, n = "failed", len(bad)
        text = f"podman auto-update FAILED for {', '.join(bad)}" + (f"; updated {', '.join(upd)}" if upd else "")
    elif mode == "apply" and upd:
        state, n, text = "updated", len(upd), f"podman auto-update: {', '.join(upd)}"
    elif mode == "plan" and pend:
        state, n, text = "pending", len(pend), f"podman auto-update: would update {', '.join(pend)}"
    elif total:
        state, n, text = "current", 0, f"podman auto-update: {cur} container(s) current"
    elif errs:
        state, n, text = "none", 0, "podman auto-update: could not ask " + ", ".join(u for u, _ in errs)
    else:
        state, n, text = "none", 0, "podman auto-update: no container with an io.containers.autoupdate label"
    if nopull:
        text += f"; image not downloaded, unchanged: {', '.join(t for _, t in nopull)}"
    out.append(f"{state}\t{n}")
    out.append(text)
    return out + extra


def main(argv):
    if len(argv) != 2 or argv[1] not in ("plan", "apply"):
        print(__doc__, file=sys.stderr)
        return 64
    for l in summarize(argv[1], parse(sys.stdin.read().splitlines())):
        print(l)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
