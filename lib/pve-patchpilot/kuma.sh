# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# kuma.sh -- functions only, sourced by guests.sh and host.sh: a maintenance window in Uptime Kuma around an update (kuma.py).
# KUMA_URL + login (pve-patchpilot.conf); KUMA_MONITORS=(...) per guest, KUMA_HOST_MONITORS=(...) for the host's reboot.
# Never in the way of an update: when Kuma can't be reached, the update goes on and the log says so.
kuma_py() { PP_KUMA_URL=$KUMA_URL PP_KUMA_USER=$KUMA_USER PP_KUMA_PASSWORD=$KUMA_PASSWORD PP_KUMA_TOKEN=$KUMA_TOKEN python3 -I "$PP_LIB_DIR/kuma.py" "$@"; }
# kuma_start TITLE MONITOR... -> KUMA_WIN = the window's ID ("" = none)
kuma_start() {
    local t=$1 err; shift; KUMA_WIN=""
    [ -n "$KUMA_URL" ] && [ $# -gt 0 ] || return 0
    err=$(mktemp)
    if KUMA_WIN=$(kuma_py start "$t" "$KUMA_WINDOW_MIN" "$@" 2>"$err") && [[ $KUMA_WIN =~ ^[0-9]+$ ]]; then
        log "  Uptime Kuma: maintenance window $KUMA_WIN open (at most $KUMA_WINDOW_MIN min)$(sed 's/^/; /' "$err" | paste -sd' ')"
    else KUMA_WIN=""; log "  WARN: Uptime Kuma: no maintenance window: $(paste -sd' ' "$err"); its alerts stay on"; fi
    rm -f "$err"; return 0
}
# kuma_stop ID [SECONDS] -- close it; Kuma itself may only just be starting (it may run in the guest that was updated)
kuma_stop() {
    local end out; [ -n "$1" ] || return 0
    end=$(( $(date +%s) + ${2:-60} ))
    until out=$(kuma_py stop "$1" 2>&1); do
        [ "$(date +%s)" -lt "$end" ] || { log "  WARN: Uptime Kuma: could not close maintenance window $1 ($out); it ends by itself"; return 0; }
        sleep 5
    done
    log "  Uptime Kuma: maintenance window $1 closed"
}
