# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# shellcheck disable=SC2154  # snap, base: locals of process_guest (guests.sh), read here through bash's dynamic scope
# bisect.sh -- functions only, sourced by guests.sh: find the update(s) that broke a guest, hold them back, apply the rest.

# ---------- bisect: find the update(s) that broke a guest, hold them back, apply the rest ----------
# Uses the pre-update snapshot ($snap), the health baselines ($base, fp.<id>) and the pending list ($RUN_DIR/pend.<id>,
# "name version", minus quarantined ones). Each round: roll back, install a subset (exact versions), health check.
bisect_budget() { [ "$BISECT_ROUNDS" -lt "$BISECT_MAX_ROUNDS" ] && [ $(( $(date +%s) - BISECT_T0 )) -lt $((BISECT_MAX_MINUTES * 60)) ]; }
bisect_reset() { # id -> back to the pre-update snapshot, running, ready for commands
    local _
    rollback "$1" "$snap" 1 >/dev/null || { HEALTH_MSG="rollback failed"; BISECT_ABORT=1; return 1; }
    wait_booted "$1" || true
    if [ "$GL" = VM ]; then for _ in $(seq 1 $((BOOT_TIMEOUT / 5))); do g_agent_up "$1" && break; sleep 5; done; fi
    # restore points never contain the pin (majors.sh); without it a round would install the held majors
    major_pin_apply "$1" || { HEALTH_MSG="could not write the major-version pin"; BISECT_ABORT=1; return 1; }
}
# a round that could not download its packages says nothing about them: stop, or an innocent package gets the blame
bisect_no_download() { HEALTH_MSG="packages could not be downloaded: $(download_why <"$RUN_DIR/bisect.$1")"; BISECT_ABORT=1; }
bisect_try() { # id pm < "name version" lines -> rc 0 if healthy after installing exactly these updates
    local id=$1 pm=$2 list r=0
    list=$(cat)
    BISECT_ROUNDS=$((BISECT_ROUNDS + 1))
    bisect_reset "$id" || return 1
    if [ -n "$list" ]; then
        os_apply_subset "$id" "$pm" <<<"$list" >"$RUN_DIR/bisect.$id" 2>&1 || r=$?
        [ "$r" = 75 ] && { bisect_no_download "$id"; return 1; }
        [ "$r" = 0 ] || { HEALTH_MSG="installing them failed: $(grep -m1 -E '^E:|Error' "$RUN_DIR/bisect.$id" || tail -n 1 "$RUN_DIR/bisect.$id")"; return 1; }
    fi
    hook_post "$id"
    health_wait "$id" "$base"
}
bisect_try_without() { # id pm names... -> rc 0 if healthy after the full update with NAMES held back
    local id=$1 pm=$2 r=0; shift 2
    BISECT_ROUNDS=$((BISECT_ROUNDS + 1))
    bisect_reset "$id" || return 1
    os_update "$id" "$pm" 1 "${HELD_NAMES:+$HELD_NAMES }$*" >"$RUN_DIR/bisect.$id" 2>&1 || r=$?
    [ "$r" = 75 ] && { bisect_no_download "$id"; return 1; }
    [ "$r" = 0 ] || { HEALTH_MSG="update without them failed"; return 1; }
    hook_post "$id"
    health_wait "$id" "$base"
}
# bisect_minimise ID PM -- (bisect_os's held[] set, all held -> healthy) drop each member the guest is also healthy
# without; leaves the guest healthy with exactly the final set held. Out of budget: the rest stays held (as before).
bisect_minimise() {
    local id=$1 pm=$2 keep=() i state=1
    for ((i = 0; i < ${#held[@]}; i++)); do
        bisect_budget || { keep+=("${held[@]:i}"); break; }
        # shellcheck disable=SC2046
        if bisect_try_without "$id" "$pm" $(printf '%s\n' "${keep[@]}" "${held[@]:i+1}" | awk 'NF{print $1}'); then
            log "  bisect: healthy without ${held[i]%% *} held back too: not a cause"; state=1
        else
            [ "$BISECT_ABORT" = 1 ] && { BISECT_INFO="aborted: $HEALTH_MSG"; return 1; }
            keep+=("${held[i]}"); state=0
        fi
    done
    held=("${keep[@]}")
    [ "$state" = 1 ] && return 0
    # the last try was a broken one: back to the healthy state with exactly the final set held
    # shellcheck disable=SC2046
    bisect_try_without "$id" "$pm" $(printf '%s\n' "${held[@]}" | awk '{print $1}') && return 0
    BISECT_INFO="the guest was not healthy again with ${held[*]} held back ($HEALTH_MSG)"; return 1
}
# bisect_os ID PM -> rc 0: the guest is healthy with every pending update except BISECT_HELD ("name=version ...");
# BISECT_HELD_LINES ("name version"), BISECT_CAUSE, BISECT_ROUNDS set. rc 1: not isolated (BISECT_INFO says why).
bisect_os() {
    local id=$1 pm=$2 cand=() held=() n c cause="" names healthy_seen
    BISECT_T0=$(date +%s); BISECT_ROUNDS=0; BISECT_ABORT=0; BISECT_HELD=""; BISECT_HELD_LINES=""; BISECT_CAUSE=""; BISECT_INFO=""
    log "  bisect: looking for the update(s) that broke $GL$id ($(wc -l <"$RUN_DIR/pend.$id") candidates)"
    for ((c = 0; c < BISECT_MAX_CULPRITS; c++)); do
        names=" $(printf '%s\n' "${held[@]}" | awk '{print $1}' | paste -sd' ') "
        mapfile -t cand < <(awk -v h="$names" 'index(h, " " $1 " ") == 0' "$RUN_DIR/pend.$id")
        [ ${#cand[@]} -gt 0 ] || break
        healthy_seen=0
        while [ ${#cand[@]} -gt 1 ]; do
            bisect_budget || { BISECT_INFO="gave up after $BISECT_ROUNDS rounds (BISECT_MAX_ROUNDS/MINUTES)"; return 1; }
            n=$(( ${#cand[@]} / 2 ))
            if bisect_try "$id" "$pm" <<<"$(printf '%s\n' "${cand[@]:0:n}")"; then
                log "  bisect round $BISECT_ROUNDS: $n of ${#cand[@]} candidates installed -> healthy"
                healthy_seen=1; cand=("${cand[@]:n}")
            else
                [ "$BISECT_ABORT" = 1 ] && { BISECT_INFO="aborted: $HEALTH_MSG"; return 1; }
                log "  bisect round $BISECT_ROUNDS: $n of ${#cand[@]} candidates installed -> broken ($HEALTH_MSG)"
                cause=$(sed -E 's/[; ]+$//' <<<"$HEALTH_MSG"); cand=("${cand[@]:0:n}")
            fi
        done
        held+=("${cand[0]}")
        log "  bisect: suspect ${cand[0]}; checking all other updates without it"
        bisect_budget || { BISECT_INFO="gave up after $BISECT_ROUNDS rounds (BISECT_MAX_ROUNDS/MINUTES)"; return 1; }
        # shellcheck disable=SC2046
        if bisect_try_without "$id" "$pm" $(printf '%s\n' "${held[@]}" | awk '{print $1}'); then
            # more than one suspect: a wrong first suspect (apt pulled the real culprit in as its dependency) stays
            # in the set. Leave each one out in turn: one the guest is healthy without isn't quarantined.
            [ ${#held[@]} -gt 1 ] && { bisect_minimise "$id" "$pm" || return 1; }
            BISECT_HELD_LINES=$(printf '%s\n' "${held[@]}")
            BISECT_HELD=$(awk '{print $1 "=" $2}' <<<"$BISECT_HELD_LINES" | paste -sd' ')
            BISECT_CAUSE=${cause:-$BISECT_FIRST_REASON}
            log "  bisect: healthy without $BISECT_HELD after $BISECT_ROUNDS rounds"
            return 0
        fi
        [ "$BISECT_ABORT" = 1 ] && { BISECT_INFO="aborted: $HEALTH_MSG"; return 1; }
        log "  bisect: still broken without ${held[*]} ($HEALTH_MSG)"
        # every subset failed and leaving the suspect out doesn't help: not one package's fault, stop searching
        [ "$healthy_seen" = 0 ] && { BISECT_INFO="every subset of the updates failed: not caused by a specific package ($BISECT_ROUNDS rounds)"; return 1; }
    done
    BISECT_INFO="more than $BISECT_MAX_CULPRITS update(s) involved, or the failure is not caused by one package ($BISECT_ROUNDS rounds)"
    return 1
}
