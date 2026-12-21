# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# vzdump.sh -- functions only, sourced by guests.sh: the vzdump fallback for guests on storage without snapshots.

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
