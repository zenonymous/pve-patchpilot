# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# outdated.sh -- functions only, sourced by guests.sh: make updates take effect.
#
# An update replaces libraries and binaries on disk, but running processes keep the old ones mapped ("(deleted)" in
# /proc/PID/maps) until they restart: the security fix is installed, not in use. After the update of a running guest
# (also on nights with nothing new, so earlier leftovers are caught), with RESTART_OUTDATED=auto (default):
#   - the systemd units of those processes are restarted;
#   - if PID 1 or dbus is affected, the guest has no systemd, or a restarted unit still runs old code, the guest is
#     rebooted instead (seconds for a container);
#   - then the usual health check decides, with rollback.
# RESTART_OUTDATED=units: restart units, never reboot (what needs one is reported); off: report only.
# Never restarted: login sessions, consoles (getty), user managers. Processes in Docker containers are skipped: their
# files come from the image, not from the guest's packages. The host itself is only reported (doctor).

# in the guest: "pid<TAB>comm<TAB>unit<TAB>replaced files" per process in the guest's own mount namespace, then
# "@@systemd" when systemd is the init system
OUTDATED_SH='m1=$(readlink /proc/1/ns/mnt 2>/dev/null)
for p in /proc/[0-9]*; do
    [ "$(readlink "$p/ns/mnt" 2>/dev/null)" = "$m1" ] || continue
    f=$(grep -oE "/(usr/)?(lib|lib32|lib64|libexec|bin|sbin)/[^ ]* \(deleted\)$" "$p/maps" 2>/dev/null | sed "s/ (deleted)$//" | sort -u | head -n 3 | tr "\n" " ")
    [ -n "$f" ] || continue
    u=$(sed -n -e "s|^0::.*/\([^/]*\)$|\1|p" -e "s|^[0-9]*:name=systemd:.*/\([^/]*\)$|\1|p" "$p/cgroup" 2>/dev/null | head -n 1)
    printf "%s\t%s\t%s\t%s\n" "${p#/proc/}" "$(cat "$p/comm" 2>/dev/null)" "${u:--}" "$f"
done
[ -d /run/systemd/system ] && echo "@@systemd"
exit 0'

# in the guest: what runs now but would not come back after a reboot (then no reboot: the health check would miss it
# and roll the update back every night): containers without a restart policy, services started by hand
# Podman starts containers at boot only through podman-restart.service, and only those whose restart policy its
# unit names (Podman 5.4: always; unless-stopped and on-failure stay down): those count as lost
REBOOT_LOSES_SH='if command -v docker >/dev/null 2>&1; then
    pm=""; if docker --version 2>/dev/null | grep -qi podman; then pm=none
        systemctl is-enabled podman-restart.service >/dev/null 2>&1 &&
            pm=" $(systemctl cat podman-restart.service 2>/dev/null | grep -o "restart-policy=[a-z-]*" | cut -d= -f2 | sort -u | tr "\n" " ")"
        [ "$pm" = " " ] && pm=" always "
    fi
    docker ps -q 2>/dev/null | while read -r c; do
        set -- $(docker inspect -f "{{.Name}} {{.HostConfig.RestartPolicy.Name}}" "$c" 2>/dev/null)
        case ${2:-no} in
            no|"") echo "container ${1#/} (no restart policy)" ;;
            *) case $pm in
                   "") ;;
                   none) echo "container ${1#/} (Podman without podman-restart.service enabled)" ;;
                   *" $2 "*) ;;
                   *) echo "container ${1#/} (restart: $2; podman-restart.service starts only: $(echo $pm))" ;;
               esac ;;
        esac
    done
fi
if [ -d /run/systemd/system ]; then
    systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | while read -r u _; do
        case $(systemctl is-enabled "$u" 2>/dev/null) in enabled|enabled-runtime|static|indirect|generated|alias|"") continue ;; esac
        # disabled, but started by an enabled socket/timer/path or pulled in by another unit: comes back too
        [ -n "$(systemctl show -p TriggeredBy,WantedBy,RequiredBy --value "$u" 2>/dev/null | tr -d " \n")" ] && continue
        echo "service $u (started by hand)"
    done
fi
exit 0'

# outdated_plan < OUTDATED_SH output -> "restart<TAB>unit<TAB>files" / "reboot<TAB>why" / "ignore<TAB>what"   (pure, unit-tested)
outdated_plan() {
    awk -F'\t' '
        $0 == "@@systemd" { sd = 1; next }
        NF < 4 { next }
        {   pid = $1; comm = $2; u = $3; files = $4; sub(/ +$/, "", files)
            if (pid == 1) { why = why (why ? ", " : "") "PID 1 (" comm ")"; next }
            if (u ~ /^(dbus|dbus-broker)\.service$/) { if (!(u in rb)) { rb[u] = 1; why = why (why ? ", " : "") u }; next }
            if (u == "-" || u ~ /\.scope$/ || u ~ /^(getty|serial-getty|container-getty|user|autovt)@/ || u == "console-getty.service") {
                ign[(u == "-" ? comm : u)] = 1; next }
            if (!(u in seen)) { seen[u] = 1; order[++n] = u; f[u] = files } }
        END {
            if (!sd && n) why = why (why ? ", " : "") "no systemd to restart services with"
            for (i = 1; i <= n; i++) print "restart\t" order[i] "\t" f[order[i]]
            if (why) print "reboot\t" why
            for (k in ign) print "ignore\t" k
        }'
}

# restart_outdated ID -- after the update of a running guest; sets RESTARTED (for the result line); may reboot the guest
restart_outdated() {
    local id=$1 mode=${RESTART_OUTDATED:-auto} plan units why u ok="" bad="" left
    plan=$(GUEST_CMD_TIMEOUT=120 gsh "$id" "$OUTDATED_SH" 2>/dev/null | outdated_plan)
    units=$(awk -F'\t' '$1=="restart"{printf "%s%s", (n++ ? " " : ""), $2}' <<<"$plan")
    why=$(awk -F'\t' '$1=="reboot"{print $2}' <<<"$plan")
    [ -n "$units$why" ] || return 0
    if [ "$mode" = off ]; then
        log "  old code still running (RESTART_OUTDATED=off): ${units:-}${why:+${units:+; }needs a reboot: $why}"
        RESTARTED="not restarted (RESTART_OUTDATED=off): ${units}${why:+${units:+; }$why}"; return 0
    fi
    local loses=""
    if [ -n "$why" ] && [ "$mode" = auto ]; then
        loses=$(gsh "$id" "$REBOOT_LOSES_SH" 2>/dev/null | head -n 5 | paste -sd',' | sed 's/,/, /g')
        if [ -z "$loses" ]; then
            log "  old code still running in $why${units:+ (and $units)}: rebooting $GL$id to load the updated code"
            RESTARTED="rebooted: $why still ran old code"
            g_reboot "$id"; wait_booted "$id" || log "  boot did not settle within ${BOOT_TIMEOUT}s"; return 0
        fi
        log "  $why still runs old code, but a reboot would not bring back: $loses; restarting services only"
    fi
    for u in $units; do
        if gsh "$id" 'systemctl restart "$1"' "$u" >/dev/null 2>&1; then ok+="${ok:+ }$u"; else bad+="${bad:+ }$u"; fi
    done
    log "  restarted to load the updated code: ${ok:-none}${bad:+; restart FAILED: $bad}"
    RESTARTED="${ok}${bad:+${ok:+; }restart failed: $bad}"
    # a unit whose processes still map old files (a helper it doesn't restart, KillMode=process): reboot instead
    left=$(GUEST_CMD_TIMEOUT=120 gsh "$id" "$OUTDATED_SH" 2>/dev/null | outdated_plan |
           awk -F'\t' -v r=" $ok " '$1=="restart" && index(r, " " $2 " ") {printf "%s%s", (n++ ? " " : ""), $2}')
    if [ -n "$left" ] && [ "$mode" = auto ] && [ -z "$loses" ] && [ -z "$(gsh "$id" "$REBOOT_LOSES_SH" 2>/dev/null)" ]; then
        log "  still old code after the restart ($left): rebooting $GL$id"
        RESTARTED+="; rebooted: $left kept old code"
        g_reboot "$id"; wait_booted "$id" || log "  boot did not settle within ${BOOT_TIMEOUT}s"; return 0
    fi
    [ -n "$left" ] && RESTARTED+="; still old code: $left"
    [ -n "$why" ] && { log "  needs a reboot to load the updated code: $why${loses:+ (not rebooted: $loses would not come back)}"
                       RESTARTED+="; needs a reboot: $why${loses:+ (not done: $loses would not come back)}"; }
    return 0
}

# outdated_report ID -> one line ("" when nothing): what still runs old code, for dry runs and doctor
outdated_report() {
    local plan units why
    plan=$(GUEST_CMD_TIMEOUT=120 gsh "$1" "$OUTDATED_SH" 2>/dev/null | outdated_plan)
    units=$(awk -F'\t' '$1=="restart"{printf "%s%s", (n++ ? " " : ""), $2}' <<<"$plan")
    why=$(awk -F'\t' '$1=="reboot"{print $2}' <<<"$plan")
    [ -n "$units$why" ] || return 0
    printf '%s%s' "${units:+services $units}" "${why:+${units:+; }needs a reboot: $why}"
}
