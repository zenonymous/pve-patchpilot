# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# held.sh -- functions only (guests.sh): one list of everything that waits for you, one way to let it go ahead.
#
#   pve-patchpilot held [--all]             what waits, each with an ID (--all: snoozed ones too)
#   pve-patchpilot held ID                  all that is known about one of them, such as the steps to take first
#   pve-patchpilot approve ID               let it go ahead with the next run (or now: guests --guest N)
#   pve-patchpilot snooze ID [DAYS]         no reminders about it for DAYS (7)
#   pve-patchpilot listen                   tap-to-approve: run the commands of ntfy buttons (systemd service)
#
# What can wait, and what approving it does (the next run still snapshots, checks and rolls back as always):
#   pkgmajor       a vendor package's new major version            -> like PKG_ALLOW_MAJOR=(pattern=MAJOR)
#   helper-review  community-scripts changes held for review       -> like HELPER_ACK="token"
#   helper-breaking  a breaking change the project announced      -> like HELPER_ACK="pr12345"; have a look first
#   helper-major   a helper-script app's new major version         -> allowed for this version (APP_MAJOR_GUARD)
#   pin-notes      a pinned app whose release notes need a look    -> like PIN_ACK_VAR=version
#   pin-major      a pinned app's release beyond its pin policy    -> the pin may move to this version
#   preflight      a compose service kept on its image             -> like COMPOSE_PREFLIGHT_ACK="token"
#   rehearsal      an update that broke its offline rehearsal      -> the next run updates without a rehearsal
#   test-guest     a test guest that isn't healthy any more        -> it is meant to be as it is now (testfirst.sh)
#   quarantine     a version that broke a guest, held everywhere   -> released (as quarantine release)
#   host-hold      host updates paused after a rollback            -> released (as host --release-hold)
# Settings in guests.d/ID.conf keep working; an approval here is the same thing, kept in $PP_STATE_DIR/approved.tsv.
# Buttons (NTFY_COMMAND_TOPIC + NTFY_BUTTON_TOKEN): a request with [Approve] [Snooze 7 days] for each new item (nightly
# summary) or each waiting item (weekly digest); quarantine and host hold stay command-line only (look first).
# State: held.tsv (what the runs saw), approved.tsv, snoozed.tsv, command.key, commands-used.tsv.

BRK_SINCE_WHEN="contain this from"   # breaking_check writes it into the text, followed by the time; cmd_approve looks for it
HELD_BUTTON_KINDS=pkgmajor,helper-review,helper-breaking,helper-major,pin-notes,pin-major,preflight,rehearsal,test-guest

held_id() { printf '%s|%s|%s' "$1" "$2" "$3" | sha1sum | cut -c1-6; }   # same as held.py hid()
approved() { # kind guest -> the approved values, one per line (oldest first)
    awk -F'\t' -v k="$1" -v g="$2" '$2 == k && $3 == g {print $4}' "$PP_STATE_DIR/approved.tsv" 2>/dev/null
}
is_approved() { # kind guest value -> rc 0 if approved (no pipe: safe under pipefail)
    awk -F'\t' -v k="$1" -v g="$2" -v v="$3" '$2 == k && $3 == g && $4 == v {f = 1} END {exit !f}' "$PP_STATE_DIR/approved.tsv" 2>/dev/null
}
approval_drop() { # kind guest -> once-only approvals (rehearsal) are used up
    local f=$PP_STATE_DIR/approved.tsv
    [ -s "$f" ] || return 0
    { flock -w 10 8; awk -F'\t' -v k="$1" -v g="$2" '!($2 == k && $3 == g)' "$f" >"$f.tmp" && mv "$f.tmp" "$f"; } 8>"$PP_STATE_DIR/.held.lock"
}
snoozed() { # id -> rc 0 while its reminders are snoozed
    local u
    u=$(awk -F'\t' -v i="$1" '$1 == i {u = $2} END {print u + 0}' "$PP_STATE_DIR/snoozed.tsv" 2>/dev/null)
    [ "${u:-0}" -gt "$(date +%s)" ]
}
# hold KIND GUEST VALUE NOTICE-KEY TEXT -> instead of notice: listed by `held`, approvable, reminded unless snoozed
hold() {
    local kind=$1 g=$2 value=$3 key=$4 text=$5 hid label
    hid=$(held_id "$kind" "$g" "$value")
    if [ "$g" = - ]; then label="all guests"; else label="${GL:-CT}$g${name:+ $name}"; fi
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$hid" "$kind" "$g" "$value" "$key" "$label" \
        "$(printf '%s' "$text" | tr '\t' ' ' | sed -e ':a' -e 'N' -e '$!ba' -e 's/\n/ \/\/ /g')" >>"$RUN_DIR/held"
    if snoozed "$hid"; then log "NOTICE (snoozed) $text"; return 0; fi
    notice "$key" "$text"$'\n'"Approve: pve-patchpilot approve $hid (no reminders for a week: pve-patchpilot snooze $hid)"
    [ "${NOTICE_SENT:-0}" = 1 ] && echo "$hid" >>"$RUN_DIR/held-new"
    return 0
}
held_merge() { # -> held.tsv updated from this run's holds and results
    [ "$DRY_RUN" = 1 ] && return 0
    touch "$RUN_DIR/held"
    python3 -I "$PP_LIB_DIR/held.py" merge "$PP_STATE_DIR/held.tsv" "$RUN_DIR/held" "$RUN_DIR/results" "$(date +%s)" ||
        log "WARN: could not update the list of held items"
}
held_get() { # ID -> the item (id kind guest value key since label text) or rc 1
    python3 -I "$PP_LIB_DIR/held.py" get "$PP_STATE_DIR/held.tsv" "$(q_file)" "$QUARANTINE_DAYS" "$PP_STATE_DIR/host-hold" "$1" "$(date +%s)"
}

# ---------- buttons: approval requests and the listener ----------
buttons_on() {
    [ -n "${NTFY_COMMAND_TOPIC:-}" ] && [ -n "${NTFY_BUTTON_TOKEN:-}" ] && [ -n "${NTFY_URL:-}" ] &&
        [[ $'\n'$(notify_backends)$'\n' == *$'\n'ntfy$'\n'* ]]
}
# approval_request ID LABEL TEXT -> a message with [Approve] [Snooze 7 days]; the buttons post a signed, single-use
# command to the command topic (button token: may only write there); `pve-patchpilot listen` carries it out
approval_request() {
    local hid=$1 label=$2 text=$3 base=${NTFY_URL%/*} topic=${NTFY_URL##*/} a s auth=()
    a=$(python3 -I "$PP_LIB_DIR/listen.py" sign approve "$hid" 14) && s=$(python3 -I "$PP_LIB_DIR/listen.py" sign snooze "$hid" 14) || return 1
    [ -n "$NTFY_TOKEN" ] && auth=(-H "Authorization: Bearer $NTFY_TOKEN")
    python3 -I -c 'import json, sys
topic, label, text, url, btn, a, s = sys.argv[1:8]
act = lambda l, body: {"action": "http", "label": l, "url": url, "method": "POST", "headers": {"Authorization": "Bearer " + btn}, "body": body, "clear": True}
print(json.dumps({"topic": topic, "title": "Waiting for you: " + label, "priority": 2, "tags": ["hourglass"],
    "message": text.replace(" // ", "\n")[:3500] + "\n\nApprove: it goes ahead with the next run (snapshot, checks and rollback as always). Snooze: no reminders for 7 days.",
    "actions": [act("Approve", a), act("Snooze 7 days", s)]}))' \
        "$topic" "$label" "${text#"$label: "}" "$base/$NTFY_COMMAND_TOPIC" "$NTFY_BUTTON_TOKEN" "$a" "$s" |
        curl -fsS -m 20 --retry 2 "${auth[@]}" -H 'Content-Type: application/json' --data-binary @- "$base/" >/dev/null ||
        { log "WARN: could not send the approval request for $hid"; return 1; }
}
approval_requests() { # [IDS-FILE] -> requests for these items (default: all waiting), at most 5 per run
    local hid kind label text n=0
    buttons_on && [ "$DRY_RUN" != 1 ] || return 0
    while IFS=$'\t' read -r hid kind label text; do
        [ -z "${1:-}" ] || grep -qx "$hid" "$1" || continue
        [ $n -lt 5 ] || { log "approval requests: more than 5 waiting; pve-patchpilot held lists them all"; break; }
        approval_request "$hid" "$label" "$text" && n=$((n + 1))
    done < <(python3 -I "$PP_LIB_DIR/held.py" waiting "$PP_STATE_DIR/held.tsv" "$PP_STATE_DIR/approved.tsv" \
                 "$PP_STATE_DIR/snoozed.tsv" "$(date +%s)" "$HELD_BUTTON_KINDS")
    [ $n -gt 0 ] && log "approval requests sent: $n"
    return 0
}

# ---------- commands ----------
cmd_held() {
    local row label text
    case ${1:-} in -h|--help) sed -n '/^#   pve-patchpilot held/,/^# State/p' "$PP_LIB_DIR/held.sh" | sed 's/^# \{0,1\}//'; return 0 ;; esac
    if [[ ${1:-} =~ ^([0-9a-f]{6}|host)$ ]]; then
        row=$(held_get "$1") || { echo "nothing waits under $1 (pve-patchpilot held lists what does)"; return 1; }
        IFS=$'\t' read -r _ _ _ _ _ _ label text <<<"$row"
        printf '%s\n' "${text// \/\/ /$'\n'}"; echo "Let it go ahead: pve-patchpilot approve $1   No reminders for a week: pve-patchpilot snooze $1"; return 0
    fi
    python3 -I "$PP_LIB_DIR/held.py" list "$PP_STATE_DIR/held.tsv" "$(q_file)" "$QUARANTINE_DAYS" "$PP_STATE_DIR/host-hold" \
        "$PP_STATE_DIR/approved.tsv" "$PP_STATE_DIR/snoozed.tsv" "$(date +%s)" "$([ "${1:-}" = --all ] && echo all)"
}
cmd_approve() { # ID [--via phone]
    local hid=${1:-} via=cli row kind g value key since label text first first_day="" go="with the next run"
    [ "${2:-}" = --via ] && via=${3:-cli}
    [[ $hid =~ ^([0-9a-f]{6}|host)$ ]] || die "usage: pve-patchpilot approve ID   (pve-patchpilot held lists what waits)"
    if ! row=$(held_get "$hid"); then
        echo "nothing waits under $hid (pve-patchpilot held lists what does)"
        [ "$via" = phone ] && notify "Nothing to approve under $hid" low grey_question "It was already approved, has gone ahead, or no longer waits."
        return 1
    fi
    IFS=$'\t' read -r _ kind g value key since label text <<<"$row"
    first=${text%% // *}; first=${first#"$label: "}
    case $kind in
        quarantine) [ "$via" = phone ] && die "a quarantined version is released on the command line only"
                    cmd_quarantine release "$value" ;;
        host-hold)  [ "$via" = phone ] && die "the host hold is released on the command line only"
                    bash "$PP_LIB_DIR/host.sh" --release-hold ;;
        *)  if is_approved "$kind" "$g" "$value"; then echo "already approved: $label: $first"
            else
                { flock -w 10 8; printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$kind" "$g" "$value" "$via" >>"$PP_STATE_DIR/approved.tsv"; } 8>"$PP_STATE_DIR/.held.lock"
                echo "approved: $label: $first"
            fi
            if [[ $text =~ "$BRK_SINCE_WHEN "([0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9:]{5}) ]] && [[ ${BASH_REMATCH[1]} > $(date '+%F %H:%M') ]]; then go="with the first run after ${BASH_REMATCH[1]}"; echo "It goes ahead $go."
            else [[ $g =~ ^[0-9]+$ ]] && first_day=$(ud_names "$(ud_of "$g")") && [ -n "$first_day" ] && go="on its next update day ($first_day)"
                 echo "It goes ahead $go$([[ $g =~ ^[0-9]+$ ]] && echo " (now: pve-patchpilot guests --guest $g)")."; fi ;;
    esac
    log "approved $hid ($kind, $label: $value) via $via"
    mqtt_send
    [ "$via" = phone ] && notify "Approved: $label" low white_check_mark "$first"$'\n'"It goes ahead $go."
    return 0
}
cmd_snooze() { # ID [DAYS] [--via phone]
    local hid=${1:-} days=7 via=cli row label text until
    shift || true
    [[ ${1:-} =~ ^[0-9]+$ ]] && { days=$1; shift; }
    [ "${1:-}" = --via ] && via=${2:-cli}
    [[ $hid =~ ^([0-9a-f]{6}|host)$ ]] && [ "$days" -ge 1 ] && [ "$days" -le 90 ] || die "usage: pve-patchpilot snooze ID [DAYS (1-90, default 7)]"
    row=$(held_get "$hid") || { echo "nothing waits under $hid (pve-patchpilot held lists what does)"; return 1; }
    IFS=$'\t' read -r _ _ _ _ _ _ label text <<<"$row"
    until=$(( $(date +%s) + days * 86400 ))
    { flock -w 10 8
      { awk -F'\t' -v i="$hid" '$1 != i' "$PP_STATE_DIR/snoozed.tsv" 2>/dev/null; printf '%s\t%s\t-\n' "$hid" "$until"; } >"$PP_STATE_DIR/snoozed.tsv.tmp" &&
          mv "$PP_STATE_DIR/snoozed.tsv.tmp" "$PP_STATE_DIR/snoozed.tsv"; } 8>"$PP_STATE_DIR/.held.lock"
    text=${text%% // *}; echo "no reminders about $label until $(date -d "@$until" '+%a %d %b'): ${text#"$label: "}"
    log "snoozed $hid ($label) for $days day(s) via $via"
    mqtt_send
    [ "$via" = phone ] && notify "Snoozed: $label" min zzz "No reminders until $(date -d "@$until" '+%a %d %b'). pve-patchpilot held still lists it."
    return 0
}
cmd_listen() {
    [ -n "${NTFY_COMMAND_TOPIC:-}" ] && [ -n "${NTFY_URL:-}" ] || die "tap-to-approve needs NTFY_URL and NTFY_COMMAND_TOPIC (and NTFY_BUTTON_TOKEN for the buttons)"
    PP_NTFY_BASE=${NTFY_URL%/*} PP_CMD_TOPIC=$NTFY_COMMAND_TOPIC PP_NTFY_TOKEN=${NTFY_LISTEN_TOKEN:-$NTFY_TOKEN} PP_BIN=${PP_BIN:-pve-patchpilot} \
        exec python3 -I "$PP_LIB_DIR/listen.py" listen
}
