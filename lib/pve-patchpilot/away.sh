# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# away.sh -- functions only (sourced by guests.sh and host.sh): away mode.
#
#   pve-patchpilot away FROM..TO | until TO | status | off
#
# FROM..TO are dates (YYYY-MM-DD, or anything `date -d` understands); TO is the day you are back. While away:
#   - guests get security updates only (apt, dnf/yum); package managers without a security-only mode (apk) wait;
#   - app updates (compose, pins, helper scripts, Pi-hole) are worked out but not applied: they wait;
#   - host runs are skipped (no upgrades, no reboots); the dead-man's-switch ping still says "ran fine";
#   - only problems notify (rollbacks, failures); everything else is collected;
#   - the first run on or after TO sends a welcome-back digest first (what was installed, what went wrong, what
#     waits), then runs as usual. `away off` ends it early and prints the digest.
# State: $PP_STATE_DIR/away (FROM=, TO=) and away-log.tsv; finished periods are kept in away-archive/.

AWAY_FILE=$PP_STATE_DIR/away
AWAY_LOG=$PP_STATE_DIR/away-log.tsv

away_get() { # -> AWAY_FROM AWAY_TO (empty when not set)
    AWAY_FROM=""; AWAY_TO=""
    [ -r "$AWAY_FILE" ] || return 1
    AWAY_FROM=$(sed -n 's/^FROM=//p' "$AWAY_FILE"); AWAY_TO=$(sed -n 's/^TO=//p' "$AWAY_FILE")
    [[ $AWAY_FROM =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $AWAY_TO =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
}
# shellcheck disable=SC2120  # the scripts ask about today; the tests pass TODAY
away_active() { # [TODAY] -> rc 0 while FROM <= today < TO
    local today=${1:-$(date +%F)}
    away_get || return 1
    [[ ! $today < $AWAY_FROM ]] && [[ $today < $AWAY_TO ]]
}
away_record() { # kind key text
    [ "${DRY_RUN:-0}" = 1 ] && return 0
    printf '%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$(tr '\t\n' '  ' <<<"$3")" >>"$AWAY_LOG"
}
away_digest() { python3 -I "$PP_LIB_DIR/away.py" digest "$AWAY_LOG" "$AWAY_FROM" "$AWAY_TO"; }
away_archive() {
    local d=$PP_STATE_DIR/away-archive
    mkdir -p "$d"
    [ -e "$AWAY_LOG" ] && mv "$AWAY_LOG" "$d/${AWAY_FROM}_${AWAY_TO}.tsv"
    rm -f "$AWAY_FILE"
}

# away_welcome_if_due -- start of a guests run: away period over -> send the digest, archive the period
away_welcome_if_due() {
    away_get || return 0
    [[ $(date +%F) < $AWAY_TO ]] && return 0
    if [ "${DRY_RUN:-0}" = 1 ]; then log "away mode ended $AWAY_TO: the next real run sends the welcome-back digest"; return 0; fi
    notify "pve: welcome back" default wave "$(away_digest)"
    log "away mode ($AWAY_FROM -> $AWAY_TO) over: welcome-back digest sent"
    away_archive
}

# away_guest ID NAME PM -- process_guest, away mode: security-only OS updates, apps deferred
away_guest() {
    local id=$1 name=$2 pm=$3 a
    case $pm in
        apt-get|dnf|yum) [ "$OS_UPDATE" = 1 ] && OS_UPDATE=security ;;
        *) if [ "$OS_UPDATE" != 0 ]; then
               OS_UPDATE=0; log "  away: $pm has no security-only mode: its updates wait until you're back"
               away_record deferred "$GL$id-os" "$GL$id $name: package updates ($pm has no security-only mode)"
           fi ;;
    esac
    if [ ${#APPS[@]} -gt 0 ]; then
        APP_LOG=""
        for a in "${APPS[@]}"; do app_step "$id" "$name" "$a" plan; done
        log "  away: app updates wait: ${APP_LOG:-nothing}"
        # compose apps aren't pulled while away, so whether new images exist is not known: say so
        APP_LOG=$(sed 's/: would pull+up;/: new images (if any) are pulled when you are back;/g' <<<"$APP_LOG")
        [ -n "$APP_LOG" ] && away_record deferred "$GL$id-apps" "$GL$id $name: $APP_LOG"
        APPS_DEFER=1; APP_LOG=""   # APPS stays: the health check still checks the apps after the security updates
    fi
}

cmd_away() {
    local a=${1:-status} from to today; today=$(date +%F)
    case $a in
        -h|--help) sed -n '/^#   pve-patchpilot away/,/^# State/p' "$PP_LIB_DIR/away.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
        status)
            if ! away_get; then echo "away mode: off"; return 0; fi
            if away_active; then echo "away mode: ON until $AWAY_TO (since $AWAY_FROM)"
            elif [[ $today < $AWAY_FROM ]]; then echo "away mode: planned $AWAY_FROM -> $AWAY_TO"
            else echo "away mode: ended $AWAY_TO (the next run sends the welcome-back digest)"; fi
            if [ -s "$AWAY_LOG" ]; then echo; away_digest; fi
            return 0 ;;
        off)
            if ! away_get; then echo "away mode: was off"; return 0; fi
            [[ $today < $AWAY_TO ]] && AWAY_TO=$today
            away_digest; away_archive
            echo; echo "away mode: off. Run the waiting updates now: pve-patchpilot guests (and pve-patchpilot host)"
            return 0 ;;
        until) to=${2:?usage: pve-patchpilot away until DATE}; from=$today ;;
        *..*)  from=${a%%..*}; to=${a#*..} ;;
        *) echo "usage: pve-patchpilot away FROM..TO | until DATE | status | off" >&2; return 2 ;;
    esac
    from=$(date -d "$from" +%F 2>/dev/null) || { echo "not a date: ${a%%..*}" >&2; return 2; }
    to=$(date -d "$to" +%F 2>/dev/null) || { echo "not a date: $to" >&2; return 2; }
    [[ $from < $to ]] || { echo "the return date ($to) must be after the start ($from)" >&2; return 2; }
    [[ $today < $to ]] || { echo "the return date ($to) is not in the future" >&2; return 2; }
    if away_get && [ -s "$AWAY_LOG" ]; then echo "an away period ($AWAY_FROM -> $AWAY_TO) with history exists: pve-patchpilot away off first" >&2; return 2; fi
    printf 'FROM=%s\nTO=%s\n' "$from" "$to" >"$AWAY_FILE"
    echo "away mode: $from -> $to (back on $to). Security updates only, app and host updates wait, only problems notify."
}
