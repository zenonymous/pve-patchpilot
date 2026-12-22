# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# drill.sh -- functions only, sourced by guests.sh: backup coverage and restore drills.
#
#   pve-patchpilot backups                         which guests have a backup, how old, which job; last drills
#   pve-patchpilot restore-drill ID [--backup VOLID] [--storage STORAGE] [--keep]
#
# A restore drill restores a guest's newest backup (or VOLID) as a new, offline guest (no network, no bind mounts,
# no passed-through devices, not started at boot, tagged rehearsal + exclude), boots it and checks it against the
# live guest: no new failed services (network-only ones aside), the same services, ports and containers (local
# fingerprint), and the data checks (CANARIES) with their counts next to the live ones. Then it is destroyed (--keep
# leaves it for a look). Result: PASS, PARTIAL (boots, something missing: listed) or FAIL (doesn't restore/boot).
# Room is checked first: the restore must not push the thin pool past THIN_MAX_DATA_PCT.
# RESTORE_DRILL=1: the monthly stopped-guest run drills every guest that has a backup of at most
# RESTORE_DRILL_MAX_GB, one after another, and reports. State: $PP_STATE_DIR/drills.tsv.

DRILL_NET_UNITS='^(networking\.service|ifup@.*|ifupdown-pre\.service|.*-wait-online\.service|systemd-networkd\.service|NetworkManager\.service|chrony\.service|chronyd\.service|ntp\.service|ntpsec\.service|systemd-timesyncd\.service|postfix@-\.service)$'

backups_list() { # -> drill.py backups lines for every active backup storage
    local st
    for st in $(pvesm status --content backup 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}'); do
        printf '%s\t%s\n' "$st" "$(pvesh get "/nodes/$NODE/storage/$st/content" --content backup --output-format json 2>/dev/null | tr -d '\n')"
    done | python3 -I "$PP_LIB_DIR/drill.py" backups "${VZDUMP_NOTES_PREFIX:-}"
}

# guests_usage -> "id<TAB>label<TAB>name<TAB>used-bytes<TAB>storages" (used: thin volumes' allocated data)
guests_usage() {
    local f id lab used
    declare -A u=()
    while read -r n s p; do
        [[ $n =~ ^vm-([0-9]+)-disk- ]] || continue
        u[${BASH_REMATCH[1]}]=$(( ${u[${BASH_REMATCH[1]}]:-0} + $(awk -v s="$s" -v p="${p:-0}" 'BEGIN{printf "%d", s * p / 100}') ))
    done < <(lvs --noheadings --units b --nosuffix -o lv_name,lv_size,data_percent 2>/dev/null | tr ',' '.')
    for f in "$PP_PVE_DIR"/lxc/*.conf "$PP_PVE_DIR"/qemu-server/*.conf; do
        [ -r "$f" ] || continue
        id=${f##*/}; id=${id%.conf}; [[ $f == */lxc/* ]] && lab=CT || lab=VM
        grep -q '^template: 1' "$f" && continue
        awk -v id="$id" -v l="$lab" -v used="${u[$id]:-0}" -F': ' '/^\[/{exit} $1 ~ /^(hostname|name)$/ {n=$2}
            $1 ~ /^(rootfs|mp[0-9]+|(ide|sata|scsi|virtio)[0-9]+|efidisk0)$/ && $2 !~ /^\// && $2 !~ /media=cdrom|cloudinit/ {split($2, a, ":"); if (!(a[1] in s)) {s[a[1]]=1; st = st (st ? "," : "") a[1]}}
            END {printf "%s\t%s\t%s\t%s\t%s\n", id, l, n, used, st}' "$f"
    done | sort -n
}

backup_coverage() { # -> drill.py coverage lines
    local w ids p
    w=$(mktemp -d)
    guests_usage >"$w/guests"
    backups_list >"$w/backups"
    ids=$(cut -f1 "$w/guests" | paste -sd,)
    for p in $(pvesh get /pools --output-format json 2>/dev/null | python3 -I -c 'import json,sys; [print(x["poolid"]) for x in json.load(sys.stdin)]' 2>/dev/null); do
        printf '%s\t%s\n' "$p" "$(pvesh get "/pools/$p" --output-format json 2>/dev/null | python3 -I -c 'import json,sys; print(",".join(str(m["vmid"]) for m in json.load(sys.stdin).get("members", []) if "vmid" in m))' 2>/dev/null)"
    done >"$w/pools"
    python3 -I "$PP_LIB_DIR/drill.py" jobs "$PP_PVE_DIR/jobs.cfg" "$ids" "$w/pools" >"$w/jobs"
    python3 -I "$PP_LIB_DIR/drill.py" coverage "$w/guests" "$w/backups" "$w/jobs" "$(date +%s)" "${BACKUP_MAX_AGE_DAYS:-8}"
    rm -rf "$w"
}

drill_last() { # id -> "date result summary" of the last drill
    local t r v
    IFS=$'\t' read -r t _ _ r v < <(awk -F'\t' -v id="$1" '$2==id {l=$0} END{if (l) print l}' "$PP_STATE_DIR/drills.tsv" 2>/dev/null) || return 0
    [ -n "$t" ] && printf '%s %s %s\n' "$(date -d "@$t" +%F)" "$r" "$v"
}

cmd_backups() {
    local id st txt l
    [ "${1:-}" = -h ] || [ "${1:-}" = --help ] && { sed -n '/^#   pve-patchpilot backups/,/^#   pve-patchpilot restore/p' "$PP_LIB_DIR/drill.sh" | sed 's/^# \{0,1\}//'; return 0; }
    while IFS=$'\t' read -r id st txt; do
        case $st in ok) m="ok  " ;; old|nojob|badverify) m="WARN" ;; *) m="NONE" ;; esac
        printf '%s %s\n' "$m" "$txt"
        l=$(drill_last "$id"); [ -n "$l" ] && printf '       last restore drill: %s\n' "$l"
    done < <(backup_coverage)
    return 0
}

# drill_one ID [VOLID] [STORAGE] [KEEP] -> prints the report; sets DRILL_RESULT (PASS|PARTIAL|FAIL|SKIP); rc 0 = PASS
drill_one() {
    local id=$1 volid=${2:-} st=${3:-} keep=${4:-0} kind name tmp out need size used pct_now psize r live_fp missing newf cv
    DRILL_RESULT=FAIL
    g_cfg "$id" >/dev/null 2>&1 || { echo "guest $id does not exist"; DRILL_RESULT=SKIP; return 1; }
    kind=$(g_kind "$id"); GL=$(g_label "$id"); name=$(g_name "$id")
    if [ -z "$volid" ]; then
        volid=$(backups_list | awk -F'\t' -v id="$id" '$1==id {print ($6=="own" ? 0 : 1) "\t" (9999999999 - $3) "\t" $2}' | sort | head -n 1 | cut -f3)
        [ -n "$volid" ] || { echo "$GL$id $name: no backup to drill"; DRILL_RESULT=SKIP; return 1; }
    fi
    size=$(backups_list | awk -F'\t' -v v="$volid" '$2==v {print $4}')
    st=${st:-$(guests_usage | awk -F'\t' -v id="$id" '$1==id {split($5, a, ","); print a[1]}')}
    used=$(guests_usage | awk -F'\t' -v id="$id" '$1==id {print $4}')
    need=${used:-0}; [ "$need" -gt 0 ] || need=$(( ${size:-0} * 3 ))
    read -r kn pn < <(storage_pool_spec "$st")
    if [ "$kn" = lvmthin ]; then
        read -r psize pct_now < <(lvs --noheadings --units b --nosuffix -o lv_size,data_percent "$pn" 2>/dev/null | tr ',' '.')
        if [ -n "$psize" ] && awk -v s="$psize" -v p="$pct_now" -v n="$need" -v m="$THIN_MAX_DATA_PCT" 'BEGIN{exit !((s*p/100 + n) / s * 100 >= m)}'; then
            echo "$GL$id $name: not enough room on $st for a restore drill (needs about $(gib "$need"); pool at ${pct_now}%, limit ${THIN_MAX_DATA_PCT}%)"
            DRILL_RESULT=SKIP; return 1
        fi
    fi
    tmp=$(pvesh get /cluster/nextid 2>/dev/null) || { echo "no free guest ID"; return 1; }
    echo "$GL$id $name: restoring $volid as $(g_label "$id")$tmp on $st (offline) ..."
    if [ "$kind" = qemu ]; then out=$(timeout 14400 qmrestore "$volid" "$tmp" --storage "$st" --unique 1 2>&1)
    else out=$(timeout 14400 pct restore "$tmp" "$volid" --storage "$st" --unique 1 2>&1); fi || {
        r=$(grep -m1 -iE 'error|fail|unable|corrupt|unexpected' <<<"$out" || tail -n 1 <<<"$out")
        echo "FAIL: the backup did not restore: ${r:0:200}"
        g_cfg "$tmp" >/dev/null 2>&1 && rh_destroy "$tmp"
        drill_record "$id" "$volid" FAIL "did not restore: ${r:0:150}"; return 1
    }
    # offline and inert: the same config filter as rehearsal clones
    if [ "$kind" = qemu ]; then
        rh_config_qemu "$tmp" "$tmp" "$name" <"$PP_PVE_DIR/qemu-server/$tmp.conf" | sed -E "s/^name: (.*)-rehearsal$/name: \1-drill/; s|^description: .*|description: pve-patchpilot restore drill of VM$id from $volid (offline; removed automatically)|" >"$PP_RUN_TMP.cfg" &&
            cat "$PP_RUN_TMP.cfg" >"$PP_PVE_DIR/qemu-server/$tmp.conf"
    else
        rh_config "$tmp" "$tmp" "$name" <"$PP_PVE_DIR/lxc/$tmp.conf" | sed -E "s/^hostname: (.*)-rehearsal$/hostname: \1-drill/; s|^description: .*|description: pve-patchpilot restore drill of CT$id from $volid (offline; removed automatically)|" >"$PP_RUN_TMP.cfg" &&
            cat "$PP_RUN_TMP.cfg" >"$PP_PVE_DIR/lxc/$tmp.conf"
    fi
    rm -f "$PP_RUN_TMP.cfg"
    if ! "$(g_cli "$tmp")" start "$tmp" >/dev/null 2>&1 9>&-; then
        echo "FAIL: the restored guest does not start"; [ "$keep" = 1 ] || rh_destroy "$tmp"
        drill_record "$id" "$volid" FAIL "restored, but does not start"; return 1
    fi
    if ! rh_wait "$tmp"; then
        echo "FAIL: the restored guest did not finish booting"; [ "$keep" = 1 ] || rh_destroy "$tmp"
        drill_record "$id" "$volid" FAIL "restored, did not finish booting"; return 1
    fi
    # the live guest is the reference (when it runs), both seen locally, without network
    live_fp=""; missing=""; newf=""
    if [ "$(g_status "$id")" = running ] && { [ "$kind" = lxc ] || g_agent_up "$id"; }; then
        fp_take "$id" "" >"$PP_RUN_TMP.fplive"; fp_take "$tmp" "" >"$PP_RUN_TMP.fpdrill"
        missing=$(FINGERPRINT_IGNORE="${FINGERPRINT_IGNORE:-} web:*" fp_diff "$PP_RUN_TMP.fplive" "$PP_RUN_TMP.fpdrill" | paste -sd',' | sed 's/,/, /g')
        newf=$(comm -13 <(g_failed_units "$id" | sort) <(g_failed_units "$tmp" | sort) | grep -vE "$DRILL_NET_UNITS" | paste -sd' ')
        live_fp=1
    else
        newf=$(g_failed_units "$tmp" | grep -vE "$DRILL_NET_UNITS" | paste -sd' ')
    fi
    rm -f "$PP_RUN_TMP.fplive" "$PP_RUN_TMP.fpdrill"
    # data checks: the restored copy's counts next to the live ones (a backup is older: fewer is normal)
    cv=""
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ]; then
        CANARIES=(); conf_load guest "$PP_CONF_DIR/guests.d/$id.conf" 2>/dev/null
        if [ ${#CANARIES[@]} -gt 0 ]; then
            cv=$(paste <(canary_take "$tmp") <([ "$(g_status "$id")" = running ] && canary_take "$id") |
                 awk -F'\t' '{printf "%s%s: %s in the backup%s", (NR>1?"; ":""), $1, $2, ($4 != "" ? " (live: " $4 ")" : "")}')
        fi
    fi
    if [ -z "$missing" ] && [ -z "$newf" ]; then DRILL_RESULT=PASS; else DRILL_RESULT=PARTIAL; fi
    r="restores and boots"
    [ -n "$live_fp" ] && [ -z "$missing" ] && r+=", all services, ports and containers of the live guest present"
    [ -n "$missing" ] && r+="; missing compared with the live guest: $missing"
    [ -n "$newf" ] && r+="; failed services: $newf"
    [ -n "$cv" ] && r+="; data: $cv"
    echo "$DRILL_RESULT: $r"
    if [ "$keep" = 1 ]; then echo "kept as $(g_label "$tmp")$tmp (offline). Remove: $(g_cli "$tmp") stop $tmp; $(g_cli "$tmp") destroy $tmp --purge"
    else rh_destroy "$tmp"; fi
    drill_record "$id" "$volid" "$DRILL_RESULT" "$r"
    [ "$DRILL_RESULT" = PASS ]
}
drill_record() { # id volid result summary
    printf '%s\t%s\t%s\t%s\t%s\n' "$(date +%s)" "$1" "$2" "$3" "$(tr '\t\n' '  ' <<<"$4" | cut -c1-400)" >>"$PP_STATE_DIR/drills.tsv"
}

cmd_drill() {
    local id="" volid="" st="" keep=0
    while [ $# -gt 0 ]; do
        case $1 in
            --backup) volid=${2:?--backup needs a VOLID}; shift ;;
            --storage) st=${2:?--storage needs a storage}; shift ;;
            --keep) keep=1 ;;
            -h|--help) sed -n '/^#   pve-patchpilot restore-drill/,/^# RESTORE_DRILL/p' "$PP_LIB_DIR/drill.sh" | sed 's/^# \{0,1\}//'; return 0 ;;
            [0-9]*) id=$1 ;;
            *) die "unknown argument: $1" ;;
        esac; shift
    done
    [ -n "$id" ] || die "usage: pve-patchpilot restore-drill ID [--backup VOLID] [--storage STORAGE] [--keep]"
    take_lock 0
    PP_RUN_TMP=$(mktemp -u "/run/pve-patchpilot-drill.XXXXXX")
    drill_one "$id" "$volid" "$st" "$keep"
}

# monthly (stopped-guest run, RESTORE_DRILL=1): drill each guest with a backup of at most RESTORE_DRILL_MAX_GB
drill_monthly() {
    local id size out lines="" n=0 bad=0 ids
    [ "${RESTORE_DRILL:-0}" = 1 ] || return 0
    PP_RUN_TMP=$RUN_DIR/drill
    ids=" $(all_guest_ids | paste -sd' ') "
    while IFS=$'\t' read -r id size; do
        [[ $ids == *" $id "* ]] || continue   # backups of deleted guests (or of another node's) are not drilled
        [ "$size" -le $(( ${RESTORE_DRILL_MAX_GB:-50} * 1073741824 )) ] || { lines+="- $(g_label "$id")$id: skipped, newest backup larger than ${RESTORE_DRILL_MAX_GB:-50} GiB"$'\n'; continue; }
        out=$(drill_one "$id" 2>&1 | tail -n 1)   # a subshell: the result comes from the text
        log "restore drill $(g_label "$id")$id: $out"
        case $out in
            PASS:*) n=$((n + 1)) ;;
            FAIL:*|PARTIAL:*) n=$((n + 1)); bad=$((bad + 1)) ;;
            *) out="skipped: $out" ;;   # no backup, not enough room: not a drill
        esac
        lines+="- $(g_label "$id")$id $(g_name "$id"): $out"$'\n'
    done < <(backups_list | awk -F'\t' '$6=="own" && !seen[$1]++ {print $1"\t"$4}')
    [ "$n" -gt 0 ] || [ -n "$lines" ] || return 0
    notify "pve restore drills: $n run, $bad not passed" "$([ "$bad" -gt 0 ] && echo high || echo default)" "$([ "$bad" -gt 0 ] && echo warning || echo floppy_disk)" "$lines"
}
