# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# mqtt.sh -- functions only, sourced by guests.sh and host.sh: the results in Home Assistant, over an MQTT broker (mqtt.py).
#
#   pve-patchpilot mqtt            send the current state now (each run does that by itself)
#   pve-patchpilot mqtt --show     print what would be sent
#   pve-patchpilot mqtt --remove   take everything out of Home Assistant again
#
# MQTT_URL, MQTT_USER, MQTT_PASSWORD, MQTT_CA in pve-patchpilot.conf. One way only: nothing can be started or approved over
# MQTT. Never in the way of an update: when the broker can't be reached the log says so, and the next run sends it all.
mqtt_py() { PP_MQTT_URL=$MQTT_URL PP_MQTT_USER=$MQTT_USER PP_MQTT_PASSWORD=$MQTT_PASSWORD PP_MQTT_CA=$MQTT_CA python3 -I "$PP_LIB_DIR/mqtt.py" "$@"; }
# mqtt_send [SECONDS] -- how long to keep trying: after a reboot of the host, the broker's guest may only just be starting
# shellcheck disable=SC2120  # host.sh passes it after a reboot
mqtt_send() {
    local end why ids=""
    [ -n "$MQTT_URL" ] && [ "${DRY_RUN:-0}" != 1 ] || return 0
    command -v pct >/dev/null 2>&1 && ids=$(all_guest_ids | paste -sd' ')
    end=$(( $(date +%s) + ${1:-0} ))
    until why=$(mqtt_py send "$PP_STATE_DIR" "$NODE" "$QUARANTINE_DAYS" "$ids" 2>&1); do
        [ "$(date +%s)" -lt "$end" ] || { log "WARN: MQTT: nothing sent to Home Assistant: $(tail -n 1 <<<"$why")"; return 1; }
        sleep 10
    done
    log "MQTT: results sent"
}
cmd_mqtt() {
    local ids=""
    command -v pct >/dev/null 2>&1 && ids=$(all_guest_ids | paste -sd' ')
    case ${1:-} in
        -h|--help) sed -n '/^#   pve-patchpilot mqtt /,/^# MQTT./p' "$PP_LIB_DIR/mqtt.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
        --show) mqtt_py show "$PP_STATE_DIR" "$NODE" "$QUARANTINE_DAYS" "$ids"; return ;;
        ""|--remove) ;;
        *) die "usage: pve-patchpilot mqtt [--show | --remove]" ;;
    esac
    [ -n "$MQTT_URL" ] || die "MQTT_URL is not set (pve-patchpilot.conf)"
    if [ "${1:-}" = --remove ]; then
        mqtt_py remove "$PP_STATE_DIR" || return 1
        echo "removed from Home Assistant. Empty MQTT_URL too, or the next run sends it again."; return 0
    fi
    mqtt_send
}
