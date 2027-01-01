# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# gexec.sh -- functions only, sourced by guests.sh: running commands in guests (pct exec / the QEMU guest agent), the Podman shim, guest state.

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
    # The lock fd (9) is closed too: pct exec hands open files on to the command in the container, and a program that it
    # leaves running (`podman start`: conmon) would hold the lock for as long as it runs. Every later run would give up.
    local id=$1 script=$2; shift 2
    [[ $script == *docker* ]] && script=$PODMAN_SHIM_SH$script
    if [ "$(g_kind "$id")" = qemu ]; then gsh_qm "$id" "$script" "$@"; return; fi
    timeout --kill-after=30 "$GUEST_CMD_TIMEOUT" pct exec "$id" -- env "${GSH_ENV[@]}" \
        "${GSH_SHELL:-sh}" -c "$script" sh "$@" </dev/null 9>&-
}
# gsh_qm -- VM variant via the QEMU guest agent. `qm guest exec` exits 0 even when the command fails and, with its
# default --timeout 30, returns early while the command keeps running. So: --timeout 0, the time limit enforced by
# coreutils timeout *inside* the guest, and stdout/stderr/exit code taken from the JSON (qm_exec_unwrap).
gsh_qm() {
    local id=$1 script=$2 out; shift 2   # (gsh already added the Podman shim)
    out=$(timeout --kill-after=30 "$((GUEST_CMD_TIMEOUT + 60))" qm guest exec "$id" --timeout 0 -- \
        timeout --kill-after=30 "$GUEST_CMD_TIMEOUT" env "${GSH_ENV[@]}" "${GSH_SHELL:-sh}" -c "$script" sh "$@" </dev/null 2>&1 9>&-) ||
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
g_restarted() { [ -z "${RUN_DIR:-}" ] || : >"$RUN_DIR/restarted.$1"; }   # since its fingerprint (gone_ok)
g_reboot()   { g_restarted "$1"; "$(g_cli "$1")" reboot "$1" 9>&-; }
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
# Rootless containers run as systemd user units: failed ones of users with lingering count too, as USER:unit.
GUEST_FAILED_SH='if command -v systemctl >/dev/null 2>&1; then systemctl --failed --plain --no-legend --no-pager 2>/dev/null
    for l in /var/lib/systemd/linger/*; do
        [ -e "$l" ] || continue; u=${l##*/}; uid=$(id -u "$u" 2>/dev/null) || continue; [ -S "/run/user/$uid/bus" ] || continue
        (cd / && runuser -u "$u" -- env XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
            systemctl --user --failed --plain --no-legend --no-pager 2>/dev/null) | sed "s|^|$u:|"
    done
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

# test_guests -> IDs of this node's test guests (testfirst.sh): the tag <TAG_PREFIX>-test, or listed in TEST_GUESTS.
# From the config files, all in one go: `pct config` takes half a second per guest.
test_guests() {
    local f=("$PP_PVE_DIR"/lxc/*.conf "$PP_PVE_DIR"/qemu-server/*.conf) l=()
    for f in "${f[@]}"; do [ -r "$f" ] && l+=("$f"); done
    [ ${#l[@]} -gt 0 ] || return 0
    awk -v t="$TAG_PREFIX-test" -v ids=" ${TEST_GUESTS//,/ } " '
        FNR == 1 {id = FILENAME; sub(/.*\//, "", id); sub(/\.conf$/, "", id); snap = 0; if (index(ids, " " id " ")) T[id] = 1}
        /^\[/ {snap = 1}
        !snap && /^tags:/ {n = split(substr($0, 6), a, /[;, ]+/); for (i = 1; i <= n; i++) if (a[i] == t) T[id] = 1}
        END {for (id in T) print id}' "${l[@]}" | sort -n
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

# order_guests ID... -> test guests (testfirst.sh), the others ascending, then tagged <prefix>-last, then ORDER_LAST (in that order)
order_guests() {
    local id l first=() normal=() tagged=() last=() ol tg
    ol=" $(expand_order_last) "; tg=" $(test_guests | paste -sd' ') "
    for id in "$@"; do
        if [[ $ol == *" $id "* ]]; then continue
        elif g_tags "$id" | finds -x "$TAG_PREFIX-last"; then tagged+=("$id")
        elif [[ $tg == *" $id "* ]]; then first+=("$id")
        else normal+=("$id"); fi
    done
    for l in $ol; do [[ " $* " == *" $l "* ]] && last+=("$l"); done
    printf '%s\n' "${first[@]}" "${normal[@]}" "${tagged[@]}" "${last[@]}" | sed '/^$/d'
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
    while snap_list "$id" | finds -x "$name"; do name="$base-$n"; n=$((n + 1)); done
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
