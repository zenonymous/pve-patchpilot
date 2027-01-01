#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""ppconf.py -- strict reader for pve-patchpilot config files. Nothing in a config file is ever executed.

  ppconf.py global|guest|marker FILE   print the settings as safe bash assignments (stdout); on any error print
                                       "FILE:LINE: message" lines (stderr) and exit 2 (nothing on stdout)
  ppconf.py --check CONF_DIR           check CONF_DIR/pve-patchpilot.conf and CONF_DIR/guests.d/*.conf; exit 2 on errors

Syntax (a subset of shell, so existing files keep working):
  # comment              blank lines are fine; a comment may also follow a value after whitespace
  KEY=value              bare word: letters, digits and  _ . / : @ % + , = - { } ^
  KEY="text"             no $ ` \\ inside (nothing is expanded; use single quotes for those characters)
  KEY='text'             taken literally
  KEY=                   empty
  KEY=(a "b c" 'd')      a list (APPS, CHECKS); may span lines up to the closing ")"
Anything else (command substitution, variables, several assignments on one line, unknown keys) is an error.
"""
import difflib, os, re, shlex, sys

INT = "int"; BOOL = "bool"; STR = "str"; LIST = "list"; DAYS = "days"
GLOBAL = {
    "NTFY_URL": STR, "NTFY_TOKEN": STR, "NTFY_MAX_BYTES": INT, "NOTIFY_BACKENDS": STR, "WEBHOOK_URL": STR,
    "WEBHOOK_AUTH_HEADER": STR, "NOTIFY_ON_NOOP": BOOL, "NOTIFY_REPEAT_DAYS": INT,
    "PING_URL": STR, "PING_URL_STOPPED": STR, "PING_URL_HOST": STR, "PING_STYLE": ("auto", "healthchecks", "kuma"),
    "KUMA_PUSH_URL": STR, "KUMA_URL": STR, "KUMA_USER": STR, "KUMA_PASSWORD": STR, "KUMA_TOKEN": STR,
    "MQTT_URL": STR, "MQTT_USER": STR, "MQTT_PASSWORD": STR, "MQTT_CA": STR,
    "KUMA_WINDOW_MIN": INT, "KUMA_HOST_MONITORS": LIST, "GITHUB_TOKEN": STR,
    "SNAP_PREFIX": STR, "KEEP_SNAPSHOTS": INT, "THIN_POOL": STR,
    "THIN_MAX_DATA_PCT": INT, "THIN_MAX_META_PCT": INT, "ZFS_MAX_CAP_PCT": INT,
    "THIN_WARN_DATA_PCT": INT, "THIN_WARN_META_PCT": INT, "ZFS_WARN_CAP_PCT": INT,
    "STORAGE_MAX_PCT": INT, "STORAGE_WARN_PCT": INT,
    "FSTRIM": BOOL, "VZDUMP_STORAGE": STR, "VZDUMP_NOTES_PREFIX": STR,
    "GUEST_CMD_TIMEOUT": INT, "HEALTH_TIMEOUT": INT, "RETRY_WAIT": INT, "BOOT_TIMEOUT": INT,
    "ORDER_LAST": STR, "TAG_PREFIX": STR, "APP_MAJOR_GUARD": BOOL, "COMPOSE_REMOVE_OLD_IMAGES": BOOL, "COMPOSE_PREFLIGHT": BOOL, "IMAGE_MIN_AGE_DAYS": INT,
    "HELPER_SOURCE": ("cooldown", "upstream"), "HELPER_COOLDOWN_DAYS": INT,
    "PIN_MIN_AGE_DAYS": INT, "IMMICH_MIN_AGE_DAYS": INT, "IMMICH_ACK": STR,
    "LOCK_WAIT_GUESTS": INT, "LOCK_WAIT_HOST": INT, "HOST_REBOOT": BOOL, "ROOT_UNLOCK_UNATTENDED": BOOL, "NEXT_DEBIAN_CODENAME": STR,
    "ALLOW_CLUSTER": BOOL, "CLUSTER_LOCK_WAIT_MIN": INT, "CLUSTER_LOCK_MAX_H": INT, "PROTECTED_HOST_PKGS": STR,
    "RECIPES": BOOL, "FINGERPRINT": BOOL, "FINGERPRINT_IGNORE": STR, "SECOND_CHECK": BOOL, "KEEP_FAILED_STATE": BOOL, "KEEP_FAILED": INT,
    "KEEP_EVIDENCE": INT, "NOTES_STATUS": BOOL, "TAG_STATUS": BOOL,
    "BISECT": BOOL, "BISECT_MAX_ROUNDS": INT, "BISECT_MAX_MINUTES": INT, "BISECT_MAX_CULPRITS": INT, "QUARANTINE_DAYS": INT,
    "UPDATE_DAYS": DAYS, "TEST_GUESTS": STR, "TEST_DAYS": INT, "TEST_SECURITY": BOOL,
    "HOST_ROOT_SNAPSHOT": BOOL, "HOST_SNAP_MIN_GB": INT, "HOST_SNAP_MAX_GB": INT, "HOST_ROLLBACK": BOOL, "HOST_CHECKS": LIST, "HOST_CHECK_WAIT": INT, "HOST_NET_WAIT": INT, "HOST_HW_WAIT": INT, "HOST_GUEST_TEST": BOOL,
    "KERNEL_TRIAL": BOOL, "REHEARSE": BOOL, "HELPER_REVIEW": BOOL, "HELPER_BREAKING": BOOL, "METRICS_FILE": STR, "PATCH_DEBT_DAYS": INT, "IP_WATCH": BOOL, "POOL_FORECAST_DAYS": INT, "CANARY_MAX_DROP_PCT": INT, "LINK_CHECK": BOOL, "HISTORY": BOOL, "BACKUP_MAX_AGE_DAYS": INT, "BACKUP_GATE_DAYS": INT, "BACKUP_GATE_VERIFIED": BOOL, "RESTORE_DRILL": BOOL, "RESTORE_DRILL_MAX_GB": INT, "LINK_IGNORE": STR, "LINK_PATHS": STR, "SNAP_BUDGET_GB": INT, "GUEST_DISK_WARN_PCT": INT, "FAILED_UNITS_IGNORE": STR,
    "VENDOR_MAJOR_GUARD": BOOL, "APT_DISTRO_ORIGINS": STR, "DNF_DISTRO_REPOS": STR, "RESTART_OUTDATED": ("auto", "units", "off"),
    "SECURITY_RADAR": BOOL, "CVE_LOOKUP": ("osv", "off"), "EOL_RADAR": BOOL, "SECURITY_REPO_CHECK": BOOL,
    "NOTIFY_STYLE": ("nightly", "digest"), "DIGEST_DAY": ("Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"),
    "NOTIFY_ATTACH": BOOL, "MAIL_TO": STR, "NOTIFY_FALLBACK_URL": STR, "NOTIFY_FALLBACK_HOURS": INT,
    "NTFY_COMMAND_TOPIC": STR, "NTFY_BUTTON_TOKEN": STR, "NTFY_LISTEN_TOKEN": STR,
}
GUEST_ONLY = {
    "MODE": ("auto", "notify", "exclude"), "OS_UPDATE": ("1", "0", "security"), "AUTO_ROLLBACK": BOOL,
    "APPS": LIST, "CHECKS": LIST, "DOCKER_HEALTH_IGNORE": STR, "HELPER_REPO": STR, "HELPER_VERSION_FILE": STR, "HELPER_ACK": STR,
    "COMPOSE_PREFLIGHT_ACK": STR, "CANARIES": LIST, "PRE_UPDATE": STR, "POST_UPDATE": STR, "KUMA_MONITORS": LIST, "PKG_ALLOW_MAJOR": LIST, "ADVISORY_REPOS": LIST,
}
GUEST_FROM_GLOBAL = ("KEEP_SNAPSHOTS", "FSTRIM", "VZDUMP_STORAGE", "GUEST_CMD_TIMEOUT", "HEALTH_TIMEOUT", "RETRY_WAIT",
                     "BOOT_TIMEOUT", "APP_MAJOR_GUARD", "COMPOSE_REMOVE_OLD_IMAGES", "COMPOSE_PREFLIGHT", "IMAGE_MIN_AGE_DAYS", "CANARY_MAX_DROP_PCT", "LINK_IGNORE", "LINK_PATHS", "GUEST_DISK_WARN_PCT", "FAILED_UNITS_IGNORE", "HISTORY", "HELPER_SOURCE",
                     "HELPER_COOLDOWN_DAYS", "PIN_MIN_AGE_DAYS", "IMMICH_ACK", "RECIPES", "FINGERPRINT", "FINGERPRINT_IGNORE", "SECOND_CHECK",
                     "KEEP_FAILED_STATE", "KEEP_FAILED", "KEEP_EVIDENCE", "NOTES_STATUS", "TAG_STATUS",
                     "BISECT", "BISECT_MAX_ROUNDS", "BISECT_MAX_MINUTES", "BISECT_MAX_CULPRITS", "REHEARSE", "HELPER_REVIEW", "HELPER_BREAKING",
                     "VENDOR_MAJOR_GUARD", "RESTART_OUTDATED", "SECURITY_RADAR", "EOL_RADAR", "SECURITY_REPO_CHECK",
                     "BACKUP_GATE_DAYS", "BACKUP_GATE_VERIFIED", "TEST_DAYS", "TEST_SECURITY", "UPDATE_DAYS")
PROFILES = {
    "global": dict(GLOBAL),
    "guest": {**{k: GLOBAL[k] for k in GUEST_FROM_GLOBAL}, **GUEST_ONLY},
    "recipe": {"RECIPE_NAME": STR, "RECIPE_FIND": LIST, "RECIPE_HEALTH": LIST, "RECIPE_DATA": LIST},
    "marker": {"EXPECTED_KERNEL": STR, "RUNNING_BEFORE": STR, "REBOOT_AT": STR, "FAILED_BEFORE": STR, "DOWN_BEFORE": STR, "CHECKS_DOWN": STR, "NET_BEFORE": STR, "KUMA_WIN": STR, "TEST": STR,
               "SNAP_VG": STR, "SNAP_CREATED": STR, "KERNEL_BEFORE": STR, "ESP_BACKUP": STR, "REASON": STR,
               "TRIAL_KERNEL": STR, "OLD_KERNEL": STR, "BOOTNUM": STR, "STEP": STR,
               "SNAP_DS": STR, "BACKEND": STR, "PANIC_ADDED": STR, "OWN_PIN": STR},
}
PATTERN_KEYS = {"global": [(re.compile(r"PIN_ACK_[A-Za-z_][A-Za-z0-9_]*"), STR)],   # PIN_ACK_<the pinned .env variable>
                "guest": [(re.compile(r"PIN_ACK_[A-Za-z_][A-Za-z0-9_]*"), STR)], "marker": [], "recipe": []}

BARE = re.compile(r"[A-Za-z0-9_./:@%+,={}^-]+")
_DAY = "(mon|tue|wed|thu|fri|sat|sun)"
DAYSRE = re.compile(rf"({_DAY}(-{_DAY})?([, ]+|$))*", re.I)   # "Sat", "Mon-Fri", "Tue, Sat" (updatedays.sh)
KEYRE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


class ConfError(Exception):
    pass


def lex_value(s, i):
    """One value starting at s[i] -> (value, next index). Raises ConfError."""
    c = s[i]
    if c == "'":
        j = s.find("'", i + 1)
        if j < 0: raise ConfError("unterminated '...'")
        val, i = s[i + 1:j], j + 1
    elif c == '"':
        j = i + 1
        while j < len(s) and s[j] != '"':
            if s[j] in "$`\\":
                raise ConfError(f"'{s[j]}' inside \"...\" is not allowed (nothing is expanded); use '...' for a literal")
            j += 1
        if j >= len(s): raise ConfError('unterminated "..."')
        val, i = s[i + 1:j], j + 1
    else:
        m = BARE.match(s, i)
        if not m:
            raise ConfError(f"unexpected {s[i]!r}: quote the value ('...' is taken literally)")
        val, i = m.group(0), m.end()
    if i < len(s) and not s[i].isspace() and s[i] != ")":
        raise ConfError(f"unexpected {s[i]!r} right after a value (one value per word; quote values with spaces)")
    return val, i


def skip_ws(s, i):
    while i < len(s) and s[i] in " \t": i += 1
    return i


def rest_is_comment(s, i):
    i = skip_ws(s, i)
    return i >= len(s) or s[i] == "#"


def check_type(key, typ, val):
    if typ == INT and not re.fullmatch(r"[0-9]+", val):
        raise ConfError(f"{key} must be a whole number, got {val!r}")
    if typ == BOOL and val not in ("0", "1"):
        raise ConfError(f"{key} must be 0 or 1, got {val!r}")
    if typ == DAYS and not DAYSRE.fullmatch(val):
        raise ConfError(f"{key} must be days such as \"Sat\", \"Mon-Fri\" or \"Tue,Sat\" (empty: every day), got {val!r}")
    if isinstance(typ, tuple) and val not in typ:
        raise ConfError(f"{key} must be one of {'|'.join(typ)}, got {val!r}")


def key_type(profile, key):
    known = PROFILES[profile]
    if key in known: return known[key]
    for rx, typ in PATTERN_KEYS[profile]:
        if rx.fullmatch(key): return typ
    if profile == "guest" and key in GLOBAL:
        raise ConfError(f"{key} is a global setting (pve-patchpilot.conf), not a per-guest one")
    if profile == "global" and key in GUEST_ONLY:
        raise ConfError(f"{key} is a per-guest setting (guests.d/<vmid>.conf)")
    hint = difflib.get_close_matches(key, list(known), n=1)
    raise ConfError(f"unknown setting {key}" + (f" (did you mean {hint[0]}?)" if hint else ""))


def parse(profile, text):
    """-> (list of (key, value|list), list of (line, message))"""
    out, errs = [], []
    lines = text.split("\n")
    n = 0
    while n < len(lines):
        line, lineno = lines[n], n + 1
        n += 1
        i = skip_ws(line, 0)
        if i >= len(line) or line[i] == "#": continue
        try:
            m = KEYRE.match(line, i)
            if not m or m.end() >= len(line) or line[m.end()] != "=":
                raise ConfError("expected KEY=value")
            key, i = m.group(0), m.end() + 1
            typ = key_type(profile, key)
            if i < len(line) and line[i] == "(":
                if typ != LIST: raise ConfError(f"{key} takes a single value, not a list")
                items, i = [], i + 1
                while True:
                    i = skip_ws(line, i)
                    if i >= len(line) or line[i] == "#":       # continue on the next line
                        if n >= len(lines): raise ConfError(f"{key}=( is never closed")
                        line, i = lines[n], 0
                        n += 1
                        continue
                    if line[i] == ")":
                        i += 1
                        break
                    val, i = lex_value(line, i)
                    items.append(val)
                if not rest_is_comment(line, i): raise ConfError("unexpected text after the list")
                out.append((key, items))
            else:
                if typ == LIST: raise ConfError(f"{key} is a list: {key}=(\"...\" \"...\")")
                val = ""
                if i < len(line) and not line[i].isspace() and line[i] != "#":
                    val, i = lex_value(line, i)
                elif i < len(line) and line[i] == "#":
                    raise ConfError("unexpected '#' right after '=' (put a space before a comment)")
                if not rest_is_comment(line, i):
                    raise ConfError("unexpected text after the value (one setting per line; quote values with spaces)")
                check_type(key, typ, val)
                out.append((key, val))
        except ConfError as e:
            errs.append((lineno, str(e)))
    return out, errs


def to_bash(settings):
    lines = []
    for key, val in settings:
        if isinstance(val, list): lines.append(f"{key}=(" + " ".join(shlex.quote(v) for v in val) + ")")
        else: lines.append(f"{key}={shlex.quote(val)}")
    return "\n".join(lines)


def load(profile, path):
    try:
        with open(path, encoding="utf-8") as f: text = f.read()
    except (OSError, UnicodeDecodeError) as e:
        return None, [(0, f"cannot read: {e}")]
    return parse(profile, text.replace("\r\n", "\n"))   # saved by a Windows editor


def main(argv):
    if len(argv) == 3 and argv[1] == "--check":
        d, bad = argv[2], 0
        files = [("global", os.path.join(d, "pve-patchpilot.conf"))]
        gd = os.path.join(d, "guests.d")
        if os.path.isdir(gd):
            files += [("guest", os.path.join(gd, f)) for f in sorted(os.listdir(gd)) if f.endswith(".conf")]
        for profile, path in files:
            if not os.path.exists(path):
                print(f"-    {path} (missing; defaults apply)"); continue
            _, errs = load(profile, path)
            print(("ok   " if not errs else "FAIL ") + path)
            for ln, msg in errs: print(f"     {path}:{ln}: {msg}")
            bad += bool(errs)
        return 2 if bad else 0
    if len(argv) != 3 or argv[1] not in PROFILES:
        print(__doc__.strip(), file=sys.stderr); return 64
    settings, errs = load(argv[1], argv[2])
    if errs:
        for ln, msg in errs: print(f"{argv[2]}:{ln}: {msg}", file=sys.stderr)
        return 2
    print(to_bash(settings))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
