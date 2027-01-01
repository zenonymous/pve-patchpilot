# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# secondcheck.sh -- functions only, sourced by guests.sh: a second look at the updated guests, some hours later.
#
#   pve-patchpilot second-check [--guest ID]... [--dry-run]
#
# The health check runs right after an update. Some things only break later: a service that crashes and restarts every
# few minutes, memory that keeps growing, a disk filled by a log. So the guests that were updated and left running are
# looked at once more, by default at 09:30 (pve-patchpilot-second-check.timer, which runs along with the nightly timer).
#   - what ran before and after the update has to run now: ports, services, containers, web pages, CHECKS, CANARIES,
#     and no newly failed units (as in the health check, checks.sh)
#   - new since the update: services or containers that keep restarting by themselves, processes killed for lack of
#     memory, memory nearly full or growing hour after hour, disks nearly full or filling up (secondcheck.py)
# It only looks. A problem is one message with what is wrong and the command to roll back: it never rolls back by
# itself, because that would lose what was written since the update.
#   --guest ID   these guests only, however long ago they were updated (default: updates at least 2 hours old)
#   --dry-run    show what it would report
# State: $PP_STATE_DIR/second/ID (how the guest was before and after its last update; result.json: what was found).
# SECOND_CHECK=1 turns it on, for all guests or per guest (off by default).

SECOND_DIR=$PP_STATE_DIR/second
SECOND_MIN_AGE=7200
# Runs inside the guest (POSIX sh, $1 = CT or VM), read-only: "mem KiB-total KiB-used KiB-in-swap", "oom KILLS",
# "svc NAME RESTARTS" / "ctr NAME RESTARTS" (automatic ones, only if any), "top KiB PROCESS", "df ..."
SECOND_SAMPLE_SH=$(cat <<'EOS'
s=""   # swap in use: a container's own count is in its cgroup (its /proc/meminfo may show the host's)
[ "$1" != CT ] || s=$(cat "${PP_CGROUP:-/sys/fs/cgroup}/memory.swap.current" 2>/dev/null || echo 0)
awk -v s="$s" '/^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} /^SwapTotal:/ {st = $2} /^SwapFree:/ {sf = $2}
    END {if (t > 0 && a != "") printf "mem %d %d %d\n", t, t - a, (s == "" ? st - sf : s / 1024)}' "${PP_MEMINFO:-/proc/meminfo}"
if [ "$1" = CT ]; then f=/sys/fs/cgroup/memory.events; else f=/proc/vmstat; fi   # (in a container vmstat is the host's)
awk '$1 == "oom_kill" {print "oom", $2}' "$f" 2>/dev/null
restarts() { awk -v u="$1" 'BEGIN {RS = ""} {id = ""; n = 0
    for (i = 1; i <= NF; i++) {if ($i ~ /^Id=/) id = substr($i, 4); else if ($i ~ /^NRestarts=/) n = substr($i, 11)}
    if (id != "" && n + 0 > 0) print "svc", u id, n}'; }
if command -v systemctl >/dev/null 2>&1; then
    systemctl show -p Id -p NRestarts '*.service' 2>/dev/null | restarts ""
    for l in /var/lib/systemd/linger/*; do
        [ -e "$l" ] || continue; u=${l##*/}; uid=$(id -u "$u" 2>/dev/null) || continue; [ -S "/run/user/$uid/bus" ] || continue
        (cd / && runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            systemctl --user show -p Id -p NRestarts '*.service' 2>/dev/null) | restarts "$u:"
    done
fi
if command -v docker >/dev/null 2>&1; then
    c=$(docker ps -aq 2>/dev/null)
    [ -n "$c" ] && docker inspect -f '{{.Name}} {{.RestartCount}}' $c 2>/dev/null |
        awk '{sub(/^\//, ""); if ($2 + 0 > 0) print "ctr", $1, $2}'
fi
cat /proc/[0-9]*/status 2>/dev/null | awk '/^Name:/ {n = $2} /^VmRSS:/ {print $2, n}' | sort -rn | head -n 3 | sed 's/^/top /'
df -Pk 2>/dev/null | sed 's/^/df /'
exit 0
EOS
)
second_sample() { # ID -> the sample (disks as "disk<TAB>mount<TAB>use%<TAB>free-MiB"); rc 1 if the guest doesn't answer
    local out
    out=$(GUEST_CMD_TIMEOUT=60 gsh "$1" "$SECOND_SAMPLE_SH" "$GL" 2>/dev/null) && [ -n "$out" ] || return 1
    grep -v '^df ' <<<"$out"
    sed -n 's/^df //p' <<<"$out" | guest_disks | sed 's/^/disk\t/'
}
sc_py() { python3 -I "$PP_LIB_DIR/secondcheck.py" "$@"; }

# second_before ID -- before the update (process_guest): the guest as it is with the old versions
second_before() {
    [ "${SECOND_CHECK:-0}" = 1 ] && [ "$DRY_RUN" != 1 ] && [ "$MODE" = auto ] || return 0
    second_sample "$1" >"$RUN_DIR/second.$1" || : >"$RUN_DIR/second.$1"
}
# second_note ID -- after its run (main): if it was updated and is running, keep what the second check compares with.
# Fingerprint: only what was there before the update too, so a start-up job that ends later isn't missed.
second_note() {
    local id=$1 line d GL
    [ -e "$RUN_DIR/second.$id" ] || return 0
    line=$(grep -E "^(ct|vm)=$id " "$RUN_DIR/results" | tail -n 1)
    [[ $line == *" status=updated "* ]] && [ "$(g_status "$id")" = running ] || return 0
    GL=$(g_label "$id"); d=$SECOND_DIR/$id
    rm -rf "${d:?}"; mkdir -p "$d" || return 0
    cp "$RUN_DIR/second.$id" "$d/before"
    second_sample "$id" >"$d/after" || : >"$d/after"
    g_failed_units "$id" | sed '/^$/d' >"$d/units"
    [ -s "$RUN_DIR/fp.$id" ] && [ -s "$RUN_DIR/fpafter.$id" ] &&
        awk 'NR == FNR {b[$1 " " $2] = 1; next} ($1 " " $2) in b' "$RUN_DIR/fp.$id" "$RUN_DIR/fpafter.$id" >"$d/fp"
    [ -s "$RUN_DIR/canaryafter.$id" ] && cp "$RUN_DIR/canaryafter.$id" "$d/canary"
    # last: without info.json the second check doesn't look at it
    sc_py info "$line" "$(stat -c %Y "$RUN_DIR/second.$id")" "$(date +%s)" >"$d/info.tmp" && mv "$d/info.tmp" "$d/info.json"
}

second_tasks() { # ID SINCE -> what someone did to it since: rolled-back | stopped | (nothing)
    pvesh get "/nodes/$NODE/tasks" --vmid "$1" --since "$2" --source all --limit 500 --output-format json 2>/dev/null | sc_py tasks "$2"
}
# second_done ID WORD TEXT [OWN] -> result.json: looked at (WORD: ok | problem | skipped; OWN: what only this check can see)
second_done() {
    [ "$DRY_RUN" = 1 ] && return 0
    python3 -I -c 'import json, sys, time; print(json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%S%z"), "result": sys.argv[1], "text": sys.argv[2], "own": sys.argv[3]}))' \
        "$2" "$3" "${4:-}" >"$SECOND_DIR/$1/result.tmp" && mv "$SECOND_DIR/$1/result.tmp" "$SECOND_DIR/$1/result.json"
}
second_get() { # ID KEY -> that value of result.json ("" = none: not looked at since its last update)
    [ ! -s "$SECOND_DIR/$1/result.json" ] || sc_py get "$SECOND_DIR/$1/result.json" "$2"
}
# second_guest ID -- looks at one guest (in a subshell: its settings don't leak); what is wrong goes to
# $RUN_DIR/problems.ID, one line each
second_guest() {
    local id=$1 d=$SECOND_DIR/$1 name end did out=$RUN_DIR/problems.$1 base kind
    MODE=auto; APPS=(); CHECKS=(); CANARIES=(); DOCKER_HEALTH_IGNORE=""; GUEST_CMD_TIMEOUT=300
    LOOK_ONLY=1   # health_wait: a container that is down is reported, not started again
    GL=$(g_label "$id"); name=$(g_name "$id"); end=$(sc_py get "$d/info.json" end)
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ] && ! conf_load guest "$PP_CONF_DIR/guests.d/$id.conf"; then
        log "$GL$id $name: config error, not looked at: $(head -n 1 <<<"$CONF_ERR")"; return   # (the nightly run reports it)
    fi
    apply_tags "$id"
    if [ "$MODE" = exclude ] || [ "${SECOND_CHECK:-0}" != 1 ]; then
        log "$GL$id $name: not looked at ($([ "$MODE" = exclude ] && echo excluded || echo "SECOND_CHECK=0"))"
        second_done "$id" skipped "not wanted"; return
    fi
    did=$(second_tasks "$id" "$end")
    if [ "$did" = rolled-back ]; then
        log "$GL$id $name: rolled back or restored since its update, nothing to compare"; second_done "$id" skipped "rolled back since"; return
    fi
    if [ "$(g_status "$id")" != running ]; then
        if [ "$did" = stopped ]; then log "$GL$id $name: stopped since its update, not looked at"; second_done "$id" skipped "stopped since"; return; fi
        echo "it is not running any more, and nobody stopped it from Proxmox" >"$out"; return
    fi
    if ! wait_booted "$id" && [ "$GL" = VM ] && ! g_agent_up "$id"; then
        echo "its guest agent doesn't answer any more (the VM may hang)" >"$out"; return
    fi
    if ! second_sample "$id" >"$RUN_DIR/now.$id"; then
        sleep "$RETRY_WAIT"
        second_sample "$id" >"$RUN_DIR/now.$id" || { echo "commands in it no longer finish (tried twice, 60 seconds each)" >"$out"; return; }
    fi
    # the health check, against the state right after the update; units the user chose to ignore don't count
    base=$RUN_DIR/base.$id; g_failed_units "$id" >"$RUN_DIR/failed.$id"
    { cat "$d/units"; grep -vxF -f <(units_ignore_filter "${FAILED_UNITS_IGNORE:-}" <"$RUN_DIR/failed.$id") "$RUN_DIR/failed.$id"; } | sed '/^$/d' | sort -u >"$base"
    [ -s "$d/fp" ] && cp -p "$d/fp" "$RUN_DIR/fp.$id"
    [ -s "$d/canary" ] && cp "$d/canary" "$RUN_DIR/canary.$id"
    health_wait "$id" "$base" || printf '%s\n' "$HEALTH_MSG" >"$out"
    [ "$GL" = CT ] && pvesh get "/nodes/$NODE/lxc/$id/rrddata" --timeframe day --cf AVERAGE --output-format json >"$RUN_DIR/history.$id" 2>/dev/null
    sc_py compare "$d/info.json" "$d/before" "$d/after" "$RUN_DIR/now.$id" "$RUN_DIR/history.$id" "${GUEST_DISK_WARN_PCT:-90}" "$(date +%s)" >"$RUN_DIR/found.$id" ||
        log "WARN: $GL$id $name: memory, disks and restarts could not be compared"
    cut -f3- "$RUN_DIR/found.$id" >>"$out"
    if [ ! -s "$out" ]; then log "$GL$id $name: fine"; second_done "$id" ok fine; return; fi
    second_evidence "$id" "$name"
}
second_look() { # ID -> rc 1 if there is a problem ($RUN_DIR/problems.ID); result.json has what was found either way
    local own=""
    ( second_guest "$1" )
    [ -s "$RUN_DIR/problems.$1" ] || return 0
    [ ! -s "$RUN_DIR/found.$1" ] || own=$(cut -f3- "$RUN_DIR/found.$1" | paste -sd';' | sed 's/;/; /g')
    second_done "$1" problem "$(paste -sd';' "$RUN_DIR/problems.$1" | sed 's/;/; /g')" "$own"; return 1
}
second_evidence() { # ID NAME -> its path in $RUN_DIR/results (failure_details makes the attachment from it)
    local id=$1 kind n dir snap UPD_T0 UPD_RB_T="" APP_LOG="" EVIDENCE_OF="second check found a problem"
    [ "${KEEP_EVIDENCE:-0}" -gt 0 ] && [ "$DRY_RUN" != 1 ] || return 0
    snap=$(sc_py get "$SECOND_DIR/$id/info.json" snap); UPD_T0=$(sc_py get "$SECOND_DIR/$id/info.json" end)
    dir=$(collect_evidence "$id" "$2" "$(paste -sd';' "$RUN_DIR/problems.$id" | sed 's/;/; /g')") || return 0
    # a service that is up at this very moment is not in there: its own log
    awk -F'\t' '$1 == "svc" || $1 == "ctr" {print $1, $2}' "$RUN_DIR/found.$id" | head -n 3 | while read -r kind n; do
        echo; echo "--- log of $n (end)"
        case $kind:$n in
            svc:*:*) gsh "$id" 'uid=$(id -u "$1") && cd / && runuser -u "$1" -- env XDG_RUNTIME_DIR="/run/user/$uid" journalctl --user -u "$2" -n 40 --no-pager 2>&1' "${n%%:*}" "${n#*:}" ;;
            svc:*)   gsh "$id" 'journalctl -u "$1" -n 40 --no-pager 2>&1' "$n" ;;
            ctr:*)   gsh "$id" 'docker logs --tail 40 "$1" 2>&1' "$n" ;;
        esac
    done >>"$dir/summary.txt"
    echo "evidence=$dir" >>"$RUN_DIR/results"; log "  evidence: $dir"
}

second_on() { # -> rc 0: on for all guests, or for at least one of them
    [ "${SECOND_CHECK:-0}" = 1 ] || grep -qsE "^[[:space:]]*SECOND_CHECK=[\"']?1" "$PP_CONF_DIR"/guests.d/[0-9]*.conf
}
cmd_second_check() {
    local only=() id d now age n=0 bad=0 title="" body="" att="" kind point k v when t snap
    while [ $# -gt 0 ]; do
        case $1 in
            --dry-run) DRY_RUN=1 ;;
            --guest) [[ ${2:-} =~ ^[0-9]+$ ]] || die "--guest needs an ID"; only+=("$2"); shift ;;
            -h|--help) sed -n '/^#   pve-patchpilot second-check/,/^# SECOND_CHECK/p' "$PP_LIB_DIR/secondcheck.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
            *) die "unknown argument: $1" ;;
        esac; shift
    done
    second_on || [ ${#only[@]} -gt 0 ] || { log "second check: off (SECOND_CHECK=1 turns it on)"; return 0; }
    if [ "$DRY_RUN" = 1 ]; then take_lock 0; else take_lock "$LOCK_WAIT_GUESTS"; fi
    [ "$DRY_RUN" = 1 ] || outbox_flush
    RUN_DIR=$(mktemp -d /run/pve-patchpilot.XXXXXX); trap 'rm -rf "$RUN_DIR"' EXIT
    : >"$RUN_DIR/results"
    for id in "${only[@]}"; do [ -s "$SECOND_DIR/$id/info.json" ] || log "$id: no update to look at again (pve-patchpilot has not updated it while it was running)"; done
    now=$(date +%s)
    for d in "$SECOND_DIR"/*/; do
        id=${d%/}; id=${id##*/}
        [[ $id =~ ^[0-9]+$ ]] || continue
        if ! g_cfg "$id" >/dev/null 2>&1; then [ "$DRY_RUN" = 1 ] || rm -rf "${SECOND_DIR:?}/$id"; continue; fi   # deleted or moved away
        [ -s "$d/info.json" ] || continue
        if [ ${#only[@]} -gt 0 ]; then [[ " ${only[*]} " == *" $id "* ]] || continue
        else
            [ -e "$d/result.json" ] && continue
            age=$(sc_py age "$d/info.json" "$now") || continue
            [ "$age" -ge "$SECOND_MIN_AGE" ] || { log "$id: updated less than 2 hours ago, next time"; continue; }
        fi
        n=$((n + 1)); second_look "$id" && continue
        bad=$((bad + 1)); GL=$(g_label "$id"); snap=$(sc_py get "$d/info.json" snap)
        while IFS= read -r t; do log "$GL$id $(g_name "$id"): PROBLEM: $t"; done <"$RUN_DIR/problems.$id"
        kind=gone; point=0
        while IFS=$'\t' read -r k v when; do [ "$v" = "$snap" ] && { kind=$k; point=$when; }; done < <(restore_points "$id")
        body+="${body:+$'\n\n'}$(sc_py message "$d/info.json" "$(date +%s)" "$kind" "$point" "$TAG_PREFIX-notify" <"$RUN_DIR/problems.$id")"
        title="$GL$id $(g_name "$id") has a problem since its update"
    done
    log "second check: $n guest(s) looked at, $bad with a problem"
    [ "$n" = 0 ] || mqtt_send
    [ "$bad" -gt 0 ] || return 0
    [ "$bad" -gt 1 ] && title="$bad guests have a problem since their update"
    [ "${NOTIFY_ATTACH:-1}" = 1 ] && [ -s "$RUN_DIR/results" ] && failure_details "$RUN_DIR/results" "$RUN_DIR/details.txt" && att=$RUN_DIR/details.txt
    notify "pve second check: $title" high warning "$body" "$att"
}
