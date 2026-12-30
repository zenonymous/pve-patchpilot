# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# hostchecks.sh -- functions only, sourced by host.sh and doctor.sh (after checks.sh): the admin's own checks of the host.
#
# HOST_CHECKS=(...) (pve-patchpilot.conf), measured before a host update and again after its reboot. A check that worked
# before and still fails HOST_CHECK_WAIT seconds after the boot check started fails that check, like a PVE service that is
# down: root rollback and hold. One that failed before too is only reported. SPEC:
#   mount:/path              something is mounted there and answers
#   http(s)://url[|text]  tcp:host:port  dns:server:name     as CHECKS for guests (checks.sh)
#   cmd:command              exit code 0; runs as root ON THE HOST, so only if nobody but root can write the config
hc_id() { sha256sum <<<"$1" | cut -c1-10; }   # what the reboot marker stores: a spec may hold any character
hc_conf_safe() { # -> rc 0 if only root can change pve-patchpilot.conf (file and folder)
    local p o m
    for p in "$PP_CONF_DIR" "$PP_CONF_DIR/pve-patchpilot.conf"; do
        read -r o m < <(stat -L -c '%u %a' "$p" 2>/dev/null) || return 1
        [ "$o" = 0 ] && (( (8#$m & 8#022) == 0 )) || return 1
    done
}
hc_one() { # SPEC -> rc 0 if it passes; HC_WHY says why it can't be run at all
    HC_WHY=""
    case $1 in
        mount:/*) timeout -k 5 15 stat "${1#mount:}/." >/dev/null 2>&1 && timeout -k 5 15 mountpoint -q "${1#mount:}" ;;
        cmd:?*) hc_conf_safe || { HC_WHY="not run: others than root can write $PP_CONF_DIR or pve-patchpilot.conf"; return 1; }
                timeout -k 5 30 sh -c "${1#cmd:}" </dev/null >/dev/null 2>&1 9>&- ;;
        http://*|https://*|tcp:*|dns:*) check_spec "" "" "$1" ;;
        *) HC_WHY="unknown kind (mount:/path, http(s)://, tcp:, dns:, cmd:)"; return 1 ;;
    esac
}
hc_failing() { # -> the HOST_CHECKS that fail now, one per line
    local s; for s in "${HOST_CHECKS[@]}"; do hc_one "$s" || printf '%s\n' "$s"; done
}
hc_ids() { local s; while IFS= read -r s; do [ -n "$s" ] && hc_id "$s"; done | paste -sd' '; }   # < specs -> "id id"
# hc_after "ID ..." -- after the reboot. ID ... = what failed before it. Sets HC_LOST (failing now, worked before) and
# HC_STILL (failing now as before), one spec per line. Waits up to HOST_CHECK_WAIT s for the first kind only.
hc_after() {
    local before=" $1 " s end
    HC_LOST=""; HC_STILL=""
    end=$(( $(date +%s) + ${HOST_CHECK_WAIT:-180} ))
    for s in "${HOST_CHECKS[@]}"; do
        if [[ $before == *" $(hc_id "$s") "* ]]; then hc_one "$s" || HC_STILL+="$s"$'\n'; continue; fi
        until hc_one "$s"; do
            [ "$(date +%s)" -lt "$end" ] || { HC_LOST+="$s"$'\n'; break; }
            sleep 5
        done
    done
}
