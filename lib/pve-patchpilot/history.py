#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""history.py -- mask secrets in a copy of a guest's config files before they go into the history repository.

  history.py mask DIR KEYFILE    every file below DIR, in place: binary files are removed; in text files the values
                                 of secret-looking settings, passwords in URLs and private key blocks are replaced by
                                 <masked:xxxxxxxx>, an HMAC of the value with a key only this host has (KEYFILE,
                                 created 0600 if missing): a changed secret still shows up as a change, the value
                                 never reaches the repository and can't be guessed from it.
  history.py mask-log KEYFILE    stdin -> stdout, for logs leaving the host (the failure details attached to a
                                 notification): the same, plus secret-looking key=value pairs anywhere in a line and
                                 "Bearer ..."/"Basic ..." credentials.
"""
import hmac, hashlib, os, re, sys

WORDS = (r"(?:pass(?:word|wd|phrase)?|secret|token|api[_\-]?key|apikey|private[_\-]?key|preshared[_\-]?key|psk|credential|"
         r"auth(?:[_\-]?key)?|cookie|salt|jwt|session[_\-]?(?:key|secret)|access[_\-]?key|client[_\-]?secret|"
         r"webhook(?:[_\-]?url)?|dsn|[_.\-]key\b)")   # ..._KEY / -key / .key: MEILI_MASTER_KEY, ENCRYPTION_KEY, ...
SECRET_KEY = re.compile(r"^(\s*(?:export\s+)?[\"']?[A-Za-z0-9_.\-]*?" + WORDS + r"[A-Za-z0-9_.\-]*[\"']?\s*[:=]\s*)(.*?)\s*$", re.I)
JSON_PAIR = re.compile(r"(\"[A-Za-z0-9_.\-]*?" + WORDS + r"[A-Za-z0-9_.\-]*\"\s*:\s*)(\"(?:[^\"\\]|\\.)*\")", re.I)
URL_PASS = re.compile(r"([a-zA-Z][a-zA-Z0-9+.\-]*://[^\s:/@\"'<>]*:)([^\s@/\"'<>]+)(@)")
BEGIN = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")
END = re.compile(r"-----END [A-Z0-9 ]*PRIVATE KEY-----")
INLINE = re.compile(r"(?<![A-Za-z0-9_.\-])([A-Za-z0-9_.\-]*?" + WORDS + r"[A-Za-z0-9_.\-]*[\"']?\s*=\s*)(\"[^\"]*\"|'[^']*'|[^\s,;&\"'<>]+)", re.I)
AUTH = re.compile(r"\b((?:Bearer|Basic)\s+)([A-Za-z0-9._~+/\-]{8,}=*)", re.I)
NOT_A_VALUE = re.compile(r"^(?:[\"']?\s*[\"']?|true|false|yes|no|none|null|0|1|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?|[{\[(]|<masked:[0-9a-f]+>)[,;]?$", re.I)


def tag(key, value):
    return "<masked:" + hmac.new(key, value.encode("utf-8", "replace"), hashlib.sha256).hexdigest()[:8] + ">"


def mask_text(text, key):
    out, in_key = [], False
    for line in text.split("\n"):
        if in_key:
            if END.search(line): in_key = False
            continue
        if BEGIN.search(line):
            out.append(line[:BEGIN.search(line).start()] + "<masked private key>")
            in_key = not END.search(line)
            continue
        m = SECRET_KEY.match(line)
        if m and m.group(2) and not NOT_A_VALUE.match(m.group(2).strip()):
            line = m.group(1) + tag(key, m.group(2))
        line = JSON_PAIR.sub(lambda j: j.group(1) + (j.group(2) if NOT_A_VALUE.match(j.group(2)) else tag(key, j.group(2))), line)
        line = URL_PASS.sub(lambda u: u.group(1) + tag(key, u.group(2)) + u.group(3), line)
        out.append(line)
    return "\n".join(out)


def mask_log(text, key):
    keep = lambda v: NOT_A_VALUE.match(v) is not None
    out = []
    for line in mask_text(text, key).split("\n"):
        line = INLINE.sub(lambda m: m.group(1) + (m.group(2) if keep(m.group(2)) else tag(key, m.group(2))), line)
        out.append(AUTH.sub(lambda m: m.group(1) + tag(key, m.group(2)), line))
    return "\n".join(out)


def load_key(path):
    if not os.path.exists(path):
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f: f.write(os.urandom(32))
    with open(path, "rb") as f: return f.read()


def mask_dir(d, key):
    n = 0
    for root, dirs, files in os.walk(d):
        for name in files:
            p = os.path.join(root, name)
            if os.path.islink(p) or not os.path.isfile(p): continue
            with open(p, "rb") as f: data = f.read()
            if b"\0" in data[:8192]:
                os.remove(p); continue
            text = data.decode("utf-8", "replace")
            new = mask_text(text, key)
            if new != text:
                with open(p, "w", encoding="utf-8") as f: f.write(new)
                n += 1
    return n


def main(argv):
    if len(argv) == 3 and argv[1] == "mask-log":
        data = sys.stdin.buffer.read().decode("utf-8", "replace")
        sys.stdout.write(mask_log(data, load_key(argv[2])))
        return 0
    if len(argv) != 4 or argv[1] != "mask":
        print(__doc__, file=sys.stderr); return 64
    mask_dir(argv[2], load_key(argv[3]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
