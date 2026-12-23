#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""kuma.py -- maintenance windows in Uptime Kuma (1.23+, 2.x), so planned restarts don't raise alerts.

  kuma.py start TITLE MINUTES MONITOR...   open a window now for these monitors; prints its ID. rc 0; unknown monitors are
                                           named on stderr; rc 1 if none is known or Kuma can't be used
  kuma.py stop ID                          delete that window
  kuma.py check MONITOR...                 log in and look the monitors up; changes nothing. rc 0 = all found

MONITOR: a monitor's or a group's exact name (a group covers what is in it), or its number.
Environment (never arguments: those show up in ps): PP_KUMA_URL; PP_KUMA_USER + PP_KUMA_PASSWORD, or PP_KUMA_TOKEN (needed
with two-factor login); neither when Kuma's own login is switched off.

A window has an end time: if this host dies halfway, monitoring comes back by itself. Kuma has no HTTP API for this; it
speaks Socket.IO, here over plain HTTP requests (long polling), so that nothing has to be installed. `start` also deletes
windows made here earlier that have ended.
"""
import json, os, sys, time, urllib.error, urllib.request
from datetime import datetime, timedelta, timezone

PREFIX = "pve-patchpilot: "


class KumaError(Exception):
    pass


def parse_packets(text):
    """Engine.IO payload -> list of ("ping"|"event"|"ack"|"other", id, data)"""
    out = []
    for p in text.split("\x1e"):
        if p == "2": out.append(("ping", None, None)); continue
        kind = {"42": "event", "43": "ack"}.get(p[:2])
        if not kind: out.append(("other", None, p)); continue
        i = 2
        while i < len(p) and p[i].isdigit(): i += 1
        out.append((kind, int(p[2:i]) if i > 2 else None, json.loads(p[i:])))
    return out


def find_monitors(monitors, wanted):
    """monitors: {id: {"name": ...}}; -> (ids, names not found)"""
    ids, missing = [], []
    for w in wanted:
        hit = [int(i) for i, m in monitors.items() if m.get("name") == w] or ([int(w)] if w.isdigit() and w in monitors else [])
        if not hit: missing.append(w)
        ids += [i for i in hit if i not in ids]
    return ids, missing


def ended_windows(maintenances):
    """IDs of our own windows that are over"""
    return [int(i) for i, m in maintenances.items() if str(m.get("title", "")).startswith(PREFIX) and m.get("status") == "ended"]


def window(title, minutes, now):
    f = "%Y-%m-%dT%H:%M:%S"
    return {"title": PREFIX + title, "description": "Planned update. Ends by itself.", "strategy": "single", "active": True,
            "timezoneOption": "UTC", "dateRange": [(now - timedelta(minutes=1)).strftime(f), (now + timedelta(minutes=minutes)).strftime(f)],
            "timeRange": [{"hours": 0, "minutes": 0}, {"hours": 0, "minutes": 0}], "weekdays": [], "daysOfMonth": [],
            "intervalDay": 1, "cron": "", "durationMinutes": 60}


class Kuma:
    def __init__(self, base, timeout=30):
        self.end = time.time() + timeout
        self.url = base.rstrip("/") + "/socket.io/?EIO=4&transport=polling"
        self.n, self.acks, self.events = 0, {}, {}
        first = self._http()
        if not first.startswith("0{"): raise KumaError("no Uptime Kuma at this address")
        self.url += "&sid=" + json.loads(first[1:])["sid"]
        self._http("40")

    def _http(self, body=None):
        left = self.end - time.time()
        if left <= 0: raise KumaError("no answer in time")
        r = urllib.request.Request(self.url, data=None if body is None else body.encode(), headers={"Content-Type": "text/plain;charset=UTF-8"})
        try:
            with urllib.request.urlopen(r, timeout=left) as f: return f.read().decode()
        except urllib.error.HTTPError as e: raise KumaError(f"HTTP {e.code}") from None
        except (OSError, ValueError) as e: raise KumaError(str(getattr(e, "reason", e))) from None

    def _poll(self):
        for kind, i, data in parse_packets(self._http()):
            if kind == "ping": self._http("3")
            elif kind == "ack": self.acks[i] = data[0] if data else {}
            elif kind == "event": self.events[data[0]] = data[1] if len(data) > 1 else None
            elif data.startswith("44"): raise KumaError("connection refused")

    def call(self, name, *args):
        self.n += 1
        self._http(f"42{self.n}" + json.dumps([name, *args]))
        while self.n not in self.acks: self._poll()
        r = self.acks.pop(self.n)
        if isinstance(r, dict) and r.get("tokenRequired"): raise KumaError("two-factor login is on: set KUMA_TOKEN")
        if not isinstance(r, dict) or not r.get("ok"): raise KumaError(f"{name}: {r.get('msg') if isinstance(r, dict) else r}")
        return r

    def wait(self, name):
        while name not in self.events: self._poll()
        return self.events[name] or {}

    def login(self, user, password, token):
        if token: self.call("loginByToken", token)
        elif user: self.call("login", {"username": user, "password": password, "token": ""})
        else:
            while "autoLogin" not in self.events:
                if "loginRequired" in self.events: raise KumaError("login needed: set KUMA_USER and KUMA_PASSWORD")
                self._poll()

    def close(self):
        try: self._http("41")
        except KumaError: pass


def main(argv):
    env = os.environ.get
    if len(argv) < 2 or argv[0] not in ("start", "stop", "check"): print(__doc__, file=sys.stderr); return 2
    k = None
    try:
        k = Kuma(env("PP_KUMA_URL", ""))
        k.login(env("PP_KUMA_USER", ""), env("PP_KUMA_PASSWORD", ""), env("PP_KUMA_TOKEN", ""))
        if argv[0] == "stop": k.call("deleteMaintenance", int(argv[1])); return 0
        ids, missing = find_monitors(k.wait("monitorList"), argv[1:] if argv[0] == "check" else argv[3:])
        if missing: print("no such monitor: " + ", ".join(missing), file=sys.stderr)
        if argv[0] == "check": return 1 if missing else 0
        if not ids: return 1
        for old in ended_windows(k.wait("maintenanceList")): k.call("deleteMaintenance", old)
        mid = k.call("addMaintenance", window(argv[1], int(argv[2]), datetime.now(timezone.utc)))["maintenanceID"]
        try: k.call("addMonitorMaintenance", mid, [{"id": i} for i in ids])
        except KumaError: k.call("deleteMaintenance", mid); raise
        print(mid); return 0
    except KumaError as e: print(e, file=sys.stderr); return 1
    except (ValueError, KeyError, TypeError, AttributeError) as e: print(f"unexpected answer from Uptime Kuma: {e!r}", file=sys.stderr); return 1
    finally:
        if k: k.close()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
