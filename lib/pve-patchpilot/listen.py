#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""listen.py -- tap-to-approve: commands from ntfy action buttons, signed by this host, each usable once.

  listen.py sign ACTION ID DAYS   prints a command for a button: "pp1 ACTION ID EXPIRES NONCE MAC"
  listen.py check COMMAND         rc 0 and "ACTION ID" if COMMAND is one this host signed, not expired and not used
                                  before (it is marked used); rc 1 and the reason otherwise
  listen.py listen                follows the command topic and runs `pve-patchpilot ACTION ID --via phone` for each
                                  valid command; nothing else is ever run

ACTION: approve | snooze (7 days). MAC: HMAC-SHA256 with $PP_STATE_DIR/command.key (32 random bytes, 0600, made on
first use, never leaves this host). The button token in a notification can only post to the command topic; without
the key nobody can make a command this listener accepts, and a command works once.
Environment: PP_STATE_DIR; for listen also PP_NTFY_BASE (http://host[:port]), PP_CMD_TOPIC, PP_NTFY_TOKEN (may read
the command topic), PP_BIN (the pve-patchpilot command).
"""
import fcntl, hashlib, hmac, json, os, re, secrets, subprocess, sys, time, urllib.request

ACTIONS = ("approve", "snooze")
ID_RE = re.compile(r"[0-9a-f]{6}")


def state(name):
    return os.path.join(os.environ.get("PP_STATE_DIR", "/var/lib/pve-patchpilot"), name)


def key():
    p = state("command.key")
    if not os.path.exists(p):
        fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f: f.write(secrets.token_bytes(32))
    with open(p, "rb") as f: return f.read()


def mac(k, action, ident, exp, nonce):
    return hmac.new(k, f"pp1|{action}|{ident}|{exp}|{nonce}".encode(), hashlib.sha256).hexdigest()[:32]


def sign(action, ident, days):
    if action not in ACTIONS or not ID_RE.fullmatch(ident): raise ValueError("bad action or id")
    exp, nonce = int(time.time() + days * 86400), secrets.token_hex(8)
    return f"pp1 {action} {ident} {exp} {nonce} {mac(key(), action, ident, exp, nonce)}"


def check(command, now=None):
    """-> (action, id) or raises ValueError(reason). Marks the command used."""
    now = int(now or time.time())
    p = command.strip().split()
    if len(p) != 6 or p[0] != "pp1": raise ValueError("not a pve-patchpilot command")
    _, action, ident, exp, nonce, m = p
    if action not in ACTIONS or not ID_RE.fullmatch(ident) or not exp.isdigit() or not re.fullmatch(r"[0-9a-f]{16}", nonce) \
            or not re.fullmatch(r"[0-9a-f]{32}", m):
        raise ValueError("malformed command")
    if not hmac.compare_digest(mac(key(), action, ident, exp, nonce), m): raise ValueError("bad signature")
    if int(exp) < now: raise ValueError("expired")
    used = state("commands-used.tsv")
    with open(used, "a+", encoding="utf-8") as f:              # check and mark under one lock: a command works once
        fcntl.flock(f, fcntl.LOCK_EX)
        f.seek(0)
        seen = [l.split("\t") for l in f.read().splitlines() if "\t" in l]
        if any(s[0] == nonce for s in seen): raise ValueError("already used")
        keep = [s for s in seen if s[1].isdigit() and int(s[1]) >= now] + [[nonce, exp]]
        f.seek(0); f.truncate()
        f.write("".join(f"{a}\t{b}\n" for a, b in keep))
    return action, ident


def log(msg):
    print(msg, flush=True)


def run(action, ident):
    cmd = [os.environ.get("PP_BIN", "pve-patchpilot"), action, ident] + (["7"] if action == "snooze" else []) + ["--via", "phone"]
    try:
        r = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=600)
        log(f"{action} {ident}: rc={r.returncode} {(r.stdout or r.stderr).strip().splitlines()[0] if (r.stdout or r.stderr).strip() else ''}")
    except (OSError, subprocess.TimeoutExpired) as e:
        log(f"{action} {ident}: could not run: {e}")


def handle(body):
    try:
        action, ident = check(body)
    except ValueError as e:
        log(f"ignored a message on the command topic: {e}")
        return
    run(action, ident)


def listen():
    base, topic, token = os.environ["PP_NTFY_BASE"].rstrip("/"), os.environ["PP_CMD_TOPIC"], os.environ.get("PP_NTFY_TOKEN", "")
    if not re.fullmatch(r"[-_A-Za-z0-9]{1,64}", topic): sys.exit("bad command topic")
    key()
    lastf, backoff = state("listen-last"), 5
    log(f"listening for approvals on {base}/{topic}")
    while True:
        last = open(lastf).read().strip() if os.path.exists(lastf) else ""
        url = f"{base}/{topic}/json?since=" + (last if re.fullmatch(r"[-_A-Za-z0-9]{1,64}", last) else "all")
        h = {"User-Agent": "pve-patchpilot"}
        if token: h["Authorization"] = "Bearer " + token
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=h), timeout=150) as r:   # keepalive every 45 s
                backoff = 5
                for raw in r:
                    try: m = json.loads(raw)
                    except ValueError: continue
                    if m.get("event") != "message": continue
                    with open(lastf, "w") as f: f.write(str(m.get("id", "")))
                    handle(m.get("message", ""))
        except Exception as e:                                   # network, server restart, auth: try again later
            log(f"command topic: {e}; again in {backoff}s")
            time.sleep(backoff); backoff = min(backoff * 2, 300)
        else:
            time.sleep(2)                                        # the server ended the stream: reconnect, not in a loop


def main(a):
    try:
        if len(a) == 5 and a[1] == "sign": print(sign(a[2], a[3], float(a[4]))); return 0
        if len(a) == 3 and a[1] == "check":
            try: print(" ".join(check(a[2]))); return 0
            except ValueError as e: print(e); return 1
        if len(a) == 2 and a[1] == "listen": listen(); return 0
    except (ValueError, KeyError) as e:
        print(f"listen.py: {e}", file=sys.stderr); return 2
    print(__doc__, file=sys.stderr); return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
