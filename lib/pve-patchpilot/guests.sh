#!/bin/bash
# pve-patchpilot guests -- snapshot, update, health-check and (on failure) roll back guests: LXC containers and
# QEMU VMs. VMs are included when their config has the guest agent enabled (agent: 1); commands run through it.
#
#   pve-patchpilot guests [--dry-run] [--guest ID]... [--stopped] [--simulate-health-failure] [--allow-cluster]
#   pve-patchpilot status                     : last runs, per-guest result and newest restore point
#   pve-patchpilot rollback ID [SNAP|VOLID] [--yes] [--dry-run] : back to the newest (or given) restore point
#   pve-patchpilot inspect ID [SNAP] [--yes] [--dry-run]  : copy a kept failed state into a new guest without network
#   pve-patchpilot quarantine [list | release NAME[=VER]] : package versions held back on all guests after breaking one
#
#   default    : all *running* guests (nightly timer)
#   --stopped  : all *stopped* guests: snapshot, start, update, check, stop (monthly timer)
#   --guest ID : just this guest, whatever its state (repeatable: these guests, in the usual order)
#   --simulate-health-failure : real run, but force the health check to fail (rollback test)
#
# PVE tags (GUI-editable, override guests.d MODE): patchpilot-exclude, patchpilot-notify,
# patchpilot-security (security updates only), patchpilot-last (process at the end).
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
GL=CT; RK=ct   # display label / result key of the guest being processed (VM / vm for QEMU guests)
PP_TAG=pve-patchpilot-guests
PP_LIB_DIR=${PP_LIB_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}
. "$PP_LIB_DIR/common.sh"
. "$PP_LIB_DIR/space.sh"
. "$PP_LIB_DIR/away.sh"
. "$PP_LIB_DIR/links.sh"
. "$PP_LIB_DIR/history.sh"
. "$PP_LIB_DIR/drill.sh"
. "$PP_LIB_DIR/majors.sh"
. "$PP_LIB_DIR/outdated.sh"
. "$PP_LIB_DIR/radar.sh"
. "$PP_LIB_DIR/digest.sh"
. "$PP_LIB_DIR/held.sh"
CANARIES=()   # per guest (guests.d); reset for each guest in process_guest

SEL_GUEST="" ; STOPPED_RUN=0 ; SIM_FAIL=0
RUN_DIR=${RUN_DIR:-}

result() {
    local line="$*"
    # vendor majors held this run (majors.sh) ride along on the guest's result line
    # per-guest findings of this run (majors.sh, outdated.sh, radar.sh) ride along on the guest's result line
    local kv f n v
    if [[ $line =~ ^(ct|vm)= ]]; then
        for kv in majors:MAJORS restarted:RESTARTED fixes:FIXES advisories:ADVISORIES eol:EOL sec_held:SEC_HELD os:OS_NOTE; do
            f=${kv%%:*}; n=${kv#*:}; v=${!n:-}
            [ -n "$v" ] && [[ $line != *" $f="* ]] && line+=" $f=\"${v//\"/}\""
        done
    fi
    printf '%s\n' "$line" >>"$RUN_DIR/results"; log "RESULT $line"
    if [ "$DRY_RUN" != 1 ] && [[ $line =~ ^(ct|vm)=([0-9]+) ]]; then
        mkdir -p "$PP_STATE_DIR/guests"
        printf '%s\n' "$line" >"$RUN_DIR/one.${BASH_REMATCH[2]}"; : >"$RUN_DIR/none"
        status_json "$PP_STATE_DIR/guests/${BASH_REMATCH[2]}.json" "guest" "$(date +%FT%T%z)" \
            "$RUN_DIR/one.${BASH_REMATCH[2]}" "$RUN_DIR/none" 2>/dev/null
        gui_update "${BASH_REMATCH[2]}" "$line"
    fi
}
notice() { # key text [urgent] -> deduplicated notify-only item; "urgent" ones are sent at once in digest mode
    NOTICE_SENT=0   # 1 when this one goes out (hold: an approval request too)
    if notify_due "$1"; then
        NOTICE_SENT=1
        printf -- '- %s\n' "$2" >>"$RUN_DIR/notices"
        printf '%s\t%s\n' "$1" "$2" >>"$RUN_DIR/notices.kv"
        [ "${3:-}" = urgent ] && printf -- '- %s\n' "$2" >>"$RUN_DIR/urgent"
    fi
    log "NOTICE $2"
}

# ---------- guest helpers ----------
GSH_ENV=(PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
         LANG=C.UTF-8 LC_ALL=C.UTF-8 DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a APT_LISTCHANGES_FRONTEND=none TERM=dumb)
# ---- Podman: guest scripts are written for the docker CLI. In a guest with Podman and no usable Docker, a `docker`
# that runs podman is put first on PATH (in /run: a tmpfs, never part of a snapshot) and DOCKER_HOST points at
# podman.socket, so `docker compose` reaches Podman's compose provider. Only docker-compose as that provider is
# compatible (podman-compose lacks `ls`, `ps -a`, `pull -q`, `config --images/--format json`): compose_check says so.
# "usable Docker" = a docker CLI that is not Podman's wrapper, with a daemon to talk to (which may be Podman's API).
DOCKER_REAL_SH='command -v docker >/dev/null 2>&1 && ! docker --version 2>/dev/null | grep -qi podman && { [ -n "${DOCKER_HOST:-}" ] || [ -S /var/run/docker.sock ]; }'
PODMAN_SHIM_SH="if command -v podman >/dev/null 2>&1 && ! { $DOCKER_REAL_SH; }; then
    ppd=\${PP_SHIM_DIR:-/run/pve-patchpilot/podman-shim}
    [ -x \"\$ppd/docker\" ] || { mkdir -p \"\$ppd\" && printf '#!/bin/sh\\nexec podman \"\$@\"\\n' >\"\$ppd/docker\" && chmod 755 \"\$ppd/docker\"; } 2>/dev/null
    PATH=\$ppd:\$PATH; export PATH PODMAN_COMPOSE_WARNING_LOGS=false
    [ -n \"\${DOCKER_HOST:-}\" ] || { [ -S /run/podman/podman.sock ] && export DOCKER_HOST=unix:///run/podman/podman.sock; }
fi
"
# compose_engine_sh -> guest script printing: docker | podman <docker-compose|podman-compose|none|other> <socket|no-socket> | none
COMPOSE_ENGINE_SH="if $DOCKER_REAL_SH; then echo docker; exit 0; fi
command -v podman >/dev/null 2>&1 || { echo none; exit 0; }
p=\$(PODMAN_COMPOSE_WARNING_LOGS=true podman compose version 2>&1 | sed -n 's/.*external compose provider \"\\([^\"]*\\)\".*/\\1/p' | head -n 1)
s=no-socket; { [ -n \"\${DOCKER_HOST:-}\" ] || [ -S /run/podman/podman.sock ]; } && s=socket
case \$p in *podman-compose*) p=podman-compose ;; *docker-compose*) p=docker-compose ;; '') p=none ;; *) p=other ;; esac
echo \"podman \$p \$s\""
# compose_verdict ENGINE-LINE -> rc 0 if compose apps can be updated; otherwise rc 1 and COMPOSE_WHY   (pure, unit-tested)
compose_verdict() {
    COMPOSE_WHY=""
    case $1 in
        docker|"podman docker-compose socket") return 0 ;;
        "podman docker-compose no-socket") COMPOSE_WHY="Podman's API socket is off, which its compose provider (docker-compose) needs: systemctl enable --now podman.socket" ;;
        "podman podman-compose "*) COMPOSE_WHY="Podman uses podman-compose, which lacks options pve-patchpilot relies on (compose ls, ps -a, pull -q, config --format json): install docker-compose (Podman then uses it as its compose provider) and systemctl enable --now podman.socket" ;;
        "podman none "*|"podman other "*) COMPOSE_WHY="Podman has no supported compose provider: install docker-compose and systemctl enable --now podman.socket" ;;
        *) COMPOSE_WHY="no container engine found (docker or podman)" ;;
    esac
    return 1
}
# compose_check ID -> compose_verdict for the guest (detected once per guest and run)
compose_check() {
    if [ "${COMPOSE_ENGINE_ID:-}" != "$1" ]; then COMPOSE_ENGINE=$(gsh "$1" "$COMPOSE_ENGINE_SH" 2>/dev/null | tail -n 1); COMPOSE_ENGINE_ID=$1; fi
    compose_verdict "$COMPOSE_ENGINE"
}
gsh() { # id script [args...] -- run a sh script inside the guest, stdin closed
    local id=$1 script=$2; shift 2
    [[ $script == *docker* ]] && script=$PODMAN_SHIM_SH$script
    if [ "$(g_kind "$id")" = qemu ]; then gsh_qm "$id" "$script" "$@"; return; fi
    timeout --kill-after=30 "$GUEST_CMD_TIMEOUT" pct exec "$id" -- env "${GSH_ENV[@]}" \
        "${GSH_SHELL:-sh}" -c "$script" sh "$@" </dev/null
}
# gsh_qm -- VM variant via the QEMU guest agent. `qm guest exec` exits 0 even when the command fails and, with its
# default --timeout 30, returns early while the command keeps running. So: --timeout 0, the time limit enforced by
# coreutils timeout *inside* the guest, and stdout/stderr/exit code taken from the JSON (qm_exec_unwrap).
gsh_qm() {
    local id=$1 script=$2 out; shift 2   # (gsh already added the Podman shim)
    out=$(timeout --kill-after=30 "$((GUEST_CMD_TIMEOUT + 60))" qm guest exec "$id" --timeout 0 -- \
        timeout --kill-after=30 "$GUEST_CMD_TIMEOUT" env "${GSH_ENV[@]}" "${GSH_SHELL:-sh}" -c "$script" sh "$@" </dev/null 2>&1) ||
        { printf 'qm guest exec failed: %s\n' "$out" >&2; return 125; }
    qm_exec_unwrap <<<"$out"
}
# qm_exec_unwrap < qm guest exec JSON -> out-data on stdout, err-data on stderr, rc = exitcode (124: not finished,
# 125: unparsable). Truncated output is flagged on stderr. (pure, unit-tested)
qm_exec_unwrap() {
    python3 -I -c 'import json,sys
raw=sys.stdin.read(); i=raw.find("{")
try: d=json.loads(raw[i:]) if i>=0 else None
except ValueError: d=None
if not isinstance(d,dict): sys.stderr.write("qm guest exec: unparsable output: "+raw[:300]+"\n"); sys.exit(125)
sys.stdout.write(d.get("out-data","")); sys.stderr.write(d.get("err-data",""))
if d.get("out-truncated") or d.get("err-truncated"): sys.stderr.write("[qm guest exec: output truncated by the agent]\n")
sys.exit(d.get("exitcode",1) if d.get("exited") else 124)'
}
g_agent_enabled() { [ "$(g_kind "$1")" != qemu ] && return 0; g_cfg "$1" | awk -F'[ ,]' '/^agent:/{for(i=2;i<=NF;i++) if($i=="1"||$i=="enabled=1") f=1} END{exit !f}'; }
g_agent_up()      { timeout 15 qm agent "$1" ping >/dev/null 2>&1; }
# Lifecycle commands run with the lock fd (9) closed: `qm start/reboot/rollback --start` fork the long-lived kvm
# process, which would otherwise inherit fd 9 and hold /run/pve-patchpilot.lock for as long as the VM runs
# (found in VM test V2: the next run waited LOCK_WAIT_GUESTS). lxc-start closes inherited fds itself.
g_start()    { "$(g_cli "$1")" start "$1" 9>&-; }
g_shutdown() { # (a guest started for its update: the major-version pin is removed and the config history "after" copy taken first)
    major_pin_remove "$1"
    [ -n "${RUN_DIR:-}" ] && [ -e "$RUN_DIR/histpending.$1" ] && history_after "$1"
    "$(g_cli "$1")" shutdown "$1" --timeout 120 9>&- || "$(g_cli "$1")" stop "$1" 9>&-; }
g_reboot()   { "$(g_cli "$1")" reboot "$1" 9>&-; }
# g_reboot_needed ID -> rc 0 if the guest wants a reboot. Containers: /var/run/reboot-required (they share the
# host kernel). VMs also: dnf/yum needs-restarting -r, or a kernel newer than the running one (kernel_reboot_needed).
GUEST_KERNEL_SH='[ -f /var/run/reboot-required ] && { echo reboot; exit 0; }
command -v needs-restarting >/dev/null 2>&1 && ! needs-restarting -r >/dev/null 2>&1 && { echo reboot; exit 0; }
echo "@@uname $(uname -r)"; ls -1 /boot/ 2>/dev/null | sed -n "s/^vmlinuz-/@@boot /p"
ls -1 /lib/modules/ 2>/dev/null | sed "s/^/@@mod /"; exit 0'
g_reboot_needed() {
    if [ "$(g_kind "$1")" != qemu ]; then gsh "$1" '[ -f /var/run/reboot-required ]'; return; fi
    gsh "$1" "$GUEST_KERNEL_SH" 2>/dev/null | kernel_reboot_needed
}
# kernel_reboot_needed < GUEST_KERNEL_SH output -> rc 0 if the VM runs an older kernel than it has installed.
# Only versioned kernel files count (vmlinuz-6.1.0-28-amd64); flavor-named ones (Alpine vmlinuz-lts/-virt, Arch
# vmlinuz-linux) are replaced in place and never match `uname -r`. Those are caught by their upgrade removing the
# running kernel's /lib/modules directory.   (pure, unit-tested)
kernel_reboot_needed() {
    local l r="" newest boot="" mods=""
    while IFS= read -r l; do
        case $l in
            reboot) return 0 ;;
            "@@uname "*) r=${l#@@uname } ;;
            "@@boot "[0-9]*) boot+="${l#@@boot }"$'\n' ;;
            "@@mod "*) mods+=" ${l#@@mod } " ;;
        esac
    done
    [ -n "$r" ] || return 1
    newest=$(printf '%s' "$boot" | sed '/^$/d' | sort -V | tail -n 1)
    [ -n "$newest" ] && [ "$newest" != "$r" ] && [ "$(printf '%s\n%s\n' "$r" "$newest" | sort -V | tail -n 1)" = "$newest" ] && return 0
    [ -n "$mods" ] && [[ $mods != *" $r "* ]] && return 0
    return 1
}
g_status() { "$(g_cli "$1")" status "$1" 2>/dev/null | awk '{print $2}'; }
g_name()   { g_cfg "$1" | awk '/^(hostname|name):/{print $2; exit}'; }
g_tags()   { g_cfg "$1" | sed -n 's/^tags: //p' | tr ';, ' '\n\n\n' | sed '/^$/d'; }
g_ip()     { gsh "$1" 'ip -4 -o route get 1.1.1.1 2>/dev/null' | sed -n 's/.* src \([0-9.]*\).*/\1/p'; }
# failed_units_filter < "systemctl --failed --plain --no-legend" -> real failed units (pure, unit-tested).
# Units with LOAD=not-found were removed by a package upgrade while still loaded ("Unit to trigger vanished");
# they are stale, not a regression (seen with wtmpdb-rotate.timer on Debian 13).
failed_units_filter() { awk '$2!="not-found"{print $1}' | sort; }
stale_units_filter()  { awk '$2=="not-found"{print $1}' | sort; }
# Non-systemd guests with OpenRC (Alpine): crashed services take the place of failed units ("<svc> openrc crashed").
GUEST_FAILED_SH='if command -v systemctl >/dev/null 2>&1; then systemctl --failed --plain --no-legend --no-pager 2>/dev/null
elif command -v rc-status >/dev/null 2>&1; then rc-status --crashed 2>/dev/null | sed "/^\$/d; s/\$/ openrc crashed/"; fi; exit 0'
g_failed_raw()   { gsh "$1" "$GUEST_FAILED_SH"; }
g_failed_units() { g_failed_raw "$1" | failed_units_filter; }
# units_ignore_filter "GLOBS" < unit names -> the names no glob matches   (pure, unit-tested)
units_ignore_filter() {
    local u g skip
    while IFS= read -r u; do
        [ -z "$u" ] && continue
        skip=0; for g in $1; do # shellcheck disable=SC2053
            [[ $u == $g ]] && { skip=1; break; }; done
        [ "$skip" = 0 ] && printf '%s\n' "$u"
    done
}
# guest_disks < "df -Pk" (inside the guest) -> "mount<TAB>use%<TAB>free-MiB" for the guest's own filesystems, one line
# per filesystem (bind mounts of the same source once). Left out: pseudo/memory filesystems, Docker/snap layers, network
# shares (not this guest's disk), /dev /proc /sys /run.   (pure, unit-tested)
guest_disks() {
    awk 'NR==1{next}
         NF>=6 {src=$1; mp=$6; for (i=7; i<=NF; i++) mp=mp " " $i
                if (src ~ /^(none|tmpfs|devtmpfs|overlay|shm|udev|efivarfs|proc|sysfs|cgroup.*|devpts|mqueue|squashfs|lxcfs|fuse.*)$/) next
                if (src ~ /^[^\/]+:/ || src ~ /^\/\//) next
                if (mp ~ /^\/(dev|proc|sys|run|snap)(\/|$)/ || mp ~ /^\/var\/lib\/(docker|containers)\//) next
                if (seen[src]++) next
                p=$5; sub(/%$/, "", p); if (p !~ /^[0-9]+$/) next
                printf "%s\t%s\t%d\n", mp, p, int($4/1024)}'
}
# disk_check ID NAME -- notice per filesystem at/over GUEST_DISK_WARN_PCT (urgent from 98%); the last result goes to
# $PP_STATE_DIR/disk-<label>.tsv for doctor. A full guest disk is not caused by an update, so it never fails one.
disk_check() {
    local id=$1 name=$2 f t mp p free fix lab
    [ "${GUEST_DISK_WARN_PCT:-90}" -gt 0 ] 2>/dev/null || return 0
    t=$(gsh "$id" 'df -Pk 2>/dev/null; exit 0' | guest_disks) || return 0
    [ -z "$t" ] && return 0
    lab=$GL$id
    if [ "$DRY_RUN" != 1 ]; then
        f=$PP_STATE_DIR/disk-$lab.tsv
        printf '%s\n' "$t" >"$f.tmp" && mv "$f.tmp" "$f"
    fi
    while IFS=$'\t' read -r mp p free; do
        [ "$p" -ge "$GUEST_DISK_WARN_PCT" ] || continue
        if [ "$GL" = VM ]; then fix="grow the disk: qm resize $id <disk> +8G, then the partition and filesystem inside the VM"
        else fix="grow it: pct resize $id $([ "$mp" = / ] && echo rootfs || echo '<mpN>') +8G (online, no restart; pct config $id shows the disks)"; fi
        log "  disk $mp: ${p}% used, ${free} MiB free"
        if [ "$p" -ge 98 ]; then
            notice "disk-full:$lab:$mp" "$lab $name: disk $mp is FULL (${p}% used, ${free} MiB free). Services and updates in it fail. See what grew: $(g_run_hint "$id" "du -xh -d2 $mp | sort -h | tail -n 15"); $fix" urgent
        else
            notice "disk:$lab:$mp" "$lab $name: disk $mp is ${p}% full (${free} MiB free; notice from GUEST_DISK_WARN_PCT=$GUEST_DISK_WARN_PCT). See what grows: $(g_run_hint "$id" "du -xh -d2 $mp | sort -h | tail -n 15"); $fix"
        fi
    done <<<"$t"
}
g_run_hint() { # id command -> how to run it in the guest, for notice texts
    if [ "$(g_kind "$1")" = qemu ]; then printf 'in VM%s: %s' "$1" "$2"; else printf 'pct exec %s -- sh -c "%s"' "$1" "$2"; fi
}
# failed_before_notice ID NAME BASELINE-FILE -- a unit that had failed before the update is not checked (the update
# didn't break it), but it is down: one notice per unit (FAILED_UNITS_IGNORE: globs to leave out)
failed_before_notice() {
    local id=$1 name=$2 u look
    [ -s "$3" ] || return 0
    while IFS= read -r u; do
        if [[ $u == *.* ]]; then look="systemctl status $u; journalctl -u $u -n 50"; else look="rc-service $u status"; fi
        notice "failed-before:$GL$id:$u" "$GL$id $name: $u has failed and is not running (already before the update, so the update didn't cause it). Look: $(g_run_hint "$id" "$look"). Not needed: disable it in the guest, or FAILED_UNITS_IGNORE=\"$u\" in guests.d/$id.conf"
    done < <(units_ignore_filter "${FAILED_UNITS_IGNORE:-}" <"$3")
}
g_reset_stale()  { # id -> reset-failed units whose unit file vanished (after package upgrades); logs them
    local s; s=$(g_failed_raw "$1" | stale_units_filter | paste -sd' ')
    [ -z "$s" ] && return 0
    log "  reset-failed stale units (unit file removed by upgrade): $s"
    # shellcheck disable=SC2086
    gsh "$1" "systemctl reset-failed $s" >/dev/null 2>&1 || true
}

# apply_tags ID -- PVE tags override MODE / OS_UPDATE from guests.d (exclude > notify > auto)
apply_tags() {
    local t
    for t in $(g_tags "$1"); do
        case $t in
            "$TAG_PREFIX-exclude")  MODE=exclude ;;
            "$TAG_PREFIX-notify")   [ "$MODE" != exclude ] && MODE=notify ;;
            "$TAG_PREFIX-security") OS_UPDATE=security ;;
        esac
    done
    return 0
}

# expand_order_last -> ORDER_LAST with the "dns" token replaced by dns_guests, de-duplicated, order kept
expand_order_last() {
    local l d out=" "
    for l in $ORDER_LAST; do
        if [ "$l" = dns ]; then for d in $(dns_guests); do [[ $out == *" $d "* ]] || out+="$d "; done
        else [[ $out == *" $l "* ]] || out+="$l "; fi
    done
    printf '%s' "${out# }"
}
# order_guests ID... -> ascending, then tagged <prefix>-last, then ORDER_LAST (in that order)
sel_guests() { # IDS... (from --guest) -> sets the caller's sel: each once, checked, in the run order; dies on an unknown one
    local id seen=" "; sel=()
    for id in "$@"; do
        [[ $seen == *" $id "* ]] && continue; seen+="$id "
        g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist"
        sel+=("$id")
    done
    [ ${#sel[@]} -gt 1 ] && mapfile -t sel < <(order_guests "${sel[@]}")
    return 0
}

order_guests() {
    local id l normal=() tagged=() last=() ol
    ol=" $(expand_order_last) "
    for id in "$@"; do
        if [[ $ol == *" $id "* ]]; then continue
        elif g_tags "$id" | grep -qx "$TAG_PREFIX-last"; then tagged+=("$id")
        else normal+=("$id"); fi
    done
    for l in $ol; do [[ " $* " == *" $l "* ]] && last+=("$l"); done
    printf '%s\n' "${normal[@]}" "${tagged[@]}" "${last[@]}" | sed '/^$/d'
}

# GUEST_BOOTSTATE_SH -> systemd: is-system-running; OpenRC: "running" once in the default runlevel with nothing
# starting, else "starting"; neither: "running"
GUEST_BOOTSTATE_SH='if command -v systemctl >/dev/null 2>&1; then systemctl is-system-running 2>/dev/null
elif command -v rc-status >/dev/null 2>&1; then
    if [ "$(rc-status --runlevel 2>/dev/null)" = default ] && ! rc-status 2>/dev/null | grep -q "\[ *starting *\]"; then echo running; else echo starting; fi
else echo running; fi'
wait_booted() { # id -- wait until the guest's init (systemd or OpenRC) finished starting
    local id=$1 t=0 st
    if [ "$(g_kind "$id")" = qemu ]; then
        until g_agent_up "$id"; do [ $t -ge "$BOOT_TIMEOUT" ] && return 1; sleep 5; t=$((t + 5)); done
    fi
    while [ $t -lt "$BOOT_TIMEOUT" ]; do
        st=$(gsh "$id" "$GUEST_BOOTSTATE_SH")
        case $st in running|degraded) return 0 ;; esac
        sleep 5; t=$((t + 5))
    done
    return 1
}

snap_list() { # id -> pve-patchpilot snapshots, oldest first
    pvesh get "/nodes/$NODE/$(g_kind "$1")/$1/snapshot" --output-format json 2>/dev/null |
        python3 -I -c 'import json,re,sys
p=re.escape(sys.argv[1])
for s in json.load(sys.stdin):
    if re.fullmatch(p+r"-\d{8}-\d{4}(-\d+)?", s["name"]): print(s["name"])' "$SNAP_PREFIX" | sort
}
snap_create() { # id -> prints snapshot name
    local id=$1 base name n=2
    base="$SNAP_PREFIX-$(date +%Y%m%d-%H%M)"; name=$base
    while snap_list "$id" | grep -qx "$name"; do name="$base-$n"; n=$((n + 1)); done
    local vm=(); [ "$(g_kind "$id")" = qemu ] && vm=(--vmstate 0)   # disk-only: the agent freezes/thaws the FS
    lvm_quiet "$(g_cli "$id")" snapshot "$id" "$name" --description "pve-patchpilot pre-update snapshot $(date -Is)" "${vm[@]}" 9>&- || return 1
    printf '%s' "$name"
}
snap_prune() { # id keep
    local id=$1 keep=$2 s i
    mapfile -t s < <(snap_list "$id")
    for ((i = 0; i < ${#s[@]} - keep; i++)); do
        if [ "$DRY_RUN" = 1 ]; then log "  would delete snapshot ${s[i]}"
        else lvm_quiet "$(g_cli "$id")" delsnapshot "$id" "${s[i]}" && log "  pruned snapshot ${s[i]}"; fi
    done
}
# trim_guest id -- LXC on a thin pool: hand blocks the guest freed back to the pool *before* the snapshot, so the
# snapshot does not pin them (the host's fstrim.timer never reaches container volumes). Works on stopped CTs too.
# Never fails the guest. VMs are left to their own fstrim.timer (needs discard=on on the disk).
trim_guest() {
    local id=$1 out
    [ "$FSTRIM" = 1 ] && [ "$(g_kind "$id")" = lxc ] || return 0
    if [ "$DRY_RUN" = 1 ]; then log "  would fstrim"; return 0; fi
    if out=$(timeout --kill-after=30 1800 pct fstrim "$id" 9>&- 2>&1); then
        log "  fstrim: $(fstrim_summary <<<"$out")"
    else
        log "  WARN: fstrim failed (continuing): $(tail -n 1 <<<"$out")"
    fi
}
# fstrim_summary < "pct fstrim" output -> "6.8 GiB trimmed (2 volumes)"   (pure, unit-tested)
fstrim_summary() {
    awk '/trimmed/{n++; if (match($0, /\(([0-9]+) bytes\)/)) b+=substr($0, RSTART+1, RLENGTH-8)}
         END{u="B"; split("KiB MiB GiB TiB", U, " "); for (i=1; b>=1024 && i<=4; i++) {b/=1024; u=U[i]}
             printf (u=="B" ? "%d %s" : "%.1f %s"), b, u; printf " trimmed (%d volume%s)\n", n, n==1?"":"s"}'
}
# pools_guard id -- guest_pools_ok + a deduplicated notice per pool that is at a warning level (rc as guest_pools_ok)
pools_guard() {
    local rc key text
    guest_pools_ok "$1"; rc=$?
    while IFS=$'\t' read -r key text; do
        [ -n "$key" ] && notice "pool-warn:$key" "$text. Free space: prune old snapshots, delete unused guests/images; containers are trimmed before each snapshot"
    done <<<"$POOL_WARNS"
    return $rc
}

# ---------- health ----------
check_spec() { # id ip spec
    local id=$1 ip=$2 spec=${3//\{ip\}/$2} url want out code hp srv name
    case $spec in
        http://*|https://*)
            url=${spec%%|*}; want=""; [[ $spec == *"|"* ]] && want=${spec#*|}
            out=$(curl -ks -m 10 -w '\n%{http_code}' "$url") || return 1
            code=${out##*$'\n'}; out=${out%$'\n'*}
            [[ $code =~ ^[23] ]] || return 1
            [ -z "$want" ] || grep -qF -- "$want" <<<"$out" ;;
        tcp:*) hp=${spec#tcp:}; nc -z -w 5 "${hp%:*}" "${hp##*:}" ;;
        dns:*) srv=${spec#dns:}; name=${srv#*:}; srv=${srv%%:*}
               [ -n "$(dig +short +time=3 +tries=1 @"$srv" "$name" A 2>/dev/null)" ] ;;
        guest:*) gsh "$id" "${spec#guest:}" >/dev/null 2>&1 ;;
        *) log "  unknown check spec: $spec"; return 1 ;;
    esac
}
compose_health() { # id dir -> prints bad containers, rc 1 if any
    gsh "$1" 'cd "$1" || exit 1; ids=$(docker compose ps -aq) && [ -n "$ids" ] || exit 1
              docker inspect -f "{{.Name}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}}" $ids' "$2" |
        compose_health_filter
}
# compose_health_filter < "/name status health exitcode" lines -> "name=status/health " for bad containers, rc 1 if any.
# Bad = not running, or running but not healthy. A container that exited with code 0 is a finished one-shot job
# (init/migration), not a failure. DOCKER_HEALTH_IGNORE names are skipped. Docker names start with "/", Podman's
# don't.   (pure, unit-tested)
compose_health_filter() {
    awk -v ign=" ${DOCKER_HEALTH_IGNORE:-} " '{n=$1; sub(/^\//, "", n); if (index(ign," " n " ")) next
         if ($2=="exited" && $4=="0") next
         if ($2!="running" || ($3!="healthy" && $3!="none")) {printf "%s=%s/%s ", n, $2, $3; bad=1}} END{exit bad}'
}
# app_dir SPEC -> compose dir for compose:/immich:/pin: specs (empty otherwise)
app_dir() {
    case $1 in
        compose:*|immich:*) printf '%s' "${1#*:}" ;;
        pin:*) local r=${1#pin:}; printf '%s' "${r%%:*}" ;;
    esac
}
# ---------- data canaries: counts that must not drop during an update ----------
# CANARIES=(...) entries: "SPEC" or "NAME|SPEC" or "NAME|SPEC|MAX-DROP-%" (default CANARY_MAX_DROP_PCT). SPEC:
#   immich:DIR      assets in Immich's database (compose project DIR, credentials from its .env)
#   files:PATH      regular files below PATH (one filesystem)
#   cmd:COMMAND     a shell command in the guest printing a number (its last number counts)
#   preset:pihole   enabled blocklists (no drop allowed) + blocklist domains (50%: lists change legitimately)
#   preset:jellyfin library items in Jellyfin's database (needs sqlite3 in the guest)
# canary_list -> "name<TAB>spec<TAB>max-drop" per canary   (pure apart from CANARIES, unit-tested)
canary_list() {
    local c n s t
    for c in "${CANARIES[@]}"; do
        case $c in
            preset:pihole)
                printf '%s\t%s\t%s\n' pihole-lists 'cmd:pihole-FTL sqlite3 /etc/pihole/gravity.db "select count(*) from adlist where enabled=1"' 0 \
                    pihole-domains 'cmd:pihole-FTL sqlite3 /etc/pihole/gravity.db "select count(*) from gravity"' 50; continue ;;
            preset:jellyfin)
                printf '%s\t%s\t%s\n' jellyfin-items 'cmd:for f in /var/lib/jellyfin/data/jellyfin.db:BaseItems /var/lib/jellyfin/data/library.db:TypedBaseItems; do d=${f%%:*}; t=${f#*:}; [ -f "$d" ] && [ -n "$(sqlite3 "$d" "pragma table_info($t)" 2>/dev/null)" ] && exec sqlite3 "$d" "select count(*) from $t"; done; echo "no Jellyfin library table found"; exit 1' "$CANARY_MAX_DROP_PCT"; continue ;;
        esac
        # "|" splits only around the spec: a cmd: spec may contain shell pipes. NAME has no ":", MAX is digits.
        n=""; t=""; s=$c
        if [[ $s =~ ^([^:|]+)\|(.*)$ ]]; then n=${BASH_REMATCH[1]}; s=${BASH_REMATCH[2]}; fi
        if [[ $s =~ ^(.*[^|])\|\ *([0-9]+)\ *$ ]]; then s=${BASH_REMATCH[1]}; t=${BASH_REMATCH[2]}; fi
        [ -n "$n" ] || n=${s%%:*}-$(tr -c 'A-Za-z0-9\n' '-' <<<"${s#*:}" | sed 's/^-*//; s/-*$//' | cut -c1-30)
        printf '%s\t%s\t%s\n' "$n" "$s" "${t:-$CANARY_MAX_DROP_PCT}"
    done
}
canary_measure() { # id spec -> a number (rc 1 + message when it can't be measured)
    local out
    case $2 in
        immich:*) out=$(GSH_SHELL=bash gsh "$1" 'cd "$1" || exit 1; v() { sed -n "s/^$1=//p" .env 2>/dev/null | tr -d "\"'"'"'" | tail -n 1; }
                    u=$(v DB_USERNAME); d=$(v DB_DATABASE_NAME)
                    docker compose exec -T database psql -U "${u:-postgres}" -d "${d:-immich}" -tAc "select count(*) from asset"' "${2#immich:}" 2>&1) ;;
        files:*)  out=$(gsh "$1" 'find "$1" -xdev -type f 2>/dev/null | wc -l' "${2#files:}" 2>&1) ;;
        cmd:*)    out=$(gsh "$1" "${2#cmd:}" 2>&1) ;;
        *) echo "unknown kind"; return 1 ;;
    esac || { out=$(tail -n 1 <<<"$out" | cut -c1-120); echo "${out:-command failed}"; return 1; }
    out=$(grep -oE '[0-9]+' <<<"$out" | tail -n 1)
    [ -n "$out" ] || { echo "no number in the output"; return 1; }
    echo "$out"
}
canary_take() { # id -> "name<TAB>value" or "name<TAB>ERR reason" lines
    local n s t v
    while IFS=$'\t' read -r n s t; do
        if v=$(GUEST_CMD_TIMEOUT=300 canary_measure "$1" "$s"); then printf '%s\t%s\n' "$n" "$v"
        else printf '%s\tERR %s\n' "$n" "$v"; fi
    done < <(canary_list)
}
# canary_compare BEFORE AFTER < canary_list -> one line per canary that dropped too far or stopped answering
# (a canary that couldn't be measured before is ignored)   (pure, unit-tested)
canary_compare() {
    awk -F'\t' -v B="$1" -v A="$2" '
        BEGIN { while ((getline l < B) > 0) { split(l, f, "\t"); b[f[1]] = f[2] }
                while ((getline l < A) > 0) { split(l, f, "\t"); a[f[1]] = f[2] } }
        { n = $1; t = $3 + 0; if (!(n in b) || b[n] !~ /^[0-9]+$/) next
          if (!(n in a) || a[n] !~ /^[0-9]+$/) { printf "data check %s could not be measured (was %s): %s\n", n, b[n], substr(a[n], 5); next }
          if (b[n] > 0 && (a[n] == 0 || a[n] < b[n] * (1 - t / 100)))
              printf "data check %s dropped %s -> %s (-%.1f%%, at most %s%% allowed)\n", n, b[n], a[n], (b[n] - a[n]) * 100 / b[n], t }'
}

health_once() { # id baseline_file -> sets HEALTH_MSG
    local id=$1 base=$2 ip spec now new a d out bad=""
    [ "$SIM_FAIL" = 1 ] && { HEALTH_MSG="simulated failure (--simulate-health-failure)"; return 1; }
    [ "$(g_status "$id")" = running ] || { HEALTH_MSG="guest not running"; return 1; }
    now=$(g_failed_units "$id")
    new=$(comm -13 "$base" <(printf '%s\n' "$now" | sed '/^$/d'))
    [ -n "$new" ] && bad+="new failed units: $(paste -sd' ' <<<"$new"); "
    ip=$(g_ip "$id")
    for spec in "${CHECKS[@]}"; do
        check_spec "$id" "$ip" "$spec" || bad+="check failed: ${spec//\{ip\}/$ip}; "
    done
    for a in "${APPS[@]}"; do
        d=$(app_dir "$a"); [ -z "$d" ] && continue
        out=$(compose_health "$id" "$d") || bad+="compose $d: ${out:-no containers}; "
    done
    if [ "$FINGERPRINT" = 1 ] && [ -s "$RUN_DIR/fp.$id" ]; then
        fp_take "$id" "$ip" "$(fp_ok_web_ports "$RUN_DIR/fp.$id")" >"$RUN_DIR/fpafter.$id"
        if ! fp_diff "$RUN_DIR/fp.$id" "$RUN_DIR/fpafter.$id" >"$RUN_DIR/fpdiff.$id"; then
            bad+="lost: $(paste -sd',' "$RUN_DIR/fpdiff.$id" | sed 's/,/, /g'); "
            fp_new "$RUN_DIR/fp.$id" "$RUN_DIR/fpafter.$id" >"$RUN_DIR/fpnew.$id"
            [ -s "$RUN_DIR/fpnew.$id" ] && bad+="new: $(head -n 5 "$RUN_DIR/fpnew.$id" | paste -sd',' | sed 's/,/, /g'); "
        fi
    fi
    # data canaries last (they may be slow): only once everything else is fine
    if [ -z "$bad" ] && [ ${#CANARIES[@]} -gt 0 ] && [ -s "$RUN_DIR/canary.$id" ]; then
        canary_take "$id" >"$RUN_DIR/canaryafter.$id"
        out=$(canary_list | canary_compare "$RUN_DIR/canary.$id" "$RUN_DIR/canaryafter.$id")
        [ -n "$out" ] && bad+="$(paste -sd';' <<<"$out" | sed 's/;/; /g'); "
    fi
    bad=${bad%; }
    HEALTH_MSG=${bad:-ok}
    [ -z "$bad" ]
}
health_wait() { # id baseline -> poll until HEALTH_TIMEOUT, then one retry after RETRY_WAIT
    local id=$1 base=$2 t=0
    while :; do
        health_once "$id" "$base" && return 0
        [ "$SIM_FAIL" = 1 ] && break
        [ $t -ge "$HEALTH_TIMEOUT" ] && break
        sleep 10; t=$((t + 10))
    done
    log "  health not OK after ${t}s ($HEALTH_MSG); retrying in ${RETRY_WAIT}s"
    sleep "$RETRY_WAIT"
    health_once "$id" "$base"
}

# ---------- fingerprint: zero-config health ("nothing that worked before the update may stop working") ----------
# Runs inside the guest (POSIX sh). One line per item: "port PORT PROCESS any|lo", "svc NAME", "ctr NAME".
# Ports: TCP listeners below the ephemeral range. Services: running, enabled at boot, not started by a timer (so
# services that are started on demand -- by a timer, a socket or D-Bus (BusName=) -- don't count: they come and go,
# and if one of them breaks it shows up as a failed unit, which is checked anyway). Containers: running docker containers.
GUEST_FP_SH=$(cat <<'EOS'
lo=$(cut -f1 /proc/sys/net/ipv4/ip_local_port_range 2>/dev/null); [ -n "$lo" ] || lo=32768
fp_ports() {
    awk -v lo="$lo" -v mode="$1" '
        { if (mode == "ss") { a = $4; p = "-"; if (match($0, /users:\(\("[^"]+"/)) p = substr($0, RSTART + 9, RLENGTH - 10) }
          else { if ($6 != "LISTEN") next; a = $4; p = $7; sub(/^[0-9]+\//, "", p); if (p == "" || p == "-") p = "-" }
          port = a; sub(/.*:/, "", port); addr = a; sub(/:[^:]*$/, "", addr)
          if (port !~ /^[0-9]+$/ || port + 0 >= lo + 0) next
          sc = (addr ~ /^(127\.|\[::1\]|::1$)/ || addr ~ /%lo$/) ? "lo" : "any"
          if (!(port in P)) { P[port] = p; S[port] = sc } else if (sc == "any") S[port] = "any" }
        END { for (k in P) print "port " k " " P[k] " " S[k] }'
}
if command -v ss >/dev/null 2>&1; then ss -Htlnp 2>/dev/null | fp_ports ss
elif command -v netstat >/dev/null 2>&1; then netstat -tlnp 2>/dev/null | fp_ports netstat; fi
if command -v systemctl >/dev/null 2>&1 && [ -d "${FP_SYSTEMD_DIR:-/run/systemd/system}" ]; then
    u=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}')
    [ -n "$u" ] && systemctl show -p Id -p UnitFileState -p TriggeredBy -p BusName $u 2>/dev/null | awk 'BEGIN { RS = "" }
        { id = ""; st = ""; t = 0; n = split($0, L, "\n")
          for (i = 1; i <= n; i++) { if (L[i] ~ /^Id=/) id = substr(L[i], 4); else if (L[i] ~ /^UnitFileState=/) st = substr(L[i], 15)
                                     else if (L[i] ~ /^(TriggeredBy|BusName)=./) t = 1 }
          if (id != "" && (st == "enabled" || st == "enabled-runtime") && !t) print "svc " id }'
elif command -v rc-status >/dev/null 2>&1; then
    rc-status -C default 2>/dev/null | awk '$2 == "[" && $3 == "started" { print "svc " $1 }'
fi
command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | sed 's/^/ctr /'
exit 0
EOS
)
# fp_http_class IP PORT -> ok (answers < 500) | 5xx | none (no HTTP answer)
fp_http_class() {
    local c
    c=$(curl -s -o /dev/null -m 3 -w '%{http_code}' "http://$1:$2/" 2>/dev/null) || true
    [ "${c:-000}" = 000 ] && { c=$(curl -ks -o /dev/null -m 3 -w '%{http_code}' "https://$1:$2/" 2>/dev/null) || true; }
    case ${c:-000} in 000) echo none ;; 5??) echo 5xx ;; *) echo ok ;; esac
}
# fp_take ID IP [PORTS] -> fingerprint lines, sorted. Web probes (from the host) for reachable ports: all of them, or
# only PORTS (the ones that answered before, when re-checking).
fp_take() {
    local id=$1 ip=$2 only=${3-all} out port n=0 _p _proc scope
    out=$(gsh "$id" "$GUEST_FP_SH" 2>/dev/null)
    {
        printf '%s\n' "$out" | grep -E '^(port|svc|ctr) '
        if [ -n "$ip" ]; then
            while read -r _p port _proc scope; do
                [ "$scope" = any ] || continue
                if [ "$only" != all ]; then [[ " $only " == *" $port "* ]] || continue; fi
                n=$((n + 1)); [ "$n" -gt 10 ] && break
                printf 'http %s %s\n' "$port" "$(fp_http_class "$ip" "$port")"
            done < <(printf '%s\n' "$out" | grep '^port ' | sort -k2,2n)
        fi
    } | sort -u
}
fp_summary() { awk '{n[$1]++} END{printf "%d ports, %d services, %d containers, %d web", n["port"], n["svc"], n["ctr"], n["http"]}' "$1"; }
# fp_diff BEFORE AFTER -> one line per thing that worked before and doesn't now (FINGERPRINT_IGNORE: space-separated
# kind:name patterns, e.g. "port:8080 svc:foo* ctr:bar"); rc 1 if any. Never counted: Podman's network helpers, which
# come and go with the containers that use them (aardvark-dns's port, netavark-firewalld-reload.service): a container
# that stopped is reported as such.   (pure, unit-tested)
fp_diff() {
    python3 -I -c 'import fnmatch, sys
def load(p):
    d = {"port": {}, "svc": set(), "ctr": set(), "http": {}}
    for l in open(p):
        f = l.split()
        if len(f) < 2: continue
        if f[0] == "port": d["port"][f[1]] = f[2] if len(f) > 2 else "-"
        elif f[0] in ("svc", "ctr"): d[f[0]].add(f[1])
        elif f[0] == "http" and len(f) > 2: d["http"][f[1]] = f[2]
    return d
b, a = load(sys.argv[1]), load(sys.argv[2])
ign = sys.argv[3].split() + ["svc:netavark-firewalld-reload.service"]
b["port"] = {p: n for p, n in b["port"].items() if n != "aardvark-dns"}
skip = lambda k, n: any(fnmatch.fnmatchcase(k + ":" + n, g) for g in ign)
lost = []
for p in sorted(b["port"], key=int):
    if p not in a["port"] and not skip("port", p): lost.append("port %s (%s) no longer listening" % (p, b["port"][p]))
for s in sorted(b["svc"] - a["svc"]):
    if not skip("svc", s): lost.append("service %s no longer running" % s)
for c in sorted(b["ctr"] - a["ctr"]):
    if not skip("ctr", c): lost.append("container %s no longer running" % c)
for p in sorted(b["http"], key=int):
    if b["http"][p] == "ok" and p in a["port"] and a["http"].get(p, "ok") != "ok" and not skip("port", p):
        lost.append("web on port %s answered before, now %s" % (p, "no answer" if a["http"][p] == "none" else "HTTP 5xx"))
print("\n".join(lost))
sys.exit(1 if lost else 0)' "$1" "$2" "${FINGERPRINT_IGNORE:-}"
}
# fp_new BEFORE AFTER -> what listens/runs now that didn't before (context for a failure: a port that moved)   (pure, unit-tested)
fp_new() {
    awk 'NR==FNR { if ($1=="port"||$1=="svc"||$1=="ctr") b[$1 " " $2]=1; next }
         ($1=="port"||$1=="svc"||$1=="ctr") && !(($1 " " $2) in b) {
             if ($1=="port") printf "port %s (%s)\n", $2, ($3=="" ? "-" : $3)
             else printf "%s %s\n", ($1=="svc" ? "service" : "container"), $2 }' "$1" "$2"
}
fp_ok_web_ports() { awk '$1=="http" && $3=="ok"{print $2}' "$1" | paste -sd' '; }

# ---------- evidence: what a failed update looked like, kept before rolling back ----------
pkg_list() { # id pm -> "name version" lines, sorted
    case $2 in
        apt-get) gsh "$1" 'dpkg-query -W -f "\${Package} \${Version}\n"' ;;
        dnf|yum) gsh "$1" 'rpm -qa --qf "%{NAME} %{VERSION}-%{RELEASE}.%{ARCH}\n"' ;;
        apk)     gsh "$1" 'apk info -v 2>/dev/null' ;;
    esac 2>/dev/null | sort
}
# collect_evidence ID NAME REASON -> directory with the diagnostics (prints its path)
collect_evidence() {
    local id=$1 name=$2 reason=$3 d f
    d="$PP_STATE_DIR/evidence/$id-$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$d" || return 1
    {
        echo "$GL$id $name -- update failed at $(date -Is)"
        echo "reason: $reason"
        echo "pre-update restore point: ${snap:-none}"
        [ -s "$RUN_DIR/fpdiff.$id" ] && { echo; echo "lost since the update:"; sed 's/^/  - /' "$RUN_DIR/fpdiff.$id"; }
        [ -s "$RUN_DIR/fpnew.$id" ] && { echo; echo "new since the update (did something move?):"; sed 's/^/  - /' "$RUN_DIR/fpnew.$id"; }
        [ -s "$RUN_DIR/histbefore.$id" ] && { echo; echo "config changed since the last run, before this update (pve-patchpilot history $id --diff 2):"; sed 's/^/  - /' "$RUN_DIR/histbefore.$id" | head -n 30; }
    } >"$d/summary.txt"
    [ -s "$RUN_DIR/osupdate.$id" ] && tail -n 300 "$RUN_DIR/osupdate.$id" >"$d/update.log"
    [ -n "${APP_LOG:-}" ] && printf 'apps: %s\n' "$APP_LOG" >>"$d/update.log"
    if [ -s "$RUN_DIR/pkgs.$id" ]; then
        pkg_list "$id" "$pm" >"$RUN_DIR/pkgs-after.$id"
        diff -u "$RUN_DIR/pkgs.$id" "$RUN_DIR/pkgs-after.$id" | tail -n +3 | grep -E '^[-+]' >"$d/packages.diff" || true
    fi
    for f in fp fpafter; do [ -s "$RUN_DIR/$f.$id" ] && cp "$RUN_DIR/$f.$id" "$d/fingerprint.${f/fpafter/after}"; done
    [ -e "$d/fingerprint.fp" ] && mv "$d/fingerprint.fp" "$d/fingerprint.before"
    gsh "$id" 'if [ -d /run/systemd/system ]; then systemctl --failed --no-legend --plain 2>/dev/null
                 for u in $(systemctl --failed --no-legend --plain 2>/dev/null | awk "{print \$1}" | head -n 5); do
                     echo; systemctl status --no-pager -n 30 "$u" 2>&1; done
                 echo; echo "--- journal (warnings and worse, this boot, last 300 lines)"
                 journalctl -b -p warning --no-pager 2>/dev/null | tail -n 300
                 if [ -n "$1" ] && [ -n "$2" ]; then   # rebooted for the update: its shutdown would fill the last lines
                     echo; echo "--- journal since the reboot for the update (all messages, last 100 lines)"
                     journalctl -b 0 --since "@$2" --no-pager 2>/dev/null | tail -n 100
                     echo; echo "--- journal from the update until that reboot (all messages, last 200 lines)"
                     j=$(journalctl --since "@$1" --until "@$2" --no-pager 2>/dev/null | tail -n 200)
                     [ -n "$j" ] && printf "%s\n" "$j" || echo "(nothing: the journal is not kept across reboots here; mkdir /var/log/journal keeps it)"
                 elif [ -n "$1" ]; then
                     echo; echo "--- journal since the update began (all messages, last 200 lines)"
                     journalctl --since "@$1" --no-pager 2>/dev/null | tail -n 200
                 fi
               else rc-status -a 2>/dev/null; echo; tail -n 300 /var/log/messages 2>/dev/null; fi' "${UPD_T0:-}" "${UPD_RB_T:-}" >"$d/guest.txt" 2>&1
    gsh "$id" 'command -v docker >/dev/null 2>&1 || exit 0
               docker ps -a --format "{{.Names}}\t{{.Image}}\t{{.Status}}"
               for c in $(docker ps -a --format "{{.Names}} {{.Status}}" | awk "!/Up/ || /unhealthy/ {print \$1}" | head -n 5); do
                   echo; echo "--- docker logs --tail 50 $c"; docker logs --tail 50 "$c" 2>&1; done' >"$d/docker.txt" 2>&1
    [ -s "$d/docker.txt" ] || rm -f "$d/docker.txt"
    # retention: KEEP_EVIDENCE per guest
    ls -1d "$PP_STATE_DIR/evidence/$id"-* 2>/dev/null | sort | head -n -"$KEEP_EVIDENCE" | xargs -r rm -rf
    printf '%s' "$d"
}
# failure_details RESULTS OUT -> what a phone needs to see why an update failed, from each evidence directory named
# in RESULTS: the summary, failed units with their status, the end of the journal, containers that stopped, which
# packages changed, the end of the update output. Shortened (the full evidence stays on the host) and masked like the
# config history (history.py mask-log). rc 1 if there's nothing to attach.
failure_details() {
    local ev
    grep -oE 'evidence=[^ ]+' "$1" | cut -d= -f2 | while read -r ev; do
        [ -d "$ev" ] || continue
        echo "==== $(head -n 1 "$ev/summary.txt" 2>/dev/null)"
        tail -n +2 "$ev/summary.txt" 2>/dev/null
        if [ -s "$ev/guest.txt" ]; then
            echo; echo "--- failed units"; sed '/^--- journal/,$d' "$ev/guest.txt" | head -n 100
            grep -q '^--- journal' "$ev/guest.txt" &&
                { echo; echo "--- journal, warnings and worse (end)"; sed '1,/^--- journal/d' "$ev/guest.txt" | tail -n 60; }
        fi
        [ -s "$ev/docker.txt" ] && { echo; echo "--- containers"; head -n 150 "$ev/docker.txt"; }
        [ -s "$ev/packages.diff" ] && { echo; echo "--- packages the update changed (- before, + after)"; head -n 80 "$ev/packages.diff"; }
        [ -s "$ev/update.log" ] && { echo; echo "--- update output (end)"; tail -n 40 "$ev/update.log"; }
        echo; echo "everything: $ev on $(hostname)"; echo
    done | python3 -I "$PP_LIB_DIR/history.py" mask-log "$PP_STATE_DIR/history-mask.key" | head -c 300000 >"$2"
    [ -s "$2" ]
}
# run_notify TITLE PRIO TAGS BODY [ATTACHMENT] -> who hears about this run, and when ($RUN_DIR/results, notices,
# notices.kv, urgent). Away mode and NOTIFY_STYLE=digest: only problems (PRIO high) and urgent notices (listed first)
# now, the rest is collected (welcome-back summary, weekly digest). Otherwise: the summary now (low only if
# NOTIFY_ON_NOOP=1). A single-guest or dry run reports as it always did.
run_notify() {
    local title=$1 prio=$2 tags=$3 body=$4 att=${5:-} l
    if [ -s "$RUN_DIR/urgent" ] && { [ "$AWAY" = 1 ] || [ "${NOTIFY_STYLE:-nightly}" = digest ]; }; then
        body=$'Urgent:\n'$(cat "$RUN_DIR/urgent")$'\n\n'$body
        [ "$prio" = high ] || { prio=high; tags=warning; title+=" (urgent notice)"; }
    fi
    if [ "$AWAY" = 1 ]; then
        while IFS= read -r l; do away_record result - "$l"; done <"$RUN_DIR/results"
        while IFS= read -r l; do [[ $l == "- "* ]] && away_record notice - "${l#- }"; done < <(cat "$RUN_DIR/notices" 2>/dev/null)
        [ "$prio" = high ] && notify "[away] $title" "$prio" "$tags" "$body" "$att"
    elif [ "${NOTIFY_STYLE:-nightly}" = digest ] && [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ]; then
        digest_record "$RUN_DIR/results" "$RUN_DIR/notices.kv"
        [ "$prio" = high ] && notify "$title" "$prio" "$tags" "$body" "$att"
        digest_send_if_due
    elif [ "$prio" != low ] || [ "$NOTIFY_ON_NOOP" = 1 ]; then
        notify "$title" "$prio" "$tags" "$body" "$att"
    fi
    # new items that wait for you: a request with buttons each (weekly digest mode: they go with the digest)
    if [ "$AWAY" != 1 ] && { [ "${NOTIFY_STYLE:-nightly}" != digest ] || [ -n "$SEL_GUEST" ]; } && [ -s "$RUN_DIR/held-new" ]; then
        approval_requests "$RUN_DIR/held-new"
    fi
    return 0
}
# keep_failed_ok ID -> rc 0 if the broken state may be kept as a snapshot: every disk on LVM-thin, where a rollback
# to an older snapshot is allowed while a newer one exists (ZFS would refuse the rollback)
keep_failed_ok() {
    local s kind name
    [ "$KEEP_FAILED_STATE" = 1 ] && [ "${KEEP_FAILED:-0}" -gt 0 ] || return 1
    for s in $(guest_storages "$1"); do
        read -r kind name < <(storage_pool_spec "$s"); [ "$kind" = lvmthin ] || return 1
    done
    [ -n "$(guest_storages "$1")" ]
}
failed_snaps() { # id -> our failed-state snapshots, oldest first
    pvesh get "/nodes/$NODE/$(g_kind "$1")/$1/snapshot" --output-format json 2>/dev/null |
        python3 -I -c 'import json,re,sys
for s in json.load(sys.stdin):
    if re.fullmatch(re.escape(sys.argv[1]) + r"-failed-\d{8}-\d{4}(-\d+)?", s["name"]): print(s["name"])' "$SNAP_PREFIX" | sort
}
keep_failed_state() { # id -> snapshot of the broken state (prints its name); prunes to KEEP_FAILED
    local id=$1 name n=2 base vm=() s
    base="$SNAP_PREFIX-failed-$(date +%Y%m%d-%H%M)"; name=$base
    while failed_snaps "$id" | grep -qx "$name"; do name="$base-$n"; n=$((n + 1)); done
    [ "$(g_kind "$id")" = qemu ] && vm=(--vmstate 0)
    lvm_quiet "$(g_cli "$id")" snapshot "$id" "$name" --description "pve-patchpilot: state after a failed update ($(date -Is))" "${vm[@]}" 9>&- || return 1
    mapfile -t s < <(failed_snaps "$id")
    for ((n = 0; n < ${#s[@]} - KEEP_FAILED; n++)); do   # stdout is the return value: log to stderr
        lvm_quiet "$(g_cli "$id")" delsnapshot "$id" "${s[n]}" 9>&- && log "  pruned failed-state snapshot ${s[n]}" >&2
    done
    printf '%s' "$name"
}

# ---------- GUI status: a block in the guest's Notes + a <TAG_PREFIX>-failed tag ----------
NOTES_BEGIN='[//]: # (pve-patchpilot:begin -- written automatically, edits inside are replaced)'
NOTES_END='[//]: # (pve-patchpilot:end)'
# notes_block RESULT-LINE WHEN NEXT -> Markdown status block (pure, unit-tested)
notes_block() {
    python3 -I -c 'import shlex, sys
line, when, nxt, b, e = sys.argv[1:6]
try: kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
except ValueError: kv = {}
st = kv.get("status", "?")
icon = {"updated": "✅", "ok": "✅", "notify-only": "🔔", "rolled-back": "⚠️", "failed": "❌", "rehearsal-failed": "🧪"}.get(st, "•")
label = {"ok": "up to date", "notify-only": "notify only", "rolled-back": "rolled back", "rehearsal-failed": "held: the update failed its rehearsal (this guest was not changed)"}.get(st, st)
out = [b, "**pve-patchpilot** %s %s · %s" % (icon, label, when), ""]
pk, sec = kv.get("pkgs"), kv.get("sec")
if st in ("updated", "notify-only") and pk not in (None, "0"):
    out.append("- %s package update%s%s" % (pk, "" if pk == "1" else "s", " (%s security)" % sec if sec not in (None, "0") else "")
               + (" pending" if st == "notify-only" else ""))
apps = kv.get("apps", "").strip().rstrip(";").strip()
if apps: out.append("- apps: " + apps)
if kv.get("held"): out.append("- held back: " + kv["held"].replace("=", " ") + " (broke a guest; quarantined on all guests)")
if kv.get("majors"): out.append("- new major version waiting for your OK: " + kv["majors"])
if kv.get("restarted"): out.append("- to load the updated code: " + kv["restarted"])
if kv.get("fixes"): out.append("- security: this update fixes " + kv["fixes"])
if kv.get("advisories"): out.append("- open security advisories: " + kv["advisories"])
if kv.get("eol"): out.append("- end of life: " + kv["eol"])
if kv.get("reason"): out.append("- reason: " + kv["reason"])
if kv.get("detail"): out.append("- " + kv["detail"])
if kv.get("failstate"): out.append("- broken state kept as `%s`: `pve-patchpilot inspect %s`" % (kv["failstate"], kv.get("ct") or kv.get("vm") or "ID"))
if kv.get("evidence"): out.append("- evidence: `%s`" % kv["evidence"])
if kv.get("snap") and kv["snap"] != "none": out.append("- restore point: `%s`" % kv["snap"])
if nxt: out.append("- next run: " + nxt)
out.append(e)
print("\n".join(out))' "$1" "$2" "$3" "$NOTES_BEGIN" "$NOTES_END"
}
# notes_merge OLD-NOTES BLOCK -> notes with the block replaced in place, or appended after a blank line (pure, unit-tested)
notes_merge() {
    python3 -I -c 'import sys
old, block, b, e = sys.argv[1:5]
lines = old.replace("\r\n", "\n").split("\n")
if b in lines:
    i = lines.index(b); j = lines.index(e, i) if e in lines[i:] else len(lines) - 1
    new = lines[:i] + block.split("\n") + lines[j + 1:]
else:
    while lines and lines[-1].strip() == "": lines.pop()
    new = lines + ([""] if lines else []) + block.split("\n")
print("\n".join(new).rstrip("\n"))' "$1" "$2" "$NOTES_BEGIN" "$NOTES_END"
}
# tags_with TAGS NAME on|off -> TAGS (;-separated) with NAME added or removed, other tags kept in order (pure, unit-tested)
tags_with() {
    local t out=() seen=0
    for t in ${1//[;, ]/ }; do [ "$t" = "$2" ] && { seen=1; [ "$3" = off ] && continue; }; out+=("$t"); done
    [ "$3" = on ] && [ "$seen" = 0 ] && out+=("$2")
    local IFS=';'; printf '%s' "${out[*]}"
}
NEXT_RUN=""
gui_update() { # id result-line -> write the Notes block and the failed tag (best effort; never fails the run)
    local id=$1 line=$2 st cfg desc tags newdesc newtags digest want args=() path
    [ "$NOTES_STATUS" = 1 ] || [ "$TAG_STATUS" = 1 ] || return 0
    st=$(sed -nE 's/.* status=([^ ]+).*/\1/p' <<<"$line")
    case $st in updated|ok|notify-only|rolled-back|failed|rehearsal-failed) ;; *) return 0 ;; esac
    g_cfg "$id" 2>/dev/null | grep -q '^template: 1' && return 0
    path="/nodes/$NODE/$(g_kind "$id")/$id/config"
    cfg=$(pvesh get "$path" --output-format json 2>/dev/null) && [ -n "$cfg" ] || return 0
    read -r digest < <(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("digest",""))' <<<"$cfg")
    desc=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("description",""), end="")' <<<"$cfg")
    tags=$(python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("tags",""), end="")' <<<"$cfg")
    if [ "$NOTES_STATUS" = 1 ]; then
        newdesc=$(notes_merge "$desc" "$(notes_block "$line" "$(date '+%Y-%m-%d %H:%M')" "$NEXT_RUN")")
        if [ "${#newdesc}" -gt 8000 ]; then log "  notes: too long (${#newdesc} chars), not updated"
        elif [ "$newdesc" != "$desc" ]; then args+=("--description=$newdesc"); fi
    fi
    if [ "$TAG_STATUS" = 1 ]; then
        want=off; [[ $st == failed || $st == rolled-back || $st == rehearsal-failed ]] && want=on
        newtags=$(tags_with "$tags" "$TAG_PREFIX-failed" "$want")
        [ "$newtags" != "$tags" ] && { if [ -n "$newtags" ]; then args+=("--tags=$newtags"); else args+=(--delete=tags); fi; }
    fi
    [ ${#args[@]} -eq 0 ] && return 0
    pvesh set "$path" "${args[@]}" ${digest:+"--digest=$digest"} >/dev/null 2>&1 || log "  notes/tags: could not update the guest config (locked?)"
    return 0
}

# ---------- OS updates ----------
pending_pkgs() { # id pm [SIM-FILE] -> "name newversion" for each pending update (indexes already refreshed by os_pending)
    case $2 in   # apt: the simulation is kept in SIM-FILE for security_pkgs
        apt-get) gsh "$1" 'apt-get -s full-upgrade 2>/dev/null' | tee "${3:-/dev/null}" | apt_sim_pkgs ;;
        dnf|yum) gsh "$1" "$2 -q check-update 2>/dev/null" | dnf_check_pkgs ;;
    esac
}
security_pkgs() { # id pm [SIM-FILE] -> names of the pending security updates (the ones OS_UPDATE=security installs)
    case $2 in
        apt-get) if [ -n "${3:-}" ] && [ -s "$3" ]; then apt_sim_security_pkgs <"$3"
                 else gsh "$1" 'apt-get -s full-upgrade 2>/dev/null' | apt_sim_security_pkgs; fi ;;
        dnf|yum) gsh "$1" "$2 -q check-update --security 2>/dev/null" | dnf_check_pkgs | awk '{print $1}' ;;
    esac
}
APT_OPTS='-q -y -o Dpkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold'
detect_pm() { gsh "$1" 'for p in apt-get dnf yum apk; do command -v $p >/dev/null 2>&1 && { echo $p; exit 0; }; done; echo none'; }
# os_name ID -> the guest's PRETTY_NAME (for messages about guests it can't update)
os_name() { gsh "$1" '. /etc/os-release 2>/dev/null || . /usr/lib/os-release 2>/dev/null; echo "${PRETTY_NAME:-${ID:-an unknown OS}}"' 2>/dev/null | head -n 1 | tr -d '"\\'; }
# is_windows < guest config -> rc 0 for a Windows VM (PVE ostype win*, w2k*, wxp, wvista): its updates are Windows
# Update's job, and the guest agent can't run the sh scripts everything here is made of   (pure, unit-tested)
is_windows() { grep -qE '^ostype: (win|w2k|wxp|wvista)'; }

# apt_sim_count < "apt-get -s full-upgrade" output -> "TOTAL SECURITY"   (pure, unit-tested)
apt_sim_count() { awk "$AWK_APT_COUNT"; }
# apt_sim_security_pkgs < sim output -> package names whose candidate comes from a *-security origin
apt_sim_security_pkgs() { awk "$AWK_APT_SECPKGS"; }

os_pending() { # id pm [norefresh] -> "TOTAL SECURITY" (refreshes indexes and drops a major-version pin left by a crashed run)
    case $2 in
        apt-get) if [ "${3:-}" = norefresh ]; then gsh "$1" 'apt-get -s full-upgrade 2>/dev/null' | apt_sim_count
                 else gsh "$1" 'rm -f "$1"; apt-get -qq update >/dev/null 2>&1; apt-get -s full-upgrade 2>/dev/null' "$MAJOR_PIN_FILE" | apt_sim_count; fi ;;
        dnf|yum) gsh "$1" "t=\$($2 -q check-update 2>/dev/null | grep -cE '^[[:alnum:]]'); s=\$($2 -q check-update --security 2>/dev/null | grep -cE '^[[:alnum:]]'); echo \$t \$s" ;;
        apk)     gsh "$1" 'apk update -q >/dev/null 2>&1; echo "$(apk version -l "<" 2>/dev/null | tail -n +2 | wc -l) 0"' ;;
        *) echo "0 0" ;;
    esac
}
os_update() { # id pm mode(1|security) [names to hold back, space-separated (apt/dnf)]
    local ex=${4:-} x xs="" upd="apt-get -q update &&" ao=$APT_OPTS rf=--refresh tg=""
    for x in $ex ${MAJOR_EXCLUDE:-}; do xs+=" --exclude=$x"; done   # (dnf) quarantined + vendor majors (majors.sh)
    # OS_OFFLINE=1 (rehearsal clone, which has no network): no index refresh, so apt installs what was downloaded
    # before the snapshot. No --no-download: apt can't fetch anything anyway, and that flag breaks local file: repos.
    [ "${OS_OFFLINE:-0}" = 1 ] && { upd=""; rf=-C; }
    [ -n "${MAJOR_TARGETS:-}" ] && tg="$2 -y upgrade $rf ${MAJOR_TARGETS} && "   # (dnf) newest same-major version of held majors
    if [ "$3" = security ]; then
        case $2 in
            apt-get) gsh "$1" "awkp=\$1; $APT_HOLD_SH $upd pk=\$(apt-get -s full-upgrade 2>/dev/null | awk \"\$awkp\") &&
                     for p in \"\$@\"; do pk=\$(printf '%s\\n' \$pk | grep -vxF \"\$p\" || true); done &&
                     { [ -z \"\$pk\" ] || apt-get $ao install --only-upgrade \$pk; }; rc=\$?; unhold_ours; exit \$rc" "$AWK_APT_SECPKGS" $ex ;;
            dnf|yum) gsh "$1" "$2 -y upgrade --security $rf$xs" ;;
            *) log "  security-only not supported for $2; doing a full upgrade"; os_update "$1" "$2" 1 "$ex" ;;
        esac
        return
    fi
    case $2 in
        apt-get) if [ -n "$ex" ]; then
                     gsh "$1" "$APT_HOLD_SH $upd apt-get $ao full-upgrade && apt-get $ao autoremove; rc=\$?; unhold_ours; exit \$rc" _ $ex
                 else gsh "$1" "$upd apt-get $ao full-upgrade && apt-get $ao autoremove"; fi ;;
        dnf|yum) gsh "$1" "$tg$2 -y upgrade $rf$xs" ;;
        apk)     gsh "$1" 'apk update && apk upgrade' ;;
        *) return 0 ;;
    esac
}
# Prefix for apt scripts run with the names to hold back as "$@" (after a placeholder $1): holds them for this run
# only (apt-mark hold), then unhold_ours releases exactly the ones that were not already held by the admin.
APT_HOLD_SH='shift; pre=$(apt-mark showhold 2>/dev/null); ours=""
for p in "$@"; do printf "%s\n" "$pre" | grep -qxF "$p" || { apt-mark hold "$p" >/dev/null 2>&1 && ours="$ours $p"; }; done
unhold_ours() { for p in $ours; do apt-mark unhold "$p" >/dev/null 2>&1; done; }
'
# os_apply_subset id pm "name version" lines on stdin -> install exactly those updates (bisect round). The package
# lists are refreshed first: bisect resets to the snapshot, which (stopped guests) can be older than the last refresh.
os_apply_subset() {
    local list
    list=$(cat)
    case $2 in
        apt-get) gsh "$1" "apt-get -q update >/dev/null && apt-get $APT_OPTS install \$(printf '%s\n' \"\$1\" | awk '{print \$1\"=\"\$2}')" "$list" ;;
        dnf|yum) gsh "$1" "$2 -y upgrade --refresh \$(printf '%s\n' \"\$1\" | awk '{print \$1}')" "$list" ;;
        *) return 1 ;;
    esac
}

DEBIAN_STABLE=""
release_check() { # id name -> notify-only on new distro release
    local id=$1 name=$2 os ver out rel
    os=$(gsh "$id" '. /etc/os-release; echo "$ID $VERSION_ID"')
    case $os in
        ubuntu*)
            if out=$(gsh "$id" 'command -v do-release-upgrade >/dev/null && do-release-upgrade -c 2>&1'); then
                rel=$(grep -o "New release '[^']*'" <<<"$out" | head -n1)
                notice "release:$id:$rel" "$GL$id $name: Ubuntu ${os#* } -> ${rel:-new release} available (notify-only; do-release-upgrade)"
            fi ;;
        debian*)
            [ -z "$DEBIAN_STABLE" ] && DEBIAN_STABLE=$(curl -fsS -m 15 http://deb.debian.org/debian/dists/stable/Release | awk '/^Version:/{print int($2); exit}')
            ver=${os#* }; ver=${ver%%.*}
            if [ -n "$DEBIAN_STABLE" ] && [ -n "$ver" ] && [ "$ver" -lt "$DEBIAN_STABLE" ]; then
                notice "release:$id:debian$DEBIAN_STABLE" "$GL$id $name: Debian $ver -> $DEBIAN_STABLE available (notify-only)"
            fi ;;
    esac
}

# ---------- applications ----------
# compose_update id dir -> prints "N container(s) on new image[, R old image(s) removed]"
# Old images (none used by any container, running or stopped, afterwards; removed by ID, they remain inside the
# pre-update snapshot for rollback). The project's untagged images are the ones pulled from one of its services' image
# repositories whose tag moved on (Docker keeps the repository in RepoDigests): from this pull, a rehearsal's prefetch,
# or an earlier night (a service held by the preflight). COMPOSE_REMOVE_OLD_IMAGES=1: those plus whatever this project's
# containers ran before. 0: the images this update replaced stay (for a quick `docker run` of the previous version),
# only older untagged ones of the project go. Images of other projects in the guest are never touched.
# With COMPOSE_PREFLIGHT=1 each new image is checked first (preflight): a service whose new image doesn't fit its compose
# file keeps its current container ("kept on current image: svc" in the output) and gets a notice.
# WHOLE=1 (pinned projects, whose services belong to one release): any hold keeps the whole project as it is, rc 3.
compose_update() {
    local id=$1 dir=$2 whole=${3:-0}
    PF_HELD=""
    gsh "$id" 'cd "$1" && docker compose pull -q' "$dir" >/dev/null || return 1
    [ "${COMPOSE_PREFLIGHT:-1}" = 1 ] && preflight "$id" "$dir" >&2   # stdout is this function's result
    if [ "$whole" = 1 ] && [ -n "$PF_HELD" ]; then echo "0 container(s) on new image, preflight held: $PF_HELD"; return 3; fi
    GSH_SHELL=bash gsh "$id" 'set -o pipefail; cd "$1" || exit 1
        held=" $3 "
        snap() { docker compose ps -q | xargs -r docker inspect -f "{{.Name}} {{.Image}}" | sort; }
        before=$(snap); before_imgs=$(awk "{print \$2}" <<<"$before" | sort -u)
        if [ "$held" = "  " ]; then docker compose up -d 2>&1 | tail -n 5 >&2 || exit 1
        else   # update everything except the held services (their containers keep running unchanged)
            svcs=$(docker compose config --services | while read -r s; do [[ $held == *" $s "* ]] || echo "$s"; done)
            if [ -n "$svcs" ]; then docker compose up -d --no-deps $svcs 2>&1 | tail -n 5 >&2 || exit 1; fi
        fi
        after=$(snap)
        msg="$(comm -13 <(echo "$before") <(echo "$after") | grep -c .) container(s) on new image"
        [ -n "$3" ] && msg+=", kept on current image: $3"
        norm() { sed -E "s#@.*##; s#^docker\.io/##; s#^library/##"; }
        repos=$(docker compose config --images 2>/dev/null | sed -E "s#:[^:/@]*(@.*)?\$##" | norm | sort -u)
        mine=""
        [ -n "$repos" ] && mine=$(docker images -q --no-trunc -f dangling=true 2>/dev/null | sort -u | while read -r i; do
                docker image inspect -f "{{range .RepoDigests}}{{println .}}{{end}}" "$i" 2>/dev/null | norm | grep -qxF -f <(echo "$repos") && echo "$i"
            done)
        if [ "$2" = 1 ]; then old=$(printf "%s\n%s\n" "$before_imgs" "$mine" | sed "/^\$/d" | sort -u)
        else old=$(comm -23 <(echo "$mine" | sed "/^\$/d" | sort -u) <(echo "$before_imgs")); fi
        used=$(docker ps -aq | xargs -r docker inspect -f "{{.Image}}" | sort -u); r=0
        for i in $(comm -23 <(echo "$old") <(echo "$used")); do docker image rm "$i" >/dev/null 2>&1 && r=$((r+1)); done
        [ "$r" -gt 0 ] && msg+=", $r old image(s) removed"
        echo "$msg"' "$dir" "${COMPOSE_REMOVE_OLD_IMAGES:-1}" "$PF_HELD"
}

# preflight ID DIR -- after pull, before up: compare each service's new image with the one its container runs
# (imgcheck.py decides). Sets PF_HELD ("svc ...": keep on the current image); a held service gets a notice.
# Any error in the preflight itself is logged and the update goes ahead as without it.
preflight() {
    local id=$1 dir=$2 w args=() l svc tok why
    w=$(mktemp -d "${RUN_DIR:-/tmp}/pf.XXXXXX")
    if ! gsh "$id" 'cd "$1" && docker compose config --format json' "$dir" >"$w/config.json" 2>/dev/null ||
       ! gsh "$id" 'cd "$1" && docker compose ps -aq | xargs -r docker inspect -f "{{index .Config.Labels \"com.docker.compose.service\"}} {{.Image}}"' \
             "$dir" >"$w/containers" 2>/dev/null; then
        log "  preflight $dir: could not read the compose project; skipped"; rm -rf "$w"; return 0
    fi
    while read -r svc l tok; do args+=("new:$svc=$l" "old:$svc=$tok"); done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" refs "$w")
    [ ${#args[@]} -gt 0 ] || { rm -rf "$w"; return 0; }
    gsh "$id" 'for a in "$@"; do k=${a%%:*}; a=${a#*:}; s=${a%%=*}; r=${a#*=}
            i=$(docker image inspect -f "{{.Id}}" "$r" 2>/dev/null); echo "@@$k $s $i"
            [ -n "$i" ] && docker image inspect -f "{{json .Config}}" "$i"; done; exit 0' "${args[@]}" >"$w/images" 2>/dev/null
    mapfile -t args < <(python3 -I "$PP_LIB_DIR/imgcheck.py" plan "$w" | sed 's/ /|/')
    if [ ${#args[@]} -gt 0 ]; then
        # a created (never started) container per image: docker cp -L tells whether a path exists in it
        GSH_SHELL=bash gsh "$id" 'declare -A c; for a in "$@"; do i=${a%%|*}; p=${a#*|}
                [ -n "${c[$i]:-}" ] || c[$i]=$(docker create --entrypoint /pp-preflight "$i" 2>/dev/null) || continue
                if [ "$p" = @os ]; then echo "@@os $i"
                    { docker cp -L "${c[$i]}:/etc/os-release" - 2>/dev/null || docker cp -L "${c[$i]}:/usr/lib/os-release" - 2>/dev/null; } |
                        tar -xO 2>/dev/null | grep -E "^(ID|VERSION_ID)="
                elif docker cp -L "${c[$i]}:$p" - >/dev/null 2>&1; then echo "Y $i $p"; else echo "N $i $p"; fi
            done; for x in "${c[@]}"; do docker rm -f -v "$x" >/dev/null 2>&1; done; exit 0' "${args[@]}" >"$w/files" 2>/dev/null
    fi
    while read -r l svc tok why; do
        case $l in
            HOLD) [[ " $PF_HELD " == *" $svc "* ]] || PF_HELD+="${PF_HELD:+ }$svc"
                  log "  preflight: HOLD $svc: $why"
                  hold preflight "$id" "$tok" "preflight:$id:$tok" "$GL$id ${name:-}: compose $dir: kept $svc on its current image: $why. Fix the compose file, or accept the new image: COMPOSE_PREFLIGHT_ACK=\"$tok\" in guests.d/$id.conf" ;;
            INFO) log "  preflight: $svc: $tok $why" ;;
        esac
    done < <(python3 -I "$PP_LIB_DIR/imgcheck.py" verdict "$w" "${COMPOSE_PREFLIGHT_ACK:-} $(approved preflight "$id" | paste -sd' ')")
    rm -rf "$w"
    return 0
}

# normalise_app SPEC -> canonical spec (immich:<dir> -> pin:<dir>:IMMICH_VERSION:immich-app/immich:minor)
normalise_app() {
    case $1 in
        immich:*) printf 'pin:%s:IMMICH_VERSION:immich-app/immich:minor' "${1#immich:}" ;;
        *) printf '%s' "$1" ;;
    esac
}

# helper_cooldown_urls -> "SCRIPTS_URL CORE_URL" pinned to commits older than HELPER_COOLDOWN_DAYS (cached per run)
helper_cooldown_urls() {
    local c="$RUN_DIR/helper-urls" a b
    if [ ! -s "$c" ]; then
        a=$(gh_commit_before community-scripts/ProxmoxVE "$HELPER_COOLDOWN_DAYS") || return 1
        b=$(gh_commit_before community-scripts/core "$HELPER_COOLDOWN_DAYS") || return 1
        echo "https://raw.githubusercontent.com/community-scripts/ProxmoxVE/$a https://raw.githubusercontent.com/community-scripts/core/$b" >"$c"
    fi
    cat "$c"
}

# pihole_state < "pihole -v" output -> current | outdated | unknown   (pure, unit-tested)
# Lines look like "Core version is v6.6 (Latest: v6.6)". unknown = no such line, or a Latest that is empty/N/A/null
# (pihole missing, GitHub check failed). Any component behind wins over unknown, because pihole -up can still fix it.
pihole_state() {
    awk '/ version is .*Latest:/{gsub(/[()]/,""); n++; if ($6=="" || $6=="N/A" || $6=="null") u=1; else if ($4!=$6) d=1}
         END{print d ? "outdated" : (n==0 || u) ? "unknown" : "current"}'
}

# app_step id name app phase(plan|apply) -> appends to APP_LOG; rc 1 = failure, rc 2 = notify-only/skip
APP_LOG=""; APP_CHANGED=0
app_step() {
    local id=$1 name=$2 app phase=$4 dir var repo policy cur plan action arg info latest inst out rc now target ack pre_changed
    app=$(normalise_app "$3")
    case $app in compose:*|pin:*)   # Docker, or Podman with a compatible compose provider
        if ! compose_check "$id"; then
            notice "compose-engine:$GL$id" "$GL$id $name: its compose apps are not updated: $COMPOSE_WHY"
            APP_LOG+="${app%%:*} ${app#*:}: skipped ($COMPOSE_ENGINE); "; return 2
        fi ;;
    esac
    case $app in
    pin:*)
        IFS=: read -r _ dir var repo policy <<<"$app"; policy=${policy:-minor}
        if [ -z "$dir" ] || [ -z "$var" ] || [ -z "$repo" ]; then APP_LOG+="bad pin spec '$3'; "; return 2; fi
        cur=$(gsh "$id" 'sed -n "s/^$2=//p" "$1/.env" | tr -d "\"'"'"' "' "$dir" "$var")
        local ackvar="PIN_ACK_$var"; ack=${!ackvar:-}; [ "$var" = IMMICH_VERSION ] && [ -z "$ack" ] && ack=$IMMICH_ACK
        local minage=$PIN_MIN_AGE_DAYS
        if [ "${SECURITY_RADAR:-1}" = 1 ] && [ -n "$cur" ] && radar_severe "$repo" "$cur"; then
            minage=0; log "  $var $cur has a high/critical security advisory: a fixing release doesn't wait PIN_MIN_AGE_DAYS"
        fi
        # approvals (pve-patchpilot approve): release notes reviewed up to a version; a version beyond the policy
        ack+=" $(approved pin-notes "$id" | sed -n "s/^$var=//p" | paste -sd' ')"
        plan=$(gh_api "repos/$repo/releases?per_page=50" |
               python3 -I "$PP_LIB_DIR/pinplan.py" --current "${cur:-none}" --policy "$policy" \
                   --min-age "$minage" --ack "$ack" --allow "$(approved pin-major "$id" | sed -n "s/^$var=//p" | paste -sd' ')") ||
            { APP_LOG+="$var: GitHub API error; "; return 2; }
        target=""
        while IFS=$'\t' read -r action arg info; do
            case $action in
                beyond)  hold pin-major "$id" "$var=$arg" "pin:$var:$arg" "$GL$id $name: $repo $arg (new $info, policy=$policy) available, $var=$cur (notify-only)" ;;
                waiting) log "  $var: $arg published $info, younger than ${PIN_MIN_AGE_DAYS}d; waiting" ;;
                notes)   hold pin-notes "$id" "$var=$arg" "pin:notes:$var:$arg" "$GL$id $name: $repo $arg release notes mention: $info -- not bumping. Review, then set PIN_ACK_$var=$arg in pve-patchpilot.conf" ;;
                bump)    target=$arg ;;
                current) log "  $var: $arg is the latest release" ;;
                error)   notice "pin:error:$id:$var" "$GL$id $name: $var: $arg"; APP_LOG+="$var: not pinned; "; return 2 ;;
            esac
        done <<<"$plan"
        if [ -n "$target" ]; then
            if [ "$phase" = plan ]; then APP_LOG+="$var $cur -> $target (would bump .env); "
            else
                gsh "$id" 'sed -i "s/^$2=.*/$2=$3/" "$1/.env"' "$dir" "$var" "$target" || return 1
                APP_LOG+="$var $cur -> $target; "; pre_changed=$APP_CHANGED; APP_CHANGED=1
            fi
        fi
        if [ "$phase" = apply ]; then
            # one release: a preflight hold on any service keeps the whole stack (and the .env) on the current version
            out=$(compose_update "$id" "$dir" "$([ -n "$target" ] && echo 1)"); rc=$?
            if [ "$rc" = 3 ]; then
                gsh "$id" 'sed -i "s/^$2=.*/$2=$3/" "$1/.env"' "$dir" "$var" "$cur" || return 1
                APP_LOG+="$var stays $cur ($out); "; APP_CHANGED=${pre_changed:-0}; return 0
            fi
            [ "$rc" = 0 ] || { APP_LOG+="compose $dir FAILED; "; return 1; }
            APP_LOG+="compose $dir: $out; "; [[ $out == 0\ * ]] || APP_CHANGED=1
        else
            APP_LOG+="compose $dir: would pull+up; "
        fi ;;
    compose:*)
        dir=${app#compose:}
        if [ "$phase" = plan ]; then APP_LOG+="compose $dir: would pull+up; "
        else out=$(compose_update "$id" "$dir") || { APP_LOG+="compose $dir FAILED; "; return 1; }
             APP_LOG+="compose $dir: $out; "; [[ $out == 0\ * ]] || APP_CHANGED=1; fi ;;
    helper)
        inst=$(helper_version "$id")
        if [ -z "$inst" ]; then
            notice "helper-nover:$id" "$GL$id $name: installed version unknown (no $HELPER_VERSION_FILE or /root/.${HELPER_REPO##*/}); helper update skipped, set HELPER_VERSION_FILE"
            APP_LOG+="helper: installed version unknown, skipped; "; return 0
        fi
        latest=$(gh_latest_tag "$HELPER_REPO") || { APP_LOG+="helper: GitHub API error; "; return 2; }
        if [ "${inst#v}" = "${latest#v}" ]; then APP_LOG+="helper: ${inst:-?} current; "; return 0; fi
        if [ "$APP_MAJOR_GUARD" = 1 ] && [ "$(semver_major "$latest")" != "$(semver_major "$inst")" ] && ! is_approved helper-major "$id" "$latest"; then
            hold helper-major "$id" "$latest" "helper:$id:$latest" "$GL$id $name: $HELPER_REPO $latest (new major) available, installed $inst (notify-only, APP_MAJOR_GUARD)"
            APP_LOG+="helper: $inst -> $latest blocked (major); "; return 0
        fi
        local ctscript urls=""
        ctscript=$(gsh "$id" 'cat /usr/bin/update 2>/dev/null' | parse_update_entrypoint)
        if [ "$HELPER_SOURCE" = cooldown ]; then
            [ -n "$ctscript" ] || { APP_LOG+="helper: cannot find ct/<app>.sh in /usr/bin/update; "; return 2; }
            urls=$(helper_cooldown_urls) || { APP_LOG+="helper: cannot resolve cooldown commits; "; return 2; }
        fi
        if [ "$phase" = plan ]; then
            local sha=${urls%% *}; sha=${sha##*/}
            APP_LOG+="helper: $inst -> $latest (would run ${ctscript:-update} via ${HELPER_SOURCE}${urls:+ @${sha:0:12}}); "
            return 0
        fi
        if [ "$HELPER_SOURCE" = cooldown ] && ! helper_review "$id" "$ctscript" "$urls"; then
            hold helper-review "$id" "$(helper_review_ack)" "helper-review:$id:$(helper_review_ack | tr ' ' '-')" "$GL$id $name: the community scripts changed in a way that needs a look before $HELPER_REPO $latest is installed:"$'\n'"$HR_SUMMARY""Not run. To allow it: HELPER_ACK=\"$(helper_review_ack)\" in guests.d/$id.conf"
            APP_LOG+="helper: $inst -> $latest held for review (script changes); "; return 0
        fi
        [ -n "$HR_INFO" ] && notice "helper-info:$id:$(md5sum <<<"$HR_INFO" | cut -c1-10)" "$GL$id $name: for information, the community scripts used for this update now also download from:"$'\n'"$HR_INFO"
        if [ "$HELPER_SOURCE" = cooldown ]; then
            log "  helper: running $ctscript at ${urls%% *} (core ${urls##* })"
            out=$(GSH_SHELL=bash gsh "$id" '
                [ -f /etc/profile.d/90-http-proxy.sh ] && { set -a; . /etc/profile.d/90-http-proxy.sh; set +a; }
                export COMMUNITY_SCRIPTS_URL="$1" COMMUNITY_SCRIPTS_CORE_URL="$2"
                s=$(curl -fsSL "$1/$3") || { echo "download of $1/$3 failed"; exit 90; }
                bash -c "$s"' "${urls%% *}" "${urls##* }" "$ctscript" 2>&1); rc=$?
        else
            out=$(gsh "$id" 'bash /usr/bin/update' 2>&1); rc=$?
        fi
        printf '%s\n' "$out" | tail -n 15 | sed "s/^/  [$GL$id update] /"
        now=$(helper_version "$id")
        if [ $rc -ne 0 ] || [ "$now" = "$inst" ]; then APP_LOG+="helper update FAILED (rc=$rc, version ${now:-?}); "; return 1; fi
        if [ -z "$now" ]; then
            notice "helper-nover:$id" "$GL$id $name: helper update ran (rc=0) but no version file found afterwards; set HELPER_VERSION_FILE"
            now="? (version file not found)"
        fi
        if [ "$HELPER_SOURCE" = cooldown ] && [ "$DRY_RUN" != 1 ]; then
            mkdir -p "$PP_STATE_DIR/helper"; echo "$HR_NEW" >"$PP_STATE_DIR/helper/$id.sha"   # the reviewed baseline for next time
        fi
        APP_LOG+="helper: $inst -> $now; "; APP_CHANGED=1 ;;
    pihole)
        out=$(gsh "$id" 'pihole -v' 2>&1); rc=$?
        case $( [ $rc -eq 0 ] && pihole_state <<<"$out" || echo unknown ) in
        current) APP_LOG+="pihole current; "; return 0 ;;
        unknown) APP_LOG+="pihole: version check failed (rc=$rc); "
                 notice "pihole-nover:$id" "$GL$id $name: 'pihole -v' failed or showed no Latest versions (rc=$rc: $(head -n 2 <<<"$out" | tr '\n' ' ')); Pi-hole not updated"
                 return 2 ;;
        esac
        if [ "$phase" = plan ]; then APP_LOG+="pihole: $(tr '\n' ' ' <<<"$out")(would run pihole -up); "; return 0; fi
        gsh "$id" 'pihole -up' 2>&1 | tail -n 8 | sed "s/^/  [$GL$id pihole] /"
        [ "${PIPESTATUS[0]}" = 0 ] || { APP_LOG+="pihole -up FAILED; "; return 1; }
        APP_LOG+="pihole: $(gsh "$id" 'pihole -v' | awk '/version is/{printf "%s=%s ", $1, $4}'); "; APP_CHANGED=1 ;;
    *) APP_LOG+="unknown app spec '$app'; "; return 2 ;;
    esac
    return 0
}

# ---------- helper-script review: what changed in the community scripts since this guest's last successful run ----------
# helper_review ID CTSCRIPT URLS -> rc 0 = may run; rc 1 = held (HR_SUMMARY says why). Sets HR_NEW ("pvesha coresha"),
# HR_INFO (info-only findings). State: PP_STATE_DIR/helper/<id>.sha = the commits of the last successful run.
helper_review() {
    local id=$1 ct=$2 urls=$3 st new_p new_c old_p old_c app out acks ok=1 r f d tok
    new_p=${urls%% *}; new_p=${new_p##*/}; new_c=${urls##* }; new_c=${new_c##*/}
    HR_NEW="$new_p $new_c"; HR_INFO=""; HR_SUMMARY=""; HR_ACK=""
    [ "$HELPER_REVIEW" = 1 ] || return 0
    st="$PP_STATE_DIR/helper/$id.sha"
    [ -s "$st" ] || { log "  helper review: first run on $GL$id, recording the commits as the baseline"; return 0; }
    read -r old_p old_c <"$st"
    app=${ct#ct/}; app=${app%.sh}
    acks=" ${HELPER_ACK:-} $(approved helper-review "$id" | paste -sd' ') "
    for r in "ProxmoxVE $old_p $new_p ct/$app.sh,install/$app-install.sh misc/" "core $old_c $new_c '' lib/,misc/,core/,api/"; do
        eval "set -- $r"
        [ "$2" = "$3" ] && continue
        d=$(mktemp -d "$RUN_DIR/hr.XXXXXX")
        gh_api "repos/community-scripts/$1/compare/$2...$3" >"$d/cmp.json" 2>/dev/null || echo '{}' >"$d/cmp.json"
        for f in $(python3 -I -c 'import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: sys.exit()
ps=[p for p in (sys.argv[2]+","+sys.argv[3]).split(",") if p]
for x in d.get("files") or []:
    if any(x["filename"].startswith(p) for p in ps): print(x["filename"])' "$d/cmp.json" "$4" "$5" | head -n 40); do
            mkdir -p "$d/old/$(dirname "$f")"
            curl -fsSL -m 20 "https://raw.githubusercontent.com/community-scripts/$1/$2/$f" -o "$d/old/$f" 2>/dev/null || true
        done
        out=$(python3 -I "$PP_LIB_DIR/scriptdiff.py" "$4" "$5" "$d/old" <"$d/cmp.json")
        read -r risk n_hold n_info < <(python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["risk"], len(d["hold"]), len(d["info"]))' <<<"$out")
        HR_INFO+=$(python3 -I -c 'import json,sys; [print("  - " + x) for x in json.load(sys.stdin)["info"]]' <<<"$out")
        if [ "$risk" = hold ]; then
            # the ack names the findings, not the commit: the cooldown commit moves on nearly every night, the
            # findings stay the same until something new turns up (an old-style commit ack still counts)
            tok=$(python3 -I -c 'import hashlib,json,sys; d=json.load(sys.stdin); print(sys.argv[1][:3].lower() + hashlib.sha1("\n".join(sorted(d["hold"])).encode()).hexdigest()[:10])' "$1" <<<"$out")
            HR_ACK+="$tok "
            if [[ $acks == *" $tok "* || $acks == *" ${3:0:12} "* ]]; then log "  helper review: $1 ${3:0:12} has findings, acknowledged (HELPER_ACK)"
            else ok=0; HR_SUMMARY+="$1 ${2:0:12}..${3:0:12}:"$'\n'"$(python3 -I -c 'import json,sys; [print("  - " + x) for x in json.load(sys.stdin)["hold"]]' <<<"$out")"$'\n'; fi
        fi
        log "  helper review: $1 ${2:0:12}..${3:0:12}: $risk ($n_hold to hold, $n_info info)"
    done
    [ "$ok" = 1 ]
}
helper_review_ack() { printf '%s' "${HR_ACK% }"; }   # one token per repository with held findings

# parse_update_entrypoint < /usr/bin/update -> "ct/<name>.sh". Handles both community-scripts formats:
#   legacy:  bash -c "$(curl -fsSL .../ProxmoxVE/main/ct/uptimekuma.sh)"
#   2026+:   export UPDATE_SCRIPT_NAME="homarr" / export SCRIPT_SLUG="homarr" (then core misc/update.sh)
parse_update_entrypoint() {
    awk '
        match($0, /^export UPDATE_SCRIPT_NAME="[A-Za-z0-9._-]+"/) { n = substr($0, 28, RLENGTH - 28) }
        match($0, /^export SCRIPT_SLUG="[A-Za-z0-9._-]+"/)        { s = substr($0, 21, RLENGTH - 21) }
        !l && match($0, /ct\/[A-Za-z0-9._-]+\.sh/)              { l = substr($0, RSTART, RLENGTH) }
        END { if (n != "") print "ct/" n ".sh"; else if (s != "") print "ct/" s ".sh"; else if (l != "") print l }'
}

# helper_version ID -> installed version of a community-helper app. Reads HELPER_VERSION_FILE; falls back to the
# framework's newer /root/.<repo-name> location (e.g. Homarr 2.x moved /opt/Homarr_version.txt -> /root/.homarr).
helper_version() {
    gsh "$1" 'for f in "$1" "$2"; do [ -n "$f" ] && [ -s "$f" ] && { tr -d " \n" <"$f"; exit 0; }; done' \
        "$HELPER_VERSION_FILE" "/root/.${HELPER_REPO##*/}"
}

detect_unconfigured() { # id -> warn about app installs not covered by APPS
    local id=$1 d a known=""
    for a in "${APPS[@]}"; do known+=" $(app_dir "$(normalise_app "$a")") "; done
    while read -r d; do
        [ -z "$d" ] && continue
        [[ $known == *" $d "* ]] || log "  note: compose project $d not configured (not updated)"
    done < <(gsh "$id" 'command -v docker >/dev/null && docker compose ls -a --format json 2>/dev/null | python3 -c "import json,sys,os
for p in json.load(sys.stdin):
    print(os.path.dirname(p[\"ConfigFiles\"].split(\",\")[0]))" 2>/dev/null')
    gsh "$id" '[ -x /usr/bin/update ]' && ! printf '%s\n' "${APPS[@]}" | grep -qx helper &&
        log "  note: helper-script /usr/bin/update present but 'helper' not configured"
    return 0
}

rollback() { # id snap start(0|1)
    log "  ROLLBACK $(g_label "$1")$1 -> $2"
    lvm_quiet "$(g_cli "$1")" rollback "$1" "$2" --start "$3" 9>&-
}

# ---------- vzdump fallback (guest storage cannot snapshot) ----------
# Backups made here carry the notes "pve-patchpilot <name>"; only those are ever listed or pruned, never the user's own.
# cfg_disk_gb < guest config -> total size in GB (rounded up) of its storage-backed disks: rootfs, mpN volumes, VM disks;
# cdroms, bind mounts and snapshot sections skipped; size=NNNM/G/T   (pure, unit-tested)
cfg_disk_gb() {
    awk -F': ' '/^\[/{exit}
        $1 ~ /^(rootfs|mp[0-9]+|(scsi|virtio|sata|ide)[0-9]+|efidisk0|tpmstate0)$/ && $2 !~ /^\// && $2 !~ /media=cdrom/ {
            if (match($2, /size=[0-9.]+[KMGT]?/)) { v = substr($2, RSTART + 5, RLENGTH - 5); u = substr(v, length(v))
                if (u ~ /[KMGT]/) v = substr(v, 1, length(v) - 1); else u = "B"
                s += v * (u == "T" ? 1024 : u == "G" ? 1 : u == "M" ? 1 / 1024 : u == "K" ? 1 / 1048576 : 1 / 1073741824) } }
        END { printf "%d\n", (s == int(s)) ? s : int(s) + 1 }'
}
snapshot_names() { # id -> names of all snapshots of the guest (from its config file)
    local dir=lxc; [ "$(g_kind "$1")" = qemu ] && dir=qemu-server
    conf_snapshots <"$PP_PVE_DIR/$dir/$1.conf" 2>/dev/null | python3 -I -c 'import json,sys
for s in json.load(sys.stdin): print(s["name"])' 2>/dev/null
}
# vzdump_filter ID < storage content JSON -> our backup volids for ID, oldest first   (pure, unit-tested)
vzdump_filter() {
    python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit()
r=[x for x in d if isinstance(x,dict) and str(x.get("vmid"))==sys.argv[1] and x.get("content","backup")=="backup"
   and str(x.get("notes","")).startswith(sys.argv[2])]
for x in sorted(r, key=lambda x:(x.get("ctime",0), x.get("volid",""))): print(x["volid"])' "$1" "$VZDUMP_NOTES_PREFIX"
}
vzdump_list() { # id -> our backup volids on VZDUMP_STORAGE, oldest first
    pvesh get "/nodes/$NODE/storage/$VZDUMP_STORAGE/content" --content backup --vmid "$1" --output-format json 2>/dev/null |
        vzdump_filter "$1"
}
vzdump_prune() { # id keep
    local id=$1 keep=$2 v i
    mapfile -t v < <(vzdump_list "$id")
    for ((i = 0; i < ${#v[@]} - keep; i++)); do
        if [ "$DRY_RUN" = 1 ]; then log "  would delete backup ${v[i]}"
        else pvesm free "${v[i]}" >/dev/null 2>&1 && log "  pruned backup ${v[i]}"; fi
    done
}
# restore_prune ID SNAP -> retention (KEEP_SNAPSHOTS) after a rolled-back run, like after a good one: a guest whose
# update fails every night must not collect a restore point per night. SNAP (this run's, newest) stays. Only called
# when SNAP is known to be good: the guest was rolled back to it and passed its health check there. Not when a
# rollback failed or the guest is still unhealthy, not when a broken guest is left as it is (AUTO_ROLLBACK=0, vzdump
# fallback), not when a stopped guest failed to start or update (its state is never checked after the rollback): the
# guest may have been broken before tonight, and pruning would delete the last good restore point.
restore_prune() {
    local keep=$KEEP_SNAPSHOTS
    [[ $keep =~ ^[0-9]+$ ]] && [ "$keep" -ge 1 ] || keep=1
    if [[ $2 == *:backup/* ]]; then vzdump_prune "$1" "$keep"; else snap_prune "$1" "$keep"; fi
}
# vzdump_fallback id -> on success sets snap=<backup volid> and AUTO_ROLLBACK=0 (restore is manual); on failure
# rc 1 and FB_REASON. Called directly (not in $(...)) so both variables reach process_guest.
vzdump_fallback() {
    local id=$1 need avail
    log "  snapshot failed; falling back to vzdump on $VZDUMP_STORAGE"
    need=$(g_cfg "$id" | cfg_disk_gb)
    avail=$(pvesm status --storage "$VZDUMP_STORAGE" | awk 'NR==2{print int($6/1048576)}')
    if [ -z "$need" ] || [ -z "$avail" ] || [ "$avail" -lt "$need" ]; then
        FB_REASON="snapshot failed and $VZDUMP_STORAGE has ${avail:-?}G free < ${need:-?}G disk size"; return 1; fi
    local comp=(--compress zstd)   # Proxmox Backup Server compresses (and deduplicates) on its own
    [ "$(storage_type "$VZDUMP_STORAGE")" = pbs ] && comp=()
    vzdump 9>&- "$id" --storage "$VZDUMP_STORAGE" --mode snapshot "${comp[@]}" --notes-template "${VZDUMP_NOTES_PREFIX}{{guestname}}" ||
        { FB_REASON="snapshot failed and vzdump failed"; return 1; }
    snap=$(vzdump_list "$id" | tail -n 1)
    [ -n "$snap" ] || { FB_REASON="vzdump ran, but its backup was not found on $VZDUMP_STORAGE"; return 1; }
    AUTO_ROLLBACK=0
}
# restore_hint id snap -> the command that undoes the update (for results when auto-rollback is off)
restore_hint() {
    local id=$1 snap=$2 st
    case $snap in
        *:backup/*)
            st=$(g_cfg "$id" | sed -nE 's/^(rootfs|scsi0|virtio0|sata0|ide0): ([^:,]+):.*/\2/p' | head -n 1)
            if [ "$(g_kind "$id")" = qemu ]; then echo "qm stop $id; qmrestore $snap $id --force${st:+ --storage $st}"
            else echo "pct stop $id; pct restore $id $snap --force${st:+ --storage $st}"; fi ;;
        ""|none|vzdump) echo "no backup recorded" ;;
        *) echo "$(g_cli "$id") rollback $id $snap" ;;
    esac
}
# os_update_summary PM < package manager output -> one short line   (pure, unit-tested)
os_update_summary() {
    case $1 in
        apt-get) grep -m 1 -E '^[0-9]+ upgraded' ;;
        dnf|yum) awk '/^Nothing to do/{n=1} $1 ~ /^(Install|Upgrade|Remove|Downgrade|Reinstall)$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^Packages?$/ {
                      v=tolower($1); sub(/e$/, "", v); s=s (s ? ", " : "") $2 " " v "ed"}
                      END{print s ? s : (n ? "nothing to do" : "done")}' ;;
        apk)     awk '/^\([0-9]+\/[0-9]+\) / && $2 != "Executing" {v=tolower($2); sub(/ing$/, "ed", v); if (!(v in c)) o[++n]=v; c[v]++}
                      END{for (i=1; i<=n; i++) s=s (s ? ", " : "") c[o[i]] " " o[i]; print s ? s : "nothing to do"}' ;;
        *)       echo "done" ;;
    esac
}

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
bisect_try() { # id pm < "name version" lines -> rc 0 if healthy after installing exactly these updates
    local id=$1 pm=$2 list
    list=$(cat)
    BISECT_ROUNDS=$((BISECT_ROUNDS + 1))
    bisect_reset "$id" || return 1
    if [ -n "$list" ] && ! os_apply_subset "$id" "$pm" <<<"$list" >"$RUN_DIR/bisect.$id" 2>&1; then
        HEALTH_MSG="installing them failed: $(grep -m1 -E '^E:|Error' "$RUN_DIR/bisect.$id" || tail -n 1 "$RUN_DIR/bisect.$id")"; return 1
    fi
    health_wait "$id" "$base"
}
bisect_try_without() { # id pm names... -> rc 0 if healthy after the full update with NAMES held back
    local id=$1 pm=$2; shift 2
    BISECT_ROUNDS=$((BISECT_ROUNDS + 1))
    bisect_reset "$id" || return 1
    os_update "$id" "$pm" 1 "${HELD_NAMES:+$HELD_NAMES }$*" >"$RUN_DIR/bisect.$id" 2>&1 || { HEALTH_MSG="update without them failed"; return 1; }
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

# ---------- rehearsal: update an offline thin clone of the pre-update snapshot first (REHEARSE=1, LVM-thin or ZFS) ----------
# rh_config OLDID NEWID NAME < `pct config OLDID --snapshot SNAP` -> config for the clone: disks renamed to NEWID, no network,
# no bind mounts / devices / raw mount entries / hookscript, no autostart, tagged so updates never touch it   (pure, unit-tested)
rh_config() {
    awk -v o="$1" -v n="$2" -v name="$3" -v tp="$TAG_PREFIX" -F': ' '
        /^\[/ { exit }
        $1 ~ /^(net[0-9]+|onboot|startup|description|meta|snaptime|parent|lock|hookscript|tags|hostname|dev[0-9]+)$/ { next }
        $1 == "lxc.mount.entry" || $1 ~ /^lxc\.mount/ { next }
        $1 ~ /^mp[0-9]+$/ && $2 ~ /^\// { next }
        $1 ~ /^(rootfs|mp[0-9]+)$/ { sub("vm-" o "-disk-", "vm-" n "-disk-", $0); sub("subvol-" o "-disk-", "subvol-" n "-disk-", $0); print; next }
        { print }
        END { print "hostname: " substr(name, 1, 50) "-rehearsal"; print "onboot: 0"
              print "tags: " tp "-rehearsal;" tp "-exclude"
              print "description: pve-patchpilot rehearsal clone of CT" o " (offline; removed automatically)" }'
}
# rh_config_qemu OLDID NEWID NAME < `qm config OLDID --snapshot SNAP` -> config for a VM clone: disks renamed, no network,
# no passthrough, no cloud-init, no autostart, a new identity (smbios uuid / vmgenid are dropped)   (pure, unit-tested)
rh_config_qemu() {
    awk -v o="$1" -v n="$2" -v name="$3" -v tp="$TAG_PREFIX" -F': ' '
        /^\[/ { exit }
        $1 ~ /^(net[0-9]+|hostpci[0-9]+|usb[0-9]+|onboot|startup|description|meta|snaptime|parent|lock|hookscript|tags|name|smbios1|vmgenid|vmstate|runningmachine|runningcpu|ipconfig[0-9]+|ciuser|cipassword|citype|sshkeys|cicustom|nameserver|searchdomain)$/ { next }
        $1 ~ /^(ide|sata|scsi|virtio)[0-9]+$/ && ($2 ~ /media=cdrom/ || $2 ~ /cloudinit/) { next }
        $1 ~ /^((ide|sata|scsi|virtio)[0-9]+|efidisk0|tpmstate0)$/ { sub("vm-" o "-disk-", "vm-" n "-disk-", $0); sub("subvol-" o "-disk-", "subvol-" n "-disk-", $0); print; next }
        { print }
        END { print "name: " substr(name, 1, 50) "-rehearsal"; print "onboot: 0"
              print "tags: " tp "-rehearsal;" tp "-exclude"
              print "description: pve-patchpilot rehearsal clone of VM" o " (offline; removed automatically)" }'
}
# rh_volumes OLDID SNAP < snapshot config -> "vg/pool-lv-of-the-snapshot newname" per disk to clone (LVM-thin only)
rh_supported() { # id pm -> rc 0 if this guest can be rehearsed (containers; VMs with a running guest agent)
    local s kind name
    if [ "$(g_kind "$1")" = qemu ]; then g_agent_enabled "$1" && g_agent_up "$1" || return 1; fi
    case $2 in apt-get|dnf|yum) ;; *) return 1 ;; esac
    for s in $(guest_storages "$1"); do read -r kind name < <(storage_pool_spec "$s"); [[ $kind == lvmthin || $kind == zfs ]] || return 1; done
    [ -n "$(guest_storages "$1")" ]
}
rh_prefetch() { # id pm -> download pending updates + compose images in the real guest (nothing installed)
    case $2 in
        apt-get) gsh "$1" "apt-get $APT_OPTS -d full-upgrade" >/dev/null 2>&1 || return 1 ;;
        dnf|yum) gsh "$1" "$2 -y upgrade --downloadonly" >/dev/null 2>&1 || return 1 ;;
    esac
    local a d
    [ "${APPS_DEFER:-0}" = 1 ] && return 0   # away mode: apps are not updated
    for a in "${APPS[@]}"; do
        case $a in compose:*|immich:*|pin:*) d=$(app_dir "$a"); gsh "$1" 'cd "$1" && docker compose pull -q' "$d" >/dev/null 2>&1 ;; esac
    done
    return 0
}
# rh_clone_name OLD-ID NEW-ID VOLUME-NAME -> the clone's volume name (vm-/subvol-/base- prefixes)   (pure, unit-tested)
rh_clone_name() { sed -E "s/^((vm|subvol)-)$1-disk-/\\1$2-disk-/" <<<"$3"; }
rh_unclone() { # "lvm:VG/LV" | "zfs:DATASET"... -> remove what rh_clone created
    local v
    for v in "$@"; do
        case $v in lvm:*) lvremove -y "${v#lvm:}" >/dev/null 2>&1 ;; zfs:*) zfs destroy "${v#zfs:}" >/dev/null 2>&1 ;; esac
    done
}
rh_clone() { # id snap -> RH_ID (new guest ID) with thin clones of the snapshot's disks; rc 1 on failure (cleaned up)
    # LVM-thin: a thin snapshot of PVE's snapshot LV; ZFS: `zfs clone` of the dataset's snapshot (instant, copy-on-write)
    local id=$1 sn=$2 cfg vol st vg pool lvname newlv out n=0 created=() kind keys dir sk ds q
    kind=$(g_kind "$id")
    RH_ID=$(pvesh get /cluster/nextid 2>/dev/null) || return 1
    cfg=$("$(g_cli "$id")" config "$id" --snapshot "$sn" 2>/dev/null) || return 1
    if [ "$kind" = qemu ]; then keys='^((ide|sata|scsi|virtio)[0-9]+|efidisk0|tpmstate0)$'; dir=qemu-server
    else keys='^(rootfs|mp[0-9]+)$'; dir=lxc; fi
    while read -r vol; do
        st=${vol%%:*}; lvname=${vol#*:}
        read -r sk pool < <(storage_pool_spec "$st")
        newlv=$(rh_clone_name "$id" "$RH_ID" "$lvname")
        if [ "$sk" = zfs ]; then
            ds=$(zfs_storage_dataset "$st")
            # a container's subvol carries its size as refquota on the dataset itself: a clone would not inherit it
            q=$(zfs get -Hp -o value refquota "$ds/$lvname" 2>/dev/null); [[ $q =~ ^[1-9][0-9]*$ ]] && q="-o refquota=$q" || q=""
            # shellcheck disable=SC2086
            if [ -n "$ds" ] && out=$(zfs clone $q "$ds/$lvname@$sn" "$ds/$newlv" 2>&1); then created+=("zfs:$ds/$newlv"); n=$((n + 1))
            else log "  rehearsal: zfs clone $ds/$newlv failed: $(tail -n 1 <<<"$out")"; rh_unclone "${created[@]}"; return 1; fi
        else
            vg=${pool%%/*}
            if out=$(lvcreate -s -kn -n "$newlv" "$vg/snap_${lvname}_$sn" 2>&1); then created+=("lvm:$vg/$newlv"); n=$((n + 1))
            else log "  rehearsal: lvcreate $vg/$newlv failed: $(tail -n 1 <<<"$out")"; rh_unclone "${created[@]}"; return 1; fi
        fi
    done < <(awk -F': ' -v k="$keys" '/^\[/{exit} $1 ~ k && $2 !~ /^\// && $2 !~ /media=cdrom|cloudinit/ {split($2, a, ","); print a[1]}' <<<"$cfg")
    if [ "$kind" = qemu ]; then rh_config_qemu "$id" "$RH_ID" "$(g_name "$id")" <<<"$cfg" >"$PP_PVE_DIR/$dir/$RH_ID.conf"
    else rh_config "$id" "$RH_ID" "$(g_name "$id")" <<<"$cfg" >"$PP_PVE_DIR/$dir/$RH_ID.conf"; fi ||
        { rh_unclone "${created[@]}"; return 1; }
    log "  rehearsal: $(g_label "$RH_ID")$RH_ID = offline thin clone of $sn ($n disk(s))"
}
rh_destroy() {
    local c; c=$(g_cli "$1")
    "$c" stop "$1" >/dev/null 2>&1
    if [ "$c" = qm ]; then qm destroy "$1" --purge --destroy-unreferenced-disks 1 >/dev/null 2>&1; else pct destroy "$1" --purge >/dev/null 2>&1; fi ||
        log "  WARN: could not destroy rehearsal clone $1"
}
rh_wait() { # id -> booted (and for VMs: guest agent answering)
    local _
    wait_booted "$1" || true
    [ "$(g_kind "$1")" = qemu ] || return 0
    for _ in $(seq 1 $((BOOT_TIMEOUT / 5))); do g_agent_up "$1" && { wait_booted "$1" || true; return 0; }; sleep 5; done
    return 1
}
# rehearse ID PM SNAP -> rc 0 = the update works on the clone; rc 1 = it broke the clone (RH_REASON, RH_EVIDENCE); rc 2 = rehearsal not possible
rehearse() {
    local id=$1 pm=$2 sn=$3 r=0 out
    RH_REASON=""; RH_EVIDENCE=""
    rh_clone "$id" "$sn" || { RH_REASON="could not clone"; return 2; }
    if ! "$(g_cli "$RH_ID")" start "$RH_ID" >/dev/null 2>&1 9>&-; then rh_destroy "$RH_ID"; RH_REASON="clone did not start"; return 2; fi
    (   # subshell: the clone is judged on its own baseline, without network (no CHECKS, no web probes)
        CHECKS=(); GL=$(g_label "$RH_ID"); SIM_FAIL=0; id=$RH_ID
        rh_wait "$id" || { echo "the clone's guest agent did not come up" >"$RUN_DIR/rh.$id"; exit 2; }
        # the snapshot it was cloned from has no pin (majors.sh); without it the clone would test the held majors
        major_pin_apply "$1" "$id" || { echo "could not write the major-version pin into the clone" >"$RUN_DIR/rh.$id"; exit 2; }
        g_failed_units "$id" | sed '/^$/d' >"$RUN_DIR/base.$id"
        [ "$FINGERPRINT" = 1 ] && fp_take "$id" "" >"$RUN_DIR/fp.$id"
        # exactly the update the real guest would get (mode + quarantine holds), from the downloaded cache
        out=$(OS_OFFLINE=1 os_update "$id" "$pm" "$OS_UPDATE" "$HELD_NAMES" 2>&1) || { printf '%s\n' "$out" >"$RUN_DIR/osupdate.$id"; echo "update failed in the clone: $(grep -m1 -E '^E:|Error' <<<"$out")" >"$RUN_DIR/rh.$id"; exit 1; }
        [ "${APPS_DEFER:-0}" = 1 ] || for a in "${APPS[@]}"; do
            case $a in compose:*|immich:*|pin:*) gsh "$id" 'cd "$1" && docker compose up -d --pull never' "$(app_dir "$a")" >/dev/null 2>&1 ;; esac
        done
        # a new kernel or libc: reboot the clone too, so it is checked the way the real guest will run
        if g_reboot_needed "$id"; then g_reboot "$id" 9>&-; sleep 5; rh_wait "$id" || { echo "the clone did not come back after its reboot" >"$RUN_DIR/rh.$id"; exit 1; }; fi
        if health_wait "$id" "$RUN_DIR/base.$id"; then exit 0; fi
        echo "$HEALTH_MSG" >"$RUN_DIR/rh.$id"; exit 1
    ) || r=$?
    if [ "$r" = 2 ]; then RH_REASON=$(cat "$RUN_DIR/rh.$RH_ID" 2>/dev/null); rh_destroy "$RH_ID"; return 2; fi   # could not rehearse
    if [ "$r" = 1 ]; then
        RH_REASON=$(sed -E 's/[; ]+$//' "$RUN_DIR/rh.$RH_ID" 2>/dev/null)
        [ "${KEEP_EVIDENCE:-0}" -gt 0 ] && RH_EVIDENCE=$(GL=$(g_label "$RH_ID"); snap=$sn; collect_evidence "$RH_ID" "rehearsal-of-$GL$id" "rehearsal: $RH_REASON" 2>/dev/null)
    fi
    rh_destroy "$RH_ID"
    return "$r"
}

# patch_debt RESULTS STATE NOW DAYS -> "key<TAB>notice" per guest whose security updates have waited longer than DAYS;
# updates STATE (id<TAB>first-seen-epoch<TAB>name): added while security updates wait without being installed,
# removed once a run installs them (updated/ok)   (pure apart from STATE, unit-tested)
patch_debt() {
    python3 -I - "$@" <<'PY'
import os, shlex, sys
results, state, now, days = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
seen = {}
if os.path.exists(state):
    for l in open(state):
        f = l.rstrip("\n").split("\t")
        if len(f) >= 2 and f[1].isdigit(): seen[f[0]] = (int(f[1]), f[2] if len(f) > 2 else "")
waiting = ("notify-only", "rehearsal-failed", "rolled-back", "failed")
for line in open(results):
    try: kv = dict(p.split("=", 1) for p in shlex.split(line) if "=" in p)
    except ValueError: continue
    gid = kv.get("ct") or kv.get("vm")
    if not gid: continue
    label = ("VM" if "vm" in kv else "CT") + gid
    st, sec = kv.get("status", ""), kv.get("sec", "0")
    held = kv.get("sec_held", "0")
    if st in ("updated", "ok"):   # installed, unless some were held back (fleet quarantine): those still wait
        if not (held.isdigit() and int(held) > 0): seen.pop(label, None); continue
        sec, st = held, "held: quarantined"
    if (st in waiting or st == "held: quarantined") and sec.isdigit() and int(sec) > 0:
        first = seen.get(label, (now, ""))[0]
        seen[label] = (first, kv.get("name", ""))
        age = (now - first) // 86400
        if age >= days:
            print(f"patch-debt:{label}\t{label} {kv.get('name', '')}: {sec} security update(s) waiting for {age} days ({st}); this guest is not getting security fixes")
tmp = state + ".tmp"
with open(tmp, "w") as f:
    for k, (t, n) in sorted(seen.items()): f.write(f"{k}\t{t}\t{n}\n")
os.replace(tmp, state)
PY
}

# addr_mode [DEV] < guest config -> "dhcp" (it gets its IPv4 address by DHCP), "static", or "" (unknown, e.g. a VM
# without cloud-init ipconfig: its address is set inside the guest). With DEV (the interface of the default route, as
# the address watch records that address) and a container NIC of that name, only that NIC counts; otherwise any NIC
# with ip=dhcp makes it "dhcp" (VM interface names inside the guest can't be matched to netN).   (pure, unit-tested)
addr_mode() { awk -v dev="${1:-}" '
    /^(net|ipconfig)[0-9]+:/ { m = ($0 ~ /[ ,]ip=dhcp(,|$)/) ? "dhcp" : ($0 ~ /[ ,]ip=[0-9]/) ? "static" : ""
        if (m == "dhcp") d = 1; else if (m == "static") s = 1
        if (dev != "" && $0 ~ ("[ ,]name=" dev "(,|$)")) { hit = 1; hm = m } }
    END { if (hit) print hm; else if (d) print "dhcp"; else if (s) print "static" }'; }
# g_macs < guest config -> the guest's MAC addresses, sorted, comma-separated: tells a guest from a new one that got
# the ID of a deleted guest   (pure, unit-tested)
g_macs() { grep -E '^net[0-9]+:' | grep -oiE '([0-9a-f]{2}:){5}[0-9a-f]{2}' | tr 'a-f' 'A-F' | sort -u | paste -sd,; }

# ip_watch STATE NOW < "label<TAB>name<TAB>ip<TAB>mode<TAB>macs" lines (running guests) -> "key<TAB>notice" per guest
# whose address changed since the last run, unless its address is configured statically (then the change was deliberate).
# STATE: label<TAB>ip<TAB>last-seen<TAB>changed-epoch<TAB>previous-ip<TAB>macs; guests not seen for 90 days are dropped;
# other MACs under the same label = a new guest that reused a deleted guest's ID -> first sighting, no notice.
# A guest without an address this time (agent down, network still starting) keeps its old entry.   (pure apart from STATE)
ip_watch() {   # the program goes in with -c: stdin carries the guest lines
    python3 -I -c "$(cat <<'PY'
import os, sys, time
state, now = sys.argv[1], int(sys.argv[2])
st = {}
if os.path.exists(state):
    for l in open(state):
        f = l.rstrip("\n").split("\t")
        if len(f) >= 3 and f[2].isdigit(): st[f[0]] = (f + ["", "", ""])[:6]
for l in sys.stdin:
    f = (l.rstrip("\n").split("\t") + [""])[:5]
    if len(f[0]) == 0 or not f[2]: continue
    label, name, ip, mode, macs = f
    old = st.get(label)
    if old and old[5] and macs and old[5] != macs: old = None   # a different guest with the same ID
    changed, prev = (old[3], old[4]) if old else ("", "")
    if old and old[1] and old[1] != ip:
        changed, prev = str(now), old[1]
        where = f"{label} {name}: address changed {old[1]} -> {ip}"
        key = f"ip-change:{label}:{now}"   # one notice per change, also when it moves back to an earlier address
        if mode == "dhcp":
            print(f"{key}\t{where}. It gets its address by DHCP, so it can move again after a reboot and "
                  "links or bookmarks to it break: give it a fixed address or a DHCP reservation on the router")
        elif mode != "static":
            print(f"{key}\t{where}; links or bookmarks to it break. If it gets its address by DHCP, "
                  "give it a fixed address or a DHCP reservation on the router")
    st[label] = [label, ip, str(now), changed, prev, macs]
tmp = state + ".tmp"
with open(tmp, "w") as fh:
    for k in sorted(st):
        if now - int(st[k][2]) < 90 * 86400: fh.write("\t".join(st[k]) + "\n")
os.replace(tmp, state)
PY
)" "$@"
}

# ---------- per-guest ----------
process_guest() { # id
    local id=$1 name state pm pending sec snap="" base rc=0 out a was_running lock need avail st reason post good
    # per-guest config (subshell: does not leak)
    MODE=auto; OS_UPDATE=1; APPS=(); APPS_DEFER=0; CHECKS=(); DOCKER_HEALTH_IGNORE=""; AUTO_ROLLBACK=1; COMPOSE_PREFLIGHT_ACK=""; CANARIES=()
    HELPER_REPO=""; HELPER_VERSION_FILE=""; HELPER_ACK=""   # HELPER_ACK: the token(s) from a review notice (one per set of findings)
    GL=$(g_label "$id"); RK=${GL,,}; APP_FAILED=0; HELD=""; HELD_NAMES=""; SEC_HELD=""
    PKG_ALLOW_MAJOR=(); MAJORS=""; MAJOR_EXCLUDE=""; MAJOR_TARGETS=""; MAJOR_PIN_ERR=0; RESTARTED=""; ADVISORY_REPOS=(); FIXES=""; ADVISORIES=""; EOL=""; OS_NOTE=""
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ] && ! conf_load guest "$PP_CONF_DIR/guests.d/$id.conf"; then
        name=$(g_name "$id")
        while IFS= read -r l; do log "  ERROR: config: $l"; done <<<"$CONF_ERR"
        result "$RK=$id name=$name status=failed reason=\"config error: $(head -n 1 <<<"$CONF_ERR" | sed -E 's/^[^:]*:([0-9]+): /line \1: /' | tr -d '"\\')\""
        return
    fi
    apply_tags "$id"
    name=$(g_name "$id"); state=$(g_status "$id"); APP_LOG=""; APP_CHANGED=0
    log "== $GL$id $name ($state, mode=$MODE, os=$([ "$OS_UPDATE" = 1 ] && echo full || echo "$OS_UPDATE"))"

    if [ "$MODE" = exclude ]; then result "$RK=$id name=$name status=excluded"; return; fi
    if g_cfg "$id" | grep -qE '^template: 1'; then result "$RK=$id name=$name status=skipped reason=template"; return; fi
    if [ "$GL" = VM ] && g_cfg "$id" | is_windows; then
        notice "os-windows:$id" "VM$id $name: a Windows VM; pve-patchpilot doesn't update Windows (that's Windows Update's job), so it is skipped. Tag it $TAG_PREFIX-exclude to silence this"
        result "$RK=$id name=$name status=skipped reason=windows"; return; fi
    if is_cluster_node && is_ha_guest "$id"; then   # the HA stack would fight stop/snapshot/rollback
        notice "ha-guest:$id" "$GL$id $name is HA-managed: not updated by pve-patchpilot (update it by hand, or take it out of HA)"
        result "$RK=$id name=$name status=skipped reason=ha"; return
    fi
    if lock=$(g_cfg "$id" | awk '/^lock:/{print $2}') && [ -n "$lock" ]; then
        result "$RK=$id name=$name status=failed reason=locked($lock)"; return; fi
    if ! g_agent_enabled "$id"; then
        result "$RK=$id name=$name status=skipped reason=no-guest-agent"; return; fi
    if [ "$state" = running ] && [ "$GL" = VM ] && ! g_agent_up "$id"; then
        notice "agent-down:$id" "VM$id $name: guest agent enabled but not responding; VM skipped (install/start qemu-guest-agent)"
        result "$RK=$id name=$name status=skipped reason=agent-not-responding"; return; fi

    if [ "$state" != running ]; then
        # notify-only guests are never changed: a stopped one is not trimmed, snapshotted or started
        if [ "$MODE" = notify ]; then
            log "  notify-only and stopped: not started (pending updates can only be counted while it runs)"
            result "$RK=$id name=$name status=notify-only reason=\"stopped, not started\""; return
        fi
        if [ "$DRY_RUN" = 1 ]; then
            log "  would: snapshot, start, update OS${APPS:+ + apps}, health-check, stop"
            snap_prune "$id" "$((KEEP_SNAPSHOTS - 1))"
            result "$RK=$id name=$name status=dry-run plan=start-update-stop"; return
        fi
        trim_guest "$id"
        pools_guard "$id" || { result "$RK=$id name=$name status=failed reason=\"$THIN_MSG\""; return; }
        snap=$(snap_create "$id") || vzdump_fallback "$id" ||
            { result "$RK=$id name=$name status=failed reason=\"$FB_REASON\""; return; }
        log "  snapshot $snap"
        if ! g_start "$id"; then
            [ "$AUTO_ROLLBACK" = 1 ] && rollback "$id" "$snap" 0
            result "$RK=$id name=$name status=failed reason=start-failed snap=$snap"; return
        fi
        was_running=0
        wait_booted "$id" || log "  boot did not settle within ${BOOT_TIMEOUT}s"
        if [ "$GL" = VM ] && ! g_agent_up "$id"; then
            if [ "$AUTO_ROLLBACK" = 1 ]; then rollback "$id" "$snap" 0; else g_shutdown "$id"; fi
            result "$RK=$id name=$name status=failed reason=guest-agent-timeout snap=$snap"; return
        fi
    else
        was_running=1
    fi

    base="$RUN_DIR/base.$id"; g_failed_units "$id" | sed '/^$/d' >"$base"
    [ -s "$base" ] && log "  baseline failed units: $(tr '\n' ' ' <"$base")"
    failed_before_notice "$id" "$name" "$base"
    disk_check "$id" "$name"
    if [ "$FINGERPRINT" = 1 ]; then
        fp_take "$id" "$(g_ip "$id")" >"$RUN_DIR/fp.$id"
        log "  fingerprint: $(fp_summary "$RUN_DIR/fp.$id")"
    fi
    if [ ${#CANARIES[@]} -gt 0 ]; then
        canary_take "$id" >"$RUN_DIR/canary.$id"
        log "  data checks: $(awk -F'\t' '{printf "%s%s=%s", (NR>1?", ":""), $1, $2}' "$RUN_DIR/canary.$id")"
        while IFS=$'\t' read -r a out; do
            [[ $out == ERR* ]] && notice "canary-err:$GL$id:$a" "$GL$id $name: data check $a can't be measured (${out#ERR }), so it doesn't protect this guest's updates. Fix CANARIES in guests.d/$id.conf"
        done <"$RUN_DIR/canary.$id"
    fi
    [ "$DRY_RUN" = 1 ] || history_before "$id" "$name"
    pm=$(detect_pm "$id")
    if [ "$pm" = none ] && [ "$OS_UPDATE" != 0 ]; then
        # not "0 pending": that would report a guest that is never patched as up to date, night after night
        local osn; osn=$(os_name "$id")
        OS_NOTE="not updated: no apt, dnf/yum or apk in $osn"
        notice "os-unsupported:$GL$id" "$GL$id $name: its OS packages are NOT updated: $osn has no apt, dnf/yum or apk, the package managers pve-patchpilot supports. Snapshots, apps and health checks still run. Update the OS yourself, or tag it $TAG_PREFIX-exclude"
    fi
    release_check "$id" "$name"
    detect_unconfigured "$id"

    [ "${AWAY:-0}" = 1 ] && away_guest "$id" "$name" "$pm"

    # ---- plan / notify-only ----
    pending=0; sec=0
    if [ "$OS_UPDATE" != 0 ]; then
        read -r pending sec < <(os_pending "$id" "$pm")
        # vendor packages stay on their major version (majors.sh); apt: count again with the pin in place
        if vendor_majors "$id" "$pm" "$name"; then
            if [ "$pm" = apt-get ] && [ "$DRY_RUN" != 1 ] && [ "$MODE" != notify ]; then read -r pending sec < <(os_pending "$id" "$pm" norefresh)
            else   # dnf (and dry runs, notify-only guests: no pin): what stays is not pending; a same-major target still is
                a=$(awk -F'\t' '$1=="hold" && $5=="-"' "$RUN_DIR/majors.$id" | grep -c .)
                [[ $pending =~ ^[0-9]+$ ]] && { pending=$((pending - a)); [ "$pending" -lt 0 ] && pending=0; }
            fi
        fi
        if [ "$MAJOR_PIN_ERR" = 1 ]; then   # without the pin apt would install the vendor majors it holds back
            [ "$was_running" = 0 ] && g_shutdown "$id"   # started for this run: nothing installed yet
            result "$RK=$id name=$name status=failed reason=\"could not write the major-version pin; not updated\"${snap:+ snap=$snap}"
            return
        fi
    fi
    [[ $pending =~ ^[0-9]+$ ]] || pending=0; [[ $sec =~ ^[0-9]+$ ]] || sec=0
    if [ "$OS_UPDATE" = security ]; then
        case $pm in apt-get|dnf|yum) pending=$sec ;; none) ;; *) log "  security-only updates are not supported for $pm: doing a full update" ;; esac
    fi
    log "  pm=$pm pending=$pending security=$sec"
    # fleet quarantine: versions that broke a guest recently are held back here too; keep the pending list for bisect
    if [ -n "$(pm_family "$pm")" ] && [ "$pending" -gt 0 ] && [ "$OS_UPDATE" != 0 ]; then
        pending_pkgs "$id" "$pm" "$RUN_DIR/sim.$id" >"$RUN_DIR/pend.$id"
        if [ -n "$MAJOR_EXCLUDE" ]; then
            awk -v h=" $MAJOR_EXCLUDE " 'index(h, " " $1 " ") == 0' "$RUN_DIR/pend.$id" >"$RUN_DIR/pend.$id.tmp" && mv "$RUN_DIR/pend.$id.tmp" "$RUN_DIR/pend.$id"
        fi
        q_active "$(pm_family "$pm")" >"$RUN_DIR/qact.$id"
        if [ -s "$RUN_DIR/qact.$id" ]; then
            HELD_NAMES=$(q_match "$RUN_DIR/qact.$id" <"$RUN_DIR/pend.$id" | sort -u | paste -sd' ')
            if [ -n "$HELD_NAMES" ]; then
                HELD=$(awk -v h=" $HELD_NAMES " 'index(h, " " $1 " ") {print $1 "=" $2}' "$RUN_DIR/pend.$id" | paste -sd' ')
                log "  quarantined (broke a guest recently), held back: $HELD"
                awk -v h=" $HELD_NAMES " 'index(h, " " $1 " ") == 0' "$RUN_DIR/pend.$id" >"$RUN_DIR/pend.$id.tmp" && mv "$RUN_DIR/pend.$id.tmp" "$RUN_DIR/pend.$id"
                # held security updates still wait (sec_held= on the result line: patch debt keeps counting them)
                a=$(security_pkgs "$id" "$pm" "$RUN_DIR/sim.$id" | awk -v h=" $HELD_NAMES " 'index(h, " " $1 " ")' | sort -u | grep -c .)
                [ "$a" -gt 0 ] && SEC_HELD=$a
                # not pending: full mode, all of them; security mode counts security updates only (and os_update
                # filters the held names out of its security list itself), so the held security ones
                if [ "$OS_UPDATE" = 1 ]; then pending=$(( pending - $(wc -w <<<"$HELD_NAMES") ))
                else pending=$(( pending - a )); fi
                [ "$pending" -lt 0 ] && pending=0
            fi
        fi
    fi
    # security radar + end-of-life radar (radar.sh): what tonight's update fixes, open advisories, unsupported software
    [ "$pending" -gt 0 ] && [ "$OS_UPDATE" != 0 ] && radar_os "$id" "$name" "$pm"
    radar_apps "$id" "$name"
    radar_eol "$id" "$name"
    if [ "$DRY_RUN" = 1 ] || [ "$MODE" = notify ]; then
        for a in "${APPS[@]}"; do app_step "$id" "$name" "$a" plan; done
        out=$(outdated_report "$id") && [ -n "$out" ] && log "  old code still running: $out ($([ "$MODE" = notify ] && echo "notify-only: left as is" || echo "the real run restarts it, RESTART_OUTDATED=${RESTART_OUTDATED:-auto}"))"
        if health_once "$id" "$base"; then log "  health now: ok"; else log "  health now: $HEALTH_MSG"; fi
        if [ "$DRY_RUN" = 1 ]; then
            trim_guest "$id"
            if pools_guard "$id"; then log "  pools: $THIN_MSG"; else log "  pools: $THIN_MSG -> WOULD REFUSE"; fi
        fi
        [ "$DRY_RUN" = 1 ] && { log "  would snapshot $SNAP_PREFIX-$(date +%Y%m%d-%H%M), keep $KEEP_SNAPSHOTS"; snap_prune "$id" "$((KEEP_SNAPSHOTS - 1))"; }
        [ "$MODE" = notify ] && [ "$pending" -gt 0 ] && notice "pending:$id:$pending" "$GL$id $name: $pending package update(s) pending, $sec security (notify-only guest)"
        result "$RK=$id name=$name status=$([ "$DRY_RUN" = 1 ] && echo dry-run || echo notify-only) pkgs=$pending sec=$sec apps=\"$APP_LOG\"${HELD:+ held=\"$HELD\"}"
        return
    fi

    # ---- apply ----
    local rh_on=0
    if [ "${REHEARSE:-0}" = 1 ] && [ "$pending" -gt 0 ] && [ -n "$(approved rehearsal "$id")" ]; then
        log "  rehearsal skipped once: approved after a failed rehearsal (pve-patchpilot approve); snapshot, checks and rollback as always"
        approval_drop rehearsal "$id"
    elif [ "${REHEARSE:-0}" = 1 ] && [ "$pending" -gt 0 ] && [ -z "$snap" ] && rh_supported "$id" "$pm"; then
        if rh_prefetch "$id" "$pm"; then rh_on=1; log "  rehearsal: updates downloaded (not installed)"
        else log "  rehearsal skipped: download failed"; fi
    elif [ "${REHEARSE:-0}" = 1 ] && [ "$pending" -gt 0 ]; then log "  rehearsal not possible here (LVM-thin or ZFS, apt/dnf, VMs with a running agent only); updating directly"; fi
    if [ -z "$snap" ]; then
        trim_guest "$id"
        pools_guard "$id" || { result "$RK=$id name=$name status=failed reason=\"$THIN_MSG\""; return; }
        major_pin_remove "$id"   # the run's temporary pin (majors.sh) stays out of the restore point
        if ! snap=$(snap_create "$id"); then
            # a vzdump is a full backup (minutes, GBs), not a near-free snapshot: skip it when nothing can change
            if [ "$pending" -eq 0 ] && { [ ${#APPS[@]} -eq 0 ] || [ "${APPS_DEFER:-0}" = 1 ]; }; then
                log "  snapshot not possible, nothing to update: no vzdump backup taken"
                result "$RK=$id name=$name status=ok pkgs=0 sec=0 apps=\"\" snap=none"; return
            fi
            vzdump_fallback "$id" || { result "$RK=$id name=$name status=failed reason=\"$FB_REASON\""; return; }
        fi
        log "  snapshot $snap"
        if ! major_pin_apply "$id"; then   # (running guests only) without it apt would install the held vendor majors
            result "$RK=$id name=$name status=failed reason=\"could not restore the major-version pin after the snapshot; not updated\" snap=$snap"
            return
        fi
    fi
    if [ "$rh_on" = 1 ] && [[ $snap != *:backup/* ]]; then
        rehearse "$id" "$pm" "$snap"; a=$?
        case $a in
            0) log "  rehearsal passed: the update works on an offline clone; updating $GL$id" ;;
            1) log "  REHEARSAL FAILED ($RH_REASON): $GL$id is NOT updated"
               hold rehearsal "$id" skip-once "rehearsal:$id:$pending" "$GL$id $name: the update broke an offline clone ($RH_REASON). $GL$id was not touched; it stays on its current packages.${RH_EVIDENCE:+ Evidence: $RH_EVIDENCE}"
               [ "$was_running" = 0 ] && g_shutdown "$id"
               snap_prune "$id" "$KEEP_SNAPSHOTS"
               result "$RK=$id name=$name status=rehearsal-failed pkgs=$pending sec=$sec reason=\"$(tr -d '"' <<<"$RH_REASON")\" snap=$snap${RH_EVIDENCE:+ evidence=$RH_EVIDENCE}"
               return ;;
            *) log "  rehearsal not possible ($RH_REASON); updating directly" ;;
        esac
    fi

    pkg_list "$id" "$pm" >"$RUN_DIR/pkgs.$id"; UPD_T0=$(date +%s); UPD_RB_T=""
    if [ "$OS_UPDATE" != 0 ] && [ "$pending" -gt 0 ]; then
        out=$(os_update "$id" "$pm" "$OS_UPDATE" "$HELD_NAMES" 2>&1); a=$?
        printf '%s\n' "$out" >"$RUN_DIR/osupdate.$id"
        if [ "$a" -eq 0 ]; then
            log "  OS: $(os_update_summary "$pm" <<<"$out")"
        else rc=1; log "  OS update FAILED:"; printf '%s\n' "$out" | tail -n 15 | sed 's/^/    /'; fi
    fi
    for a in "${APPS[@]}"; do
        [ $rc -ne 0 ] || [ "${APPS_DEFER:-0}" = 1 ] && break
        app_step "$id" "$name" "$a" apply; [ $? -eq 1 ] && { rc=1; APP_FAILED=1; }
    done
    [ $rc -eq 0 ] && g_reset_stale "$id"
    # VMs are rebooted even when they were stopped, so a new kernel is health-checked before we stop them again
    if [ $rc -eq 0 ] && { [ "$was_running" = 1 ] || [ "$GL" = VM ]; } && g_reboot_needed "$id"; then
        log "  reboot required; rebooting $GL$id"; UPD_RB_T=$(date +%s); g_reboot "$id"; wait_booted "$id" || log "  boot did not settle within ${BOOT_TIMEOUT}s"
    elif [ $rc -eq 0 ] && [ "$was_running" = 1 ]; then
        restart_outdated "$id"   # services still running replaced code (outdated.sh); a guest started for its update is stopped anyway
    fi

    if [ $rc -eq 0 ] && health_wait "$id" "$base"; then
        st=ok; { [ "$pending" -gt 0 ] || [ "$APP_CHANGED" = 1 ]; } && st=updated
        [ "$was_running" = 0 ] && g_shutdown "$id"
        if [[ $snap == *:backup/* ]]; then vzdump_prune "$id" "$KEEP_SNAPSHOTS"; else snap_prune "$id" "$KEEP_SNAPSHOTS"; fi
        result "$RK=$id name=$name status=$st pkgs=$pending sec=$sec apps=\"$APP_LOG\" snap=$snap${HELD:+ held=\"$HELD\"}"
        return
    fi

    [ $rc -eq 0 ] && reason="health: $HEALTH_MSG" || reason="update step failed"
    reason=$(tr -d '"\\' <<<"$reason")   # it goes into reason="..." (CHECKS specs may contain quotes)
    local evidence="" failstate="" ex=""
    if [ "${KEEP_EVIDENCE:-0}" -gt 0 ]; then
        evidence=$(collect_evidence "$id" "$name" "$reason") && log "  evidence: $evidence" || evidence=""
    fi
    if [ "$AUTO_ROLLBACK" = 1 ] && [[ $snap != *:backup/* ]] && keep_failed_ok "$id"; then
        failstate=$(keep_failed_state "$id") && log "  kept the failed state as snapshot $failstate (pve-patchpilot inspect $id)" || failstate=""
    fi
    [ -n "$evidence" ] && ex+=" evidence=$evidence"
    [ -n "$failstate" ] && ex+=" failstate=$failstate"
    local bnote="" total applied l
    if [ "$BISECT" = 1 ] && [ "$AUTO_ROLLBACK" = 1 ] && [ "$SIM_FAIL" = 0 ] && [[ $snap != *:backup/* ]] && [ "$OS_UPDATE" = 1 ] &&
       [ -n "$(pm_family "$pm")" ] && [ "$APP_CHANGED" = 0 ] && [ "$APP_FAILED" = 0 ] && [ -s "$RUN_DIR/pend.$id" ]; then
        BISECT_FIRST_REASON=$reason
        if bisect_os "$id" "$pm"; then
            total=$(wc -l <"$RUN_DIR/pend.$id"); applied=$((total - $(wc -l <<<"$BISECT_HELD_LINES")))
            while read -r l; do
                q_add "$(pm_family "$pm")" "${l%% *}" "${l#* }" "$GL$id $name" "$BISECT_CAUSE"
                hold quarantine - "${l%% *}=${l#* }" "held:${l%% *}=${l#* }" "$GL$id $name: ${l%% *} ${l#* } breaks it ($BISECT_CAUSE). Held back on all guests for $QUARANTINE_DAYS days or until a newer version; the other $applied update(s) were applied."
            done <<<"$BISECT_HELD_LINES"
            [ -n "$evidence" ] && printf '\nbisect: %s rounds; healthy with all updates except %s\n' "$BISECT_ROUNDS" "$BISECT_HELD" >>"$evidence/summary.txt"
            [ "$was_running" = 0 ] && g_shutdown "$id"
            snap_prune "$id" "$KEEP_SNAPSHOTS"
            HELD="${HELD:+$HELD }$BISECT_HELD"
            result "$RK=$id name=$name status=updated pkgs=$applied sec=$sec apps=\"$APP_LOG\" snap=$snap held=\"$HELD\" detail=\"$applied of $total updates applied; bisect found ${BISECT_HELD} in $BISECT_ROUNDS rounds; it broke: $(tr -d '"' <<<"$BISECT_CAUSE")\"$ex"
            return
        fi
        log "  bisect: $BISECT_INFO; rolling back everything"
        bnote="; bisect: $BISECT_INFO"
    fi
    if [ "$AUTO_ROLLBACK" = 1 ]; then
        if rollback "$id" "$snap" "$was_running"; then
            post="rolled back to $snap"; good=0
            if [ "$was_running" = 1 ]; then
                wait_booted "$id"; SIM_FAIL=0
                if health_once "$id" "$base"; then post+=", healthy after rollback"; good=1; else post+=", STILL UNHEALTHY: $HEALTH_MSG"; fi
            fi
            post=$(tr -d '"\\' <<<"$post$bnote")
            [ "$good" = 1 ] && restore_prune "$id" "$snap"   # only a restore point known to be good allows pruning
            result "$RK=$id name=$name status=rolled-back reason=\"$reason\" detail=\"$post\" apps=\"$APP_LOG\"$ex"
        else
            result "$RK=$id name=$name status=failed reason=\"$reason; ROLLBACK FAILED\" snap=$snap$ex"
        fi
    else
        [ "$was_running" = 0 ] && g_shutdown "$id"
        result "$RK=$id name=$name status=failed reason=\"$reason\" detail=\"auto-rollback off; to restore: $(restore_hint "$id" "$snap")\" snap=$snap$ex"
    fi
}

# ---------- status / rollback subcommands ----------
UNIT_PREFIX=${UNIT_PREFIX:-pve-patchpilot}
# rp_parse ID SNAP_PREFIX NOTES_PREFIX < '{"snapshots": [...pvesh snapshot list...], "backups": [...storage content...]}'
# -> "snapshot|backup<TAB>name<TAB>epoch" for this tool's restore points, oldest first   (pure, unit-tested)
rp_parse() {
    python3 -I -c 'import json,re,sys
vmid,prefix,notes=sys.argv[1:4]
try: d=json.load(sys.stdin)
except Exception: sys.exit()
out=[]
for s in d.get("snapshots") or []:
    if isinstance(s,dict) and re.fullmatch(re.escape(prefix)+r"-\d{8}-\d{4}(-\d+)?", str(s.get("name",""))):
        out.append(("snapshot", s["name"], int(s.get("snaptime") or 0)))
for b in d.get("backups") or []:
    if isinstance(b,dict) and str(b.get("vmid"))==vmid and b.get("content","backup")=="backup" and str(b.get("notes","")).startswith(notes):
        out.append(("backup", b["volid"], int(b.get("ctime") or 0)))
for k,n,t in sorted(out, key=lambda x:(x[2],x[1])): print(f"{k}\t{n}\t{t}")' "$1" "$SNAP_PREFIX" "$VZDUMP_NOTES_PREFIX"
}
backup_content_json() { # -> storage content JSON of VZDUMP_STORAGE (all guests), "[]" on error
    pvesh get "/nodes/$NODE/storage/$VZDUMP_STORAGE/content" --content backup --output-format json 2>/dev/null || echo '[]'
}
# conf_snapshots < raw guest config (/etc/pve/{lxc,qemu-server}/ID.conf) -> JSON [{"name","snaptime"}]   (pure, unit-tested)
conf_snapshots() {
    python3 -I -c 'import json,re,sys
out=[]; cur=None
for line in sys.stdin:
    m=re.match(r"^\[([^\]]+)\]\s*$", line)
    if m:
        cur={"name":m.group(1),"snaptime":0}
        if cur["name"]!="pending": out.append(cur)
        continue
    m=re.match(r"^snaptime:\s*(\d+)", line)
    if m and cur is not None: cur["snaptime"]=int(m.group(1))
print(json.dumps(out))'
}
# snaps_newer NAME < conf_snapshots JSON -> snapshots taken after NAME, oldest first   (pure, unit-tested)
snaps_newer() {
    python3 -I -c 'import json,sys
try: s=json.load(sys.stdin)
except Exception: sys.exit()
t=[x["snaptime"] for x in s if x.get("name")==sys.argv[1]]
if t: print("\n".join(x["name"] for x in sorted(s, key=lambda x: x["snaptime"]) if x["snaptime"]>t[0] and x["name"]!=sys.argv[1]))' "$1"
}
restore_points() { # id [backup content JSON] -> rp_parse lines
    local snaps backups=${2:-} dir=lxc
    [ "$(g_kind "$1")" = qemu ] && dir=qemu-server
    snaps=$(conf_snapshots <"$PP_PVE_DIR/$dir/$1.conf" 2>/dev/null) || snaps='[]'
    [ -n "$backups" ] || backups=$(backup_content_json)
    printf '{"snapshots": %s, "backups": %s}' "${snaps:-[]}" "${backups:-[]}" | rp_parse "$1"
}
# status_render STATE_DIR < "id<TAB>label<TAB>name<TAB>state<TAB>newest restore point<TAB>count" lines
# (env STATUS_TIMERS: "run<TAB>next" lines) -> human-readable status   (pure, unit-tested)
status_render() {
    local py
    py=$(cat <<'PY'
import json, os, sys, time
sd = sys.argv[1]
def load(p):
    try:
        with open(p) as f: return json.load(f)
    except Exception: return None
def hm(ts): return (ts or "")[:16].replace("T", " ")
timers = dict(l.split("\t", 1) for l in os.environ.get("STATUS_TIMERS", "").splitlines() if "\t" in l)
print("Last runs:")
for run in ("guests", "stopped-guests", "host"):
    d = load(os.path.join(sd, f"last-run-{run}.json"))
    nxt = timers.get(run, "").strip()
    if d:
        c = d.get("counts") or {}
        cs = ", ".join(f"{v} {k}" for k, v in sorted(c.items(), key=lambda kv: (-kv[1], kv[0]))) or "no guests"
        line = f"  {run:<15} {hm(d.get('started'))} -> {hm(d.get('finished'))[11:]}  {cs}"
        if d.get("notices"): line += f"; {len(d['notices'])} notice(s)"
    else:
        line = f"  {run:<15} never"
    print(line + (f"   (next: {nxt})" if nxt else ""))
print()
rows = [l.rstrip("\n").split("\t") for l in sys.stdin if l.strip()]
print(f"  {'ID':<9}{'NAME':<16}{'STATE':<9}{'LAST RESULT':<12}{'WHEN':<17}{'PKGS':>5}  {'NEWEST RESTORE POINT':<34}{'#':>2}")
for r in rows:
    r += [""] * (6 - len(r))
    gid, label, name, state, rp, n = r[:6]
    d = load(os.path.join(sd, "guests", f"{gid}.json")) or {}
    res = (d.get("results") or [{}])[0]
    st = res.get("status", "never") if d else "never"
    when = hm(d.get("started")) if d else ""
    pk = res.get("pkgs", "") if d else ""
    print(f"  {label+gid:<9}{name[:15]:<16}{state:<9}{st:<12}{when:<17}{pk:>5}  {(rp or '-')[:33]:<34}{n or '0':>2}")
    why = res.get("reason") or res.get("detail") or ""
    if st in ("failed", "rolled-back") and why: print(f"  {'':<9}-> {why}")
    if st in ("failed", "rolled-back") and res.get("failstate"): print(f"  {'':<9}-> broken state kept: {res['failstate']} (pve-patchpilot inspect {gid})")
    if st in ("failed", "rolled-back") and res.get("evidence"): print(f"  {'':<9}-> evidence: {res['evidence']}")
    if res.get("held"): print(f"  {'':<9}-> held back: {res['held']}")
    if res.get("majors"): print(f"  {'':<9}-> new major waiting for your OK: {res['majors']}")
    if res.get("restarted"): print(f"  {'':<9}-> to load the updated code: {res['restarted']}")
    if res.get("fixes"): print(f"  {'':<9}-> fixed: {res['fixes']}")
    if res.get("advisories"): print(f"  {'':<9}-> open security advisories: {res['advisories']}")
    if res.get("eol"): print(f"  {'':<9}-> end of life: {res['eol']}")
g = load(os.path.join(sd, "last-run-guests.json")) or {}
if g.get("notices"):
    print("\nNotices (last guests run):")
    for n in g["notices"]: print("  - " + n)
PY
)
    python3 -I -c "$py" "$1"
}
# guest_rows NODE < /cluster/resources JSON -> "id<TAB>CT|VM<TAB>name<TAB>status" for guests on NODE, by id   (pure, unit-tested)
guest_rows() {
    python3 -I -c 'import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit()
r=[x for x in d if isinstance(x,dict) and x.get("node")==sys.argv[1] and x.get("type") in ("lxc","qemu") and not x.get("template")]
for x in sorted(r, key=lambda x:int(x["vmid"])):
    print("%s\t%s\t%s\t%s" % (x["vmid"], "VM" if x["type"]=="qemu" else "CT", x.get("name",""), x.get("status","")))' "$1"
}
cmd_status() {
    local id content rp pts=() runs=(guests stopped-guests host) units=(guests guests-stopped host) i
    case ${1:-} in -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;; "") ;; *) die "status takes no arguments" ;; esac
    content=$(backup_content_json)
    STATUS_TIMERS=$(for i in 0 1 2; do
        printf '%s\t%s\n' "${runs[i]}" "$(systemctl show -p NextElapseUSecRealtime --value "$UNIT_PREFIX-${units[i]}.timer" 2>/dev/null | sed '/^$/d')"
    done) || true
    export STATUS_TIMERS
    # one cluster query for name/state of every guest on this node (pct/qm per guest is slow)
    while IFS=$'\t' read -r id label name state; do
        mapfile -t pts < <(restore_points "$id" "$content")
        rp=""; [ ${#pts[@]} -gt 0 ] && rp=$(cut -f2 <<<"${pts[-1]}")
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$id" "$label" "$name" "$state" "$rp" "${#pts[@]}"
    done < <(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | guest_rows "$NODE") | status_render "$PP_STATE_DIR"
    i=$(cmd_held | grep -cE '^  ([0-9a-f]{6}|host) ')
    [ "$i" -gt 0 ] && printf '\n%s item(s) wait for you: pve-patchpilot held\n' "$i"
    return 0
}
# rollback_plan ID KIND TARGET WAS_RUNNING STORAGE -> the commands cmd_rollback runs, one per line   (pure, unit-tested)
rollback_plan() {
    local id=$1 kind=$2 target=$3 run=$4 st=$5 cli=pct
    [ "$GL" = VM ] && cli=qm
    if [ "$kind" = snapshot ]; then echo "$cli rollback $id $target --start $run"; return; fi
    [ "$run" = 1 ] && echo "$cli stop $id"
    if [ "$cli" = qm ]; then echo "qmrestore $target $id --force${st:+ --storage $st}"
    else echo "pct restore $id $target --force${st:+ --storage $st}"; fi
    [ "$run" = 1 ] && echo "$cli start $id"
    return 0
}
cmd_rollback() {
    local id="" target="" yes=0 pts=() p kind="" t=0 state name run st tags ans line
    while [ $# -gt 0 ]; do
        case $1 in
            --yes|-y) yes=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            -*) die "unknown rollback option: $1" ;;
            *) if [ -z "$id" ]; then id=$1; elif [ -z "$target" ]; then target=$1; else die "too many arguments"; fi ;;
        esac
        shift
    done
    [[ $id =~ ^[0-9]+$ ]] || die "usage: pve-patchpilot rollback ID [SNAPSHOT|BACKUP-VOLID] [--yes] [--dry-run]"
    g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist on this node"
    GL=$(g_label "$id"); RK=${GL,,}; name=$(g_name "$id"); state=$(g_status "$id")
    mapfile -t pts < <(restore_points "$id")
    if [ -z "$target" ]; then
        [ ${#pts[@]} -gt 0 ] || die "$GL$id has no $SNAP_PREFIX-* snapshot or pve-patchpilot backup to roll back to"
        IFS=$'\t' read -r kind target t <<<"${pts[-1]}"
    else
        for p in "${pts[@]}"; do [ "$(cut -f2 <<<"$p")" = "$target" ] && IFS=$'\t' read -r kind target t <<<"$p"; done
        if [ -z "$kind" ]; then
            if [[ $target == *:backup/* ]]; then kind=backup
            elif snapshot_names "$id" | grep -qFx -- "$target"; then kind=snapshot
            else die "$target is not a snapshot or backup of $GL$id (see: pve-patchpilot status)"; fi
            log "note: $target was not made by pve-patchpilot"
        fi
    fi
    if [ "$kind" = snapshot ]; then   # ZFS rolls a volume back to its newest snapshot only: say so before PVE fails
        local s sk sn newer dir=lxc; [ "$GL" = VM ] && dir=qemu-server
        newer=$(conf_snapshots <"$PP_PVE_DIR/$dir/$id.conf" 2>/dev/null | snaps_newer "$target")
        if [ -n "$newer" ]; then
            for s in $(guest_storages "$id"); do
                read -r sk sn < <(storage_pool_spec "$s")
                [ "$sk" = zfs ] || continue
                die "$GL$id has a disk on ZFS storage $s ($sn), where Proxmox can only roll back to the newest snapshot.
  $target has newer ones: $(paste -sd' ' <<<"$newer")
  To go back to $target, delete those first (they are lost): $(sed "s|^|$(g_cli "$id") delsnapshot $id |" <<<"$newer" | paste -sd';' | sed 's/;/; /g')
  or roll back to the newest one: pve-patchpilot rollback $id $(tail -n 1 <<<"$newer")"
            done
        fi
    fi
    run=0; [ "$state" = running ] && run=1
    st=""; [ "$kind" = backup ] && st=$(g_cfg "$id" | sed -nE 's/^(rootfs|scsi0|virtio0|sata0|ide0): ([^:,]+):.*/\2/p' | head -n 1)
    echo "$GL$id $name ($state)"
    echo "  roll back to: $target ($kind$([ "$t" -gt 0 ] && date -d "@$t" '+, taken %F %H:%M'))"
    echo "  everything written to $GL$id since then is lost, including app data (uploads, databases)."
    [ "$kind" = backup ] && echo "  a restore replaces the whole disk: all snapshots of $GL$id are deleted too."
    echo "  commands:"; rollback_plan "$id" "$kind" "$target" "$run" "$st" | sed 's/^/    /'
    [ "$DRY_RUN" = 1 ] && { echo "  (dry-run: nothing done)"; return 0; }
    if [ "$yes" != 1 ]; then
        [ -t 0 ] || die "no terminal to confirm on; add --yes"
        read -r -p "Type the guest ID ($id) to roll back: " ans
        [ "$ans" = "$id" ] || { echo "aborted"; return 1; }
    fi
    take_lock 0
    log "manual rollback: $GL$id $name -> $target ($kind)"
    while IFS= read -r line; do
        log "  run: $line"
        # shellcheck disable=SC2086
        lvm_quiet $line 9>&- || { log "ERROR: '$line' failed; $GL$id may need attention"; return 1; }
    done < <(rollback_plan "$id" "$kind" "$target" "$run" "$st")
    log "manual rollback done: $GL$id is now $(g_status "$id")"
    gui_update "$id" "$RK=$id name=$name status=rolled-back reason=\"rolled back by hand to $target\""
    tags=$(g_cfg "$id" | sed -n 's/^tags: //p')
    case ";$tags;" in
        *";$TAG_PREFIX-exclude;"*) ;;
        *) echo "Note: the next nightly run updates $GL$id again. To hold it: $(g_cli "$id") set $id --tags \"${tags:+$tags;}$TAG_PREFIX-exclude\"" ;;
    esac
}

# ---------- main ----------
# inspect_strip KIND < guest config -> comma list of keys to delete from an inspection clone: all network devices,
# bind mounts (they'd share host data with production), passed-through devices   (pure, unit-tested)
inspect_strip() {
    awk -v k="$1" -F': ' '/^\[/{exit}
        $1 ~ /^net[0-9]+$/ { print $1 }
        k == "lxc" && $1 ~ /^mp[0-9]+$/ && $2 ~ /^\// { print $1 }
        k == "lxc" && $1 ~ /^dev[0-9]+$/ { print $1 }
        k == "qemu" && $1 ~ /^(hostpci|usb|serial|parallel)[0-9]+$/ { print $1 }' | paste -sd,
}
cmd_inspect() { # ID [FAILED-SNAPSHOT] [--yes] [--dry-run]
    local id="" target="" yes=0 newid kind cli name strip size ans s cmds=()
    while [ $# -gt 0 ]; do
        case $1 in
            --yes|-y) yes=1 ;;
            --dry-run) DRY_RUN=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            -*) die "unknown inspect option: $1" ;;
            *) if [ -z "$id" ]; then id=$1; elif [ -z "$target" ]; then target=$1; else die "too many arguments"; fi ;;
        esac
        shift
    done
    [[ $id =~ ^[0-9]+$ ]] || die "usage: pve-patchpilot inspect ID [FAILED-SNAPSHOT] [--yes] [--dry-run]"
    g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist on this node"
    kind=$(g_kind "$id"); cli=$(g_cli "$id"); GL=$(g_label "$id"); name=$(g_name "$id")
    if [ -z "$target" ]; then
        target=$(failed_snaps "$id" | tail -n 1)
        [ -n "$target" ] || die "$GL$id has no $SNAP_PREFIX-failed-* snapshot (kept when an update fails on LVM-thin storage)"
    else
        snapshot_names "$id" | grep -qFx -- "$target" || die "$GL$id has no snapshot $target"
    fi
    newid=$(pvesh get /cluster/nextid 2>/dev/null) || die "could not get a free guest ID"
    strip=$(g_cfg "$id" | inspect_strip "$kind")
    size=$(g_cfg "$id" | cfg_disk_gb)
    if [ "$kind" = qemu ]; then
        cmds=("qm clone $id $newid --snapname $target --full 1 --name $name-inspect")
    else
        cmds=("pct clone $id $newid --snapname $target --full 1 --hostname $name-inspect")
    fi
    cmds+=("$cli set $newid --onboot 0 --tags $TAG_PREFIX-inspect;$TAG_PREFIX-exclude${strip:+ --delete $strip}")
    echo "$GL$id $name: copy the failed state $target into a new $GL$newid ($name-inspect)"
    echo "  full copy of the disks (~${size} GB, same storage), not started; removed from the copy: ${strip:-nothing}"
    echo "  tagged $TAG_PREFIX-inspect + $TAG_PREFIX-exclude, so updates never touch it. Production is not affected."
    echo "  commands:"; printf '    %s\n' "${cmds[@]}"
    [ "$DRY_RUN" = 1 ] && { echo "  (dry-run: nothing done)"; return 0; }
    if [ "$yes" != 1 ]; then
        [ -t 0 ] || die "no terminal to confirm on; add --yes"
        read -r -p "Type the guest ID ($id) to create the copy: " ans
        [ "$ans" = "$id" ] || { echo "aborted"; return 1; }
    fi
    log "inspect: $GL$id $target -> $GL$newid"
    for s in "${cmds[@]}"; do
        log "  run: $s"
        # shellcheck disable=SC2086
        lvm_quiet $s || { log "ERROR: '$s' failed"; return 1; }
    done
    echo "Done. $GL$newid is the broken state of $GL$id, without network."
    if [ "$kind" = qemu ]; then echo "  look:   qm start $newid, then its console in the GUI"; echo "  remove: qm destroy $newid --purge"
    else echo "  look:   pct start $newid && pct enter $newid"; echo "  remove: pct destroy $newid --purge"; fi
}

# q_render < quarantine.tsv (pure, unit-tested) -> human-readable list (NOW, DAYS from the environment)
q_render() {
    awk -F'\t' -v now="${NOW:-$(date +%s)}" -v days="$QUARANTINE_DAYS" '
        { left = int(($4 + days * 86400 - now) / 86400); if (left < 0) next
          printf "  %-28s %-26s %-6s %3d days left  %s: %s\n", $2, $3, $1, left, $5, $6; n++ }
        END { if (!n) print "  (nothing quarantined)" }'
}
cmd_quarantine() { # [list] | release NAME[=VERSION]|--all
    local f; f=$(q_file)
    case ${1:-list} in
        list) echo "Held back on all guests (a version that broke a guest; QUARANTINE_DAYS=$QUARANTINE_DAYS):"; if [ -r "$f" ]; then q_render <"$f"; else echo "  (nothing quarantined)"; fi ;;
        release)
            [ -n "${2:-}" ] || die "usage: pve-patchpilot quarantine release NAME[=VERSION] | --all"
            [ -s "$f" ] || { echo "nothing quarantined"; return 0; }
            take_lock 0
            if [ "$2" = --all ]; then : >"$f"; echo "released everything"
            else
                local rname=${2%%=*} rver=""; [[ $2 == *=* ]] && rver=${2#*=}
                awk -F'\t' -v n="$rname" -v v="$rver" '!($2 == n && (v == "" || $3 == v))' "$f" >"$f.tmp" && mv "$f.tmp" "$f"
                echo "released $2 (the next run installs it again)"; log "quarantine: released $2"
            fi ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0" ;;
        *) die "usage: pve-patchpilot quarantine [list | release NAME[=VERSION] | release --all]" ;;
    esac
}

main() {
    case ${1:-} in
        status)   shift; cmd_status "$@"; exit ;;
        rollback) shift; cmd_rollback "$@"; exit ;;
        inspect)  shift; cmd_inspect "$@"; exit ;;
        quarantine) shift; cmd_quarantine "$@"; exit ;;
        space)    shift; cmd_space "$@"; exit ;;
        away)     shift; cmd_away "$@"; exit ;;
        links)    shift; cmd_links "$@"; exit ;;
        history)  shift; cmd_history "$@"; exit ;;
        backups)  shift; cmd_backups "$@"; exit ;;
        restore-drill) shift; cmd_drill "$@"; exit ;;
        digest)   shift; cmd_digest "$@"; exit ;;
        held)     shift; cmd_held "$@"; exit ;;
        approve)  shift; cmd_approve "$@"; exit ;;
        snooze)   shift; cmd_snooze "$@"; exit ;;
        listen)   shift; cmd_listen "$@"; exit ;;
    esac
    while [ $# -gt 0 ]; do
        case $1 in
            --dry-run) DRY_RUN=1 ;;
            --guest) SEL_GUEST+="${SEL_GUEST:+ }${2:?--guest needs an ID}"; shift ;;
            --stopped) STOPPED_RUN=1 ;;
            --simulate-health-failure) SIM_FAIL=1 ;;
            --allow-cluster) ALLOW_CLUSTER=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
            *) die "unknown argument: $1" ;;
        esac
        shift
    done
    [ "$SIM_FAIL" = 1 ] && [ -z "$SEL_GUEST" ] && die "--simulate-health-failure requires --guest"
    cluster_guard || exit 3

    if [ "$DRY_RUN" = 1 ]; then take_lock 0; else take_lock "$LOCK_WAIT_GUESTS"; fi
    outbox_flush   # notifications the server didn't take last time
    RUN_DIR=$(mktemp -d /run/pve-patchpilot.XXXXXX)
    trap 'rm -rf "$RUN_DIR"' EXIT
    : >"$RUN_DIR/results"; : >"$RUN_DIR/notices"
    local started id st all=() sel=() label ping=""
    started=$(date +%FT%T%z)

    mapfile -t all < <(all_guest_ids)
    if [ -n "$SEL_GUEST" ]; then
        # shellcheck disable=SC2086  # a space-separated list of IDs
        sel_guests $SEL_GUEST
    else
        for id in "${all[@]}"; do
            st=$(g_status "$id")
            if [ "$STOPPED_RUN" = 1 ]; then [ "$st" = stopped ] && sel+=("$id")
            else [ "$st" = running ] && sel+=("$id"); fi
        done
        [ ${#sel[@]} -gt 0 ] && mapfile -t sel < <(order_guests "${sel[@]}")
    fi

    label=$([ "$STOPPED_RUN" = 1 ] && echo stopped-guests || echo guests)
    [ -z "$SEL_GUEST" ] && away_welcome_if_due
    AWAY=0
    if away_active; then AWAY=1; log "away mode until $AWAY_TO: security updates only, app updates wait, only problems notify"; fi
    [ "$DRY_RUN" = 1 ] || q_prune
    NEXT_RUN=$(systemctl show -p NextElapseUSecRealtime --value "$UNIT_PREFIX-$([ "$STOPPED_RUN" = 1 ] && echo guests-stopped || echo guests).timer" 2>/dev/null |
               sed '/^$/d; s/:[0-9][0-9] [A-Z]*$//')
    if [ -z "$SEL_GUEST" ]; then ping=$([ "$STOPPED_RUN" = 1 ] && echo "$PING_URL_STOPPED" || echo "$PING_URL"); fi
    log "pve-patchpilot guests start: run=$label dry_run=$DRY_RUN guests=${sel[*]:-none}"
    ping_send "$ping" start "pve-patchpilot $label started"
    [ ${#sel[@]} -gt 0 ] && log "order-last: $(expand_order_last)"
    [ "${#sel[@]}" -eq 0 ] && log "no guests selected"

    for id in "${sel[@]}"; do
        ( process_guest "$id" )
        major_pin_remove "$id"
        [ -e "$RUN_DIR/histpending.$id" ] &&
            history_after "$id" "$(grep -E "^(ct|vm)=$id " "$RUN_DIR/results" | tail -n 1 | grep -oE 'status=[a-z-]+' | cut -d= -f2)"
    done

    # ---------- address watch: a guest whose address moved (DHCP after a reboot) breaks links and bookmarks ----------
    if [ "$DRY_RUN" != 1 ] && [ "$STOPPED_RUN" != 1 ] && [ -z "$SEL_GUEST" ] && [ "$IP_WATCH" = 1 ]; then
        local route dev
        for id in "${sel[@]}"; do
            # same decision as the run itself: excluded (tag or guests.d MODE=exclude), templates, VMs without a
            # working agent -> nothing is run inside them
            grep -qE "^(ct|vm)=$id .*status=(excluded|skipped)( |$)" "$RUN_DIR/results" && continue
            [ "$(g_status "$id")" = running ] || continue
            # a hanging exec must not hold up the summary and the dead-man's-switch ping
            route=$(GUEST_CMD_TIMEOUT=20 gsh "$id" 'ip -4 -o route get 1.1.1.1 2>/dev/null')
            dev=$(sed -n 's/.* dev \([^ ]*\).*/\1/p' <<<"$route")
            printf '%s\t%s\t%s\t%s\t%s\n' "$(g_label "$id")$id" "$(g_name "$id")" "$(sed -n 's/.* src \([0-9.]*\).*/\1/p' <<<"$route")" \
                "$(g_cfg "$id" | addr_mode "$dev")" "$(g_cfg "$id" | g_macs)"
        done | ip_watch "$PP_STATE_DIR/addresses.tsv" "$(date +%s)" >"$RUN_DIR/ipw"
        while IFS=$'\t' read -r key text; do [ -n "$key" ] && notice "$key" "$text"; done <"$RUN_DIR/ipw"
    fi
    # ---------- end of life: the host's own Proxmox VE and Debian release ----------
    if [ "$STOPPED_RUN" != 1 ] && [ -z "$SEL_GUEST" ]; then
        GL="" radar_eol host "$(hostname)" "$(host_eol_lines)"
    fi
    # ---------- broken links: config references to LAN addresses that stopped answering (after the address watch) ----------
    if [ "$DRY_RUN" != 1 ] && [ "$STOPPED_RUN" != 1 ] && [ -z "$SEL_GUEST" ] && [ "${LINK_CHECK:-1}" = 1 ]; then
        local lk=()
        for id in "${sel[@]}"; do
            grep -qE "^(ct|vm)=$id .*status=(excluded|skipped)( |$)" "$RUN_DIR/results" || lk+=("$id")
        done
        [ ${#lk[@]} -gt 0 ] && link_watch "${lk[@]}"
    fi

    # ---------- monthly restore drills (RESTORE_DRILL=1) ----------
    [ "$STOPPED_RUN" = 1 ] && [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ] && drill_monthly

    # ---------- space: pool history + forecast; optional snapshot budget ----------
    if [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ]; then pool_history_add; pool_forecast_notices; fi
    [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ] && snap_budget_prune

    # ---------- patch debt: security updates that keep waiting on guests that aren't updated ----------
    if [ "$DRY_RUN" != 1 ]; then
        patch_debt "$RUN_DIR/results" "$PP_STATE_DIR/patch-debt.tsv" "$(date +%s)" "$PATCH_DEBT_DAYS" >"$RUN_DIR/debt"
        while IFS=$'\t' read -r key text; do [ -n "$key" ] && notice "$key" "$text"; done <"$RUN_DIR/debt"
    fi

    held_merge   # what waits for you now (pve-patchpilot held)

    # ---------- summary ----------
    local up rb fl okc title body prio tags l
    n() { grep -c "status=$1" "$RUN_DIR/results"; }
    up=$(n updated); rb=$(n rolled-back); fl=$(n failed); okc=$(n ok); rf=$(n rehearsal-failed)
    title="pve $label: $up updated"
    [ "$rf" -gt 0 ] && title+=", $rf HELD (rehearsal failed)"
    [ "$rb" -gt 0 ] && title+=", $rb ROLLED BACK"
    [ "$fl" -gt 0 ] && title+=", $fl FAILED"
    [ "$DRY_RUN" = 1 ] && title="[dry-run] $title"
    body=$(sed -E 's/^ct=([0-9]+) name=([^ ]+) /CT\1 \2: /; s/^vm=([0-9]+) name=([^ ]+) /VM\1 \2: /' "$RUN_DIR/results")
    [ -s "$RUN_DIR/notices" ] && body+=$'\n\nNotices:\n'$(cat "$RUN_DIR/notices")
    if [ $((rb + fl + rf)) -gt 0 ]; then prio=high; tags=rotating_light
    elif [ "$up" -gt 0 ] || [ -s "$RUN_DIR/notices" ]; then prio=default; tags=package
    else prio=low; tags=white_check_mark; fi
    log "SUMMARY $title (ok=$okc)"
    [ -z "$SEL_GUEST" ] && metrics_write "$label" "$RUN_DIR/results"
    while IFS= read -r l; do log "$l"; done < <(thin_provision_lines)
    # failed/rolled-back/held guests: what went wrong goes along as an attachment (ntfy, NOTIFY_ATTACH=1)
    local att=""
    [ $((rb + fl + rf)) -gt 0 ] && [ "${NOTIFY_ATTACH:-1}" = 1 ] && failure_details "$RUN_DIR/results" "$RUN_DIR/details.txt" &&
        att=$RUN_DIR/details.txt
    run_notify "$title" "$prio" "$tags" "$body" "$att"
    if [ "$DRY_RUN" != 1 ] && [ -z "$SEL_GUEST" ]; then
        status_json "$PP_STATE_DIR/last-run-$label.json" "$label" "$started" "$RUN_DIR/results" "$RUN_DIR/notices" ||
            log "WARN: could not write status json"
    fi
    ping_send "$ping" "$([ $((rb + fl)) -eq 0 ] && echo success || echo fail)" "$title"$'\n'"$body"
    [ $((rb + fl)) -eq 0 ]
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
