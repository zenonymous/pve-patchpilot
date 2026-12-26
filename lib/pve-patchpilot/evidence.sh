# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2154  # pm: locals of process_guest (guests.sh), read here through bash's dynamic scope
# evidence.sh -- functions only, sourced by guests.sh: evidence bundles of failed updates and the status block in the guest's Notes.

# ---------- evidence: what a failed update looked like, kept before rolling back ----------
pkg_list() { # id pm -> "name version" lines, sorted
    case $2 in
        apt-get) gsh "$1" 'dpkg-query -W -f "\${Package} \${Version}\n"' ;;
        dnf|yum) gsh "$1" 'rpm -qa --qf "%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n"' ;;
        apk)     gsh "$1" 'apk info -v 2>/dev/null' ;;
    esac 2>/dev/null | sort
}
# collect_evidence ID NAME REASON -> directory with the diagnostics (prints its path)
collect_evidence() {
    local id=$1 name=$2 reason=$3 d f
    d="$PP_STATE_DIR/evidence/$id-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$d" || return 1
    {
        echo "$GL$id $name -- ${EVIDENCE_OF:-update failed} at $(date -Is)"
        echo "reason: $reason"
        echo "pre-update restore point: ${snap:-none}"
        [ -s "$RUN_DIR/fpdiff.$id" ] && { echo; echo "lost since the update:"; sed 's/^/  - /' "$RUN_DIR/fpdiff.$id"; }
        [ -s "$RUN_DIR/fpnew.$id" ] && { echo; echo "new since the update (did something move?):"; sed 's/^/  - /' "$RUN_DIR/fpnew.$id"; }
        [ -s "$RUN_DIR/histbefore.$id" ] && { echo; echo "config changed since the last run, before this update (pve-patchpilot history $id --diff 2):"; sed 's/^/  - /' "$RUN_DIR/histbefore.$id" | head -n 30; }
    } >"$d/summary.txt"
    [ -s "$RUN_DIR/osupdate.$id" ] && tail -n 300 "$RUN_DIR/osupdate.$id" >"$d/update.log"
    [ -n "${APP_LOG:-}" ] && printf 'apps: %s\n' "$APP_LOG" >>"$d/update.log"
    if [ -s "$RUN_DIR/pkgs.$id" ]; then
        pkg_list "$id" "$pm" >"$RUN_DIR/pkgs-after.$id"
        diff -u "$RUN_DIR/pkgs.$id" "$RUN_DIR/pkgs-after.$id" | tail -n +3 | grep -E '^[-+]' >"$d/packages.diff" || true
    fi
    for f in fp fpafter; do [ -s "$RUN_DIR/$f.$id" ] && cp "$RUN_DIR/$f.$id" "$d/fingerprint.${f/fpafter/after}"; done
    [ -e "$d/fingerprint.fp" ] && mv "$d/fingerprint.fp" "$d/fingerprint.before"
    gsh "$id" 'if [ -d /run/systemd/system ]; then systemctl --failed --no-legend --plain 2>/dev/null
                 for u in $(systemctl --failed --no-legend --plain 2>/dev/null | awk "{print \$1}" | head -n 5); do
                     echo; systemctl status --no-pager -n 30 "$u" 2>&1; done
                 echo; echo "--- journal (warnings and worse, this boot, last 300 lines)"
                 journalctl -b -p warning --no-pager 2>/dev/null | tail -n 300
                 if [ -n "$1" ] && [ -n "$2" ]; then   # rebooted for the update: its shutdown would fill the last lines
                     echo; echo "--- journal since the reboot for the update (all messages, last 100 lines)"
                     journalctl -b 0 --since "@$2" --no-pager 2>/dev/null | tail -n 100
                     echo; echo "--- journal from the update until that reboot (all messages, last 200 lines)"
                     j=$(journalctl --since "@$1" --until "@$2" --no-pager 2>/dev/null | tail -n 200)
                     [ -n "$j" ] && printf "%s\n" "$j" || echo "(nothing: the journal is not kept across reboots here; mkdir /var/log/journal keeps it)"
                 elif [ -n "$1" ]; then
                     echo; echo "--- journal since the update began (all messages, last 200 lines)"
                     journalctl --since "@$1" --no-pager 2>/dev/null | tail -n 200
                 fi
               else rc-status -a 2>/dev/null; echo; tail -n 300 /var/log/messages 2>/dev/null; fi' "${UPD_T0:-}" "${UPD_RB_T:-}" >"$d/guest.txt" 2>&1
    gsh "$id" 'command -v docker >/dev/null 2>&1 || exit 0
               docker ps -a --format "{{.Names}}\t{{.Image}}\t{{.Status}}"
               for c in $(docker ps -a --format "{{.Names}} {{.Status}}" | awk "!/Up/ || /unhealthy/ {print \$1}" | head -n 5); do
                   echo; echo "--- docker logs --tail 50 $c"; docker logs --tail 50 "$c" 2>&1; done' >"$d/docker.txt" 2>&1
    [ -s "$d/docker.txt" ] || rm -f "$d/docker.txt"
    # retention: KEEP_EVIDENCE per guest
    ls -1d "$PP_STATE_DIR/evidence/$id"-* 2>/dev/null | sort | head -n -"$KEEP_EVIDENCE" | xargs -r rm -rf
    printf '%s' "$d"
}
# failure_details RESULTS OUT -> what a phone needs to see why an update failed, from each evidence directory named
# in RESULTS: the summary, failed units with their status, the end of the journal, containers that stopped, which
# packages changed, the end of the update output. Shortened (the full evidence stays on the host) and masked like the
# config history (history.py mask-log). rc 1 if there's nothing to attach.
failure_details() {
    local ev
    grep -oE 'evidence=[^ ]+' "$1" | cut -d= -f2 | while read -r ev; do
        [ -d "$ev" ] || continue
        echo "==== $(head -n 1 "$ev/summary.txt" 2>/dev/null)"
        tail -n +2 "$ev/summary.txt" 2>/dev/null
        if [ -s "$ev/guest.txt" ]; then
            echo; echo "--- failed units"; sed '/^--- journal/,$d' "$ev/guest.txt" | head -n 100
            grep -q '^--- journal' "$ev/guest.txt" &&
                { echo; echo "--- journal, warnings and worse (end)"; sed '1,/^--- journal/d' "$ev/guest.txt" | tail -n 60; }
        fi
        [ -s "$ev/docker.txt" ] && { echo; echo "--- containers"; head -n 150 "$ev/docker.txt"; }
        [ -s "$ev/packages.diff" ] && { echo; echo "--- packages the update changed (- before, + after)"; head -n 80 "$ev/packages.diff"; }
        [ -s "$ev/update.log" ] && { echo; echo "--- update output (end)"; tail -n 40 "$ev/update.log"; }
        echo; echo "everything: $ev on $(hostname)"; echo
    done | python3 -I "$PP_LIB_DIR/history.py" mask-log "$PP_STATE_DIR/history-mask.key" | head -c 300000 >"$2"
    [ -s "$2" ]
}
# run_notify TITLE PRIO TAGS BODY [ATTACHMENT] -> who hears about this run, and when ($RUN_DIR/results, notices,
# notices.kv, urgent). Away mode and NOTIFY_STYLE=digest: only problems (PRIO high) and urgent notices (listed first)
# now, the rest is collected (welcome-back summary, weekly digest). Otherwise: the summary now (low only if
# NOTIFY_ON_NOOP=1). A single-guest or dry run reports as it always did.
run_notify() {
    local title=$1 prio=$2 tags=$3 body=$4 att=${5:-} l
    if [ -s "$RUN_DIR/urgent" ] && { [ "$AWAY" = 1 ] || [ "${NOTIFY_STYLE:-nightly}" = digest ]; }; then
        body=$'Urgent:\n'$(cat "$RUN_DIR/urgent")$'\n\n'$body
        [ "$prio" = high ] || { prio=high; tags=warning; title+=" (urgent notice)"; }
    fi
    if [ "$AWAY" = 1 ]; then
        while IFS= read -r l; do away_record result - "$l"; done <"$RUN_DIR/results"
        while IFS= read -r l; do [[ $l == "- "* ]] && away_record notice - "${l#- }"; done < <(cat "$RUN_DIR/notices" 2>/dev/null)
        [ "$prio" = high ] && notify "[away] $title" "$prio" "$tags" "$body" "$att"
    elif [ "${NOTIFY_STYLE:-nightly}" = digest ] && [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ]; then
        digest_record "$RUN_DIR/results" "$RUN_DIR/notices.kv"
        [ "$prio" = high ] && notify "$title" "$prio" "$tags" "$body" "$att"
        digest_send_if_due
    elif [ "$prio" != low ] || [ "$NOTIFY_ON_NOOP" = 1 ]; then
        notify "$title" "$prio" "$tags" "$body" "$att"
    fi
    # new items that wait for you: a request with buttons each (weekly digest mode: they go with the digest)
    if [ "$AWAY" != 1 ] && { [ "${NOTIFY_STYLE:-nightly}" != digest ] || [ -n "$SEL_GUEST" ]; } && [ -s "$RUN_DIR/held-new" ]; then
        approval_requests "$RUN_DIR/held-new"
    fi
    return 0
}
# keep_failed_ok ID -> rc 0 if the broken state may be kept as a snapshot: every disk on LVM-thin, where a rollback
# to an older snapshot is allowed while a newer one exists (ZFS would refuse the rollback)
keep_failed_ok() {
    local s kind name
    [ "$KEEP_FAILED_STATE" = 1 ] && [ "${KEEP_FAILED:-0}" -gt 0 ] || return 1
    for s in $(guest_storages "$1"); do
        read -r kind name < <(storage_pool_spec "$s"); [ "$kind" = lvmthin ] || return 1
    done
    [ -n "$(guest_storages "$1")" ]
}
failed_snaps() { # id -> our failed-state snapshots, oldest first
    pvesh get "/nodes/$NODE/$(g_kind "$1")/$1/snapshot" --output-format json 2>/dev/null |
        python3 -I -c 'import json,re,sys
for s in json.load(sys.stdin):
    if re.fullmatch(re.escape(sys.argv[1]) + r"-failed-\d{8}-\d{4}(-\d+)?", s["name"]): print(s["name"])' "$SNAP_PREFIX" | sort
}
keep_failed_state() { # id -> snapshot of the broken state (prints its name); prunes to KEEP_FAILED
    local id=$1 name n=2 base vm=() s
    base="$SNAP_PREFIX-failed-$(date +%Y%m%d-%H%M)"; name=$base
    while failed_snaps "$id" | finds -x "$name"; do name="$base-$n"; n=$((n + 1)); done
    [ "$(g_kind "$id")" = qemu ] && vm=(--vmstate 0)
    lvm_quiet "$(g_cli "$id")" snapshot "$id" "$name" --description "pve-patchpilot: state after a failed update ($(date -Is))" "${vm[@]}" 9>&- || return 1
    mapfile -t s < <(failed_snaps "$id")
    for ((n = 0; n < ${#s[@]} - KEEP_FAILED; n++)); do   # stdout is the return value: log to stderr
        lvm_quiet "$(g_cli "$id")" delsnapshot "$id" "${s[n]}" 9>&- && log "  pruned failed-state snapshot ${s[n]}" >&2
    done
    printf '%s' "$name"
}

# ---------- GUI status: a block in the guest's Notes + a <TAG_PREFIX>-failed tag ----------
NOTES_BEGIN='[//]: # (pve-patchpilot:begin -- written automatically, edits inside are replaced)'
NOTES_END='[//]: # (pve-patchpilot:end)'
# notes_block RESULT-LINE WHEN NEXT -> Markdown status block (pure, unit-tested)
notes_block() {
    python3 -I -c 'import shlex, sys
line, when, nxt, b, e = sys.argv[1:6]
try: kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
except ValueError: kv = {}
st = kv.get("status", "?")
icon = {"updated": "✅", "ok": "✅", "notify-only": "🔔", "rolled-back": "⚠️", "failed": "❌", "rehearsal-failed": "🧪"}.get(st, "•")
label = {"ok": "up to date", "notify-only": "notify only", "rolled-back": "rolled back", "rehearsal-failed": "held: the update failed its rehearsal (this guest was not changed)"}.get(st, st)
osn = kv.get("os", "")   # updates may be missing: REASON | not updated: REASON (no supported package manager)
if osn and st == "ok": label = "updates may be missing" if osn.startswith("updates may be missing") else "checked"
if osn.startswith("updates may be missing") and st in ("ok", "updated"): icon = "⚠️"
if kv.get("waits") and st == "ok" and not osn: label = "updates wait for a test guest"
out = [b, "**pve-patchpilot** %s %s · %s" % (icon, label, when), ""]
pk, sec = kv.get("pkgs"), kv.get("sec")
if st in ("updated", "notify-only") and pk not in (None, "0"):
    out.append("- %s package update%s%s" % (pk, "" if pk == "1" else "s", " (%s security)" % sec if sec not in (None, "0") else "")
               + (" pending" if st == "notify-only" else ""))
if osn: out.append("- OS packages: " + osn)
apps = kv.get("apps", "").strip().rstrip(";").strip()
if apps: out.append("- apps: " + apps)
if kv.get("held"): out.append("- held back: " + kv["held"].replace("=", " ") + " (broke a guest; quarantined on all guests)")
if kv.get("waits"): out.append("- waiting: " + kv["waits"])
if kv.get("majors"): out.append("- new major version waiting for your OK: " + kv["majors"])
if kv.get("restarted"): out.append("- to load the updated code: " + kv["restarted"])
if kv.get("fixes"): out.append("- security: this update fixes " + kv["fixes"])
if kv.get("advisories"): out.append("- open security advisories: " + kv["advisories"])
if kv.get("eol"): out.append("- end of life: " + kv["eol"])
if kv.get("secrepo"): out.append("- no security fixes: " + kv["secrepo"])
if kv.get("reason"): out.append("- reason: " + kv["reason"])
if kv.get("detail"): out.append("- " + kv["detail"])
if kv.get("failstate"): out.append("- broken state kept as `%s`: `pve-patchpilot inspect %s`" % (kv["failstate"], kv.get("ct") or kv.get("vm") or "ID"))
if kv.get("evidence"): out.append("- evidence: `%s`" % kv["evidence"])
if kv.get("snap") and kv["snap"] != "none": out.append("- restore point: `%s`" % kv["snap"])
if nxt: out.append("- next run: " + nxt)
out.append(e)
print("\n".join(out))' "$1" "$2" "$3" "$NOTES_BEGIN" "$NOTES_END"
}
# notes_merge OLD-NOTES BLOCK -> notes with the block replaced in place, or appended after a blank line (pure, unit-tested)
notes_merge() {
    python3 -I -c 'import sys
old, block, b, e = sys.argv[1:5]
lines = old.replace("\r\n", "\n").split("\n")
if b in lines:
    i = lines.index(b); j = lines.index(e, i) if e in lines[i:] else len(lines) - 1
    new = lines[:i] + block.split("\n") + lines[j + 1:]
else:
    while lines and lines[-1].strip() == "": lines.pop()
    new = lines + ([""] if lines else []) + block.split("\n")
print("\n".join(new).rstrip("\n"))' "$1" "$2" "$NOTES_BEGIN" "$NOTES_END"
}
# tags_with TAGS NAME on|off -> TAGS (;-separated) with NAME added or removed, other tags kept in order (pure, unit-tested)
tags_with() {
    local t out=() seen=0
    for t in ${1//[;, ]/ }; do [ "$t" = "$2" ] && { seen=1; [ "$3" = off ] && continue; }; out+=("$t"); done
    [ "$3" = on ] && [ "$seen" = 0 ] && out+=("$2")
    local IFS=';'; printf '%s' "${out[*]}"
}
NEXT_RUN=""
gui_update() { # id result-line -> write the Notes block and the failed tag (best effort; never fails the run)
    local id=$1 line=$2 st cfg desc tags newdesc newtags digest want args=() path
    [ "$NOTES_STATUS" = 1 ] || [ "$TAG_STATUS" = 1 ] || return 0
    st=$(sed -nE 's/.* status=([^ ]+).*/\1/p' <<<"$line")
    case $st in updated|ok|notify-only|rolled-back|failed|rehearsal-failed) ;; *) return 0 ;; esac
    g_cfg "$id" 2>/dev/null | finds '^template: 1' && return 0
    path="/nodes/$NODE/$(g_kind "$id")/$id/config"
    cfg=$(pvesh get "$path" --output-format json 2>/dev/null) && [ -n "$cfg" ] || return 0
    read -r digest < <(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("digest",""))' <<<"$cfg")
    desc=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("description",""), end="")' <<<"$cfg")
    tags=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("tags",""), end="")' <<<"$cfg")
    if [ "$NOTES_STATUS" = 1 ]; then
        newdesc=$(notes_merge "$desc" "$(notes_block "$line" "$(date '+%Y-%m-%d %H:%M')" "$NEXT_RUN")")
        if [ "${#newdesc}" -gt 8000 ]; then log "  notes: too long (${#newdesc} chars), not updated"
        elif [ "$newdesc" != "$desc" ]; then args+=("--description=$newdesc"); fi
    fi
    if [ "$TAG_STATUS" = 1 ]; then
        want=off; [[ $st == failed || $st == rolled-back || $st == rehearsal-failed ]] && want=on
        newtags=$(tags_with "$tags" "$TAG_PREFIX-failed" "$want")
        [ "$newtags" != "$tags" ] && { if [ -n "$newtags" ]; then args+=("--tags=$newtags"); else args+=(--delete=tags); fi; }
    fi
    [ ${#args[@]} -eq 0 ] && return 0
    pvesh set "$path" "${args[@]}" ${digest:+"--digest=$digest"} >/dev/null 2>&1 || log "  notes/tags: could not update the guest config (locked?)"
    return 0
}
