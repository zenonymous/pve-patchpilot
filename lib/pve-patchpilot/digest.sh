# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# digest.sh -- functions only (guests.sh, host.sh): quiet nights and the weekly digest.
#
#   pve-patchpilot digest [--preview | --send]
#
# NOTIFY_STYLE=digest: a run notifies only when something needs you now: a failed or rolled-back update, a held
# rehearsal, an urgent notice (an actively exploited CVE fixed tonight, a critical advisory), a host problem. Everything
# else (what was updated, held majors, advisories, end of life, restarts, other notices) is collected, and on DIGEST_DAY
# (Sun) the first run sends one weekly digest. `--preview` shows what the next digest would say; `--send` sends it now
# and starts a new period. NOTIFY_STYLE=nightly (default): a summary after every run, as before.
# State: $PP_STATE_DIR/digest-log.tsv (this period), digest-archive/ (the last 8), digest-last (when the last went out).

DIGEST_LOG=$PP_STATE_DIR/digest-log.tsv

digest_record() { # RESULTS [NOTICES_KV] -> appends this run's results and notices to the digest log
    local now l k t
    [ "$DRY_RUN" = 1 ] && return 0
    now=$(date +%s)
    while IFS= read -r l; do [ -n "$l" ] && printf '%s\tresult\t-\t%s\n' "$now" "$(tr '\t\n' '  ' <<<"$l")"; done <"$1" >>"$DIGEST_LOG"
    if [ -s "${2:-}" ]; then
        while IFS=$'\t' read -r k t; do printf '%s\tnotice\t%s\t%s\n' "$now" "$k" "$(tr '\t\n' '  ' <<<"$t")"; done <"$2" >>"$DIGEST_LOG"
    fi
}
digest_host() { # TITLE -> the host run's summary line for the digest
    [ "$DRY_RUN" = 1 ] || printf '%s\thost\t-\t%s\n' "$(date +%s)" "$(tr '\t\n' '  ' <<<"$1")" >>"$DIGEST_LOG"
}
# (a Backup Server / Mail Gateway host has no guest runs, which send the digest, and one run a week: always sent now)
notify_or_digest() { # title priority tags body -> digest mode: only "high" goes out now, the rest into the digest
    if [ "${NOTIFY_STYLE:-nightly}" = digest ] && [ "$2" != high ] && [ "${PRODUCT:-pve}" = pve ]; then digest_host "$1"; else notify "$@"; fi
}
digest_due() { # -> rc 0 on DIGEST_DAY once the last digest is 5+ days old
    local last
    [ "$(LC_ALL=C date +%a)" = "${DIGEST_DAY:-Sun}" ] || return 1
    last=$(cat "$PP_STATE_DIR/digest-last" 2>/dev/null); [[ $last =~ ^[0-9]+$ ]] || last=0
    [ $(( $(date +%s) - last )) -ge $((5 * 86400)) ]
}
digest_render() { # -> title line + body of the digest for what's collected now
    local from
    from=$(head -n 1 "$DIGEST_LOG" 2>/dev/null | cut -f1)
    from=$([[ $from =~ ^[0-9]+$ ]] && date -d "@$from" +%F || date +%F)
    local brief rc
    brief=$(mktemp)
    python3 -I "$PP_LIB_DIR/held.py" brief "$PP_STATE_DIR/held.tsv" "$(q_file)" "$QUARANTINE_DAYS" "$PP_STATE_DIR/host-hold" \
        "$PP_STATE_DIR/approved.tsv" "$PP_STATE_DIR/snoozed.tsv" "$(date +%s)" >"$brief" 2>/dev/null || : >"$brief"
    python3 -I "$PP_LIB_DIR/digest.py" render "$DIGEST_LOG" "$from" "$(date +%F)" "$brief"; rc=$?
    rm -f "$brief"; return $rc
}
digest_send() { # -> sends the digest, archives the period (keeps 8), starts a new one
    local out
    [ "$DRY_RUN" = 1 ] && { log "DRY-RUN: would send the weekly digest"; return 0; }
    out=$(digest_render)
    notify "$(head -n 1 <<<"$out")" default newspaper "$(tail -n +2 <<<"$out")"
    declare -F approval_requests >/dev/null && approval_requests   # what waits, with buttons (held.sh)
    mkdir -p "$PP_STATE_DIR/digest-archive"
    [ -e "$DIGEST_LOG" ] && mv "$DIGEST_LOG" "$PP_STATE_DIR/digest-archive/$(date +%F-%H%M).tsv"
    find "$PP_STATE_DIR/digest-archive" -maxdepth 1 -name '*.tsv' -printf '%T@ %p\n' 2>/dev/null | sort -rn | tail -n +9 | cut -d' ' -f2- | xargs -r rm -f
    date +%s >"$PP_STATE_DIR/digest-last"
    log "weekly digest sent"
}
digest_send_if_due() { digest_due && digest_send; return 0; }

cmd_digest() {
    case ${1:---preview} in
        --preview) if [ -s "$DIGEST_LOG" ]; then digest_render; else echo "nothing collected yet (NOTIFY_STYLE=${NOTIFY_STYLE:-nightly})"; fi ;;
        --send) take_lock 0; digest_send; echo "digest sent" ;;
        -h|--help) sed -n '/^#   pve-patchpilot digest/,/^# State/p' "$PP_LIB_DIR/digest.sh" | sed 's/^# \{0,1\}//' ;;
        *) echo "usage: pve-patchpilot digest [--preview | --send]" >&2; return 2 ;;
    esac
}
