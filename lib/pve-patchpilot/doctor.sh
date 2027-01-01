#!/bin/bash
# pve-patchpilot doctor -- check this host's setup and say exactly what to fix. Changes nothing.
#
#   pve-patchpilot doctor [--guest ID]... [--send-test]
#   pve-patchpilot doctor --report
#
#   --report     : print a summary of this setup to paste into a bug report: versions, boot type, root filesystem,
#                  storage TYPES, guest OS families and which features are on. Only categories and counts: no host or
#                  guest names, IDs, addresses, storage names, URLs or tokens. Read it before you paste it.
#   --guest ID   : only check these guests (repeatable); default: every guest on this node
#   --send-test  : also send one low-priority test notification through the configured backends
#
# Exit code: 0 all good, 1 warnings, 2 problems (something will not work as intended).
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
PP_LIB_DIR=${PP_LIB_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}
PP_CONF_DIR=${PP_CONF_DIR:-/etc/pve-patchpilot}

N_OK=0 N_WARN=0 N_BAD=0
section() { printf '\n%s\n' "$1"; }
ok()   { N_OK=$((N_OK + 1));   printf '  ✓ %s\n' "$1"; }
warn() { N_WARN=$((N_WARN + 1)); printf '  ! %s\n' "$1"; [ -n "${2:-}" ] && printf '      fix: %s\n' "$2"; return 0; }
bad()  { N_BAD=$((N_BAD + 1));  printf '  ✗ %s\n' "$1"; [ -n "${2:-}" ] && printf '      fix: %s\n' "$2"; return 0; }
info() { printf '  · %s\n' "$1"; }

# ---- pure helpers (unit-tested) ----
# ntfy_base URL -> scheme://host[:port] (where /v1/health lives)
ntfy_base() { sed -E 's#^([a-z]+://[^/]+).*#\1#' <<<"$1"; }
# doctor_verdict OK WARN BAD -> summary line; rc 0/1/2
doctor_verdict() {
    local v="all good"; [ "$2" -gt 0 ] && v="works, with warnings"; [ "$3" -gt 0 ] && v="needs fixing"
    printf 'Result: %s ok, %s warning(s), %s problem(s): %s\n' "$1" "$2" "$3" "$v"
    [ "$3" -gt 0 ] && return 2; [ "$2" -gt 0 ] && return 1; return 0
}
# tally < one item per line -> "a ×2, b ×1" (most first, then by name; empty lines skipped)   (pure, unit-tested)
tally() { sed '/^$/d' | sort | uniq -c | sort -k1,1nr -k2 | awk '{n=$1; $1=""; sub(/^ /,""); printf "%s%s ×%d", (NR>1?", ":""), $0, n}'; }
# guest_os_family KIND < guest config -> a family word for the report: the container's ostype, "linux"/"windows"/"other"
# for VMs (PVE's own ostype values; nothing the user named)   (pure, unit-tested)
guest_os_family() {
    awk -v k="$1" -F': ' '$1=="ostype" {o=$2} END {
        if (k == "lxc") { print (o == "" ? "unknown" : o); exit }
        if (o ~ /^l(24|26)$/) print "linux"; else if (o ~ /^(win|w2k|wxp|wvista)/) print "windows"; else if (o == "") print "unknown"; else print "other" }'
}
# age_days ISO-TIMESTAMP -> whole days since then ("" if unparsable)
age_days() { local t; t=$(date -d "$1" +%s 2>/dev/null) || return 0; echo $(( ($(date +%s) - t) / 86400 )); }

doctor_main() {
    local sel=() send=0 report=0 id st kind d f s t u n
    while [ $# -gt 0 ]; do
        case $1 in
            --guest) sel+=("${2:?--guest needs an ID}"); shift ;;
            --send-test) send=1 ;;
            --report) report=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            *) echo "unknown argument: $1" >&2; return 64 ;;
        esac
        shift
    done

    echo "pve-patchpilot doctor -- $(hostname) -- $(date '+%F %H:%M')"
    # the config first: everything else reads it, and a broken one stops every run
    section "Configuration ($PP_CONF_DIR)"
    if out=$(python3 -I "$PP_LIB_DIR/ppconf.py" --check "$PP_CONF_DIR" 2>&1); then
        ok "config files parse ($(grep -c '^ok' <<<"$out") file(s); defaults apply where missing)"
    else
        bad "config errors -- every run stops until they are fixed:" "edit the lines below (pve-patchpilot check-config)"
        grep -E '^ +/' <<<"$out" | sed 's/^ */      /'
        echo; doctor_verdict "$N_OK" "$N_WARN" "$N_BAD"; return $?
    fi
    # shellcheck source=/dev/null
    . "$PP_LIB_DIR/hostchecks.sh"
    . "$PP_LIB_DIR/hostnet.sh"
    . "$PP_LIB_DIR/guests.sh"   # functions + common.sh (config loaded); main() is guarded
    . "$PP_LIB_DIR/hosthw.sh"
    PP_TAG=pve-patchpilot-doctor
    [ "$report" = 1 ] && { doctor_report; return 0; }

    section "Host"
    [ "$(id -u)" = 0 ] && ok "running as root" || bad "not running as root" "run as root on the PVE host"
    case $PRODUCT in
        pve)
            pv=$(pveversion | head -n 1); pm=$(pve_major "$pv")
            if [ -n "$pm" ] && [ "$pm" -lt 9 ]; then warn "$pv: Proxmox VE $pm is not supported (PVE 9 only)" "upgrade the host to PVE 9 (Proxmox's upgrade guide)"
            else ok "$pv"; fi ;;
        pbs|pmg)
            local need; need=$([ "$PRODUCT" = pbs ] && echo 4 || echo 9)
            if [ "$(product_major)" -lt "$need" ] 2>/dev/null; then warn "$(product_info name) $(product_version | cut -d' ' -f2) is not supported ($need.x only)" "upgrade it (Proxmox's upgrade guide)"
            else ok "$(product_info name) $(product_version | cut -d' ' -f2): the host routine only (weekly upgrade, root snapshot, kernel trial, check after boot); no guests here"; fi
            if [ "$PRODUCT" = pbs ]; then info "datastores: $(proxmox-backup-manager datastore list --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: print(", ".join(d["name"] + " (" + d.get("path", "?") + ")" for d in json.load(sys.stdin)) or "none")
except Exception: print("?")')"
            else info "mail queue: $(postqueue -p 2>/dev/null | tail -n 1)"; fi ;;
        *) bad "not a Proxmox VE, Backup Server or Mail Gateway host (no pveversion, proxmox-backup-manager or pmgversion)" ;;
    esac
    if is_cluster_node; then
        if [ "$ALLOW_CLUSTER" = 1 ]; then
            ok "cluster node, per-node mode (ALLOW_CLUSTER=1): only this node's guests are updated"
            q=$(pvecm status 2>/dev/null | quorum_spare); read -r qv qt qq ql <<<"$q"
            if [ "$qv" = ok ]; then ok "quorum survives this node rebooting ($qt votes, $qq needed, this node $ql)"
            else warn "host reboots are deferred: the cluster would lose quorum without this node ($qt votes, $qq needed, this node $ql)" "add a node or a QDevice (pvecm qdevice setup)"; fi
            hag=$(ha_guest_ids 2>/dev/null <"$PP_PVE_DIR/ha/resources.cfg" | paste -sd' ')
            [ -n "$hag" ] && info "HA-managed guests are skipped: $hag"
            has=$(ha-manager status 2>/dev/null | ha_started_on "$NODE")
            if [ -n "$has" ] && ! ha_migrates_on_shutdown 2>/dev/null <"$PP_PVE_DIR/datacenter.cfg"; then
                warn "host reboots are deferred while HA resources run here ($has)" "datacenter.cfg: ha: shutdown_policy=migrate"; fi
            if [ -r "$(CLUSTER_LOCK_DIR)/owner" ]; then info "cluster reboot lock held by: $(cut -d' ' -f1 "$(CLUSTER_LOCK_DIR)/owner")"; fi
        else bad "cluster node: every run refuses (exit 3)" "per-node mode: ALLOW_CLUSTER=1 (docs/cluster.md)"; fi
    else ok "single node (not in a cluster)"; fi
    for t in curl:curl python3:python3 dig:bind9-dnsutils nc:netcat-openbsd; do
        command -v "${t%%:*}" >/dev/null && continue
        case ${t%%:*} in
            dig|nc) warn "${t%%:*} missing: \"${t%%:*}\" health checks (CHECKS=\"dns:...\"/\"tcp:...\") always fail" "apt install ${t#*:}" ;;
            *) bad "${t%%:*} missing" "apt install ${t#*:}" ;;
        esac
    done
    doctor_snap_room
    if [ -r "$PP_STATE_DIR/kernel-trial.conf" ]; then ok "kernel trial set up: new kernels boot once first ($(if grep -q '^BACKEND=.sdboot' "$PP_STATE_DIR/kernel-trial.conf"; then echo "systemd-boot one-shot"; elif grep -q '^BACKEND=.pbtgrub' "$PP_STATE_DIR/kernel-trial.conf"; then echo "GRUB next_entry"; elif grep -q '^BACKEND=.efigrub' "$PP_STATE_DIR/kernel-trial.conf"; then echo "one-time GRUB entry"; else sed -n 's/^BOOTNUM=//p' "$PP_STATE_DIR/kernel-trial.conf" | tr -d "\"'" | sed 's/^/UEFI Boot/'; fi))"
    elif [ -d /sys/firmware/efi ] || { [ -s /etc/kernel/proxmox-boot-uuids ] && proxmox-boot-tool status 2>/dev/null | finds 'configured with: grub'; }; then info "kernel trial not set up (pve-patchpilot host --setup-kernel-trial): a new kernel becomes the default right away"; fi
    [ -r "$PP_STATE_DIR/kernel-held" ] && warn "kernel $(cut -d' ' -f1 "$PP_STATE_DIR/kernel-held") failed its trial boot and is held back" "wait for a newer kernel, or remove $PP_STATE_DIR/kernel-held to try it again"
    s=$(proxmox-boot-tool kernel list 2>/dev/null | pinned_kernel)   # (a trial's own pin is not the admin's)
    if [ -n "$s" ] && ! grep -qsE "^OWN_PIN=.?[0-9]" "$PP_STATE_DIR/kernel-trial.conf"; then
        d=$(ls /boot/vmlinuz-*-pve 2>/dev/null | sed 's|.*/vmlinuz-||' | sort -V | tail -n 1)
        if [ -n "$d" ] && [ "$d" != "$s" ] && [ "$(printf '%s\n%s\n' "$s" "$d" | sort -V | tail -n 1)" = "$d" ]; then
            warn "kernel $s is pinned: $d is installed but not used, nor are the security fixes in it" "when the reason for the pin is gone: proxmox-boot-tool kernel unpin"
        else info "kernel $s is pinned (proxmox-boot-tool kernel pin)"; fi
    fi
    s=$(services_down | paste -sd' ')
    [ -n "$s" ] && warn "not running: $s (the check after a reboot reports these, but doesn't roll back for a service that was already down)" "systemctl status $s"
    if net_before; then ok "network after a host update: the router must answer again, as it does now ($NET_ROUTER${NET_CARDS:+, $NET_CARDS})"
    elif [ "$HOST_NET_WAIT" = 0 ]; then info "network after a host update: not checked (HOST_NET_WAIT=0)"
    else warn "network after a host update: can't be checked, $NET_WHY" "only a router that answered before the update can show that the host came back without network"; fi
    d=$(mktemp)
    if hw_before "$d"; then ok "hardware after a host update: compared with before ($HW_SEEN)"
    elif [ "$HOST_HW_WAIT" = 0 ]; then info "hardware after a host update: not compared (HOST_HW_WAIT=0)"
    else warn "hardware after a host update: can't be compared, $HW_WHY" "run it by hand to see why: python3 $PP_LIB_DIR/hosthw.py list </dev/null"; fi
    rm -f "$d"
    if [ "$HOST_GUEST_TEST" = 1 ]; then info "host update without a reboot: a throwaway container and VM must still start after it (HOST_GUEST_TEST)"
    else info "host update without a reboot: not tested whether guests still start (HOST_GUEST_TEST=0)"; fi
    for s in "${HOST_CHECKS[@]}"; do
        if hc_one "$s"; then ok "host check: $s"
        else warn "host check fails: $s${HC_WHY:+ ($HC_WHY)}" "until it passes, it doesn't protect a host update (HOST_CHECKS in pve-patchpilot.conf)"; fi
    done
    [ -e "$PP_STATE_DIR/host-hold" ] && warn "host updates are on hold: $(cat "$PP_STATE_DIR/host-hold")" "pve-patchpilot host --release-hold"
    if root_unlock_prompt; then warn "host reboots are held: $UNLOCK_WHY" "reboot by hand when you can type it; ROOT_UNLOCK_UNATTENDED=1 if it unlocks by itself. Simpler: an unencrypted root with only the guest data encrypted (docs/safety-model.md)"; fi
    local eds
    eds=$(zfs list -H -o name,keystatus 2>/dev/null | awk '$2 == "unavailable" {print $1}' | while read -r d; do [ "$(zfs get -H -o value encryptionroot "$d")" = "$d" ] && echo "$d"; done | paste -sd' ')
    [ -n "$eds" ] && warn "encrypted ZFS dataset(s) with the key not loaded: $eds (guests on them can't start and are skipped)" "zfs load-key DATASET, then start the guests"
    [ -f /run/reboot-required ] && warn "the host wants a reboot (/run/reboot-required)" "the weekly host run reboots it when HOST_REBOOT=1"
    # the host's own releases (cached end-of-life data; no notices from doctor)
    local hl
    hl=$(notice() { :; }; GL="" radar_eol host "$(hostname)" "$(host_eol_lines)"; printf '%s' "$EOL")
    [ -n "$hl" ] && warn "end of life: $hl" "plan the upgrade (pve-patchpilot never upgrades Proxmox VE majors)"
    hl=$(notice() { :; }; GL="" secrepo_check host "$(hostname)" "$(sh -c "$SECREPO_SH" 2>/dev/null)"; printf '%s' "$SECREPO")
    [ -n "$hl" ] && warn "the host gets no Debian security fixes: $hl" "check its apt sources (deb http://security.debian.org/debian-security CODENAME-security main)"
    # host services on replaced code (report only: the host's services are never restarted by pve-patchpilot)
    local hp hu hw
    hp=$(sh -c "$OUTDATED_SH" 2>/dev/null | outdated_plan)
    hu=$(awk -F'\t' '$1=="restart"{printf "%s%s", (n++ ? " " : ""), $2}' <<<"$hp"); hw=$(awk -F'\t' '$1=="reboot"{print $2}' <<<"$hp")
    if [ -n "$hu$hw" ]; then
        warn "host services still run replaced code (an update's fix isn't in use yet): ${hu}${hw:+${hu:+; }needs a reboot: $hw}" \
             "${hu:+systemctl restart $hu}${hw:+${hu:+; }reboot the host (or wait for the next kernel update)}"
    fi

    section "Schedule"
    local tl="guests:nightly guests-stopped:monthly host:weekly"; [ "$PRODUCT" = pve ] || tl="host:weekly"
    for t in $tl; do
        u="$UNIT_PREFIX-${t%%:*}.timer"
        if [ "$(systemctl is-enabled "$u" 2>/dev/null)" = enabled ]; then
            ok "$u enabled (${t#*:}; next: $(systemctl show -p NextElapseUSecRealtime --value "$u" 2>/dev/null | sed '/^$/d'))"
        else
            warn "$u is not enabled: the ${t#*:} run never happens" "systemctl enable --now $u"
        fi
    done
    if [ "$PRODUCT" = pve ] && second_on && [ "$(systemctl is-active "$UNIT_PREFIX-guests.timer" 2>/dev/null)" = active ]; then
        u="$UNIT_PREFIX-second-check.timer"   # not enabled by itself: the nightly timer starts it
        if [ "$(systemctl is-active "$u" 2>/dev/null)" = active ]; then ok "$u running (a second look at updated guests; next: $(systemctl show -p NextElapseUSecRealtime --value "$u" 2>/dev/null))"
        else warn "$u is not running: updated guests get no second look" "systemctl start $u (after a reboot it starts along with the nightly timer), or SECOND_CHECK=0"; fi
    fi
    [ "$(systemctl is-enabled "$UNIT_PREFIX-postboot.service" 2>/dev/null)" = enabled ] && ok "post-boot check enabled" ||
        warn "$UNIT_PREFIX-postboot.service not enabled: no verification after a host reboot" "systemctl enable $UNIT_PREFIX-postboot.service"
    for t in $([ "$PRODUCT" = pve ] && echo guests) host; do
        f="$PP_STATE_DIR/last-run-$t.json"
        [ -s "$f" ] || { info "no $t run yet"; continue; }
        s=$(python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("started",""))' "$f" 2>/dev/null)
        n=$(age_days "$s")
        if [ -n "$n" ] && { { [ "$t" = guests ] && [ "$n" -gt 2 ]; } || { [ "$t" = host ] && [ "$n" -gt 8 ]; }; }; then
            warn "last $t run was $n days ago" "check the timer: journalctl -t $UNIT_PREFIX-$t --since -${n}d"
        else ok "last $t run: ${s:0:16}"; fi
    done

    section "Notifications"
    local backends; backends=$(notify_backends | paste -sd' ')
    [ -z "$backends" ] && bad "no notification backend: you will not hear about failures or rollbacks" "set NTFY_URL or WEBHOOK_URL, or leave both empty to use PVE's notification system"
    for b in $backends; do
        case $b in
            ntfy)
                t=$(curl -fsS -m 5 "$(ntfy_base "$NTFY_URL")/v1/health" 2>/dev/null)
                if grep -q '"healthy":true' <<<"$t"; then ok "ntfy server reachable ($(ntfy_base "$NTFY_URL"))"
                else bad "ntfy server not reachable at $(ntfy_base "$NTFY_URL")" "check NTFY_URL and that the server runs"; fi ;;
            webhook) ok "webhook configured (${WEBHOOK_URL%%\?*}); not tested (doctor --send-test sends one)" ;;
            mail)
                if command -v "${PP_SENDMAIL:-sendmail}" >/dev/null 2>&1; then ok "mail to $MAIL_TO through the local sendmail; not tested (doctor --send-test sends one; check root's forwarding in /etc/aliases)"
                else bad "mail backend selected but there is no sendmail" "apt install postfix (local only), or use NTFY_URL / WEBHOOK_URL"; fi ;;
            pve)
                t=$(pvesh get /cluster/notifications/matchers --output-format json 2>/dev/null | python3 -I -c 'import json,sys
m=[x for x in json.load(sys.stdin) if not x.get("disable")]
print(len(m), ", ".join("%s -> %s" % (x["name"], "/".join(x.get("target") or [])) for x in m))' 2>/dev/null)
                if [ "${t%% *}" -gt 0 ] 2>/dev/null; then ok "PVE notifications: ${t#* }"
                else bad "PVE notification system: no enabled matcher, messages go nowhere" "Datacenter -> Notifications: add a target and a matcher"; fi ;;
        esac
    done
    n=$(outbox_count)
    [ "${n:-0}" -gt 0 ] && warn "$n notification(s) in the outbox: the notification server didn't take them; resent with the next run" \
        "check the server (ntfy: curl -s $(ntfy_base "$NTFY_URL")/v1/health), then: ls $OUTBOX"
    if [ -n "$NTFY_COMMAND_TOPIC" ]; then   # tap-to-approve (held.sh, listen.py)
        local ltok=${NTFY_LISTEN_TOKEN:-$NTFY_TOKEN} lauth=()
        [ -n "$NTFY_BUTTON_TOKEN" ] || warn "NTFY_COMMAND_TOPIC is set but NTFY_BUTTON_TOKEN is empty: no buttons are sent" \
            "a token that may only write to $NTFY_COMMAND_TOPIC (docs/operations.md, Held items and approvals)"
        [ -n "$ltok" ] && lauth=(-H "Authorization: Bearer $ltok")
        if curl -fsS -m 10 "${lauth[@]}" "${NTFY_URL%/*}/$NTFY_COMMAND_TOPIC/json?poll=1&since=1m" >/dev/null 2>&1; then
            ok "tap-to-approve: the host can read the command topic ($NTFY_COMMAND_TOPIC)"
        else warn "the host can't read the command topic $NTFY_COMMAND_TOPIC: taps on the buttons do nothing" \
            "in the ntfy server: ntfy access <the host's user> $NTFY_COMMAND_TOPIC read-only"; fi
        if [ "$(systemctl is-active "$UNIT_PREFIX-listen.service" 2>/dev/null)" = active ]; then ok "tap-to-approve listener running"
        else warn "$UNIT_PREFIX-listen.service is not running: taps on Approve/Snooze wait until it runs" "systemctl enable --now $UNIT_PREFIX-listen.service"; fi
    else info "tap-to-approve buttons off (NTFY_COMMAND_TOPIC); pve-patchpilot held / approve work without them"; fi
    if [ -z "$PING_URL$PING_URL_STOPPED$PING_URL_HOST" ]; then
        warn "no dead-man's-switch pings: a run that never happens (timer off, host down) stays silent" "PING_URL / PING_URL_HOST: healthchecks.io or an Uptime Kuma push monitor"
    else
        for t in PING_URL PING_URL_STOPPED PING_URL_HOST; do [ -n "${!t}" ] && ok "$t set (${!t%%\?*})" || info "$t not set"; done
    fi
    if [ -n "$KUMA_URL" ]; then
        local km=() kf
        mapfile -t km < <(printf '%s\n' "${KUMA_HOST_MONITORS[@]}"; for kf in "$PP_CONF_DIR"/guests.d/*.conf; do
            [ -r "$kf" ] && ( KUMA_MONITORS=(); conf_load guest "$kf" 2>/dev/null; printf '%s\n' "${KUMA_MONITORS[@]}" ); done)
        mapfile -t km < <(printf '%s\n' "${km[@]}" | sed '/^$/d' | sort -u)
        if [ ${#km[@]} -eq 0 ]; then warn "KUMA_URL is set, but no monitors are" "KUMA_MONITORS in guests.d/<id>.conf, KUMA_HOST_MONITORS in pve-patchpilot.conf"
        elif kf=$(kuma_py check "${km[@]}" 2>&1); then ok "Uptime Kuma: login works, ${#km[@]} monitor(s) found (maintenance windows during updates)"
        else warn "Uptime Kuma: $(paste -sd' ' <<<"$kf")" "KUMA_URL, KUMA_USER/KUMA_PASSWORD or KUMA_TOKEN, and the monitors' exact names"; fi
    fi
    if [ -n "$MQTT_URL" ]; then
        if t=$(mqtt_py check 2>&1); then ok "Home Assistant: the MQTT broker takes the login"
        else warn "Home Assistant: $(tail -n 1 <<<"$t")" "MQTT_URL, MQTT_USER, MQTT_PASSWORD (try: pve-patchpilot mqtt)"; fi
    fi
    if [ "$send" = 1 ]; then
        DRY_RUN=0 notify "pve-patchpilot doctor: test notification from $(hostname)" low white_check_mark "If you read this, notifications work."
        info "test notification sent via: ${backends:-nothing}"
    fi

    if [ "$PRODUCT" = pve ]; then   # the rest is about guests
    section "Storage"
    while read -r t; do [ -n "$t" ] && info "$t"; done < <(thin_provision_lines)
    local seen=" " kindname
    for id in $(all_guest_ids); do
        for s in $(guest_storages "$id"); do
            [[ $seen == *" $s "* ]] && continue; seen+="$s "
            read -r kind kindname < <(storage_pool_spec "$s")
            [ "$kind" = none ] && continue
            if pool_ok "$kind" "$kindname"; then
                if [ -n "$POOL_WARN" ]; then warn "$s: $POOL_WARN" "free space (pct fstrim, old snapshots) before it reaches the limit"
                else ok "$s: $POOL_MSG"; fi
            else bad "$s: $POOL_MSG -- over the limit, updates are refused" "free space: pct fstrim <id>, delete old snapshots"; fi
        done
    done
    # where the vzdump fallback goes (guests whose storage can't snapshot): a missing storage would only show at night
    local vt pbs
    vt=$(storage_type "$VZDUMP_STORAGE")
    pbs=$(pvesh get /storage --output-format json 2>/dev/null | python3 -I -c 'import json,sys
try: print(" ".join(s["storage"] for s in json.load(sys.stdin) if s.get("type") == "pbs"))
except Exception: pass')
    if [ -z "$vt" ]; then bad "VZDUMP_STORAGE=$VZDUMP_STORAGE: no such storage (the vzdump fallback would fail)" "set VZDUMP_STORAGE to a backup storage from: pvesm status --content backup"
    elif [ "$vt" = pbs ]; then info "vzdump fallback: $VZDUMP_STORAGE (Proxmox Backup Server: deduplicated)"
    elif [ -n "$pbs" ]; then info "vzdump fallback: $VZDUMP_STORAGE ($vt); a Proxmox Backup Server storage exists ($pbs): VZDUMP_STORAGE=${pbs%% *} would deduplicate these backups"
    else info "vzdump fallback: $VZDUMP_STORAGE ($vt)"; fi
    local p rate cur dw dm
    for p in $(thin_pools); do   # trend from the nightly runs' history (no metadata snapshot: doctor changes nothing)
        if IFS=$'\t' read -r rate cur dw dm < <(pool_forecast "$p"); then
            if [ "$dm" != "-" ] && [ "${POOL_FORECAST_DAYS:-0}" -gt 0 ] && [ "$dm" -le "$POOL_FORECAST_DAYS" ]; then
                warn "$(forecast_text "$p" "$rate" "$cur" "$dw" "$dm")" "see what each snapshot holds: pve-patchpilot space"
            else info "$(forecast_text "$p" "$rate" "$cur" "$dw" "$dm")"; fi
        else info "thin pool $p: trend not known yet (each nightly run records the pool; needs 5 runs over 5 days)"; fi
    done

    section "Backups"
    local cov nnone nall top
    cov=$(backup_coverage)
    nall=$(grep -c . <<<"$cov"); nnone=$(awk -F'\t' '$2=="none"' <<<"$cov" | grep -c .)
    if [ "$nall" -gt 0 ] && [ "$nnone" = "$nall" ]; then
        top=$(guests_usage | sort -t$'\t' -k4,4nr | head -n 3 | awk -F'\t' '{printf "%s%s%s %s (%.0f GiB)", (NR>1?", ":""), $2, $1, $3, $4/1073741824}')
        warn "none of the $nall guests has a backup or a backup job: their data exists only on this host's disks (most: $top)" \
             "Datacenter -> Backup -> Add, to another disk, a NAS or a Proxmox Backup Server; then: pve-patchpilot backups"
    elif [ "$nall" = 0 ]; then
        info "no guests"
    else
        while IFS=$'\t' read -r id st t; do
            [ -n "$id" ] || continue
            case $st in ok) ok "$t" ;; *) warn "$t" ;; esac
            l=$(drill_last "$id"); [ -n "$l" ] && info "  last restore drill: $l"
        done <<<"$cov"
    fi
    if [ "${BACKUP_GATE_DAYS:-0}" -gt 0 ]; then
        local bl gr gt nb=0
        bl=$(backups_list)
        while IFS=$'\t' read -r id _; do
            [ -n "$id" ] || continue
            IFS=$'\t' read -r gr gt < <(python3 -I "$PP_LIB_DIR/drill.py" gate "$id" "$(date +%s)" "$BACKUP_GATE_DAYS" "${BACKUP_GATE_VERIFIED:-0}" <<<"$bl")
            [ "$gr" = pass ] || { nb=$((nb + 1)); warn "backup gate: $id would NOT be updated tonight: $gt" "check its backup job: pve-patchpilot backups (a guests.d/$id.conf can set its own BACKUP_GATE_DAYS, or 0)"; }
        done <<<"$cov"
        [ "$nb" = 0 ] && ok "backup gate on (a backup at most $BACKUP_GATE_DAYS day(s) old$([ "${BACKUP_GATE_VERIFIED:-0}" = 1 ] && echo ", verified")): every guest passes"
    else info "backup gate: off (BACKUP_GATE_DAYS=N: don't update a guest without a backup at most N days old)"; fi
    [ "${RESTORE_DRILL:-0}" = 1 ] || info "restore drills: off (RESTORE_DRILL=1 for monthly drills; once: pve-patchpilot restore-drill ID)"

    section "Links between services (last nightly run)"
    local lf nd=0 nl=0
    for lf in "$PP_STATE_DIR"/links-*.tsv; do
        [ -r "$lf" ] || continue
        nl=$((nl + $(grep -c . "$lf"))); nd=$((nd + $(awk -F'\t' '$5=="dead" || $5=="noname"' "$lf" | grep -c .)))
    done
    if [ "$nl" = 0 ] && [ "$nd" = 0 ]; then info "no results yet (LINK_CHECK runs with the nightly run; now: pve-patchpilot links)"
    elif [ "$nd" -gt 0 ]; then warn "$nd of $nl config reference(s) to LAN addresses don't answer" "pve-patchpilot links --dead (shows where and why)"
    else ok "$nl config reference(s) to LAN addresses, all answering"; fi

    section "Disk space inside guests (last run)"
    local df_ n=0 nw=0 top="" lab mp p fr asof
    for df_ in "$PP_STATE_DIR"/disk-*.tsv; do
        [ -r "$df_" ] || continue
        lab=${df_##*/disk-}; lab=${lab%.tsv}
        [ -e "$PP_PVE_DIR/lxc/${lab#CT}.conf" ] || [ -e "$PP_PVE_DIR/qemu-server/${lab#VM}.conf" ] || continue   # guest gone
        asof=$(date -r "$df_" '+%F %R')
        while IFS=$'\t' read -r mp p fr; do
            [[ $p =~ ^[0-9]+$ ]] || continue
            n=$((n + 1))
            if [ "$p" -ge "${GUEST_DISK_WARN_PCT:-90}" ] && [ "${GUEST_DISK_WARN_PCT:-90}" -gt 0 ]; then
                nw=$((nw + 1))
                warn "$lab $mp: ${p}% used, $fr MiB free (as of $asof)" \
                    "find what grew: du -xh -d2 $mp in the guest; grow it: pct resize ${lab#CT} rootfs|mpN +8G (VM: qm resize, then grow inside)"
            fi
            [ -z "$top" ] || [ "$p" -gt "${top##* }" ] && top="$lab $mp $p"
        done <"$df_"
    done
    if [ "$n" = 0 ]; then info "no results yet (measured by each guest run in running guests)"
    elif [ "${GUEST_DISK_WARN_PCT:-90}" = 0 ]; then info "disk notices off (GUEST_DISK_WARN_PCT=0); fullest: ${top% *} ${top##* }%"
    elif [ "$nw" = 0 ]; then ok "$n filesystem(s) below ${GUEST_DISK_WARN_PCT:-90}%; fullest: ${top% *} ${top##* }%"; fi

    section "Guests"
    [ ${#sel[@]} -gt 0 ] || mapfile -t sel < <(all_guest_ids)
    TEST_LIST=$(test_guests | paste -sd' ')
    [ -n "$TEST_LIST" ] && [ "$TEST_DAYS" -gt 0 ] &&
        info "test guests: $TEST_LIST (other guests with the same OS get a package version once it has run there for $TEST_DAYS days)"
    for id in "${sel[@]}"; do doctor_guest "$id"; done
    fi

    section "Summary"
    doctor_verdict "$N_OK" "$N_WARN" "$N_BAD"
}

# doctor_report -> Markdown summary for bug reports (see --report above): categories and counts only
doctor_report() {
    local boot root rootfs loader f lx=() vm=()
    if [ -d /sys/firmware/efi ]; then boot=UEFI; else boot=BIOS; fi
    if [ -e /etc/kernel/proxmox-boot-uuids ]; then loader="proxmox-boot-tool ($(proxmox-boot-tool status 2>/dev/null | grep -oE 'uefi|grub|systemd-boot' | sort -u | paste -sd/ -))"
    elif [ -d /boot/grub ]; then loader=GRUB; else loader=unknown; fi
    rootfs=$(findmnt -no FSTYPE / 2>/dev/null)
    root=${rootfs:-unknown}; [ -n "$(root_lv)" ] && root+=" on LVM (linear)"
    mountpoint -q /boot 2>/dev/null && root+=", separate /boot"
    for f in "$PP_PVE_DIR"/lxc/*.conf; do [ -e "$f" ] && lx+=("$(guest_os_family lxc <"$f")"); done
    for f in "$PP_PVE_DIR"/qemu-server/*.conf; do [ -e "$f" ] && vm+=("$(guest_os_family qemu <"$f")"); done
    echo '```'
    echo "pve-patchpilot: $("${PP_BIN:-pve-patchpilot}" version 2>/dev/null | awk '{print $2}')"
    echo "proxmox: $(pveversion 2>/dev/null | head -n 1 | cut -d' ' -f1)   kernel: $(uname -r)   debian: $(cat /etc/debian_version 2>/dev/null)"
    echo "boot: $boot, $loader   root: $root   cluster: $(is_cluster_node && echo yes || echo no)"
    echo "storage types: $(pvesh get /storage --output-format json 2>/dev/null | python3 -I -c 'import json,sys
for s in json.load(sys.stdin): print(s.get("type", "?"))' 2>/dev/null | tally)"
    echo "containers: ${#lx[@]}${lx[*]:+ ($(printf '%s\n' "${lx[@]}" | tally))}"
    echo "vms: ${#vm[@]}${vm[*]:+ ($(printf '%s\n' "${vm[@]}" | tally))}"
    echo "notify: backends=$NOTIFY_BACKENDS style=$NOTIFY_STYLE$([ -n "${NTFY_URL:-}" ] && echo ' ntfy=set')$([ -n "${WEBHOOK_URL:-}" ] && echo ' webhook=set')"
    echo "features: fingerprint=$FINGERPRINT host_root_snapshot=$HOST_ROOT_SNAPSHOT kernel_trial=$KERNEL_TRIAL$([ -e /etc/default/grub.d/pve-patchpilot.cfg ] && echo '(set up)') security_radar=$SECURITY_RADAR eol_radar=$EOL_RADAR"
    # per-guest settings, counted: guests.d lines and PVE tags (never which guest)
    local gd=("$PP_CONF_DIR"/guests.d/*.conf) pv=("$PP_PVE_DIR"/lxc/*.conf "$PP_PVE_DIR"/qemu-server/*.conf)
    [ -e "${gd[0]}" ] || gd=(); cnt() { [ $# -gt 1 ] || { echo 0; return; }; local rx=$1; shift; grep -lE "$rx" "$@" 2>/dev/null | grep -c .; }
    echo "guest configs: ${#gd[@]} in guests.d; rehearse=$(cnt '^REHEARSE=1' "${gd[@]}") security-only=$(( $(cnt '^OS_UPDATE=security' "${gd[@]}") + $(cnt "^tags:.*$TAG_PREFIX-security" "${pv[@]}") )) test-guests=$(test_guests | grep -c .) notify-only=$(( $(cnt '^MODE=notify' "${gd[@]}") + $(cnt "^tags:.*$TAG_PREFIX-notify" "${pv[@]}") )) excluded=$(( $(cnt '^MODE=exclude' "${gd[@]}") + $(cnt "^tags:.*$TAG_PREFIX-exclude" "${pv[@]}") ))"
    echo '```'
}

doctor_snap_room() { # -> one line: is there enough free space for the root snapshot of the next host update?
    local vg="" lv="" ds pool free="" size="" g none="no root snapshot before a host update, so no automatic rollback of the host"
    if [ "$HOST_ROOT_SNAPSHOT" != 1 ]; then info "$none (HOST_ROOT_SNAPSHOT=0)"; return; fi
    read -r vg lv < <(root_lv); ds=$(root_zfs)
    if [ -n "$lv" ]; then
        # one that is still there takes its space from the volume group; the next host update replaces it
        if lvs "$vg/$HOST_SNAP_NAME" >/dev/null 2>&1; then info "root snapshot of the last host update still there ($vg/$HOST_SNAP_NAME)"; return; fi
        free=$(vgs --noheadings --units g --nosuffix -o vg_free "$vg" 2>/dev/null | tr -d ' ')
        if [ -n "$(host_snap_size_gb "${free:-0}")" ]; then info "enough space for the root snapshot before a host update: ${free%.*} GB free in volume group $vg"
        else warn "$none: only ${free:-?} GB free in volume group $vg, it takes $((HOST_SNAP_MIN_GB + 1))" "add a disk or partition to it (vgextend), or remove a volume you no longer need (lvs $vg)"; fi
    elif [ -n "$ds" ]; then
        pool=${ds%%/*}; read -r free size < <(zpool list -Hp -o free,size "$pool" 2>/dev/null); g=$(zfs_snap_room "${free:-0}" "${size:-0}")
        if [ -n "$g" ]; then info "enough space for the root snapshot before a host update: $g GB free in pool $pool"
        else warn "$none: only $((${free:-0} / 1073741824)) of $((${size:-0} / 1073741824)) GB free in pool $pool, it takes $HOST_SNAP_MIN_GB and 10 % of the pool" "free some space in it (zfs list -o space)"; fi
    else info "$none: / is neither on an LVM volume nor on ZFS"; fi
}

doctor_guest() { # id -> one line per guest, sub-lines for issues
    local id=$1 name state kind cfg tags mode=auto f t init checks=0 snapf osu=1
    cfg=$(g_cfg "$id" 2>/dev/null) || { bad "guest $id: no config on this node"; return; }
    kind=$(g_kind "$id"); GL=$(g_label "$id"); name=$(g_name "$id"); state=$(g_status "$id")
    grep -q '^template: 1' <<<"$cfg" && { info "$GL$id $name: template (skipped)"; return; }
    [ "$kind" = qemu ] && is_windows <<<"$cfg" && { info "$GL$id $name: Windows VM (skipped: Windows Update's job; tag it $TAG_PREFIX-exclude to silence the notice)"; return; }
    tags=" $(g_tags "$id" | paste -sd' ') "
    f="$PP_CONF_DIR/guests.d/$id.conf"
    if [ -r "$f" ]; then
        if ! python3 -I "$PP_LIB_DIR/ppconf.py" guest "$f" >/dev/null 2>"$PP_STATE_DIR/.doctor.err"; then
            bad "$GL$id $name: guests.d/$id.conf has errors (this guest fails every run)" "$(head -n 1 "$PP_STATE_DIR/.doctor.err")"; return
        fi
        IFS='|' read -r mode checks osu < <(MODE=auto; CHECKS=(); OS_UPDATE=1; eval "$(python3 -I "$PP_LIB_DIR/ppconf.py" guest "$f")"; echo "$MODE|${#CHECKS[@]}|$OS_UPDATE")
    fi
    [[ $tags == *" $TAG_PREFIX-notify "* ]] && mode=notify
    [[ $tags == *" $TAG_PREFIX-exclude "* ]] && mode=exclude
    [[ $tags == *" $TAG_PREFIX-security "* ]] && osu=security
    tf_doctor "$id" "$state" "$mode" "$osu"   # a test guest, or waiting for one (testfirst.sh)
    if [ "$mode" = exclude ]; then
        if [ -n "$TF_ISSUE" ]; then warn "$GL$id $name: $TF_ISSUE"; else info "$GL$id $name: excluded"; fi
        return
    fi
    local issues=() lvl=ok
    # snapshots, as PVE itself sees it
    snapf=$(pvesh get "/nodes/$NODE/$kind/$id/feature" --feature snapshot --output-format json 2>/dev/null |
            python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("hasFeature",0))' 2>/dev/null)
    if [ "$snapf" != 1 ]; then
        issues+=("no snapshots on its storage: each update makes a full vzdump to $VZDUMP_STORAGE and rollback is manual"); lvl=warn
    fi
    if grep -q '^lock:' <<<"$cfg"; then issues+=("locked ($(sed -n 's/^lock: //p' <<<"$cfg")): runs fail until it is unlocked"); lvl=bad; fi
    if [ "$kind" = qemu ]; then
        if ! g_agent_enabled "$id"; then issues+=("guest agent not enabled: VMs without it are skipped (Options -> QEMU Guest Agent, install qemu-guest-agent)"); lvl=bad
        elif [ "$state" = running ] && ! g_agent_up "$id"; then issues+=("guest agent enabled but not answering: skipped (install/start qemu-guest-agent)"); lvl=bad; fi
    fi
    # address: a DHCP guest can get a new one after a reboot (seen: links and bookmarks broke). Last seen / changed
    # come from the nightly address watch; an entry with other MACs belonged to a deleted guest with this ID.
    local am a="" c="" p="" m=""
    am=$(addr_mode <<<"$cfg")
    if [ "$am" != static ]; then
        # (tab is IFS whitespace: empty columns would collapse, so they are joined with \037 for the read)
        IFS=$'\037' read -r _ a _ c p m < <(awk -F'\t' -v OFS='\037' -v l="$GL$id" '$1==l {$1=$1; print}' "$PP_STATE_DIR/addresses.tsv" 2>/dev/null) || true
        [ -n "$m" ] && [ "$m" != "$(g_macs <<<"$cfg")" ] && { a=""; c=""; }
        if [[ $c =~ ^[0-9]+$ ]] && [ $(( $(date +%s) - c )) -lt $((7 * 86400)) ]; then
            issues+=("address changed $p -> $a on $(date -d "@$c" +%F)$([ "$am" = dhcp ] && echo ': it gets its address by DHCP'); give it a fixed address or a DHCP reservation on the router (this warning clears 7 days after the change)")
            [ "$lvl" = ok ] && lvl=warn
        elif [ "$am" = dhcp ]; then
            issues+=("gets its address by DHCP${a:+ (last seen $a)}: fine with a DHCP reservation on the router, otherwise it can change after a reboot")
        fi
    fi
    if [ "$state" = running ] && { [ "$kind" = lxc ] || g_agent_up "$id"; }; then
        init=$(gsh "$id" 'if [ -d /run/systemd/system ]; then echo systemd; elif command -v rc-status >/dev/null 2>&1; then echo openrc; else echo none; fi' 2>/dev/null)
        if [ "$init" = none ] && [ "$checks" = 0 ] && [ "$FINGERPRINT" != 1 ]; then
            issues+=("no systemd/OpenRC and no CHECKS: a broken update can't be noticed"); [ "$lvl" = ok ] && lvl=warn
        fi
        t="health: ${init:-?} units"; [ "$FINGERPRINT" = 1 ] && t+=" + fingerprint"; [ "$checks" -gt 0 ] && t+=" + $checks check(s)"
        f=$(outdated_report "$id"); [ -n "$f" ] && issues+=("still runs replaced code: $f (the next update run restarts it; RESTART_OUTDATED)")
        f=$(gsh "$id" "$REBOOT_LOSES_SH" 2>/dev/null | sed -n 's/^container //p' | head -n 5 | paste -sd',' | sed 's/,/, /g')
        [ -n "$f" ] && issues+=("a restart of the guest would not start again: container $f. Docker: restart: unless-stopped in its compose file; Podman: a Quadlet unit")
        # compose apps configured: can they be updated with this guest's container engine (Docker / Podman)?
        if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ] && grep -qE '^APPS=.*(compose|pin|immich):' "$PP_CONF_DIR/guests.d/$id.conf"; then
            COMPOSE_ENGINE_ID=""
            if ! compose_check "$id"; then issues+=("compose apps are not updated: $COMPOSE_WHY"); lvl=bad
            elif [[ $COMPOSE_ENGINE == podman* ]]; then t+=", Podman"; fi
        fi
    else
        t="stopped: updated by the monthly run"; [ "$mode" = notify ] && t="stopped, notify-only: not started"
    fi
    [ "$mode" = notify ] && t+=", notify-only"
    t+=$TF_NOTE
    f=""; [ "$state" = running ] && f=$(ud_names "$(ud_of "$id")")
    if [ -n "$f" ]; then
        t+=", updated on $f"
        grep -qx "$id" <<<"$(test_guests)" && issues+=("a test guest that is not updated every night (UPDATE_DAYS): the guests that wait for it wait longer")
    fi
    if [ -n "$TF_ISSUE" ]; then issues+=("$TF_ISSUE"); [ "$lvl" = ok ] && lvl=warn; fi
    # from the guest's last result: majors waiting (majors.sh), open advisories and end of life (radar.sh)
    while IFS=$'\t' read -r k f; do
        case $k in
            majors)     issues+=("new major version waiting for your OK: $f (the last run's notice says how to allow it)") ;;
            advisories) issues+=("open security advisories: $f"); [ "$lvl" = ok ] && lvl=warn ;;
            eol)        issues+=("end of life: $f"); [ "$lvl" = ok ] && lvl=warn ;;
            secrepo)    issues+=("no security fixes: $f"); [ "$lvl" = ok ] && lvl=warn ;;
            os)         if [[ $f == "updates may be missing: "* ]]; then issues+=("$f (in the last run; fix it in the guest, then: pve-patchpilot guests --guest $id)")
                        else issues+=("OS packages $f: update the OS yourself, or tag it $TAG_PREFIX-exclude"); fi; lvl=bad ;;
        esac
    done < <(python3 -I -c 'import json,sys
try: r = (json.load(open(sys.argv[1])).get("results") or [{}])[0]
except Exception: sys.exit()
for k in ("majors", "advisories", "eol", "secrepo", "os"):
    if r.get(k): print(k + "\t" + r[k])' "$PP_STATE_DIR/guests/$id.json" 2>/dev/null)
    case $lvl in
        ok) ok "$GL$id $name ($t)" ;;
        warn) warn "$GL$id $name ($t)" ;;
        bad) bad "$GL$id $name ($t)" ;;
    esac
    for f in "${issues[@]}"; do printf '      - %s\n' "$f"; done
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then doctor_main "$@"; exit $?; fi
