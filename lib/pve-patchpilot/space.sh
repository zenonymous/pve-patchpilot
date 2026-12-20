# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# space.sh -- functions only, sourced by guests.sh: what each snapshot really costs, pool history and forecast,
# snapshot budget, and the `pve-patchpilot space` command.
#
# Snapshot cost comes from thin_ls (thin-provisioning-tools), which reads the pool's metadata through a metadata
# snapshot: reserved with `dmsetup message <pool>-tpool 0 reserve_metadata_snap`, always released afterwards (also
# when interrupted; a reservation left by a crashed run is recognised by its marker file and released next time).
# A reservation held by another tool is left alone and the costs are skipped.

dm_name() { sed 's/-/--/g' <<<"${1%/*}"; }   # VG name with dm escaping
thin_dm()  { printf '%s-%s' "$(dm_name "$1")" "$(sed 's/-/--/g' <<<"${1#*/}")"; }

# thin_costs VG/POOL OUTDIR -> OUTDIR/lvs ("lv|thin_id|time") and OUTDIR/thinls ("dev mapped exclusive"); rc 1 + reason
thin_costs() {
    local pool=$1 out=$2 dm tp held mark
    mark=$PP_STATE_DIR/.thin-metasnap-$(thin_dm "$1")
    command -v thin_ls >/dev/null || { echo "thin_ls not installed (thin-provisioning-tools)"; return 1; }
    dm=$(thin_dm "$pool"); tp=$dm-tpool
    dmsetup status "$tp" >/dev/null 2>&1 || { echo "pool $pool has no active thin-pool device"; return 1; }
    # one measurement at a time (nightly snapshot budget, `space`, two `space` commands): with the lock held, a
    # marker can only be left by a run that crashed, so its reservation is safe to release
    (
        exec {lk}>"$PP_STATE_DIR/.thin-metasnap.lock"
        flock -w 900 "$lk" || { echo "another pve-patchpilot is measuring $pool; skipped"; exit 1; }
        held=$(dmsetup status "$tp" | awk '{print $7}')
        if [ "$held" != "-" ]; then
            if [ -e "$mark" ]; then dmsetup message "$tp" 0 release_metadata_snap 2>/dev/null; rm -f "$mark"
            else echo "another tool holds the metadata snapshot of $pool; skipped"; exit 1; fi
        fi
        lvs --noheadings --separator '|' -o lv_name,thin_id,lv_time -S "vg_name=${pool%/*} && pool_lv=${pool#*/}" 2>/dev/null |
            sed 's/^ *//' >"$out/lvs"
        trap 'dmsetup message "$tp" 0 release_metadata_snap 2>/dev/null; rm -f "$mark"' EXIT
        trap 'exit 130' INT TERM HUP
        touch "$mark"
        dmsetup message "$tp" 0 reserve_metadata_snap 2>/dev/null || { trap - EXIT; rm -f "$mark"; echo "could not reserve the metadata snapshot of $pool"; exit 1; }
        timeout 600 thin_ls --metadata-snap --no-headers -o DEV,MAPPED_BYTES,EXCLUSIVE_BYTES "/dev/mapper/${dm}_tmeta" 2>/dev/null >"$out/thinls" ||
            { echo "thin_ls failed on $pool"; exit 1; }
    )
}

# snap_costs VG/POOL -> "id<TAB>snapshot<TAB>exclusive<TAB>mapped<TAB>created", most expensive first (rc 1 + reason)
snap_costs() {
    local d r=0
    d=$(mktemp -d)
    if thin_costs "$1" "$d" >"$d/why"; then python3 -I "$PP_LIB_DIR/space.py" snaps "$d/lvs" "$d/thinls"
    else cat "$d/why"; r=1; fi
    rm -rf "$d"; return $r
}

thin_pools() { lvs --noheadings -o vg_name,lv_name -S segtype=thin-pool 2>/dev/null | awk '{print $1"/"$2}'; }
gib() { awk -v b="$1" 'BEGIN{printf (b >= 1073741824 ? "%.1f GiB" : "%.0f MiB"), (b >= 1073741824 ? b/1073741824 : b/1048576)}'; }

# pool_history_add -- one line per thin pool per run: "epoch pool data% meta%" (120 days kept)
pool_history_add() {
    local f=$PP_STATE_DIR/pool-history.tsv now; now=$(date +%s)
    { [ -r "$f" ] && awk -F'\t' -v cut=$((now - 120 * 86400)) '$1 >= cut' "$f"
      lvs --noheadings --nosuffix -o vg_name,lv_name,data_percent,metadata_percent -S segtype=thin-pool 2>/dev/null |
          awk -v t="$now" '{gsub(",", "."); printf "%s\t%s/%s\t%s\t%s\n", t, $1, $2, $3, $4}'; } >"$f.tmp" && mv "$f.tmp" "$f"
}

# pool_forecast POOL -> "rate<TAB>current<TAB>days-to-warn<TAB>days-to-max" (empty: too little history)
pool_forecast() {
    python3 -I "$PP_LIB_DIR/space.py" forecast "$PP_STATE_DIR/pool-history.tsv" "$1" "$(date +%s)" \
        "$THIN_WARN_DATA_PCT" "$THIN_MAX_DATA_PCT"
}

# forecast_text POOL RATE CUR DW DM -> one readable line
forecast_text() {
    local p=$1 rate=$2 cur=$3 dw=$4 dm=$5
    if [ "$dm" = "-" ]; then printf 'thin pool %s: %s%% used, not growing (%s%%/day over 30 days)' "$p" "$cur" "$rate"; return; fi
    printf 'thin pool %s: %s%% used, growing %s%%/day: %s%% around %s, %s%% (updates stop) around %s' "$p" "$cur" "$rate" \
        "$THIN_WARN_DATA_PCT" "$(date -d "+$dw days" +%F)" "$THIN_MAX_DATA_PCT" "$(date -d "+$dm days" +%F)"
}

# pool_forecast_notices -- nightly: a notice when a pool reaches the update limit within POOL_FORECAST_DAYS
pool_forecast_notices() {
    local p rate cur dw dm
    [ "${POOL_FORECAST_DAYS:-0}" -gt 0 ] || return 0
    for p in $(thin_pools); do
        IFS=$'\t' read -r rate cur dw dm < <(pool_forecast "$p") || continue
        [ -n "$dm" ] && [ "$dm" != "-" ] && [ "$dm" -le "$POOL_FORECAST_DAYS" ] || continue
        notice "pool-forecast:$p:$(date +%G-%V)" "$(forecast_text "$p" "$rate" "$cur" "$dw" "$dm"). To see what each snapshot holds: pve-patchpilot space"
    done
}

# snap_budget_prune -- (not in dry runs: measuring reserves the pools' metadata snapshots) SNAP_BUDGET_GB > 0: per guest, while its update snapshots other than the newest hold more than
# the budget exclusively, delete the oldest of them (never the newest, never snapshots made by anything else)
snap_budget_prune() {
    local p id snaps n i sum budget tries
    [ "${SNAP_BUDGET_GB:-0}" -gt 0 ] || [ -n "${SNAP_BUDGET_BYTES:-}" ] || return 0
    budget=${SNAP_BUDGET_BYTES:-$((SNAP_BUDGET_GB * 1073741824))}   # SNAP_BUDGET_BYTES: tests only
    for p in $(thin_pools); do
        for tries in 1 2 3 4 5 6 7 8 9 10; do
            local costs; costs=$(snap_costs "$p") || { log "snapshot budget: $costs"; break; }
            local acted=0
            for id in $(awk -F'\t' '{print $1}' <<<"$costs" | sort -un); do
                # dated update snapshots only (as snap_list): never failed-state or pre-release snapshots
                mapfile -t snaps < <(awk -F'\t' -v id="$id" -v pre="$SNAP_PREFIX-" '$1==id && index($2,pre)==1 &&
                    substr($2, length(pre)+1) ~ /^[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9](-[0-9]+)?$/ {print $2}' <<<"$costs" | sort)
                n=${#snaps[@]}; [ "$n" -ge 2 ] || continue
                sum=0
                for ((i = 0; i < n - 1; i++)); do
                    sum=$((sum + $(awk -F'\t' -v id="$id" -v s="${snaps[i]}" '$1==id && $2==s {print $3}' <<<"$costs")))
                done
                [ "$sum" -gt "$budget" ] || continue
                lvm_quiet "$(g_cli "$id")" delsnapshot "$id" "${snaps[0]}" 9>&- &&
                    log "snapshot budget: $(g_label "$id")$id: deleted ${snaps[0]} (older update snapshots held $(gib "$sum"), budget $(gib "$budget"))" && acted=1
            done
            [ "$acted" = 1 ] || break   # re-measure after deleting: shared blocks may now belong to one snapshot
        done
    done
}

cmd_space() {
    local p sz d m rate cur dw dm costs id snap ex mp cr n tot shown sel=""
    while [ $# -gt 0 ]; do
        case $1 in
            --guest) sel=${2:?--guest needs an ID}; shift ;;
            -h|--help) echo "usage: pve-patchpilot space [--guest ID]   pool use, trend and what each snapshot really holds"; return 0 ;;
            *) die "unknown argument: $1" ;;
        esac; shift
    done
    for p in $(thin_pools); do
        read -r sz d m < <(lvs --noheadings --units g --nosuffix -o lv_size,data_percent,metadata_percent "$p" | tr ',' '.')
        printf 'Thin pool %s: %s GiB, data %s%%, metadata %s%%\n' "$p" "${sz%.*}" "$d" "$m"
        thin_provision_lines | grep -F " $p:" | sed 's/^thin pool [^:]*: /  /; s/, data .*//; s/$/ allocated to volumes/'
        if IFS=$'\t' read -r rate cur dw dm < <(pool_forecast "$p"); then echo "  trend: $(forecast_text "$p" "$rate" "$cur" "$dw" "$dm" | sed 's/^thin pool [^:]*: //')"
        else echo "  trend: not enough history yet (each nightly run records the pool; needs 5 runs over 5 days)"; fi
        if ! costs=$(snap_costs "$p"); then echo "  snapshot costs: $costs"; echo; continue; fi
        echo "  Snapshots, by the space only they use (what deleting each one frees):"
        n=0; tot=0; shown=0
        while IFS=$'\t' read -r id snap ex mp cr; do
            [ -n "$id" ] || continue
            [ -n "$sel" ] && [ "$id" != "$sel" ] && continue
            n=$((n + 1)); tot=$((tot + ex))
            [ "$shown" -lt 25 ] || continue; shown=$((shown + 1))
            printf '    %-6s %-16s %-30s %10s   %s\n' "$(g_label "$id" 2>/dev/null)$id" "$(g_name "$id" 2>/dev/null | cut -c1-16)" "$snap" "$(gib "$ex")" "$cr"
        done <<<"$costs"
        [ "$n" -gt "$shown" ] && echo "    ... $((n - shown)) more"
        printf '  %d snapshot(s), %s used by them alone. Several snapshots of one disk can share blocks: deleting them\n' "$n" "$(gib "$tot")"
        echo "  together frees more than the sum. Delete one: pct delsnapshot ID NAME (qm for VMs)."
        echo
    done
}
