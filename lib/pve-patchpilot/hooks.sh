# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# hooks.sh -- functions only, sourced by guests.sh: the guest's own commands before and after an update.
#
# PRE_UPDATE / POST_UPDATE (guests.d): one shell command each, run as root INSIDE the guest, never on the host.
# PRE_UPDATE runs right before the restore point of a running guest, so what it writes (a database dump) survives a
# rollback; if it fails nothing is updated. POST_UPDATE undoes it (maintenance mode off, service on), so it runs once for
# every state PRE_UPDATE left behind: before each health check, after a rollback (the restore point holds PRE_UPDATE's
# effects), and on every early exit (EXIT trap of the guest's subshell).
HOOK_OPEN=0      # 1 = PRE_UPDATE's effects are in the guest now, POST_UPDATE still has to run
HOOK_PRE_DONE=0  # 1 = PRE_UPDATE ran in this guest's run: a rollback brings its effects back
HOOK_ID="" HOOK_NAME=""

# hook_due PENDING -> rc 0 if this run may change the guest (updates pending, or apps to look at)
hook_due() {
    [ -n "${PRE_UPDATE:-}${POST_UPDATE:-}" ] || return 1
    { [ "$OS_UPDATE" != 0 ] && [ "$1" -gt 0 ]; } || { [ ${#APPS[@]} -gt 0 ] && [ "${APPS_DEFER:-0}" != 1 ]; }
}
# hook_pre ID NAME -> rc 1 if PRE_UPDATE failed (HOOK_MSG says how)
hook_pre() {
    local out rc=0
    HOOK_ID=$1; HOOK_NAME=$2; HOOK_OPEN=1; HOOK_PRE_DONE=1; HOOK_MSG=""
    trap 'hook_post "$HOOK_ID"' EXIT
    [ -n "$PRE_UPDATE" ] || return 0
    log "  PRE_UPDATE: running the guest's command before the update"
    out=$(gsh "$1" "$PRE_UPDATE" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] && return 0
    [ "$rc" -eq 124 ] && HOOK_MSG="PRE_UPDATE took longer than ${GUEST_CMD_TIMEOUT}s" || HOOK_MSG="PRE_UPDATE failed (exit $rc)"
    log "  $HOOK_MSG:"
    [ -z "$out" ] || printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
    return 1
}
# hook_post ID [quiet] -- POST_UPDATE if it is still due. Its failure is a notice, not a failed update: whether the guest
# works is for the health check to say. quiet: a rehearsal clone (no notice).
hook_post() {
    local out rc=0 _
    [ "$HOOK_OPEN" = 1 ] || return 0
    HOOK_OPEN=0
    [ -n "${POST_UPDATE:-}" ] && [ "$(g_status "$1")" = running ] || return 0
    if [ "$(g_kind "$1")" = qemu ]; then for _ in $(seq 1 $((BOOT_TIMEOUT / 5))); do g_agent_up "$1" && break; sleep 5; done; fi
    log "  POST_UPDATE: running the guest's command after the update"
    out=$(gsh "$1" "$POST_UPDATE" 2>&1) || rc=$?
    [ "$rc" -eq 0 ] && return 0
    log "  POST_UPDATE failed (exit $rc):"
    [ -z "$out" ] || printf '%s\n' "$out" | tail -n 5 | sed 's/^/    /'
    [ "${2:-}" = quiet ] || notice "post-update:$GL$1" "$GL$1 $HOOK_NAME: the command after its update (POST_UPDATE) failed (exit $rc). Check that the app isn't still stopped or in maintenance mode; the log has its output"
    return 0
}
# hook_rolled_back -- the restore point was taken after PRE_UPDATE: its effects are back
hook_rolled_back() { if [ "$HOOK_PRE_DONE" = 1 ]; then HOOK_OPEN=1; fi; }
