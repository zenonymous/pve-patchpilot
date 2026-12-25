# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# history.sh -- functions only, sourced by guests.sh: each guest's config files in a git repository on the host.
#
#   pve-patchpilot history ID [--diff [N]] [--since DATE]
#
# Every run copies each guest's /etc and its app config files (compose project folders and /opt/*, two levels deep,
# config file types only) twice: before the update and after it. Changes in the "before" copy were made since the
# last run by someone or something else; the "after" commit is what the update changed. Secrets are masked first
# (history.py: values of password/token/key settings, passwords in URLs, private keys) and some files are never
# copied (shadow, SSH host keys, private keys, databases). A failed update's evidence lists what changed in between.
#   (no option)     the guest's history, newest first, with the files each commit changed
#   --diff [N]      the full change of the newest commit (or the N-th newest: 1 = newest)
# Repository: $PP_STATE_DIR/history (0700, local only, never pushed); HISTORY=0 turns it off.

# pack LIST -> the files named in LIST, as a .tar.gz on stdout. AlmaLinux and Rocky containers come without tar; python3
# is always there, because dnf needs it.
HISTORY_PACK_SH='pack() {
    if command -v tar >/dev/null 2>&1; then tar -czf - -T "$1" 2>/dev/null; return; fi
    command -v python3 >/dev/null 2>&1 || { echo "config history: neither tar nor python3 in this guest" >&2; return 1; }
    python3 -I -c "
import os, sys, tarfile
with tarfile.open(fileobj=sys.stdout.buffer, mode=\"w|gz\") as t:
    for f in open(sys.argv[1], \"rb\").read().split(b\"\n\"):
        if f: t.add(os.fsdecode(f), recursive=False)" "$1" 2>/dev/null
}
'
HISTORY_LIST_SH=$HISTORY_PACK_SH'cfgdirs() {
    if command -v docker >/dev/null 2>&1; then
        docker compose ls -a --format json 2>/dev/null | grep -o "\"ConfigFiles\":\"[^\"]*\"" | cut -d\" -f4 | tr , "\n" |
            while read -r f; do [ -n "$f" ] && dirname "$f"; done
    fi
    for d in /opt/*; do [ -d "$d" ] && echo "$d"; done
}
l=$(mktemp) || exit 1
{ find /etc -xdev \( -path /etc/ssl/private -o -path /etc/.git -o -path /etc/.hg -o -path /etc/.bzr \) -prune -o -type f -size -512k -print 2>/dev/null
  cfgdirs | sort -u | while read -r d; do
      find "$d" -maxdepth 2 \( -name node_modules -o -name .git -o -name postgres -o -name pgdata -o -name library \
          -o -name upload -o -name uploads -o -name cache -o -name thumbs -o -name model-cache -o -name encoded-video \
          -o -name backups \) -prune -o -type f -size -512k \( -name "*.yml" -o -name "*.yaml" -o -name "*.env" \
          -o -name ".env" -o -name "*.json" -o -name "*.conf" -o -name "*.toml" -o -name "*.ini" -o -name "*.cfg" \
          -o -name "*.xml" -o -name "*.properties" \) -print 2>/dev/null
  done
} | grep -vE "^/etc/(\.gitignore|\.etckeeper|g?shadow-?|ld\.so\.cache|\.pwd\.lock|mtab|adjtime|machine-id|\.updated)$|/ssh_host_[a-z0-9]+_key$|\.(key|p12|pfx|db|sqlite3?|db-wal|db-shm|pem\.key)$|/id_(rsa|ed25519|ecdsa|dsa)$|/private/" |
  head -n 20000 >"$l"
{ pack "$l"; echo $? >"$l.rc"; } | base64; rc=$?
[ "$(cat "$l.rc" 2>/dev/null)" = 0 ] || rc=1   # a file that vanished mid-copy: no copy this time
rm -f "$l" "$l.rc"; exit $rc'

HIST_REPO=$PP_STATE_DIR/history

history_git() { git -C "$HIST_REPO" -c user.name=pve-patchpilot -c user.email=pve-patchpilot@localhost -c core.quotepath=off "$@"; }

# history_capture ID MESSAGE -> commits the guest's current config if anything changed; prints the changed files
history_capture() {
    local id=$1 msg=$2 lab w
    command -v git >/dev/null || return 0
    lab=$(g_label "$id")$id
    if [ ! -d "$HIST_REPO/.git" ]; then
        mkdir -p "$HIST_REPO" && chmod 700 "$HIST_REPO" && git init -q "$HIST_REPO" || return 0
    fi
    w=$(mktemp -d "$PP_STATE_DIR/.hist.XXXXXX")
    # all or nothing: a copy cut short (timeout, truncated output) would show up as files deleted "by someone else"
    if ! GUEST_CMD_TIMEOUT=300 gsh "$id" "$HISTORY_LIST_SH" | base64 -d 2>/dev/null | tar -xzf - -C "$w" 2>/dev/null ||
       [ -z "$(ls -A "$w")" ]; then
        log "  config history: could not copy the guest's config files; not recorded this time" >&2; rm -rf "$w"; return 0
    fi
    python3 -I "$PP_LIB_DIR/history.py" mask "$w" "$PP_STATE_DIR/history-mask.key" || { rm -rf "$w"; return 0; }
    rm -rf "${HIST_REPO:?}/$lab"; mv "$w" "$HIST_REPO/$lab"
    history_git add -A -- "$lab" >/dev/null 2>&1
    if ! history_git diff --cached --quiet -- "$lab"; then
        history_git diff --cached --name-only -- "$lab" | sed "s|^$lab||"
        history_git commit -q -m "$msg" -- "$lab" >/dev/null 2>&1
    fi
}

# history_before ID NAME -- before the update: anything that changed since the last run, made by someone else
history_before() {
    local ch lab
    [ "${HISTORY:-1}" = 1 ] || return 0
    lab=$(g_label "$1")$1
    if [ ! -d "$HIST_REPO/$lab" ]; then   # the first copy is a baseline, not a change
        ch=$(history_capture "$1" "$lab $2: first copy of its config, $(date '+%F %H:%M')")
        [ -n "$ch" ] && log "  config history: first copy ($(grep -c . <<<"$ch") files)"
        touch "$RUN_DIR/histpending.$1"; return 0
    fi
    ch=$(history_capture "$1" "$lab $2: changed since the last run (by someone or something else), seen $(date '+%F %H:%M')")
    if [ -n "$ch" ]; then
        printf '%s\n' "$ch" >"$RUN_DIR/histbefore.$1"
        log "  config changed since the last run: $(head -n 8 <<<"$ch" | paste -sd' ')$([ "$(grep -c . <<<"$ch")" -gt 8 ] && echo " ...")"
    fi
    touch "$RUN_DIR/histpending.$1"
}

# history_after ID [STATUS] -- after the update (called before a started guest is stopped again, or at the end).
# Runs only when history_before did (histpending): HISTORY was decided there, with the guest's own settings.
history_after() {
    local id=$1 ch name
    [ -e "$RUN_DIR/histpending.$id" ] || return 0
    rm -f "$RUN_DIR/histpending.$id"
    [ "$(g_status "$id")" = running ] || return 0
    name=$(g_name "$id")
    ch=$(history_capture "$id" "$(g_label "$id")$id $name: after the update run $(date '+%F %H:%M')${2:+ ($2)}")
    [ -n "$ch" ] && log "  config changed by the update: $(head -n 8 <<<"$ch" | paste -sd' ')$([ "$(grep -c . <<<"$ch")" -gt 8 ] && echo " ...")"
    return 0
}

cmd_history() {
    local id="" diff=0 n=1 since="" lab
    while [ $# -gt 0 ]; do
        case $1 in
            --diff) diff=1; [[ ${2:-} =~ ^[0-9]+$ ]] && { n=$2; shift; } ;;
            --since) since=${2:?--since needs a date}; shift ;;
            -h|--help) sed -n '/^#   pve-patchpilot history/,/^# Repository/p' "$PP_LIB_DIR/history.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
            [0-9]*) id=$1 ;;
            *) die "unknown argument: $1" ;;
        esac; shift
    done
    [ -n "$id" ] || die "usage: pve-patchpilot history ID [--diff [N]] [--since DATE]"
    lab=$(g_label "$id")$id
    [ -d "$HIST_REPO/.git" ] && history_git log -1 --format=%h -- "$lab" >/dev/null 2>&1 && [ -n "$(history_git log -1 --format=%h -- "$lab")" ] ||
        { echo "no config history for $lab yet (recorded by each run; HISTORY=1)"; return 0; }
    if [ "$diff" = 1 ]; then
        history_git log --format=%h -- "$lab" | sed -n "${n}p" | xargs -r -I{} git -C "$HIST_REPO" -c core.quotepath=off show --stat --patch --format='%ad  %s%n' --date=format:'%F %H:%M' {} -- "$lab"
    else
        history_git log ${since:+--since="$since"} --format='%n%ad  %s' --date=format:'%F %H:%M' --name-status -- "$lab" | sed "s|\t$lab/|\t/|"
    fi
}
