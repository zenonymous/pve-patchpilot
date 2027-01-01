#!/bin/bash
# pve-patchpilot guests -- snapshot, update, health-check and (on failure) roll back guests: LXC containers and
# QEMU VMs. VMs are included when their config has the guest agent enabled (agent: 1); commands run through it.
#
#   pve-patchpilot guests [--dry-run] [--guest ID]... [--stopped] [--no-wait] [--simulate-health-failure] [--allow-cluster]
#   pve-patchpilot status                     : last runs, per-guest result and newest restore point
#   pve-patchpilot rollback ID [SNAP|VOLID] [--yes] [--dry-run] : back to the newest (or given) restore point
#   pve-patchpilot inspect ID [SNAP] [--yes] [--dry-run]  : copy a kept failed state into a new guest without network
#   pve-patchpilot quarantine [list | release NAME[=VER]] : package versions held back on all guests after breaking one
#
#   default    : all *running* guests (nightly timer)
#   --stopped  : all *stopped* guests: snapshot, start, update, check, stop (monthly timer)
#   --guest ID : just this guest, whatever its state (repeatable: these guests, in the usual order)
#   --no-wait  : install what waits for a test guest now (TEST_DAYS)
#   --simulate-health-failure : real run, but force the health check to fail (rollback test)
#
# PVE tags (GUI-editable, override guests.d MODE): patchpilot-exclude, patchpilot-notify,
# patchpilot-security (security updates only), patchpilot-last (process at the end), patchpilot-test (updated first;
# the other guests with the same OS get a package version once it has run there for TEST_DAYS).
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

SEL_GUEST="" ; STOPPED_RUN=0 ; SIM_FAIL=0 ; NO_WAIT=0
RUN_DIR=${RUN_DIR:-}

result() {
    local line="$*"
    # vendor majors held this run (majors.sh) ride along on the guest's result line
    # per-guest findings of this run (majors.sh, outdated.sh, radar.sh) ride along on the guest's result line
    local kv f n v
    if [[ $line =~ ^(ct|vm)= ]]; then
        for kv in majors:MAJORS restarted:RESTARTED fixes:FIXES advisories:ADVISORIES eol:EOL secrepo:SECREPO sec_held:SEC_HELD os:OS_NOTE waits:WAITS; do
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

# ---------- the parts of a guest run, one file each (functions and constants) ----------
. "$PP_LIB_DIR/gexec.sh"
. "$PP_LIB_DIR/checks.sh"
. "$PP_LIB_DIR/recipes.sh"
. "$PP_LIB_DIR/hooks.sh"
. "$PP_LIB_DIR/kuma.sh"
. "$PP_LIB_DIR/mqtt.sh"
. "$PP_LIB_DIR/evidence.sh"
. "$PP_LIB_DIR/updates.sh"
. "$PP_LIB_DIR/vzdump.sh"
. "$PP_LIB_DIR/bisect.sh"
. "$PP_LIB_DIR/testfirst.sh"
. "$PP_LIB_DIR/updatedays.sh"
. "$PP_LIB_DIR/rehearse.sh"
. "$PP_LIB_DIR/commands.sh"
. "$PP_LIB_DIR/secondcheck.sh"

# backup_gate ID -> rc 0 if ID has a backup to come back to (BACKUP_GATE_DAYS, BACKUP_GATE_VERIFIED), else rc 1;
# GATE_MSG says which. The backup list is read once per run; a failure to read it blocks (it can't be shown safe).
backup_gate() {
    local r="" t=""
    if [ ! -e "$RUN_DIR/backups.read" ]; then backups_list >"$RUN_DIR/backups.tsv"; : >"$RUN_DIR/backups.read"; fi
    IFS=$'\t' read -r r t < <(python3 -I "$PP_LIB_DIR/drill.py" gate "$1" "$(date +%s)" "$BACKUP_GATE_DAYS" "${BACKUP_GATE_VERIFIED:-0}" <"$RUN_DIR/backups.tsv")
    GATE_MSG=${t:-the backup list could not be read}
    if [ "$r" = pass ]; then log "  backup gate: ok, $GATE_MSG"; return 0; fi
    log "  backup gate: $GATE_MSG -> not updated"; return 1
}

# ---------- per-guest ----------
# guest_run ID -> one guest, in a subshell of its own. Every way through process_guest ends with a result; without one it died
# half-way (a bug in here, or something killed it): the report must not leave the guest out
guest_run() {
    local id=$1 snap
    ( process_guest "$id" )
    grep -qE "^(ct|vm)=$id " "$RUN_DIR/results" 2>/dev/null && return
    GL=$(g_label "$id"); snap=$(cat "$RUN_DIR/snap.$id" 2>/dev/null)
    if [ -e "$RUN_DIR/started.$id" ]; then log "  $GL$id was stopped before this run: shutting it down again"; g_shutdown "$id"; fi
    result "${GL,,}=$id name=$(g_name "$id") status=failed reason=\"pve-patchpilot itself broke off in the middle of this guest and checked nothing after that. The journal says where (journalctl -u $UNIT_PREFIX-guests): please report it${snap:+. Back to before the update: pve-patchpilot rollback $id $snap}\"${snap:+ snap=$snap}"
}
process_guest() { # id
    local id=$1 name state pm pending sec snap="" base rc=0 out a was_running lock need avail st reason post good
    # per-guest config (subshell: does not leak)
    MODE=auto; OS_UPDATE=1; APPS=(); APPS_DEFER=0; CHECKS=(); DOCKER_HEALTH_IGNORE=""; AUTO_ROLLBACK=1; COMPOSE_PREFLIGHT_ACK=""; CANARIES=(); PRE_UPDATE=""; POST_UPDATE=""; KUMA_MONITORS=()
    HELPER_REPO=""; HELPER_VERSION_FILE=""; HELPER_ACK=""   # HELPER_ACK: the token(s) from a review notice (one per set of findings)
    GL=$(g_label "$id"); RK=${GL,,}; APP_FAILED=0; HELD=""; HELD_NAMES=""; SEC_HELD=""; WAITS=""; OS_ONLY=""
    PKG_ALLOW_MAJOR=(); MAJORS=""; MAJOR_EXCLUDE=""; MAJOR_TARGETS=""; MAJOR_PIN_ERR=0; RESTARTED=""; ADVISORY_REPOS=(); FIXES=""; ADVISORIES=""; EOL=""; SECREPO=""; OS_NOTE=""
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ] && ! conf_load guest "$PP_CONF_DIR/guests.d/$id.conf"; then
        name=$(g_name "$id")
        while IFS= read -r l; do log "  ERROR: config: $l"; done <<<"$CONF_ERR"
        result "$RK=$id name=$name status=failed reason=\"config error: $(head -n 1 <<<"$CONF_ERR" | sed -E 's/^[^:]*:([0-9]+): /line \1: /' | tr -d '"\\')\""
        return
    fi
    apply_tags "$id"
    [ "$STOPPED_RUN" = 1 ] || [ -z "$NEXT_RUN" ] || [ "$MODE" != auto ] || NEXT_RUN=$(ud_next "$NEXT_RUN" "$UPDATE_DAYS")   # shown in its Notes
    name=$(g_name "$id"); state=$(g_status "$id"); APP_LOG=""; APP_CHANGED=0
    log "== $GL$id $name ($state, mode=$MODE, os=$([ "$OS_UPDATE" = 1 ] && echo full || echo "$OS_UPDATE"))"

    if [ "$MODE" = exclude ]; then result "$RK=$id name=$name status=excluded"; return; fi
    if g_cfg "$id" | finds '^template: 1'; then result "$RK=$id name=$name status=skipped reason=template"; return; fi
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
    if [ "${BACKUP_GATE_DAYS:-0}" -gt 0 ] && [ "$MODE" != notify ] && ! backup_gate "$id"; then
        notice "backup-gate:$id" "$GL$id $name: NOT updated, the backup gate is on (BACKUP_GATE_DAYS=$BACKUP_GATE_DAYS$([ "${BACKUP_GATE_VERIFIED:-0}" = 1 ] && echo ", verified")): $GATE_MSG. Check its backup job (pve-patchpilot backups); it is updated on the first run after a good backup"
        result "$RK=$id name=$name status=skipped reason=\"backup gate: $(tr -d '"\\' <<<"$GATE_MSG")\""; return
    fi

    if [ "$state" != running ] && lk=$(guest_locked_keys "$id") && [ -n "$lk" ]; then
        notice "key-locked:$id" "$GL$id $name: not updated: its storage is encrypted and the key is not loaded, so it can't start (zfs load-key $(key_roots <<<"$lk"))"
        result "$RK=$id name=$name status=skipped reason=key-not-loaded"; return
    fi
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
        log "  snapshot $snap"; echo "$snap" >"$RUN_DIR/snap.$id"
        if ! g_start "$id"; then
            [ "$AUTO_ROLLBACK" = 1 ] && rollback "$id" "$snap" 0
            result "$RK=$id name=$name status=failed reason=start-failed snap=$snap"; return
        fi
        was_running=0; : >"$RUN_DIR/started.$id"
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
    second_before "$id"
    if [ "$FINGERPRINT" = 1 ]; then
        fp_take "$id" "$(g_ip "$id")" >"$RUN_DIR/fp.$id"
        log "  fingerprint: $(fp_summary "$RUN_DIR/fp.$id")"
    fi
    recipe_use "$id"
    if [ ${#CANARIES[@]} -gt 0 ]; then
        canary_take "$id" >"$RUN_DIR/canary.$id"
        log "  data checks: $(awk -F'\t' '{printf "%s%s=%s", (NR>1?", ":""), $1, $2}' "$RUN_DIR/canary.$id")"
        while IFS=$'\t' read -r a out; do
            [[ $out == ERR* ]] && [ "$RECIPE_DATA_ON" = 0 ] && notice "canary-err:$GL$id:$a" "$GL$id $name: data check $a can't be measured (${out#ERR }), so it doesn't protect this guest's updates. Fix CANARIES in guests.d/$id.conf"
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

    if grep -qx "$id" "$RUN_DIR/testguests" && [ -n "$(pm_family "$pm")" ]; then tf_health "$id" "$name"; fi   # testfirst.sh

    [ "${AWAY:-0}" = 1 ] && away_guest "$id" "$name" "$pm"

    # ---- plan / notify-only ----
    pending=0; sec=0
    if [ "$OS_UPDATE" != 0 ]; then
        read -r pending sec a < <(os_pending "$id" "$pm"); if [ -n "$a" ]; then not_looked "$id" "$name" "$a"; else : >"$RUN_DIR/offer.$id"; fi
        # vendor packages stay on their major version (majors.sh); apt: count again with the pin in place
        if vendor_majors "$id" "$pm" "$name"; then
            if [ "$pm" = apt-get ] && [ "$DRY_RUN" != 1 ] && [ "$MODE" != notify ]; then read -r pending sec _ < <(os_pending "$id" "$pm" norefresh)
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
        [ -e "$RUN_DIR/offer.$id" ] && [ "$OS_UPDATE" = 1 ] && cp "$RUN_DIR/pend.$id" "$RUN_DIR/offer.$id"   # (tf_record)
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
    # test guests first (testfirst.sh): what a test guest hasn't run long enough waits
    if [ "$pending" -gt 0 ] && [ "$OS_UPDATE" != 0 ] && [ "$MODE" != notify ] && tf_applies "$id" "$pm"; then tf_wait "$id" "$pm"; fi
    # security radar + end-of-life radar (radar.sh): what tonight's update fixes, open advisories, unsupported software
    [ "$pending" -gt 0 ] && [ "$OS_UPDATE" != 0 ] && radar_os "$id" "$name" "$pm"
    radar_apps "$id" "$name"
    radar_eol "$id" "$name"
    [ "$pm" = apt-get ] && secrepo_check "$id" "$name"
    if [ "$DRY_RUN" = 1 ] || [ "$MODE" = notify ]; then
        for a in "${APPS[@]}"; do app_step "$id" "$name" "$a" plan; done
        out=$(outdated_report "$id") && [ -n "$out" ] && log "  old code still running: $out ($([ "$MODE" = notify ] && echo "notify-only: left as is" || echo "the real run restarts it, RESTART_OUTDATED=${RESTART_OUTDATED:-auto}"))"
        if health_once "$id" "$base"; then log "  health now: ok"; else log "  health now: $HEALTH_MSG"; fi
        if [ "$DRY_RUN" = 1 ]; then
            trim_guest "$id"
            if pools_guard "$id"; then log "  pools: $THIN_MSG"; else log "  pools: $THIN_MSG -> WOULD REFUSE"; fi
        fi
        [ "$DRY_RUN" = 1 ] && hook_due "$pending" && log "  would run in the guest:${PRE_UPDATE:+ PRE_UPDATE}${POST_UPDATE:+ POST_UPDATE}"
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
    # always, not only with updates pending: services with old code are restarted on other nights too
    if [ "$was_running" = 1 ] && [ ${#KUMA_MONITORS[@]} -gt 0 ]; then
        kuma_start "update of $GL$id $name" "${KUMA_MONITORS[@]}"; echo "$KUMA_WIN" >"$RUN_DIR/kuma.$id"
    fi
    if hook_due "$pending" && ! hook_pre "$id" "$name"; then
        hook_post "$id"   # PRE_UPDATE may have got halfway
        [ "$was_running" = 0 ] && { g_shutdown "$id"; snap_prune "$id" "$KEEP_SNAPSHOTS"; }
        result "$RK=$id name=$name status=failed reason=\"$HOOK_MSG; not updated\"${snap:+ snap=$snap}"; return
    fi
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
        log "  snapshot $snap"; echo "$snap" >"$RUN_DIR/snap.$id"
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
        elif [ "$a" -eq 75 ]; then   # nothing was installed: nothing to roll back, and nothing one package could have caused
            not_looked "$id" "$name" "$pending package(s) could not be downloaded, nothing was installed: $(download_why <<<"$out")"
            [ "$sec" -gt 0 ] && SEC_HELD=$((${SEC_HELD:-0} + sec))   # they still wait (patch debt)
            pending=0; sec=0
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

    [ $rc -eq 0 ] && hook_post "$id"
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
                hook_post "$id"
                # as after an update: containers that have just started are "starting" for a while, not broken
                if health_wait "$id" "$base"; then post+=", healthy after rollback"; good=1; else post+=", STILL UNHEALTHY: $HEALTH_MSG"; fi
            fi
            post=$(tr -d '"\\' <<<"$post$bnote")
            [ "$good" = 1 ] && restore_prune "$id" "$snap"   # only a restore point known to be good allows pruning
            result "$RK=$id name=$name status=rolled-back reason=\"$reason\" detail=\"$post\" apps=\"$APP_LOG\"$ex"
        else
            result "$RK=$id name=$name status=failed reason=\"$reason; ROLLBACK FAILED\" snap=$snap$ex"
        fi
    else
        hook_post "$id"
        [ "$was_running" = 0 ] && g_shutdown "$id"
        result "$RK=$id name=$name status=failed reason=\"$reason\" detail=\"auto-rollback off; to restore: $(restore_hint "$id" "$snap")\" snap=$snap$ex"
    fi
}

# ---------- main ----------
main() {
    case ${1:-} in
        status)   shift; cmd_status "$@"; exit ;;
        rollback) shift; cmd_rollback "$@"; exit ;;
        inspect)  shift; cmd_inspect "$@"; exit ;;
        quarantine) shift; cmd_quarantine "$@"; exit ;;
        space)    shift; cmd_space "$@"; exit ;;
        away)     shift; cmd_away "$@"; exit ;;
        links)    shift; cmd_links "$@"; exit ;;
        second-check) shift; cmd_second_check "$@"; exit ;;
        history)  shift; cmd_history "$@"; exit ;;
        backups)  shift; cmd_backups "$@"; exit ;;
        restore-drill) shift; cmd_drill "$@"; exit ;;
        digest)   shift; cmd_digest "$@"; exit ;;
        held)     shift; cmd_held "$@"; exit ;;
        approve)  shift; cmd_approve "$@"; exit ;;
        snooze)   shift; cmd_snooze "$@"; exit ;;
        mqtt)     shift; cmd_mqtt "$@"; exit ;;
        listen)   shift; cmd_listen "$@"; exit ;;
    esac
    while [ $# -gt 0 ]; do
        case $1 in
            --dry-run) DRY_RUN=1 ;;
            --guest) SEL_GUEST+="${SEL_GUEST:+ }${2:?--guest needs an ID}"; shift ;;
            --stopped) STOPPED_RUN=1 ;;
            --no-wait) NO_WAIT=1 ;;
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
    tf_begin
    if [ -n "$SEL_GUEST" ]; then
        # shellcheck disable=SC2086  # a space-separated list of IDs
        sel_guests $SEL_GUEST
    else
        for id in "${all[@]}"; do
            st=$(g_status "$id")
            if [ "$STOPPED_RUN" = 1 ]; then [ "$st" = stopped ] && sel+=("$id")
            else [ "$st" = running ] && sel+=("$id"); fi
        done
        [ "$STOPPED_RUN" != 1 ] && [ ${#sel[@]} -gt 0 ] && mapfile -t sel < <(ud_filter "$(date +%u)" "${sel[@]}")   # UPDATE_DAYS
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
        guest_run "$id"
        [ -e "$RUN_DIR/kuma.$id" ] && kuma_stop "$(cat "$RUN_DIR/kuma.$id")"   # whichever way it ended
        major_pin_remove "$id"
        [ -e "$RUN_DIR/histpending.$id" ] &&
            history_after "$id" "$(grep -E "^(ct|vm)=$id " "$RUN_DIR/results" | tail -n 1 | grep -oE 'status=[a-z-]+' | cut -d= -f2)"
        second_note "$id"   # (secondcheck.sh)
        tf_record "$id"
    done
    not_looked_notice
    tf_stuck_notice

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
        GL="" secrepo_check host "$(hostname)" "$(sh -c "$SECREPO_SH" 2>/dev/null)"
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
    mqtt_send
    ping_send "$ping" "$([ $((rb + fl)) -eq 0 ] && echo success || echo fail)" "$title"$'\n'"$body"
    [ $((rb + fl)) -eq 0 ]
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
