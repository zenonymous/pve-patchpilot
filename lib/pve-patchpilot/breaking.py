#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""breaking.py -- which breaking changes of the community scripts concern one app (pure: reads files, prints a verdict).

  breaking.py check NAMES SINCE ASOF NOW ACKS LIST FEED
  breaking.py check NAMES SINCE ASOF NOW ACKS LIST --own FEED...
        NAMES   the names of the app's script, comma-separated
        SINCE   epoch: changes merged before it were in the scripts that ran on this guest last time
        ASOF    epoch: changes merged before it are in the scripts that would run now
        ACKS    the approved ones, separated by blanks: pr12345 ...
        LIST    community-scripts.org/api/breaking-changes (JSON: the last 30 days, with the steps to take)
        FEED    .../api/breaking-changes/rss: the last 40 of all apps, older ones too; with --own the app's own feed(s)
                (/rss?slug=NAME), which go back to its first one
  The first line, separated by tabs: STATE TOKENS FROM ("-" = empty)
        none   nothing new for this app
        ok     TOKENS are new, approved, and in the scripts that would run now
        later  TOKENS are approved, but the scripts that would run now don't have them yet: they do after FROM (epoch)
        hold   TOKENS wait for an approval (FROM as above, for the last of them that isn't in the scripts yet)
        feed   FEED doesn't go back to SINCE: ask again with --own
  then (not for none and feed) a headline about TOKENS and the details. rc 1: a list can't be read, or doesn't look like one.

The texts are the project's, written by many people: control characters go, lengths are limited, and a link is only shown if
it is a pull request of the project.
"""
import hashlib, json, re, sys
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from email.utils import parsedate_to_datetime

MARGIN = 60          # seconds between a merge and its commit; the same rule decides "ran last time" and "runs now"
PR = re.compile(r"https://github\.com/community-scripts/[A-Za-z0-9._-]+/pull/(\d+)")
AFFECTED = re.compile(r"\s*Affected scripts?: (.*?)\. Severity: (\w+)\.\s*$", re.S)


class Unreadable(Exception):
    pass


def clean(s, n):
    s = " ".join("".join(c if c.isprintable() else " " for c in str(s or "")).split())
    return s if len(s) <= n else s[:n - 3].rstrip() + "..."


def when(s):   # "2026-12-07 20:30:00.000Z" -> epoch; None if it isn't a date (counts as new and in the scripts: hold it)
    m = re.match(r"(\d{4})-(\d\d)-(\d\d)[T ](\d\d):(\d\d)(?::(\d\d))?", str(s or ""))
    try:
        return int(datetime(*(int(x or 0) for x in m.groups()), tzinfo=timezone.utc).timestamp()) if m else None
    except ValueError:
        return None


def entry(slugs, number, title, summary, severity, merged, block=False, steps=()):
    title, summary = clean(title, 200), clean(summary, 600)
    if re.sub(r"[^a-z]", "", summary.lower()) in ("", "breakingchange", re.sub(r"[^a-z]", "", title.lower())): summary = ""
    number = str(number or "")
    token = "pr" + number if number.isdigit() else "bc" + hashlib.sha1(f"{','.join(slugs)}|{title}".encode()).hexdigest()[:8]
    return {"slugs": slugs, "token": token, "title": title, "summary": summary, "critical": severity == "critical", "merged": merged,
            "url": "", "block": block, "steps": [s for s in (clean(x, 300) for x in list(steps)[:10]) if s]}


def read_list(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f: data = json.load(f)
    except (OSError, ValueError) as e:
        raise Unreadable(f"list: {e}")
    if not isinstance(data, list): raise Unreadable("list: not a JSON list")
    out = []
    for d in data:
        if not isinstance(d, dict) or not isinstance(d.get("slug"), str): raise Unreadable("list: an entry without a slug")
        steps = d.get("pre_update_steps")
        e = entry([d["slug"].lower()], d.get("pr_number"), d.get("pr_title"), d.get("summary"), d.get("severity"), when(d.get("merged_at")),
                  d.get("action") == "block", steps if isinstance(steps, list) else ())
        m = PR.fullmatch(str(d.get("pr_url") or "")); e["url"] = m.group(0) if m else ""
        out.append(e)
    return out


def read_feed(path):
    try:
        with open(path, "rb") as f: raw = f.read()
        if b"<!DOCTYPE" in raw or b"<!ENTITY" in raw: raise Unreadable("feed: a DTD")
        root = ET.fromstring(raw)
    except (OSError, ET.ParseError) as e:
        raise Unreadable(f"feed: {e}")
    if root.tag != "rss" or root.find("channel") is None: raise Unreadable("feed: not RSS")
    out = []
    for i in root.iter("item"):
        text, m = i.findtext("description") or "", AFFECTED.search(i.findtext("description") or "")
        if not m: raise Unreadable("feed: an item that doesn't name its scripts")
        slugs, title = [s.strip().lower() for s in m.group(1).split(",")], (i.findtext("title") or "").strip()
        tail = "(" + ", ".join(slugs) + ")"
        if title.lower().endswith(tail): title = title[:-len(tail)]
        link = next((p for p in (PR.fullmatch((i.findtext(t) or "").strip()) for t in ("guid", "link")) if p), None)
        try: merged = int(parsedate_to_datetime(i.findtext("pubDate")).timestamp())
        except (TypeError, ValueError, AttributeError): merged = None
        e = entry(slugs, link.group(1) if link else "", title, text[:m.start()], m.group(2), merged)
        e["url"] = link.group(0) if link else ""
        out.append(e)
    return out


def included(merged, asof):   # were scripts of the moment ASOF already changed by this?
    return merged is not None and merged + MARGIN <= asof


def check(names, since, asof, now, acks, listfile, feeds, own):
    names, acks = {n.lower() for n in names.split(",") if n}, set(acks.split())
    active, old = read_list(listfile), [e for f in feeds for e in read_feed(f)]
    if not own:
        dates = [e["merged"] for e in old if e["merged"] is not None]
        if not dates: raise Unreadable("feed: empty")          # the list of all apps is never empty
        if since < min(dates): return "feed", [], None
    found = {}
    for e in old + active:                                     # the JSON entry has more to say: it comes last and wins
        if names & set(e["slugs"]) and not included(e["merged"], since): found[e["token"]] = e
    new = sorted(found.values(), key=lambda e: (e["merged"] or 0, e["token"]))
    if not new: return "none", [], None
    wait = [e for e in new if e["token"] not in acks]
    show = wait or new
    late = [e["merged"] + MARGIN + now - asof for e in show if e["merged"] is not None and not included(e["merged"], asof)]
    if not wait and late: show = [e for e in show if not included(e["merged"], asof)]
    return "hold" if wait else "later" if late else "ok", show, max(late) if late else None


def text(show):
    def name(e):
        d = datetime.fromtimestamp(e["merged"]).strftime("%-d %b %Y") if e["merged"] is not None else "no date"
        return f"{e['title'] or 'no title'} ({'critical, ' if e['critical'] else ''}{d})"
    one = len(show) == 1
    yield "breaking change in the community scripts: " + name(show[0]) if one else f"{len(show)} breaking changes in the community scripts"
    for e in show:
        if not one: yield "  - " + name(e)
        for x in ([e["summary"]] if e["summary"] else []) + ["Before the update: " + s for s in e["steps"]] + \
                 (["The project itself stops unattended updates for this one."] if e["block"] else []) + ([e["url"]] if e["url"] else []):
            yield ("  " if one else "    ") + x


def main(a):
    if len(a) >= 9 and a[1] == "check" and all(x.isdigit() for x in a[3:6]) and (a[8] != "--own" or len(a) > 9) and (a[8] == "--own" or len(a) == 9):
        own = a[8] == "--own"
        try:
            state, show, late = check(a[2], int(a[3]), int(a[4]), int(a[5]), a[6], a[7], a[9:] if own else a[8:], own)
        except Unreadable as e:
            print(e, file=sys.stderr); return 1
        print("\t".join([state, " ".join(e["token"] for e in show) or "-", str(late) if late else "-"]))
        for x in text(show) if show else (): print(x)
        return 0
    print(__doc__, file=sys.stderr); return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
