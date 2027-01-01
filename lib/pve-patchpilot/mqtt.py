#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""mqtt.py -- results for Home Assistant, over an MQTT broker (mqtt.sh). No library: PVE has none.

  mqtt.py send   STATE-DIR NODE QUARANTINE-DAYS IDS   publish what the state files say; IDS = "100 101 ...": the guests that exist
  mqtt.py show   (the same)                           print the messages instead
  mqtt.py remove STATE-DIR                            take everything back (retained messages emptied)
  mqtt.py check                                       log in to the broker, nothing else

Environment: PP_MQTT_URL (mqtt://HOST[:1883] or mqtts://HOST[:8883]), PP_MQTT_USER, PP_MQTT_PASSWORD, PP_MQTT_CA (a file).
All messages are retained: Home Assistant finds them whenever it (re)starts. Nothing is ever received: this only reports.
"""
import json, os, re, socket, ssl, sys, time
from urllib.parse import urlsplit

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import held

TIMEOUT = 10
BAD = ("failed", "rolled-back", "rehearsal-failed")
REFUSED = {1: "it doesn't speak MQTT 3.1.1", 2: "client name refused", 3: "not available", 4: "wrong user or password", 5: "not allowed (user, password)"}


class MqttError(Exception):
    pass


# ---------- the protocol: connect, publish (QoS 1), disconnect ----------
def _len(n):
    out = b""
    while True:
        n, d = n >> 7, n & 127
        out += bytes([d | (128 if n else 0)])
        if not n: return out


def _s(v):
    v = v.encode() if isinstance(v, str) else v
    return len(v).to_bytes(2, "big") + v


def packet(head, body):
    return bytes([head]) + _len(len(body)) + body


def connect_packet(client, user, password):
    flags = 2 | (128 if user else 0) | (64 if user and password else 0)          # clean session
    return packet(0x10, _s("MQTT") + bytes([4, flags]) + (60).to_bytes(2, "big") + _s(client) +
                  (_s(user) if user else b"") + (_s(password) if user and password else b""))


def publish_packet(topic, payload, pid):
    return packet(0x33, _s(topic) + pid.to_bytes(2, "big") + payload.encode())   # QoS 1, retained


class Broker:
    def __init__(self, url, user="", password="", ca=""):
        try:
            u = urlsplit(url); port = u.port
        except ValueError as e:
            raise MqttError(f"MQTT_URL: {e}")
        if u.scheme not in ("mqtt", "mqtts") or not u.hostname or u.username is not None or u.path not in ("", "/"):
            raise MqttError("MQTT_URL must look like mqtt://192.0.2.10:1883 or mqtts://broker.example.org:8883 (login: MQTT_USER, MQTT_PASSWORD)")
        self.end = time.monotonic() + 3 * TIMEOUT
        try:
            self.s = socket.create_connection((u.hostname, port or (8883 if u.scheme == "mqtts" else 1883)), TIMEOUT)
            if u.scheme == "mqtts":
                self.s = ssl.create_default_context(cafile=ca or None).wrap_socket(self.s, server_hostname=u.hostname)
            self.s.sendall(connect_packet(f"pve-patchpilot-{os.getpid()}", user, password))
            t, b = self.read()
        except OSError as e:
            raise MqttError(f"no connection to {u.hostname}: {e}")
        if t != 2 or len(b) != 2: raise MqttError("that is no MQTT broker")
        if b[1]: raise MqttError("the broker refused the login: " + REFUSED.get(b[1], f"code {b[1]}"))

    def _get(self, n):
        out = b""
        while len(out) < n:
            if time.monotonic() > self.end: raise MqttError("the broker takes too long")
            d = self.s.recv(n - len(out))
            if not d: raise MqttError("the broker closed the connection")
            out += d
        return out

    def read(self):
        t, n, shift = self._get(1)[0] >> 4, 0, 0
        while True:
            d = self._get(1)[0]
            n |= (d & 127) << shift; shift += 7
            if not d & 128: break
            if shift > 21: raise MqttError("that is no MQTT broker")
        return t, self._get(n) if n else b""

    def publish(self, msgs):
        """[(topic, payload)] -> returns once the broker has them all"""
        self.end = time.monotonic() + 3 * TIMEOUT
        try:
            for pid, (topic, payload) in enumerate(msgs, 1):
                self.s.sendall(publish_packet(topic, payload, pid))
                while True:
                    t, b = self.read()
                    if t == 4 and int.from_bytes(b[:2], "big") == pid: break
        except OSError as e:
            raise MqttError(f"the connection broke off: {e}")

    def close(self):
        try:
            self.s.sendall(b"\xe0\x00"); self.s.close()
        except OSError:
            pass


# ---------- the messages ----------
def load(path):
    try:
        with open(path, encoding="utf-8") as f: return json.load(f)
    except (OSError, ValueError):
        return {}


def iso(t):      # 2026-12-31T03:40:17+0100 -> ...+01:00
    return re.sub(r"([+-]\d\d)(\d\d)$", r"\1:\2", t or "") or None


def cut(t, n=300):
    t = re.sub(r"\s+", " ", str(t)).strip()
    return t if len(t) <= n else t[:n - 3] + "..."


def waiting(state, qdays, now):
    p = lambda f: os.path.join(state, f)
    ap, sn = held.approvals(p("approved.tsv")), held.snoozes(p("snoozed.tsv"), now)
    out = []
    for i, kind, g, value, _key, _since, label, text in held.items(p("held.tsv"), p("quarantine.tsv"), qdays, p("host-hold"), now):
        if kind == "quarantine" or (kind, g, value) in ap or i in sn: continue   # the first waits for no one
        text = text.split(" // ")[0]
        out.append(cut(text if text.startswith(label) else f"{label}: {text}"))
    return out


def build(state, node, qdays, ids, now):
    """-> [(topic, payload)]: what Home Assistant needs to know (discovery) and the values"""
    slug = re.sub(r"[^A-Za-z0-9_-]", "_", node)
    base, uid = f"pve-patchpilot/{slug}", f"pve_patchpilot_{slug}"
    dev = {"identifiers": [uid], "name": f"Updates {node}", "manufacturer": "pve-patchpilot", "model": "Proxmox VE updates"}
    msgs = []

    def entity(comp, obj, topic, **kw):
        msgs.append((f"homeassistant/{comp}/{uid}/{obj}/config", json.dumps(
            {"unique_id": f"{uid}_{obj}", "device": dev, "origin": {"name": "pve-patchpilot"}, "state_topic": topic, **kw})))

    guests, problems = [], []
    for i in ids:
        d = load(os.path.join(state, "guests", f"{i}.json"))
        r = (d.get("results") or [{}])[0]
        st = r.get("status")
        if not st or st == "excluded": continue
        label = ("VM" if "vm" in r else "CT") + i + " " + r.get("name", "")
        second = load(os.path.join(state, "second", i, "result.json"))
        why = r.get("reason") or r.get("detail") or ""
        if st in BAD: problems.append(cut(f"{label}: {st}" + (f": {why}" if why else "")))
        elif second.get("result") == "problem":
            why = f"second check: {second.get('text', '')}"; problems.append(cut(f"{label}: {why}"))
        a = {"last_run": iso(d.get("started")), "packages": r.get("pkgs"), "security": r.get("sec"), "reason": cut(why),
             "apps": cut(r.get("apps", "")), "restore_point": r.get("snap"), "waiting": cut(r.get("waits", "")), "end_of_life": cut(r.get("eol", ""))}
        guests.append((i, label.strip(), {"status": st, "attributes": {k: v for k, v in a.items() if v}}))
    host, run = load(os.path.join(state, "last-run-host.json")), load(os.path.join(state, "last-run-guests.json"))
    hr = (host.get("results") or [{}])[0]
    try:
        with open(os.path.join(state, "host-hold"), encoding="utf-8", errors="replace") as f: hold = cut(f.read())
    except OSError:
        hold = ""
    try:
        with open(os.path.join(state, "host-problem"), encoding="utf-8", errors="replace") as f: trouble = cut(f.read())
    except OSError:
        trouble = ""
    hs = "on hold" if hold else "problem" if trouble else hr.get("status")
    if hold: problems.insert(0, f"host: updates on hold: {hold}")
    elif trouble: problems.insert(0, f"host: {trouble}")
    elif hs == "failed": problems.insert(0, "host: the last update failed")
    wait = waiting(state, qdays, now)
    top = f"{base}/state"
    entity("binary_sensor", "problem", top, name="Problem", device_class="problem", value_template="{{ value_json.problem }}",
           json_attributes_topic=top, json_attributes_template="{{ {'problems': value_json.problems} | tojson }}")
    entity("sensor", "waiting", top, name="Waiting for you", icon="mdi:account-clock", value_template="{{ value_json.waiting }}",
           json_attributes_topic=top, json_attributes_template="{{ {'items': value_json.waiting_items} | tojson }}")
    val = {"problem": "ON" if problems else "OFF", "problems": problems[:20], "waiting": len(wait), "waiting_items": wait[:20]}
    if run:
        entity("sensor", "last_guest_run", top, name="Last guest run", device_class="timestamp", value_template="{{ value_json.guest_run }}")
        entity("sensor", "updated", top, name="Guests updated in the last run", icon="mdi:package-up", value_template="{{ value_json.updated }}")
        val.update(guest_run=iso(run.get("finished")), updated=(run.get("counts") or {}).get("updated", 0))
    if host:
        entity("sensor", "last_host_run", top, name="Last host run", device_class="timestamp", value_template="{{ value_json.host_run }}")
        val["host_run"] = iso(host.get("finished"))
    if hs:
        entity("sensor", "host", top, name="Host", icon="mdi:server", value_template="{{ value_json.host }}")
        val["host"] = hs
    msgs.append((top, json.dumps(val)))
    for i, label, v in guests:
        t = f"{base}/guest/{i}"
        entity("sensor", f"guest_{i}", t, name=label, icon="mdi:cube-outline", value_template="{{ value_json.status }}",
               json_attributes_topic=t, json_attributes_template="{{ value_json.attributes | tojson }}")
        msgs.append((t, json.dumps(v)))
    return msgs


def topics_file(state): return os.path.join(state, "mqtt-topics.json")


def main(a):
    cmd = a[1] if len(a) > 1 else ""
    if cmd not in ("send", "show", "remove", "check") or len(a) < {"send": 5, "show": 5, "remove": 3, "check": 2}[cmd]:
        print(__doc__.strip(), file=sys.stderr); return 64
    old = load(topics_file(a[2])) if cmd in ("send", "remove") else []
    msgs = []
    if cmd in ("send", "show"):
        msgs = build(a[2], a[3], int(a[4]), a[5].split() if len(a) > 5 else [], int(time.time()))
    if cmd == "show":
        for t, p in msgs: print(f"{t}\n  {p}")
        return 0
    new = [t for t, _ in msgs]
    gone = [(t, "") for t in old if t not in new]     # a guest that was removed, or excluded since
    try:
        b = Broker(os.environ.get("PP_MQTT_URL", ""), os.environ.get("PP_MQTT_USER", ""), os.environ.get("PP_MQTT_PASSWORD", ""), os.environ.get("PP_MQTT_CA", ""))
        if cmd in ("send", "remove"):
            tmp = topics_file(a[2]) + ".tmp"          # first: what is sent is never forgotten
            with open(tmp, "w", encoding="utf-8") as f: json.dump(sorted(set(old) | set(new)), f)
            os.replace(tmp, topics_file(a[2]))
            b.publish(gone + msgs)
            with open(tmp, "w", encoding="utf-8") as f: json.dump(new, f)
            os.replace(tmp, topics_file(a[2]))
        b.close()
    except MqttError as e:
        print(e, file=sys.stderr); return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
