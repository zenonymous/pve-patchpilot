#!/bin/bash
# pve-patchpilot host -- full-upgrade the PVE host, reboot only for a new kernel, detect (never perform) major upgrades.
# With the root filesystem on LVM (free space in its volume group) or on ZFS (proxmox-boot-tool: UEFI + systemd-boot, or
# GRUB on legacy BIOS or with Secure Boot),
# / is snapshotted before the upgrade; if the check after the reboot fails, the host is rolled back to it (LVM: merge;
# ZFS: rolled back by the initramfs during a one-shot boot) and host updates are put on hold until you release them.
#
#   pve-patchpilot host [--dry-run] [--allow-cluster]   weekly run (refuses on a cluster node unless allowed)
#   pve-patchpilot host --post-boot                     verification after a pve-patchpilot reboot (postboot.service)
#   pve-patchpilot host --rollback-root [--yes]         merge the root snapshot back and reboot (asks first)
#   pve-patchpilot host --drop-root-snapshot            keep the current state, delete the root snapshot
#   pve-patchpilot host --release-hold                  allow host updates again after a rollback
#   pve-patchpilot host --check-root-snapshot           take a root snapshot and drop it again (no reboot): can it work here?
#   pve-patchpilot host --setup-kernel-trial [--yes]    one-time boot setup so new kernels are tried once first (UEFI):
#                       GRUB_DEFAULT=saved + panic=30 (/etc/default/grub.d/pve-patchpilot.cfg), \EFI\pp-trial\ on the
#                       EFI partition, one UEFI boot entry outside the boot order. With proxmox-boot-tool + systemd-boot:
#                       panic=30 in /etc/kernel/cmdline only (trials use the one-shot entry). With proxmox-boot-tool +
#                       GRUB (legacy BIOS, Secure Boot): nothing changes (trials use an entry in custom.cfg, booted once through
#                       grubenv's next_entry). With Secure Boot on and GRUB on /boot/efi: no UEFI entry, but one in
#                       /boot/grub/custom.cfg while a trial is pending. --remove-kernel-trial undoes it all.
#   pve-patchpilot host --test-kernel-trial [--yes]     unattended test (4 boots): one-time boot of another installed
#                       kernel, back to the default, then a trial kernel that panics -> automatic fallback
#   pve-patchpilot host --test-root-snapshot good|fail|all [--yes]
#                       test the whole path without updating: snapshot, reboot, check; "fail" forces the check to
#                       fail, so the host is rolled back (a second reboot) and put on hold. "all" runs both on its
#                       own (3 reboots, no interaction), releases the test's hold and reports the result by
#                       notification and in /var/lib/pve-patchpilot/host-test-report.txt
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
PP_TAG=pve-patchpilot-host
PP_LIB_DIR=${PP_LIB_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}
. "$PP_LIB_DIR/common.sh"
. "$PP_LIB_DIR/away.sh"
. "$PP_LIB_DIR/checks.sh"
. "$PP_LIB_DIR/hostchecks.sh"
. "$PP_LIB_DIR/kuma.sh"
. "$PP_LIB_DIR/mqtt.sh"
. "$PP_LIB_DIR/hostnet.sh"
. "$PP_LIB_DIR/hosthw.sh"
. "$PP_LIB_DIR/guesttest.sh"
. "$PP_LIB_DIR/digest.sh"

POST_BOOT=0 ACTION="" TEST_MODE="" YES=0
while [ $# -gt 0 ]; do
    case $1 in
        --dry-run) DRY_RUN=1 ;;
        --post-boot) POST_BOOT=1 ;;
        --allow-cluster) ALLOW_CLUSTER=1 ;;
        --rollback-root) ACTION=rollback ;;
        --drop-root-snapshot) ACTION=drop ;;
        --release-hold) ACTION=release ;;
        --check-root-snapshot) ACTION=check ;;
        --setup-kernel-trial) ACTION=kt-setup ;;
        --remove-kernel-trial) ACTION=kt-remove ;;
        --test-kernel-trial) ACTION=kt-test ;;
        --test-root-snapshot) ACTION="test"; TEST_MODE=${2:-}; shift ;;
        --yes|-y) YES=1 ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done
MARKER=$PP_STATE_DIR/host-reboot.pending      # written after the snapshot: gone again after a rollback
SNAPINFO=$PP_STATE_DIR/host-snapshot.info     # written before the snapshot: still there after a rollback
HOLD=$PP_STATE_DIR/host-hold                  # host updates paused (after a rollback or an interrupted update)
RB_AGAIN=$PP_STATE_DIR/host-rollback.again    # after a rollback (LVM): one more reboot was needed, and is done only once
ESP_NOTE=pve-patchpilot-rollback.txt          # on the EFI partition, which a root rollback does not touch
ESP_LOG=pve-patchpilot-rollback.log           # the failed boot's journal etc.: the rollback erases it from /
RB_LV=pp-rollback-log                         # LVM without an EFI partition (legacy BIOS): a volume that takes both
[ "$POST_BOOT" = 1 ] || cluster_guard || exit 3
case ${ACTION:-} in   # the self-tests reboot several times, unattended
    test|kt-test) if root_unlock_prompt; then die "$UNLOCK_WHY: the self-test's reboots would wait at that prompt (ROOT_UNLOCK_UNATTENDED=1 if it unlocks by itself)"; fi ;;
esac

kv() { # FILE KEY=VALUE... -> strict-syntax file for conf_load. Single quotes: taken literally (unit names like
    # mnt-nas\x2dbackup.mount keep their backslash); only ' and newlines can't be stored and are dropped.
    local f=$1 a; shift
    for a in "$@"; do printf "%s='%s'\n" "${a%%=*}" "$(tr -d "'\n" <<<"${a#*=}")"; done >"$f"
}
# busy_wait -> rc 0 once nothing is running that a reboot would break (waits up to REBOOT_BUSY_WAIT_MIN, 60): on PVE a
# vzdump backup, on a Backup Server its running tasks (a backup into it, verify, garbage collection, sync). A reboot
# deferred to next week would go without the root snapshot taken for this upgrade. (A guest run can't be active here:
# this run holds the run lock, so a guest run that started meanwhile is only waiting for it.)
host_busy() { # -> what is running, or nothing
    case $PRODUCT in
        pbs) proxmox-backup-manager task list --output-format json 2>/dev/null | python3 -I -c 'import json, sys
try: t = json.load(sys.stdin)
except ValueError: t = []
r = [x.get("worker_type", "?") for x in t if isinstance(x, dict) and not x.get("endtime")]
if r: print("Backup Server task(s): " + ", ".join(sorted(set(r))))' ;;
        *) pgrep -x vzdump >/dev/null && echo "a vzdump backup" ;;
    esac
    return 0
}
busy_wait() {
    local i b
    for ((i = 0; i <= ${REBOOT_BUSY_WAIT_MIN:-60}; i++)); do
        b=$(host_busy); [ -n "$b" ] || return 0
        [ "$i" = 0 ] && log "reboot waits for $b (up to ${REBOOT_BUSY_WAIT_MIN:-60} min)"
        [ "${DRY_RUN:-0}" = 1 ] && return 1
        sleep 60
    done
    return 1
}
esp_dir() { mountpoint -q /boot/efi 2>/dev/null && echo /boot/efi; }
# ---------- EFI system partitions of proxmox-boot-tool hosts (not mounted; one per boot disk) + systemd-boot ----------
PBT_UUIDS=/etc/kernel/proxmox-boot-uuids
SDB_VARS=/sys/firmware/efi/efivars
SDB_GUID=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f   # systemd-boot's vendor GUID (LoaderEntryOneShot etc.)
pbt_host() { [ -s "$PBT_UUIDS" ]; }
sb_on() { # -> rc 0 if the firmware enforces Secure Boot (EFI variable: 4 bytes of attributes, then the value)
    [ "$(tail -c 1 "$SDB_VARS/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c" 2>/dev/null | od -An -tu1 | tr -d ' ')" = 1 ]
}
pbt_sdboot() { # -> rc 0 if proxmox-boot-tool manages the ESPs and this boot came through systemd-boot (UEFI)
    pbt_host && [ -d /sys/firmware/efi ] && command -v bootctl >/dev/null && tr -d '\0' 2>/dev/null <"$SDB_VARS/LoaderInfo-$SDB_GUID" | finds systemd-boot
}
# esp_each FUNC [ARGS] -> FUNC runs with $ESP set to each EFI system partition: proxmox-boot-tool's (mounted for the
# call; a root rollback must find the same files on whichever disk the firmware boots), else /boot/efi.
# rc 1 if no ESP was found or FUNC failed on any of them.
esp_each() {
    local f=$1 u d rc=0 n=0; shift
    if ! pbt_host; then ESP=$(esp_dir) ESP_UUID=""; [ -n "$ESP" ] || return 1; "$f" "$@"; return; fi
    while read -r u; do
        [[ $u =~ ^[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}$ ]] && [ -e "/dev/disk/by-uuid/$u" ] || continue
        d=$(mktemp -d) || return 1
        if mount -t vfat "/dev/disk/by-uuid/$u" "$d" 2>/dev/null; then
            ESP=$d ESP_UUID=$u; "$f" "$@" || rc=1; n=$((n + 1)); sync; umount "$d" || rc=1
        else log "WARN: could not mount the EFI partition $u"; rc=1; fi
        rmdir "$d" 2>/dev/null
    done <"$PBT_UUIDS"
    [ "$n" -gt 0 ] || return 1
    return $rc
}
# systemd-boot one-shot entry (EFI variable LoaderEntryOneShot): the boot loader boots it once and deletes the variable
# itself before starting it. Unlike `proxmox-boot-tool kernel pin --next-boot` (loader.conf default, cleared by a service
# once the system is up), a kernel that never reaches user space can't make it stick.
# (efivarfs files can't seek: read them through cat; 4 bytes of attributes, then the UTF-16 entry id)
sdb_oneshot_get() { [ -r "$SDB_VARS/LoaderEntryOneShot-$SDB_GUID" ] && cat "$SDB_VARS/LoaderEntryOneShot-$SDB_GUID" 2>/dev/null | tail -c +5 | tr -d '\0'; }
sdb_oneshot_set() { # ENTRY-ID (file name in loader/entries) -> rc 0 if the variable now names it; on failure it is cleared
    bootctl set-oneshot "$1" >/dev/null 2>&1 || { log "WARN: bootctl set-oneshot $1 failed"; sdb_oneshot_clear; return 1; }
    [ "$(sdb_oneshot_get)" = "$1" ] || { log "WARN: one-shot boot entry not set (reads '$(sdb_oneshot_get)')"; sdb_oneshot_clear; return 1; }
}
sdb_oneshot_clear() { [ -e "$SDB_VARS/LoaderEntryOneShot-$SDB_GUID" ] && bootctl set-oneshot "" >/dev/null 2>&1; return 0; }
# proxmox-boot-tool + GRUB: legacy BIOS, or UEFI with Secure Boot (shim + signed GRUB). Both keep grub.cfg, grubenv and the
# kernels in the same places on the ESP; the kernels we copy there are Proxmox's signed ones, so shim accepts them.
pbt_grub() { pbt_host && command -v grub-editenv >/dev/null && proxmox-boot-tool status 2>/dev/null | finds 'configured with: grub'; }
PBT_MODE=""; if pbt_host; then if pbt_sdboot; then PBT_MODE=sdboot; elif pbt_grub; then PBT_MODE=grub; fi; fi
# one-time boot entries on proxmox-boot-tool hosts, by ID: systemd-boot: loader/entries/ID.conf + LoaderEntryOneShot;
# GRUB: a block in custom.cfg + next_entry=ID in grubenv. Either way the boot loader uses it up before the kernel starts.
os_entry() { # ID TITLE VERSION OPTIONS LINUX INITRD -> the entry on $ESP (called through esp_each)
    local c
    case $PBT_MODE in
        sdboot) sdboot_entry "$2" "$3" "$4" "$5" "$6" >"$ESP/loader/entries/$1.conf" ;;
        grub) c=$ESP/grub/custom.cfg; [ -d "$ESP/grub" ] || return 1
              { [ -r "$c" ] && grub_custom_strip "$1" <"$c"; grub_custom_entry "$1" "$2" "$5" "$6" "$4" "$ESP_UUID"; } >"$c.pp-new" && mv "$c.pp-new" "$c" ;;
        *) return 1 ;;
    esac
}
os_entry_rm() { # ID -> removed from $ESP (called through esp_each); a custom.cfg with nothing else in it goes too
    local c=$ESP/grub/custom.cfg
    rm -f "$ESP/loader/entries/$1.conf"
    if [ -r "$c" ] && grub_custom_strip "$1" <"$c" >"$c.pp-new"; then
        if grep -q '[^[:space:]]' "$c.pp-new"; then mv "$c.pp-new" "$c"; else rm -f "$c" "$c.pp-new"; fi
    fi
    return 0
}
grubenv_next() { # ID -> next_entry=ID in $ESP's grubenv (called through esp_each)
    local e=$ESP/grub/grubenv
    [ -f "$e" ] || grub-editenv "$e" create || return 1
    grub-editenv "$e" set "next_entry=$1" && [ "$(grub-editenv "$e" list 2>/dev/null | sed -n 's/^next_entry=//p')" = "$1" ]
}
grubenv_unset() { [ -f "$ESP/grub/grubenv" ] && grub-editenv "$ESP/grub/grubenv" unset next_entry 2>/dev/null; return 0; }
grubenv_count() { local v; GN=$((GN + 1)); v=$(grub-editenv "$ESP/grub/grubenv" list 2>/dev/null | sed -n 's/^next_entry=//p'); [ -n "$v" ] && { GS=$((GS + 1)); GV=$v; }; return 0; }
os_set() { # ID -> rc 0 if the next boot (only) runs entry ID; on failure nothing stays armed
    case $PBT_MODE in
        sdboot) sdb_oneshot_set "$1.conf" ;;
        grub) esp_each grubenv_next "$1" || { log "WARN: could not set next_entry=$1 in grubenv"; os_clear; return 1; } ;;
        *) return 1 ;;
    esac
}
# os_get -> the armed entry: systemd-boot's variable; GRUB: only if every ESP still has it (the one booted from clears
# its own, the others keep theirs until os_clear)
os_get() {
    case $PBT_MODE in
        sdboot) sdb_oneshot_get ;;
        grub) GN=0 GS=0 GV=""; esp_each grubenv_count; [ "$GN" -gt 0 ] && [ "$GS" = "$GN" ] && printf '%s' "$GV" ;;
    esac
    return 0
}
os_clear() { case $PBT_MODE in sdboot) sdb_oneshot_clear ;; grub) esp_each grubenv_unset ;; esac; return 0; }
esp_avail_kb() { df -Pk "$ESP" 2>/dev/null | awk 'NR == 2 { print $4 }'; }
snap_kind() { if [ -n "$(root_lv)" ]; then echo lvm; elif [ -n "$(root_zfs)" ]; then echo zfs; fi; }
snap_label() { case $(snap_kind) in lvm) echo "$(snap_vg)/$HOST_SNAP_NAME" ;; zfs) echo "$(root_zfs)@$HOST_ZFS_SNAP" ;; esac; }
snap_vg() { local vg _l; read -r vg _l < <(root_lv); printf '%s' "$vg"; }
snap_now() {
    local vg ds; vg=$(snap_vg)
    if [ -z "$vg" ]; then
        ds=$(root_zfs); [ -n "$ds" ] || { echo none; return; }
        zfs list -H -t snapshot -o name -d 1 "$ds" 2>/dev/null | zfs_snap_state "$ds"; return
    fi
    lvs -a --noheadings -o lv_name,lv_attr,snap_percent "$vg" 2>/dev/null | snap_state
}
confirm() { # PROMPT -> rc 0 if confirmed (or --yes)
    [ "$YES" = 1 ] && return 0
    [ -t 0 ] || die "no terminal to confirm on; add --yes"
    local ans; read -r -p "$1 Type the host name ($(hostname)) to continue: " ans; [ "$ans" = "$(hostname)" ]
}

# host_snap_create -> rc 0 and a snapshot of / exists (plus SNAPINFO and an EFI-partition backup); rc 1: skipped (logged)
host_snap_create() {
    local vg lv free size esp espb=""
    [ "$HOST_ROOT_SNAPSHOT" = 1 ] || return 1
    read -r vg lv < <(root_lv)
    if [ -z "${lv:-}" ] && [ -n "$(root_zfs)" ]; then zfs_snap_create; return; fi
    [ -n "${lv:-}" ] || { log "no host root snapshot: / is not on a linear LVM volume or a ZFS dataset"; return 1; }
    root_whole || { log "no host root snapshot: $ROOT_APART is not on the file system of / (a rollback of / would leave the new package versions there)"; return 1; }
    # /boot on its own partition would keep the new kernels after a rollback of / (whose /lib/modules goes back):
    # the next boot would start a kernel without its modules
    if mountpoint -q /boot 2>/dev/null; then log "no host root snapshot: /boot is a separate partition (a rollback of / would leave the new kernel without its modules)"; return 1; fi
    # the same when the kernels are on EFI partitions that proxmox-boot-tool fills (its usual place is a ZFS root)
    if pbt_host; then log "no host root snapshot: / is on LVM, but the kernels are on EFI partitions managed by proxmox-boot-tool (a rollback of / would leave the new kernel there, without its modules)"; return 1; fi
    case $(snap_now) in
        snapshot|invalid) log "removing a leftover $vg/$HOST_SNAP_NAME"; lvremove -y "$vg/$HOST_SNAP_NAME" >/dev/null 2>&1 ;;
        merging) log "a root rollback is still merging; no new snapshot"; return 1 ;;
    esac
    free=$(vgs --noheadings --units g --nosuffix -o vg_free "$vg" 2>/dev/null | tr -d ' ')
    size=$(host_snap_size_gb "${free:-0}")
    [ -n "$size" ] || { log "no host root snapshot: only ${free:-?} GB free in VG $vg (HOST_SNAP_MIN_GB=$HOST_SNAP_MIN_GB)"; return 1; }
    esp=$(esp_dir)
    if [ -n "$esp" ]; then espb=$PP_STATE_DIR/esp-backup.tar; tar -C "$esp" -cf "$espb" . 2>/dev/null || { log "WARN: EFI partition backup failed"; espb=""; }; fi
    mkdir -p "$PP_STATE_DIR"; rm -f "$RB_AGAIN"
    kv "$SNAPINFO" "SNAP_VG=$vg" "SNAP_CREATED=$(date -Is)" "KERNEL_BEFORE=$(uname -r)" \
        "RUNNING_BEFORE=$(running_guest_ids | paste -sd' ')" "FAILED_BEFORE=$(host_failed_known | paste -sd' ')" "ESP_BACKUP=$espb" "NET_BEFORE=${NET_BEFORE:-}"
    sync
    if ! lvcreate -s -n "$HOST_SNAP_NAME" -L "${size}G" "$vg/$lv" -y >/dev/null 2>&1; then
        log "WARN: lvcreate of the root snapshot failed; continuing without one"; rm -f "$SNAPINFO" "$espb"; return 1
    fi
    log "host root snapshot $vg/$HOST_SNAP_NAME (${size} GB copy-on-write) taken before the upgrade"
}
host_snap_drop() { # [reason]
    local vg; vg=$(snap_vg)
    if [ -z "$vg" ] && [ -n "$(root_zfs)" ]; then zfs_snap_drop "$@"; return; fi
    if [ "$(snap_now)" != none ]; then
        if lvremove -y "$vg/$HOST_SNAP_NAME" >/dev/null 2>&1; then log "root snapshot dropped${1:+ ($1)}"; else log "WARN: could not remove $vg/$HOST_SNAP_NAME"; fi
    fi
    rm -f "$SNAPINFO" "$PP_STATE_DIR/esp-backup.tar"
}
# host_snap_rollback REASON -> merge the snapshot back (takes effect at the next boot) and reboot. Does not return on success.
RB_BY_HAND="rolled back by hand"
rb_why() { # REASON -> the first line of the messages about a rollback
    if [ "$1" = "$RB_BY_HAND" ]; then echo "Rolled back by hand (--rollback-root)."; else echo "The check after the update failed: $1"; fi
}
host_snap_rollback() {
    local reason=$1 vg esp ESP_BACKUP="" KERNEL_BEFORE=""
    vg=$(snap_vg)
    [ "$(snap_now)" = snapshot ] || { log "ERROR: no valid root snapshot to roll back to ($(snap_now))"; return 1; }
    if [ -z "$vg" ] && [ -n "$(root_zfs)" ]; then zfs_snap_rollback "$reason"; return; fi
    [ -r "$SNAPINFO" ] && conf_load marker "$SNAPINFO"
    # schedule the merge first: if it fails, the EFI partition must stay as it is (it matches the running root)
    lvconvert --merge "$vg/$HOST_SNAP_NAME" -y >/dev/null 2>&1 || { log "ERROR: lvconvert --merge failed; nothing changed"; return 1; }
    # The merge starts when / is activated during the next boot. GRUB runs before that and still reads the updated /boot:
    # left alone it starts a new kernel, whose modules the merge then takes away (no network bridge, no guests). So that
    # boot gets the kernel from before the update. GRUB can't clear next_entry on LVM; the merge does, with the old grubenv.
    if [ -r "${PP_GRUB_DIR:-/boot/grub}/grub.cfg" ]; then
        if grub_next_boot "${KERNEL_BEFORE:-$(uname -r)}"; then log "the next boot runs the kernel from before the update, ${KERNEL_BEFORE:-$(uname -r)}"
        else log "WARN: could not choose kernel ${KERNEL_BEFORE:-$(uname -r)} for the next boot; if GRUB starts another one, a second reboot follows"; fi
    fi
    esp=$(esp_dir)
    if [ -n "$esp" ]; then
        if [ -n "$ESP_BACKUP" ] && [ -s "$ESP_BACKUP" ]; then
            tar -C "$esp" -xf "$ESP_BACKUP" 2>/dev/null && log "EFI partition restored from the pre-update backup" || log "WARN: EFI partition restore failed"
        fi
        ESP=$esp esp_evidence "$reason" || log "WARN: could not write the rollback log to the EFI partition"
    else rb_lv_save "$vg" "$reason" || log "WARN: could not keep the rollback log: no EFI partition, and no room for a volume in $vg"; fi
    log "ROLLBACK host root: merging $vg/$HOST_SNAP_NAME at the next boot ($reason)"
    notify "$PT host: ROLLING BACK ($(hostname))" high rotating_light \
        "$(rb_why "$reason")"$'\n'"The root filesystem is merged back to its pre-update state; rebooting now. Host updates will be on hold afterwards."
    sleep 5
    KEEP_CLUSTER_LOCK=1   # cluster: the reboot lock stays ours until the post-boot check after the rollback
    systemctl reboot
    exit 0
}
# esp_evidence REASON -> $ESP/ESP_NOTE + $ESP/ESP_LOG: why, and the failed boot's evidence; everything on / written since
# the snapshot is about to be erased, the EFI partition is not
esp_evidence() {
    kv "$ESP/$ESP_NOTE" "REASON=$1" "REBOOT_AT=$(date -Is)" "KERNEL_BEFORE=$(uname -r)" || return 1
    {   echo "pve-patchpilot: host rollback at $(date -Is) -- $1"; echo "kernel $(uname -r); $(product_version)"
        echo; echo "--- failed units"; systemctl --failed --no-pager 2>&1
        echo; echo "--- $(product_info name) services"; # shellcheck disable=SC2046
        systemctl status --no-pager -n 5 $(product_info services) 2>&1 | head -n 80
        case $PRODUCT in
            pve) echo; echo "--- guests"; pct list 2>&1; qm list 2>&1 ;;
            pbs) echo; echo "--- datastores"; proxmox-backup-manager datastore list 2>&1 ;;
            pmg) echo; echo "--- mail queue"; postqueue -p 2>&1 | tail -n 1 ;;
        esac
        echo; echo "--- network"; ip -br link 2>&1; ip -br addr 2>&1; ip route 2>&1; ip -6 route show default 2>&1
        echo; echo "--- journal of this boot (last 2000 lines)"; journalctl -b --no-pager 2>&1 | tail -n 2000
    } | head -c 2000000 >"$ESP/$ESP_LOG" 2>/dev/null
    [ -s "$ESP/$ESP_LOG" ]   # (not the pipe's own result: that is a failure if there was more than head takes)
}
# On LVM a host with legacy BIOS has no EFI partition mounted. There a small volume beside the root's takes the note and the
# log, as a tar file without a file system: merging the root's snapshot doesn't touch it.
rb_lv_save() { # VG REASON
    local d rc=1; d=$(mktemp -d) || return 1
    ESP=$d esp_evidence "$2"
    if lvchange -ay "$1/$RB_LV" >/dev/null 2>&1 || lvcreate -y -n "$RB_LV" -L 4M "$1" >/dev/null 2>&1; then   # (an old one is used again)
        tar -C "$d" -cf "${PP_DEV:-/dev}/$1/$RB_LV" "$ESP_NOTE" "$ESP_LOG" 2>/dev/null && rc=0
    fi
    rm -rf "$d"; return $rc
}
rb_lv_take() { # VG -> rc 0: both are in $PP_STATE_DIR/evidence now, and the volume is gone; rc 1: there is none
    lvchange -ay "$1/$RB_LV" >/dev/null 2>&1 && mkdir -p "$PP_STATE_DIR/evidence" || return 1
    tar -C "$PP_STATE_DIR/evidence" -xf "${PP_DEV:-/dev}/$1/$RB_LV" "$ESP_NOTE" "$ESP_LOG" 2>/dev/null
    lvremove -y "$1/$RB_LV" >/dev/null 2>&1 || log "WARN: could not remove the volume $1/$RB_LV"
    return 0
}
# esp_evidence_take -> REASON (and KERNEL_BEFORE, REBOOT_AT) from the note, the failed boot's log moved to $EVD_DIR; both
# removed from the EFI partition. Called through esp_each: the first ESP with a note wins, the others are cleaned.
esp_evidence_take() {
    if [ -r "$ESP/$ESP_NOTE" ]; then [ -n "${NOTE_SEEN:-}" ] || conf_load marker "$ESP/$ESP_NOTE" || true; NOTE_SEEN=1; rm -f "$ESP/$ESP_NOTE"; fi
    if [ -s "$ESP/$ESP_LOG" ] && [ -z "${EVD:-}" ]; then
        EVD="$PP_STATE_DIR/evidence/host-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$EVD" && mv "$ESP/$ESP_LOG" "$EVD/failed-boot.log" || EVD=""
    fi
    rm -f "$ESP/$ESP_LOG"; return 0
}
esp_note_seen() { [ -r "$ESP/$ESP_NOTE" ] && NOTE_SEEN=1; return 0; }

# ---------- ZFS root: snapshot of the root dataset; rollback = a one-time boot entry (systemd-boot one-shot, or GRUB
# next_entry) whose zfs-initramfs rolls
# the dataset back before mounting it (root=ZFS=<ds>@<snap> rollback=on), booting the pre-update kernel + initrd copied
# out of the snapshot. Only the root dataset: rpool/data (guest disks), rpool/var-lib-vz etc. are never touched. ----------
ZFS_RB_ID=pve-patchpilot-rollback            # loader/entries/ID.conf or a custom.cfg block on every ESP, only while armed
ZFS_RB_DIR=EFI/pp-rollback                    # the pre-update kernel + initrd for that boot
ZFS_RB_ARMED=$PP_STATE_DIR/host-rollback.armed   # on /, written after the snapshot: a rollback erases it
# zfs_rollback_ready DATASET -> rc 0 if a rollback of DATASET can be booted here; else logs why and rc 1
zfs_rollback_ready() {
    local ds=$1 why=""
    if [ -z "$PBT_MODE" ]; then why="the ZFS root rollback needs proxmox-boot-tool with systemd-boot or GRUB"
    elif [ "$(zfs get -H -o value encryption "$ds" 2>/dev/null)" != off ]; then why="$ds is encrypted (not tested; not supported yet)"
    elif [ "$(zfs list -H -o name -r "$ds" 2>/dev/null | grep -cvxF "$ds")" != 0 ]; then why="$ds has child datasets (not supported yet)"
    elif [ "$PBT_MODE" = sdboot ] && ! zfs_rollback_cmdline "$ds" "$HOST_ZFS_SNAP" </etc/kernel/cmdline >/dev/null 2>&1; then why="/etc/kernel/cmdline has no root=ZFS=$ds"
    elif [ "$PBT_MODE" = grub ] && ! sed -E "s#@$HOST_ZFS_SNAP([[:space:]]|\$)#\\1#" "${PP_CMDLINE:-/proc/cmdline}" | zfs_rollback_cmdline "$ds" "$HOST_ZFS_SNAP" >/dev/null 2>&1; then
        why="the kernel was not booted with root=ZFS=$ds"   # (a boot that rolled back has root=ZFS=DATASET@SNAPSHOT: fine too)
    elif mountpoint -q /boot 2>/dev/null; then why="/boot is a separate file system (a rollback of / would leave the new kernel without its modules)"
    elif ! root_whole; then why="$ROOT_APART is not on the file system of / (a rollback of / would leave the new package versions there)"
    fi
    [ -z "$why" ] && return 0
    log "no host root snapshot: $why"; return 1
}
zfs_esp_room() { # KB-NEEDED -> rc 0 if $ESP has that much free (called through esp_each)
    local a; a=$(esp_avail_kb); [ "${a:-0}" -ge "$1" ] || { log "EFI partition $ESP: ${a:-?} KB free, $1 KB needed"; return 1; }
}
zfs_snap_create() {
    local ds pool free size g need k
    ds=$(root_zfs); pool=${ds%%/*}
    zfs_rollback_ready "$ds" || return 1
    # the rollback boot copies the running kernel + initrd to every ESP; the upgrade may add a new kernel there too
    k=$(uname -r); need=$(stat -c %s "/boot/vmlinuz-$k" "/boot/initrd.img-$k" 2>/dev/null | awk '{ s += $1 } END { print int(s * 2 / 1024) + 16384 }')
    esp_each zfs_esp_room "$need" || { log "no host root snapshot: not enough room on the EFI partition(s) for the rollback boot files"; return 1; }
    if [ "$(snap_now)" = snapshot ]; then log "removing a leftover $ds@$HOST_ZFS_SNAP"; zfs destroy "$ds@$HOST_ZFS_SNAP" >/dev/null 2>&1; fi
    read -r free size < <(zpool list -Hp -o free,size "$pool" 2>/dev/null)
    g=$(zfs_snap_room "${free:-0}" "${size:-0}")
    [ -n "$g" ] || { log "no host root snapshot: pool $pool has $(( ${free:-0} / 1073741824 )) of $(( ${size:-0} / 1073741824 )) GB free (needs HOST_SNAP_MIN_GB=$HOST_SNAP_MIN_GB and < 90 % used)"; return 1; }
    mkdir -p "$PP_STATE_DIR"; rm -f "$ZFS_RB_ARMED"
    kv "$SNAPINFO" "SNAP_DS=$ds" "SNAP_CREATED=$(date -Is)" "KERNEL_BEFORE=$k" \
        "RUNNING_BEFORE=$(running_guest_ids | paste -sd' ')" "FAILED_BEFORE=$(host_failed_known | paste -sd' ')" "ESP_BACKUP=" "NET_BEFORE=${NET_BEFORE:-}"
    sync
    if ! zfs snapshot "$ds@$HOST_ZFS_SNAP" >/dev/null 2>&1; then
        log "WARN: zfs snapshot of the root failed; continuing without one"; rm -f "$SNAPINFO"; return 1
    fi
    log "host root snapshot $ds@$HOST_ZFS_SNAP taken before the upgrade ($g GB free in pool $pool)"
}
zfs_rb_remove() { rm -rf "${ESP:?}/$ZFS_RB_DIR"; os_entry_rm "$ZFS_RB_ID"; return 0; }
zfs_rb_write() { # DATASET KERNEL -> rollback entry + files on $ESP (called through esp_each)
    local ds=$1 k=$2 src opts
    src="/.zfs/snapshot/$HOST_ZFS_SNAP"; [ "$ds" = "$(root_zfs)" ] || return 1
    [ -r "$src/boot/vmlinuz-$k" ] && [ -r "$src/boot/initrd.img-$k" ] || { log "WARN: kernel $k not found in the snapshot"; return 1; }
    if [ "$PBT_MODE" = grub ]; then   # the options of that kernel's own entry in the ESP's grub.cfg (from /etc/default/grub)
        opts=$(grub_linux_opts "$k" <"$ESP/grub/grub.cfg" | zfs_rollback_cmdline "$ds" "$HOST_ZFS_SNAP") || { log "WARN: no GRUB entry with root=ZFS=$ds for kernel $k on $ESP"; return 1; }
    else
        opts=$(zfs_rollback_cmdline "$ds" "$HOST_ZFS_SNAP" <"$src/etc/kernel/cmdline") || { log "WARN: no root=ZFS=$ds in the snapshot's /etc/kernel/cmdline"; return 1; }
    fi
    zfs_rb_remove; mkdir -p "$ESP/$ZFS_RB_DIR" || return 1
    [ "$PBT_MODE" = sdboot ] && { mkdir -p "$ESP/loader/entries" || return 1; }
    cp "$src/boot/vmlinuz-$k" "$ESP/$ZFS_RB_DIR/vmlinuz" && cp "$src/boot/initrd.img-$k" "$ESP/$ZFS_RB_DIR/initrd.img" || { zfs_rb_remove; return 1; }
    os_entry "$ZFS_RB_ID" "pve-patchpilot: roll back to $ds@$HOST_ZFS_SNAP" "$k" "$opts" "/$ZFS_RB_DIR/vmlinuz" "/$ZFS_RB_DIR/initrd.img" \
        || { zfs_rb_remove; return 1; }
}
zfs_snap_rollback() { # REASON -> arm the one-shot rollback boot and reboot. Does not return on success.
    local reason=$1 ds SNAP_DS="" KERNEL_BEFORE=""
    ds=$(root_zfs)
    [ -r "$SNAPINFO" ] && conf_load marker "$SNAPINFO"
    [ -n "$KERNEL_BEFORE" ] || KERNEL_BEFORE=$(uname -r)
    zfs_rollback_ready "$ds" || { log "ERROR: rollback not possible here; nothing changed"; return 1; }
    if ! esp_each zfs_rb_write "$ds" "$KERNEL_BEFORE"; then
        esp_each zfs_rb_remove; log "ERROR: could not put the rollback boot entry on the EFI partition(s); nothing changed"; return 1
    fi
    # written after the snapshot, so a real rollback erases it: if it is still there after the reboot, the rollback boot
    # did not happen (the one-shot entry is used up either way: it never loops)
    kv "$ZFS_RB_ARMED" "REASON=$reason" "REBOOT_AT=$(date -Is)"; sync
    esp_each esp_evidence "$reason" || log "WARN: could not write the rollback log to the EFI partition"
    if ! os_set "$ZFS_RB_ID"; then   # (cleared again by os_set)
        NOTE_SEEN="" EVD=""; esp_each zfs_rb_remove; esp_each esp_evidence_take; rm -f "$ZFS_RB_ARMED"
        log "ERROR: could not arm the one-shot rollback boot; nothing changed"; return 1
    fi
    log "ROLLBACK host root: the next boot (only) rolls $ds back to @$HOST_ZFS_SNAP, kernel $KERNEL_BEFORE ($reason)"
    notify "$PT host: ROLLING BACK ($(hostname))" high rotating_light \
        "$(rb_why "$reason")"$'\n'"The root filesystem is rolled back to its pre-update snapshot during the next boot; rebooting now. Host updates will be on hold afterwards."
    sleep 5
    systemctl reboot
    exit 0
}
# zfs_rb_status -> rolled (the rollback boot happened) | missed (armed, but / was not rolled back) | "" (no rollback)
zfs_rb_status() {
    NOTE_SEEN=""; esp_each esp_note_seen 2>/dev/null
    [ -n "$NOTE_SEEN" ] || { [ -e "$ZFS_RB_ARMED" ] && echo missed; return 0; }
    if [ -e "$ZFS_RB_ARMED" ]; then echo missed; else echo rolled; fi
}
zfs_snap_drop() { # [reason]
    local ds; ds=$(root_zfs)
    if [ "$(snap_now)" != none ]; then
        if zfs destroy "$ds@$HOST_ZFS_SNAP" >/dev/null 2>&1; then log "root snapshot dropped${1:+ ($1)}"; else log "WARN: could not destroy $ds@$HOST_ZFS_SNAP"; fi
    fi
    rm -f "$SNAPINFO" "$PP_STATE_DIR/esp-backup.tar" "$ZFS_RB_ARMED"
}
host_failed_units() { systemctl --failed --plain --no-legend 2>/dev/null | awk '{print $1}' | sort; }
# host_failed_known -> units whose failure after a reboot says nothing about the update: they are failed now, or they
# failed right after the last boot too (a network drive whose server starts later, say) and were fixed since
host_failed_known() {
    {   host_failed_units
        journalctl -b 0 -o json --output-fields=UNIT MESSAGE_ID=d9b373ed55a64feb8242e02dbe79a49c --no-pager 2>/dev/null | boot_failures
    } | sort -u
}
# failed_sort "KNOWN..." -> the units that are failed now, in three lists: F_KNOWN (they were in KNOWN, see above), F_JOBS (new,
# but jobs with a timer: a Mail Gateway fetches its virus signatures at every boot, and their server may be down) and F_NEW
# (all others: a reason to roll back)
failed_sort() {
    local u; F_KNOWN="" F_JOBS="" F_NEW=""
    for u in $(host_failed_units); do
        if [[ " $1 " == *" $u "* ]]; then F_KNOWN+=" $u"
        elif [ -n "$(units_timed "$u")" ]; then F_JOBS+=" $u"
        else F_NEW+=" $u"; fi
    done
    F_KNOWN=${F_KNOWN# } F_JOBS=${F_JOBS# } F_NEW=${F_NEW# }
}
# guests_start ID... -> starts them. One that can't start is tried again for 5 minutes: its storage may come from another
# guest that is still booting. GS_BAD: the ones that still don't run
guests_start() {
    local id n still left=("$@"); GS_BAD=""
    for ((n = 0; ; n++)); do
        still=()
        for id in "${left[@]}"; do
            [ "$("$(g_cli "$id")" status "$id" 2>/dev/null | awk '{print $2}')" = running ] || "$(g_cli "$id")" start "$id" 9>&- || still+=("$id")
        done
        left=("${still[@]}")
        { [ ${#left[@]} = 0 ] || [ "$n" -ge 5 ]; } && break
        log "could not start ${left[*]} yet; trying again in a minute"; sleep "${GUESTS_PAUSE:-60}"
    done
    GS_BAD="${left[*]}"
}
# root_whole -> rc 0 if everything a package update writes is on the file system of /; else rc 1 and ROOT_APART names a
# folder that is not: a rollback of / would leave the new versions there (apt's database, say) and take the old ones back here
root_whole() {
    local d r; ROOT_APART=""; r=$(stat -L -c %d "${PP_ROOT:-/}" 2>/dev/null)
    for d in ${ROOT_PARTS:-/usr /etc /var /var/lib /var/lib/dpkg "$PP_STATE_DIR"}; do
        [ ! -e "$d" ] || [ "$(stat -L -c %d "$d")" = "$r" ] || { ROOT_APART=$d; return 1; }
    done
}

# ---------- kernel trial (UEFI BootNext boots the new kernel's EFI stub once; GRUB keeps the last good kernel) ----------
KT_STATE=$PP_STATE_DIR/kernel-trial.conf      # BOOTNUM of our UEFI entry (setup done)
KT_HELD=$PP_STATE_DIR/kernel-held             # a kernel that failed its trial: not booted again until a newer one exists
KT_DROPIN=/etc/default/grub.d/pve-patchpilot.cfg
KT_PIN=/etc/default/grub.d/proxmox-kernel-pin.cfg   # Proxmox's: the kernel the admin pinned (proxmox-boot-tool kernel pin)
KT_SAVED="[ -e $KT_PIN ] || GRUB_DEFAULT=saved"     # in KT_DROPIN, which grub-mkconfig reads after KT_PIN: the pin comes first
KT_PLAN=$PP_STATE_DIR/kernel-test.plan
KT_REPORT=$PP_STATE_DIR/kernel-test-report.txt
# kt_get KEY -> its value in KT_STATE (written by kv: KEY='value'; older files: KEY="value" or bare)
kt_get() { [ -r "$KT_STATE" ] && sed -n "s/^$1='\{0,1\}\"\{0,1\}\([^'\"]*\)['\"]\{0,1\}\$/\1/p" "$KT_STATE"; }
kt_bootnum() { kt_get BOOTNUM | grep -xE '[0-9A-Fa-f]+'; }
# until 0.2.0 KT_DROPIN said GRUB_DEFAULT=saved in any case, so a pinned kernel was not booted. rc 0 always
kt_dropin_fix() {
    grep -qx 'GRUB_DEFAULT=saved' "$KT_DROPIN" 2>/dev/null || return 0
    sed -i "s#^GRUB_DEFAULT=saved\$#$KT_SAVED#" "$KT_DROPIN" || { log "WARN: could not change $KT_DROPIN: GRUB ignores a pinned kernel"; return 0; }
    [ -e "$KT_PIN" ] || return 0   # nothing pinned: nothing changes for GRUB
    if update-grub >/dev/null 2>&1; then log "GRUB boots the kernel pinned with proxmox-boot-tool now (the setup for kernel trials overruled it)"
    else log "WARN: update-grub failed: GRUB still ignores the pinned kernel"; fi
}
# backend: grub = UEFI BootNext + GRUB saved_entry (/boot/efi); sdboot = proxmox-boot-tool + systemd-boot: one-shot entry
# (LoaderEntryOneShot), the default kernel kept by a proxmox-boot-tool pin that is ours (OWN_PIN) until promotion
# pbtgrub = proxmox-boot-tool + GRUB (legacy BIOS, Secure Boot): our entry in custom.cfg booted once via grubenv's next_entry, the default
# kernel kept by our proxmox-boot-tool pin like sdboot
# efigrub = GRUB on /boot/efi with Secure Boot on: the firmware won't start a Proxmox kernel directly (BootNext), so our
# entry in /boot/grub/custom.cfg is booted once through a flag on the EFI partition; the default stays GRUB's saved_entry
kt_backend() { if [ -n "$(kt_bootnum)" ]; then echo grub; else case $(kt_get BACKEND) in sdboot|pbtgrub|efigrub) kt_get BACKEND ;; esac; fi; }
kt_state_set() { # KEY=VALUE -> KT_STATE (sdboot backend) with that key changed
    local BACKEND PANIC_ADDED OWN_PIN; BACKEND=$(kt_get BACKEND) PANIC_ADDED=$(kt_get PANIC_ADDED) OWN_PIN=$(kt_get OWN_PIN)
    local "$1"; kv "$KT_STATE" "BACKEND=$BACKEND" "PANIC_ADDED=$PANIC_ADDED" "OWN_PIN=$OWN_PIN"
}
newest_kernel() { for k in /boot/vmlinuz-*-pve; do [ -e "$k" ] && printf '%s\n' "${k#/boot/vmlinuz-}"; done | sort -V | tail -n1; }
pbt() { proxmox-boot-tool "$@" </dev/null >/dev/null 2>&1; }
kt_ready() { # -> rc 0 if a trial boot can be armed
    local n; n=$(kt_bootnum)
    [ "$KERNEL_TRIAL" = 1 ] || return 1
    if [ "$(kt_backend)" = sdboot ]; then pbt_sdboot; return; fi
    if [ "$(kt_backend)" = pbtgrub ]; then [ "$PBT_MODE" = grub ]; return; fi
    if [ "$(kt_backend)" = efigrub ]; then [ -n "$(esp_dir)" ] && [ -n "$(kt_efi_uuid)" ]; return; fi
    if [ -n "$n" ] && sb_on; then
        log "WARN: Secure Boot was turned on after the kernel trial was set up: no trial boot (run host --remove-kernel-trial, then --setup-kernel-trial)"; return 1
    fi
    [ -n "$n" ] && [ -n "$(esp_dir)" ] && efibootmgr 2>/dev/null | finds "^Boot$n"
}
kt_set_default() { # KERNEL -> the kernel that boots by default (GRUB saved_entry, or proxmox-boot-tool pin); rc 1 on failure
    local id
    if [ "$(kt_backend)" = sdboot ] || [ "$(kt_backend)" = pbtgrub ]; then
        # the newest kernel is proxmox-boot-tool's default anyway: no pin. Any other kernel: pinned, and the pin is ours
        if [ "$1" = "$(newest_kernel)" ]; then pbt kernel unpin && kt_state_set OWN_PIN=
        else pbt kernel pin "$1" && kt_state_set "OWN_PIN=$1"; fi || { log "WARN: proxmox-boot-tool could not make $1 the default"; return 1; }
        pbt refresh || { log "WARN: proxmox-boot-tool refresh failed"; return 1; }
        log "default kernel: $1 ($([ -n "$(kt_get OWN_PIN)" ] && echo "pinned until a trial passes" || echo "newest, unpinned"))"
        return 0
    fi
    id=$(grub_entry_id "$1" </boot/grub/grub.cfg)
    [ -n "$id" ] || { log "WARN: no GRUB entry for kernel $1"; return 1; }
    grub-set-default "$id"
}
KT_ID=pve-patchpilot-trial
KT_SDB_ENTRY=$KT_ID.conf
kt_sdb_has() { [ -r "$ESP/loader/entries/proxmox-$1.conf" ] || { log "WARN: no boot entry for $1 on $ESP"; return 1; }; }
kt_sdb_broken() { # KERNEL CMDLINE -> our own entry on $ESP: KERNEL with a truncated initrd (it must panic)
    mkdir -p "$ESP/EFI/pp-trial" "$ESP/loader/entries" && cp "/boot/vmlinuz-$1" "$ESP/EFI/pp-trial/vmlinuz" &&
        head -c 1048576 "/boot/initrd.img-$1" >"$ESP/EFI/pp-trial/initrd.img" &&
        sdboot_entry "pve-patchpilot trial (deliberately broken)" "$1" "$2" /EFI/pp-trial/vmlinuz /EFI/pp-trial/initrd.img \
            >"$ESP/loader/entries/$KT_SDB_ENTRY"
}
kt_pbt_clean() { rm -rf "${ESP:?}/EFI/pp-trial"; os_entry_rm "$KT_ID"; return 0; }   # (loader/entries/$KT_SDB_ENTRY too)
kt_pbg_write() { # KERNEL [broken] -> our trial entry in $ESP's custom.cfg: proxmox-boot-tool's copy of KERNEL, its own
    # options from grub.cfg plus panic=30; broken: a truncated initrd (it must panic)
    local k=$1 opts lin=/vmlinuz-$1 ini=/initrd.img-$1 t="pve-patchpilot trial"
    opts=$(grub_linux_opts "$k" <"$ESP/grub/grub.cfg" | cmdline_panic) && [ -n "$opts" ] || { log "WARN: no GRUB entry for $k on $ESP"; return 1; }
    if [ "${2:-}" = broken ]; then
        mkdir -p "$ESP/EFI/pp-trial" && cp "/boot/vmlinuz-$k" "$ESP/EFI/pp-trial/vmlinuz" &&
            head -c 1048576 "/boot/initrd.img-$k" >"$ESP/EFI/pp-trial/initrd.img" || return 1
        lin=/EFI/pp-trial/vmlinuz ini=/EFI/pp-trial/initrd.img t="$t (deliberately broken)"
    else
        [ -r "$ESP/vmlinuz-$k" ] && [ -r "$ESP/initrd.img-$k" ] || { log "WARN: kernel $k is not on $ESP (proxmox-boot-tool refresh)"; return 1; }
    fi
    os_entry "$KT_ID" "$t" "$k" "$opts" "$lin" "$ini"
}
KT_CUSTOM=/boot/grub/custom.cfg
kt_efi_uuid() { findmnt -no UUID /boot/efi 2>/dev/null | grep -xE '[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}'; }
kt_efi_flag() { grub-editenv "$(esp_dir)/EFI/pp-trial/grubenv" list 2>/dev/null | sed -n 's/^pp_next=//p'; }   # 1 = armed
kt_efi_strip() { [ ! -r "$KT_CUSTOM" ] || grub_custom_strip "$KT_ID" <"$KT_CUSTOM" | grub_custom_strip "$KT_ID-once"; }
kt_efi_write() { # -> our two blocks in custom.cfg (the user's own lines stay); the files are in \EFI\pp-trial
    local u opts; u=$(kt_efi_uuid)
    [ -n "$u" ] || { log "WARN: no UUID for /boot/efi"; return 1; }
    grep -q 'custom\.cfg' /boot/grub/grub.cfg || { log "WARN: grub.cfg doesn't read custom.cfg (/etc/grub.d/41_custom)"; return 1; }
    opts=$(trial_cmdline </proc/cmdline | sed 's/ initrd=[^ ]*$//')
    { kt_efi_strip; grub_custom_entry "$KT_ID" "pve-patchpilot trial" /EFI/pp-trial/vmlinuz.efi /EFI/pp-trial/initrd.img "$opts" "$u"
      grub_once_select "$KT_ID" "$u"; } >"$KT_CUSTOM.pp-new" && grub-script-check "$KT_CUSTOM.pp-new" 2>/dev/null && mv "$KT_CUSTOM.pp-new" "$KT_CUSTOM" && return 0
    rm -f "$KT_CUSTOM.pp-new"; log "WARN: could not write the trial entry to $KT_CUSTOM"; return 1
}
kt_efi_clean() { # flag first, then the entry, then the files; a custom.cfg with nothing else in it goes too
    local d; d=$(esp_dir)
    if [ -n "$d" ]; then rm -rf "$d/EFI/pp-trial"; fi
    if [ -r "$KT_CUSTOM" ] && kt_efi_strip >"$KT_CUSTOM.pp-new"; then
        if grep -q '[^[:space:]]' "$KT_CUSTOM.pp-new"; then mv "$KT_CUSTOM.pp-new" "$KT_CUSTOM"; else rm -f "$KT_CUSTOM" "$KT_CUSTOM.pp-new"; fi
    fi
    return 0
}
kt_arm() { # KERNEL [broken] -> files on the EFI partition + BootNext; the next boot (only) runs KERNEL
    local k=$1 d n; d="$(esp_dir)/EFI/pp-trial"; n=$(kt_bootnum)
    [ -r "/boot/vmlinuz-$k" ] && [ -r "/boot/initrd.img-$k" ] || { log "WARN: kernel $k files missing"; return 1; }
    if [ "$(kt_backend)" = sdboot ]; then
        # proxmox-boot-tool's own entry for KERNEL (its options are /etc/kernel/cmdline, with panic=30 since the setup)
        if [ "${2:-}" = broken ]; then
            esp_each kt_sdb_broken "$k" "$(cmdline_panic </etc/kernel/cmdline)" || { esp_each kt_pbt_clean; log "WARN: could not write the trial entry"; return 1; }
            sdb_oneshot_set "$KT_SDB_ENTRY" || { esp_each kt_pbt_clean; return 1; }
        else
            esp_each kt_sdb_has "$k" || return 1
            sdb_oneshot_set "proxmox-$k.conf" || return 1
        fi
        log "kernel trial armed: the next boot (only) runs $k${2:+ ($2)} via systemd-boot's one-shot entry"
        return 0
    fi
    if [ "$(kt_backend)" = pbtgrub ]; then
        esp_each kt_pbg_write "$k" "${2:-}" || { esp_each kt_pbt_clean; log "WARN: could not write the trial entry"; return 1; }
        os_set "$KT_ID" || { esp_each kt_pbt_clean; return 1; }
        log "kernel trial armed: the next boot (only) runs $k${2:+ ($2)} via GRUB's next_entry"
        return 0
    fi
    mkdir -p "$d" && cp "/boot/vmlinuz-$k" "$d/vmlinuz.efi" || return 1
    if [ "${2:-}" = broken ]; then head -c 1048576 "/boot/initrd.img-$k" >"$d/initrd.img"; else cp "/boot/initrd.img-$k" "$d/initrd.img"; fi || return 1
    echo "$k${2:+ ($2)}" >"$d/version"; sync
    if [ "$(kt_backend)" = efigrub ]; then
        # the flag last: only with everything else in place
        if kt_efi_write && rm -f "$d/grubenv" && grub-editenv "$d/grubenv" create && grub-editenv "$d/grubenv" set pp_next=1 && [ "$(kt_efi_flag)" = 1 ]; then
            sync; log "kernel trial armed: the next boot (only) runs $k${2:+ ($2)} via a one-time GRUB entry"; return 0
        fi
        kt_efi_clean; log "WARN: could not arm the trial"; return 1
    fi
    efibootmgr -n "$n" >/dev/null 2>&1 || { log "WARN: efibootmgr --bootnext $n failed"; return 1; }
    efibootmgr 2>/dev/null | finds "^BootNext: $n" || { log "WARN: BootNext not set"; return 1; }
    log "kernel trial armed: the next boot (only) runs $k${2:+ ($2)} via UEFI Boot$n"
}
kt_clean() { # remove the trial files and a pending BootNext
    local d; d="$(esp_dir)/EFI/pp-trial"
    case $(kt_backend) in sdboot|pbtgrub) esp_each kt_pbt_clean; os_clear; return 0 ;; efigrub) kt_efi_clean; return 0 ;; esac
    rm -f "$d/vmlinuz.efi" "$d/initrd.img" "$d/version" 2>/dev/null
    efibootmgr 2>/dev/null | finds '^BootNext:' && efibootmgr -N >/dev/null 2>&1
    return 0
}
kt_dropin_write() { # GRUB boots the saved kernel from now on, and that is the running one
    printf '%s\n' '# managed by pve-patchpilot (kernel trial); remove with: pve-patchpilot host --remove-kernel-trial' \
        '# GRUB boots the saved (last good) kernel; a new kernel becomes the default only after a good trial boot.' \
        '# A kernel you pinned yourself (proxmox-boot-tool kernel pin) comes first.' \
        "$KT_SAVED" '# a kernel that panics reboots after 30 s instead of hanging (the firmware then boots normally)' \
        'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT panic=30"' >"$KT_DROPIN"
    update-grub >/dev/null 2>&1 || die "update-grub failed (remove $KT_DROPIN)"
    kt_set_default "$(uname -r)" || die "could not set the GRUB default"
}
kreport() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$KT_REPORT"; log "KTEST: $*"; }

PLAN=$PP_STATE_DIR/host-test.plan            # "all" test chain; written before each snapshot, so it survives a rollback
REPORT=$PP_STATE_DIR/host-test-report.txt
# net_measure -> NET_BEFORE (hostnet.sh): is there a router whose answer the check after the reboot can wait for?
net_measure() {
    if net_before; then log "network: the router answers ($NET_ROUTER${NET_CARDS:+, $NET_CARDS}); after a reboot it must answer again"
    else log "network: the check after a reboot can't tell whether it still works: $NET_WHY"; fi
}
hw_measure() { # the hardware now (hosthw.sh), before the root snapshot: a rollback brings the list back too
    if hw_before; then log "hardware: $HW_SEEN; after a reboot it must be there again"; else log "hardware: not compared after a reboot: $HW_WHY"; fi
}
# gt_measure -> GT_ON (guesttest.sh): which kinds of guests start now. Before the root snapshot: nothing of it may be in there
gt_measure() {
    if gt_before; then log "guests: $GT_SEEN started and removed again as a test${GT_WHY:+ ($GT_WHY)}; after an update without a reboot that must work again"
    else log "guests: no test whether they still start after an update without a reboot: $GT_WHY"; fi
}
# gt_check -> after an update without a reboot. rc 0: guests still start, or nothing is known. rc 1: they can't (GT_LOST), and
# GT_DO says what to do about it: back (roll back now: that takes a reboot), hold (root snapshot kept, for you to decide), tell
gt_check() {
    GT_DO=""; [ ${#GT_ON[@]} -gt 0 ] || return 0
    if gt_after; then log "guests: ${GT_NOTE:-$GT_SEEN still start}"; return 0; fi
    log "guests: $GT_LOST"
    if [ "$(snap_now)" != snapshot ]; then GT_DO=tell
    elif [ "$HOST_ROLLBACK" != 1 ] || [ "$HOST_REBOOT" != 1 ] || [ "$need_reboot" = 1 ] || root_unlock_prompt || ! busy_wait; then GT_DO=hold
    elif is_cluster_node && ! cluster_reboot_check; then GT_DO=hold
    else GT_DO=back; fi
    return 1
}
# test_start good|fail -> snapshot, (fail: a file written after it), marker, reboot. Does not return on success.
test_start() {
    net_measure; hw_measure
    host_snap_create || { log "TEST: could not take a root snapshot"; return 1; }
    [ "$1" = fail ] && echo "written after the snapshot; must be gone after the rollback" >/root/pve-patchpilot-rollback-test
    kv "$MARKER" "EXPECTED_KERNEL=$(uname -r)" "RUNNING_BEFORE=$(running_guest_ids | paste -sd' ')" "REBOOT_AT=$(date -Is)" \
        "FAILED_BEFORE=$(host_failed_known | paste -sd' ')" "DOWN_BEFORE=$(services_down | paste -sd' ')" "CHECKS_DOWN=$(hc_failing | hc_ids)" "NET_BEFORE=$NET_BEFORE" "TEST=$1"
    notify "$PT host: root snapshot test ($1), rebooting" default test_tube "Snapshot taken; rebooting now to check the path after boot."
    log "TEST root snapshot ($1): rebooting"
    sleep 5; systemctl reboot; exit 0
}
report() { printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$REPORT"; log "TEST: $*"; }

# ---------- manual actions ----------
case $ACTION in
    kt-setup)
        [ -d /sys/firmware/efi ] || [ "$PBT_MODE" = grub ] || die "not booted via UEFI: the kernel trial needs UEFI, or GRUB managed by proxmox-boot-tool"
        if pbt_host && [ "$PBT_MODE" = grub ]; then   # proxmox-boot-tool + GRUB: nothing to change up front
            if [ "$(kt_backend)" = pbtgrub ]; then echo "already set up (GRUB next_entry)"; exit 0; fi
            cat <<EOF
One-time boot setup for kernel trials (proxmox-boot-tool + GRUB): nothing on the system changes now.
  - a new kernel boots once through an entry pve-patchpilot writes to grub/custom.cfg on each EFI system partition
    (the kernel's own options plus panic=30, so a kernel that panics reboots after 30 s instead of hanging), chosen
    by next_entry in grub/grubenv there, which GRUB itself clears before it starts the kernel
  - until it passed the check after boot, the previous kernel stays the default (proxmox-boot-tool kernel pin
    <previous>; the pin is removed again once the new kernel is promoted)
Undo: pve-patchpilot host --remove-kernel-trial
EOF
            confirm "" || { echo "aborted"; exit 1; }
            take_lock 0
            kv "$KT_STATE" "BACKEND=pbtgrub" "PANIC_ADDED=0" "OWN_PIN="
            log "kernel trial set up: GRUB next_entry (proxmox-boot-tool)"
            echo "done: kernel trials via GRUB's next_entry; default kernel: $(newest_kernel)"; exit 0
        fi
        if pbt_host; then   # proxmox-boot-tool (ZFS root): systemd-boot one-shot entries, no GRUB, no own UEFI entry
            pbt_sdboot || die "proxmox-boot-tool manages the boot here, but neither with systemd-boot nor with GRUB: no kernel trial"
            if [ "$(kt_backend)" = sdboot ]; then echo "already set up (systemd-boot one-shot)"; exit 0; fi
            [ -s /etc/kernel/cmdline ] || die "/etc/kernel/cmdline missing"
            addp=0; grep -qE '(^|[[:space:]])panic=' /etc/kernel/cmdline || addp=1
            cat <<EOF
One-time boot setup for kernel trials (proxmox-boot-tool + systemd-boot):
  1. $([ "$addp" = 1 ] && echo "panic=30 added to /etc/kernel/cmdline (a kernel that panics reboots after 30 s instead of hanging)" || echo "/etc/kernel/cmdline already has a panic= setting: kept")
     then proxmox-boot-tool refresh
  2. a new kernel boots once through systemd-boot's one-shot entry (EFI variable LoaderEntryOneShot, used up by the
     boot loader itself); until it passed the check after boot, the previous kernel stays the default
     (proxmox-boot-tool kernel pin <previous>; the pin is removed again once the new kernel is promoted)
Undo everything: pve-patchpilot host --remove-kernel-trial
EOF
            confirm "" || { echo "aborted"; exit 1; }
            take_lock 0
            if [ "$addp" = 1 ]; then
                cl=$(cmdline_panic </etc/kernel/cmdline) && [ -n "$cl" ] && printf '%s\n' "$cl" >/etc/kernel/cmdline.pp-new &&
                    mv /etc/kernel/cmdline.pp-new /etc/kernel/cmdline || die "could not update /etc/kernel/cmdline"
            fi
            pbt refresh || die "proxmox-boot-tool refresh failed"
            kv "$KT_STATE" "BACKEND=sdboot" "PANIC_ADDED=$addp" "OWN_PIN="
            log "kernel trial set up: systemd-boot one-shot (proxmox-boot-tool), panic=30 added: $addp"
            echo "done: kernel trials via systemd-boot one-shot entries; default kernel: $(newest_kernel)"; exit 0
        fi
        [ -n "$(esp_dir)" ] || die "EFI partition not mounted at /boot/efi"
        if [ "$(kt_backend)" = efigrub ]; then echo "already set up (one-time GRUB entry)"; exit 0; fi
        if sb_on; then
            [ -z "$(kt_bootnum)" ] || die "set up before Secure Boot was turned on: run pve-patchpilot host --remove-kernel-trial, then this again"
            for c in grub-editenv grub-script-check update-grub; do command -v $c >/dev/null || die "$c missing"; done
            [ -n "$(kt_efi_uuid)" ] || die "no UUID found for the EFI partition at /boot/efi"
            grep -q 'custom\.cfg' /boot/grub/grub.cfg 2>/dev/null || die "/boot/grub/grub.cfg doesn't read custom.cfg (/etc/grub.d/41_custom)"
            cat <<EOF
One-time boot setup for kernel trials (GRUB, Secure Boot on):
  1. $KT_DROPIN: GRUB_DEFAULT=saved (unless you pin a kernel with proxmox-boot-tool), panic=30 on the
     kernel command line; then update-grub
  2. GRUB default = the running kernel $(uname -r)
  A new kernel then boots once through an entry in $KT_CUSTOM, chosen by a flag in \EFI\pp-trial\grubenv that GRUB
  clears before it starts the kernel. The entry, the flag and the copied kernel exist only while a trial is pending.
Undo everything: pve-patchpilot host --remove-kernel-trial
EOF
            confirm "" || { echo "aborted"; exit 1; }
            take_lock 0
            kt_dropin_write
            kv "$KT_STATE" "BACKEND=efigrub"
            log "kernel trial set up: one-time GRUB entry (Secure Boot), GRUB default $(uname -r)"
            echo "done: kernel trials via a one-time GRUB entry; default kernel: $(uname -r)"; exit 0
        fi
        command -v efibootmgr >/dev/null || die "efibootmgr missing (apt install efibootmgr)"
        grep -q '^CONFIG_EFI_STUB=y' "/boot/config-$(uname -r)" 2>/dev/null || die "the running kernel has no EFI stub"
        if [ -n "$(kt_bootnum)" ]; then echo "already set up (UEFI Boot$(kt_bootnum))"; exit 0; fi
        espdev=$(findmnt -no SOURCE /boot/efi); disk="/dev/$(lsblk -no PKNAME "$espdev")"; part=$(lsblk -no PARTN "$espdev" | tr -d ' ')
        cmdl=$(trial_cmdline </proc/cmdline)
        cat <<EOF
One-time boot setup for kernel trials:
  1. $KT_DROPIN: GRUB_DEFAULT=saved (unless you pin a kernel with proxmox-boot-tool), panic=30 on the
     kernel command line; then update-grub
  2. GRUB default = the running kernel $(uname -r)
  3. $(esp_dir)/EFI/pp-trial/ (a new kernel + initrd are copied there for its trial boot)
  4. UEFI boot entry "pve-patchpilot trial" on $disk partition $part, NOT in the boot order:
     \EFI\pp-trial\vmlinuz.efi $cmdl
Undo everything: pve-patchpilot host --remove-kernel-trial
EOF
        confirm "" || { echo "aborted"; exit 1; }
        take_lock 0
        kt_dropin_write
        mkdir -p "$(esp_dir)/EFI/pp-trial"
        before=$(efibootmgr | sed -n 's/^Boot\([0-9A-F]\{4\}\).*/\1/p')
        efibootmgr -C -d "$disk" -p "$part" -L "pve-patchpilot trial" -l '\EFI\pp-trial\vmlinuz.efi' -u "$cmdl" >/dev/null 2>&1 ||
            die "efibootmgr could not create the entry"
        num=$(efibootmgr | sed -n 's/^Boot\([0-9A-F]\{4\}\).*pve-patchpilot trial.*/\1/p' | grep -vxF -f <(printf '%s\n' "$before") | head -n 1)
        [ -n "$num" ] || die "created entry not found"
        kv "$KT_STATE" "BOOTNUM=$num"
        log "kernel trial set up: UEFI Boot$num, GRUB default $(uname -r)"
        echo "done: UEFI Boot$num (boot order unchanged: $(efibootmgr | sed -n 's/^BootOrder: //p'))"; exit 0 ;;
    kt-remove)
        take_lock 0
        if [ "$(kt_backend)" = sdboot ] || { pbt_host && [ -z "$(kt_bootnum)" ]; }; then
            # (an unreadable state file on a proxmox-boot-tool host: still this branch; then only what the state proves is undone)
            esp_each kt_pbt_clean; os_clear
            own=$(kt_get OWN_PIN)
            if [ -n "$own" ] && [ "$(proxmox-boot-tool kernel list 2>/dev/null | pinned_kernel)" = "$own" ]; then pbt kernel unpin && echo "kernel pin $own removed"; fi
            if [ "$(kt_get PANIC_ADDED)" = 1 ]; then
                sed -E 's/(^|[[:space:]])panic=30([[:space:]]|$)/\1\2/; s/[[:space:]]+$//' /etc/kernel/cmdline >/etc/kernel/cmdline.pp-new &&
                    mv /etc/kernel/cmdline.pp-new /etc/kernel/cmdline && echo "panic=30 removed from /etc/kernel/cmdline"
            fi
            pbt refresh
            rm -f "$KT_STATE" "$KT_HELD"
            log "kernel trial removed"; echo "kernel trial removed (proxmox-boot-tool boots the newest kernel again)"; exit 0
        fi
        n=$(kt_bootnum); kt_clean
        [ -n "$n" ] && efibootmgr -b "$n" -B >/dev/null 2>&1 && echo "UEFI Boot$n removed"
        [ -n "$(esp_dir)" ] && rm -rf "$(esp_dir)/EFI/pp-trial"
        if [ -e "$KT_DROPIN" ]; then rm -f "$KT_DROPIN"; update-grub >/dev/null 2>&1; fi
        grub-editenv - unset saved_entry 2>/dev/null
        rm -f "$KT_STATE" "$KT_HELD"
        log "kernel trial removed"; echo "kernel trial removed (GRUB boots the newest kernel again)"; exit 0 ;;
    kt-test)
        kt_ready || die "kernel trial is not set up (pve-patchpilot host --setup-kernel-trial)"
        other=$(for k in /boot/vmlinuz-*-pve; do k=${k#/boot/vmlinuz-}; [ "$k" != "$(uname -r)" ] && [ -r "/boot/initrd.img-$k" ] && echo "$k"; done | sort -V | tail -n 1)
        [ -n "$other" ] || die "needs a second installed kernel to boot once"
        echo "Kernel trial test (unattended, ~4 boots, ~15 min): one-time boot of $other, back to $(uname -r),"
        echo "then a trial of $other with a deliberately broken initrd: it panics, reboots after 30 s and must come back on $(uname -r)."
        echo "Result: notification + $KT_REPORT"
        confirm "" || { echo "aborted"; exit 1; }
        take_lock 0
        : >"$KT_REPORT"; kreport "start: default $(uname -r), trial kernel $other"
        kt_arm "$other" || die "could not arm the trial"
        kv "$KT_PLAN" "STEP=one-shot" "TRIAL_KERNEL=$other" "OLD_KERNEL=$(uname -r)"
        kv "$MARKER" "EXPECTED_KERNEL=$other" "RUNNING_BEFORE=$(running_guest_ids | paste -sd' ')" "REBOOT_AT=$(date -Is)" \
            "FAILED_BEFORE=$(host_failed_known | paste -sd' ')" "DOWN_BEFORE=$(services_down | paste -sd' ')" "TEST=kernel" "TRIAL_KERNEL=$other" "OLD_KERNEL=$(uname -r)"
        notify "$PT host: kernel trial test, rebooting" default test_tube "Step 1/3: one-time boot of $other."
        sleep 5; systemctl reboot; exit 0 ;;
    check)
        take_lock 0
        [ "$(snap_now)" = none ] || die "a root snapshot already exists ($(snap_now)); not touching it"
        host_snap_create || { echo "root snapshot: NOT possible here (see the log line above)"; exit 1; }
        if [ "$(snap_kind)" = zfs ]; then
            zfs list -H -t snapshot -o name,used,refer "$(snap_label)" 2>/dev/null | sed 's/^/  /'
            k=$(uname -r)
            # the options as zfs_rb_write takes them: GRUB: the kernel's own entry in the ESP's grub.cfg; else /etc/kernel/cmdline
            esp_opts() { grub_linux_opts "$k" <"$ESP/grub/grub.cfg" | zfs_rollback_cmdline "$(root_zfs)" "$HOST_ZFS_SNAP" >"$RB_OPTS"; }
            RB_OPTS=$(mktemp); how="one-shot systemd-boot entry"
            if [ "$PBT_MODE" = grub ]; then how="one-time GRUB entry (next_entry)"; esp_each esp_opts
            else zfs_rollback_cmdline "$(root_zfs)" "$HOST_ZFS_SNAP" <"/.zfs/snapshot/$HOST_ZFS_SNAP/etc/kernel/cmdline" >"$RB_OPTS"; fi; ok=$?
            opts=$(cat "$RB_OPTS"); rm -f "$RB_OPTS"
            if [ -r "/.zfs/snapshot/$HOST_ZFS_SNAP/boot/initrd.img-$k" ] && [ "$ok" = 0 ] && [ -n "$opts" ]; then
                echo "  rollback boot: kernel $k from the snapshot, $how on $(grep -c . "$PBT_UUIDS") EFI partition(s):"
                echo "    options $opts"
            else echo "  rollback boot: NOT possible (kernel $k or root=ZFS= not found in the snapshot)"; host_snap_drop "check only"; exit 1; fi
        else
            lvs --noheadings -o lv_name,lv_size,origin,snap_percent "$(snap_vg)/$HOST_SNAP_NAME" 2>/dev/null | sed 's/^ */  /'
        fi
        [ -s "$PP_STATE_DIR/esp-backup.tar" ] && echo "  EFI partition backup: $(tar -tf "$PP_STATE_DIR/esp-backup.tar" | grep -vc '/$') files"
        host_snap_drop "check only"
        echo "root snapshot: OK (taken and dropped again; state now: $(snap_now))"; exit 0 ;;
    release) rm -f "$HOLD" && log "host hold released: the next weekly run updates the host again"; echo "released"; exit 0 ;;
    drop)    [ "$(snap_now)" = none ] && { echo "no root snapshot"; exit 0; }; take_lock 0; host_snap_drop "by hand"; echo "dropped"; exit 0 ;;
    rollback)
        [ "$(snap_now)" = snapshot ] || die "no valid root snapshot ($(snap_now))"
        echo "Roll the host's root filesystem back to $(snap_label) and reboot now? Everything written to / since then is lost."
        confirm "" || { echo "aborted"; exit 1; }
        take_lock 0; host_snap_rollback "$RB_BY_HAND" ;;
    test)
        case $TEST_MODE in good|fail|all) ;; *) die "usage: pve-patchpilot host --test-root-snapshot good|fail|all [--yes]" ;; esac
        echo "Test of the host root snapshot ($TEST_MODE): snapshot /, reboot now, check after boot."
        [ "$TEST_MODE" != good ] && echo "The forced-failure step rolls the host back (an extra, automatic reboot) and puts host updates on hold."
        [ "$TEST_MODE" = all ] && echo "Runs on its own: 3 reboots in total; the result arrives as a notification and in $REPORT."
        echo "Guests are shut down and started again by the reboot(s)."
        confirm "" || { echo "aborted"; exit 1; }
        take_lock 0
        [ -e "$HOLD" ] && die "host updates are on hold ($(cat "$HOLD")); release first: pve-patchpilot host --release-hold"
        [ "$(snap_now)" = none ] || die "a root snapshot already exists ($(snap_now)); drop or roll back first"
        rm -f "$PLAN"
        if [ "$TEST_MODE" = all ]; then
            : >"$REPORT"; report "start: test 1/2 (good path), then test 2/2 (forced failure + rollback)"
            kv "$PLAN" "TEST=good" "REBOOT_AT=$(date -Is)"
            test_start good
        fi
        test_start "$TEST_MODE"; die "could not take a root snapshot (see above)" ;;
esac

# ---------- post-boot verification ----------
if [ "$POST_BOOT" = 1 ]; then
    # cluster: the check is done when this exits (unless it rolls back and reboots again): free the reboot lock
    # whichever way it ends: the result for Home Assistant (unless it reboots again), and the cluster's reboot lock
    trap '[ "${KEEP_CLUSTER_LOCK:-0}" = 1 ] || { ! is_cluster_node || cluster_lock_release; mqtt_send 180; }' EXIT
    if [ -r "$MARKER" ]; then
        EXPECTED_KERNEL="?" RUNNING_BEFORE="" REBOOT_AT="?" FAILED_BEFORE="" DOWN_BEFORE="" CHECKS_DOWN="" NET_BEFORE="" KUMA_WIN="" TEST=""
        TRIAL_KERNEL="" OLD_KERNEL=""
        conf_load marker "$MARKER" || log "WARN: unreadable $MARKER: $CONF_ERR"
        rm -f "$MARKER"
        if [ "$TEST" = kernel ] && [ -r "$KT_PLAN" ]; then   # unattended kernel trial test, one step per boot
            STEP=""; conf_load marker "$KT_PLAN" || true
            run=$(uname -r); kok=1
            case $STEP in
                one-shot)
                    if [ "$run" = "$TRIAL_KERNEL" ]; then kreport "step 1/3 PASSED: the one-time boot ran $run"
                    else kok=0; kreport "step 1/3 FAILED: expected the trial kernel $TRIAL_KERNEL, running $run (firmware ignored BootNext / the one-shot entry?)"; fi
                    # the boot loader must have used up the one-shot itself (checked before kt_clean clears it)
                    case $(kt_backend) in sdboot|pbtgrub) [ -n "$(os_get)" ] && { kok=0; kreport "one-shot entry still set after the boot"; } ;;
                        efigrub) [ -n "$(kt_efi_flag)" ] && { kok=0; kreport "the trial flag is still set after the boot"; } ;; esac
                    kt_clean
                    [ "$(kt_backend)" = grub ] && efibootmgr 2>/dev/null | finds '^BootNext:' && { kok=0; kreport "BootNext still set after the boot"; }
                    if [ "$kok" = 1 ]; then
                        kv "$KT_PLAN" "STEP=default" "TRIAL_KERNEL=$TRIAL_KERNEL" "OLD_KERNEL=$OLD_KERNEL"
                        kv "$MARKER" "EXPECTED_KERNEL=$OLD_KERNEL" "TEST=kernel" "REBOOT_AT=$(date -Is)" "RUNNING_BEFORE=$RUNNING_BEFORE"
                        kreport "step 2/3: plain reboot, must come back on the default $OLD_KERNEL"
                        sleep 5; systemctl reboot; exit 0
                    fi ;;
                default)
                    if [ "$run" = "$OLD_KERNEL" ]; then kreport "step 2/3 PASSED: plain reboot ran the default $run (the trial was one-time only)"
                        kt_arm "$TRIAL_KERNEL" broken || { kok=0; kreport "could not arm the broken trial"; }
                        if [ "$kok" = 1 ]; then
                            kv "$KT_PLAN" "STEP=panic" "TRIAL_KERNEL=$TRIAL_KERNEL" "OLD_KERNEL=$OLD_KERNEL"
                            kv "$MARKER" "EXPECTED_KERNEL=$OLD_KERNEL" "TEST=kernel" "REBOOT_AT=$(date -Is)" "RUNNING_BEFORE=$RUNNING_BEFORE"
                            kreport "step 3/3: trial boot with a broken initrd: must panic, reboot after 30 s, and come back on $OLD_KERNEL"
                            sleep 5; systemctl reboot; exit 0
                        fi
                    else kok=0; kreport "step 2/3 FAILED: expected the default $OLD_KERNEL, running $run"; fi ;;
                panic)
                    if [ "$run" = "$OLD_KERNEL" ]; then kreport "step 3/3 PASSED: the broken trial did not stick; back on $run without help"
                    else kok=0; kreport "step 3/3 FAILED: running $run"; fi
                    kt_clean
                    prev=$(journalctl --list-boots --no-pager 2>/dev/null | tail -n 3 | head -n 2 | awk '{print $4, $5}' | paste -sd' ')
                    kreport "recent boots (start times): $prev" ;;
                *) kok=0; kreport "unknown test step '$STEP'" ;;
            esac
            rm -f "$KT_PLAN"; kt_clean
            for id in $RUNNING_BEFORE; do [ "$("$(g_cli "$id")" status "$id" 2>/dev/null | awk '{print $2}')" = running ] || "$(g_cli "$id")" start "$id" 9>&- || true; done
            if [ "$kok" = 1 ]; then kreport "ALL PASSED"; notify "$PT host: kernel trial test PASSED" default white_check_mark "$(cat "$KT_REPORT")"
            else kreport "FAILED"; notify "$PT host: kernel trial test FAILED" high rotating_light "$(cat "$KT_REPORT")"; fi
            exit 0
        fi
        # a real kernel trial: did the new kernel come up?
        if [ -n "$TRIAL_KERNEL" ]; then
            kt_clean
            if [ "$(uname -r)" = "$TRIAL_KERNEL" ]; then
                KT_PROMOTE=$TRIAL_KERNEL   # becomes the GRUB default only if the rest of the check passes too
                log "kernel $TRIAL_KERNEL came up in its trial boot"
            else
                printf '%s %s\n' "$TRIAL_KERNEL" "$(date -Is)" >"$KT_HELD"
                kt_set_default "$OLD_KERNEL" || true
                notify "$PT host: kernel $TRIAL_KERNEL did not boot" high rotating_light \
                    "The one-time trial boot of $TRIAL_KERNEL did not come up (panic or hang + reset); the host is back on $(uname -r), which stays the default."$'\n'"$TRIAL_KERNEL is held back; a newer kernel will be tried when one is installed."
                log "kernel trial FAILED for $TRIAL_KERNEL: back on $(uname -r); held"
                EXPECTED_KERNEL=$(uname -r)   # judge the rest of the host on the kernel it is running
            fi
        fi
        body="Rebooted at $REBOOT_AT for kernel $EXPECTED_KERNEL; now running $(uname -r)."$'\n'
        bad=0; why=""
        [ "$(uname -r)" = "$EXPECTED_KERNEL" ] || { bad=1; why+="kernel $(uname -r) instead of $EXPECTED_KERNEL; "; }
        # a service that was already down before (switched off by the admin, say): reported, but no reason to roll back
        down=$(services_settle "$DOWN_BEFORE")
        for s in $(services_lost "$DOWN_BEFORE" "$down"); do bad=1; why+="$s not running; "; done
        for s in $down; do [[ " $DOWN_BEFORE " == *" $s "* ]] && body+="$s: not running, as before the reboot"$'\n'; done
        todo=() locked=()
        for id in $RUNNING_BEFORE; do
            L=$(g_label "$id")
            st=$("$(g_cli "$id")" status "$id" 2>/dev/null | awk '{print $2}')
            if [ "$st" != running ] && lk=$(guest_locked_keys "$id") && [ -n "$lk" ]; then
                # an encrypted data dataset whose key is loaded by hand after boot: not the update's fault
                log "$L$id was running before reboot; not started: encryption key not loaded ($(key_roots <<<"$lk"))"
                body+="$L$id: not started, its storage is encrypted and the key is not loaded yet: zfs load-key $(key_roots <<<"$lk"), then start it"$'\n'
                locked+=("$id"); continue
            fi
            if [ "$st" != running ]; then log "$L$id was running before reboot, now '$st'; starting it"; todo+=("$id"); fi
        done
        guests_start "${todo[@]}"
        for id in "${todo[@]}"; do
            if [[ " $GS_BAD " == *" $id "* ]]; then bad=1; why+="$(g_label "$id")$id failed to start; "
            else body+="$(g_label "$id")$id: was not auto-started (no onboot?), started it"$'\n'; fi
        done
        failed_sort "$FAILED_BEFORE"
        [ -n "$F_NEW" ] && { bad=1; why+="new failed units: $F_NEW; "; }
        [ -n "$F_KNOWN" ] && body+="failed, as before the update or after the previous boot: $F_KNOWN"$'\n'
        [ -n "$F_JOBS" ] && body+="failed, but no reason to roll back (a timer starts it again): $F_JOBS"$'\n'
        # the hardware, once the guests are started: a VM may have a card of its own
        if [ -r "$HW_FILE" ]; then
            l=(); for id in "${locked[@]}"; do l+=("$(g_label "$id")$id"); done
            if hw_after "${l[@]}"; then log "hardware: nothing missing that was there before"
            else bad=1; why="hardware: $HW_LOST; $why"; fi
            [ -z "$HW_NOTE" ] || body+="hardware, no reason to roll back: $(paste -sd';' <<<"$HW_NOTE")"$'\n'
            rm -f "$HW_FILE"
        fi
        # the network, once the guests are started: the router can be one of them
        net_lost=0
        if [ -n "$NET_BEFORE" ]; then
            id=$(net_guest "$NET_BEFORE" "${locked[@]}")
            if [ -n "$id" ]; then body+="network: not checked, the router is $(g_label "$id")$id, which waits for its encryption key"$'\n'
            elif net_after "$NET_BEFORE"; then log "network: the router answers again ($NET_ROUTER${NET_CARDS:+, $NET_CARDS})"
            else net_lost=1; bad=1; why="no network: $NET_WHY; $why"; fi   # first: a unit that needs it fails because of it
        fi
        # the admin's own checks, last: they may need the guests and the network
        if [ ${#HOST_CHECKS[@]} -gt 0 ] && [ "$net_lost" = 0 ]; then
            hc_after "$CHECKS_DOWN"
            while IFS= read -r s; do [ -n "$s" ] && { bad=1; why+="host check failed: $s; "; }; done <<<"$HC_LOST"
            while IFS= read -r s; do [ -n "$s" ] && body+="host check $s: fails, as before the reboot"$'\n'; done <<<"$HC_STILL"
        fi
        [ "$TEST" = fail ] && { bad=1; why+="test: simulated failed check; "; }
        why=${why%; }
        # about to roll back = another reboot: the window stays, and ends by itself
        [ $bad = 1 ] && [ "$HOST_ROLLBACK" = 1 ] && [ "$(snap_now)" = snapshot ] || kuma_stop "$KUMA_WIN" 180
        rm -f "$PP_STATE_DIR/host-problem"
        if [ $bad = 0 ]; then
            kt_dropin_fix
            if [ -n "${KT_PROMOTE:-}" ] && kt_set_default "$KT_PROMOTE"; then
                rm -f "$KT_HELD"; log "kernel $KT_PROMOTE passed its trial boot: now the default"
                body+="kernel $KT_PROMOTE passed its trial boot and is now the default"$'\n'
            fi
            [ "$(snap_now)" != none ] && { host_snap_drop "the host is fine"; body+="root snapshot dropped (the host is fine)"$'\n'; }
            body+="$(product_version)"
            if [ -n "${TEST:-}" ]; then notify "$PT host: reboot OK ($(uname -r)) [test $TEST]" default white_check_mark "$body"
            else notify_or_digest "$PT host: reboot OK ($(uname -r))" default white_check_mark "$body"; fi
            log "POSTBOOT ok $(tr '\n' ' ' <<<"$body")"
            if [ "$TEST" = good ] && [ -r "$PLAN" ]; then
                report "test 1/2 PASSED: rebooted, check ok, snapshot dropped ($(snap_now))"
                kv "$PLAN" "TEST=fail" "REBOOT_AT=$(date -Is)"   # before the next snapshot: survives the rollback
                report "test 2/2: snapshot, forced failure, expect an automatic rollback"
                test_start fail
                report "test 2/2 could not start (no snapshot)"; rm -f "$PLAN"
                notify "$PT host: root snapshot test FAILED" high rotating_light "$(cat "$REPORT")"
            fi
            exit 0
        fi
        log "POSTBOOT bad: $why"
        if [ "$HOST_ROLLBACK" = 1 ] && [ "$(snap_now)" = snapshot ]; then host_snap_rollback "$why"; fi
        body+="PROBLEMS: $why"$'\n'"$(product_version)"
        [ -n "${KT_PROMOTE:-}" ] && body+=$'\n'"kernel $KT_PROMOTE booted but the host is not healthy: it was NOT made the default (the next reboot uses $OLD_KERNEL)"
        [ "$(snap_now)" = snapshot ] && body+=$'\n'"root snapshot kept: pve-patchpilot host --rollback-root (reboots) or --drop-root-snapshot"
        echo "problems after the reboot: $why" >"$PP_STATE_DIR/host-problem"   # (mqtt.py)
        notify "$PT host: PROBLEMS after reboot" high rotating_light "$body"
        exit 1
    fi
    if [ -r "$SNAPINFO" ]; then   # no marker but snapshot info: either we were rolled back, or an update was interrupted
        SNAP_VG="" SNAP_CREATED="?" KERNEL_BEFORE="?" RUNNING_BEFORE="" FAILED_BEFORE="" ESP_BACKUP="" NET_BEFORE=""
        conf_load marker "$SNAPINFO" || log "WARN: unreadable $SNAPINFO: $CONF_ERR"
        st=$(snap_now); rb=""; [ "$(snap_kind)" = zfs ] && rb=$(zfs_rb_status)
        if [ "$rb" = missed ]; then   # ZFS: the rollback was armed, but this root was not rolled back. Never re-armed.
            REASON="(reason not recorded)"; NOTE_SEEN="" EVD=""
            esp_each esp_evidence_take; esp_each zfs_rb_remove; os_clear; rm -f "$ZFS_RB_ARMED"
            date -Is | tr -d '\n' >"$HOLD"; printf ' root rollback did not happen (root snapshot kept)\n' >>"$HOLD"
            log "POSTBOOT: the rollback boot did not happen ($REASON); root snapshot kept, host updates on hold"
            if [ -r "$PLAN" ]; then rm -f "$PLAN"; report "test FAILED: the rollback boot did not happen (snapshot kept, hold set)"; fi
            notify "$PT host: rollback did NOT happen" high rotating_light \
                "A root rollback was set up ($REASON), but this boot is not rolled back (the one-shot boot entry was skipped or failed; it is not tried again)."$'\n'"${EVD:+Log of the failed boot: $EVD/failed-boot.log}"$'\n'"Go back: pve-patchpilot host --rollback-root (reboots). Keep this state: --drop-root-snapshot. Then --release-hold."
            exit 1
        fi
        if [ "$st" = none ] || [ "$st" = merging ] || [ "$rb" = rolled ]; then
            REASON="(reason not recorded)"; esp=$(esp_dir); evd=""; merged=""
            if [ "$rb" = rolled ]; then   # ZFS: zfs-initramfs rolled the root back; the snapshot has done its job
                NOTE_SEEN="" EVD=""; esp_each esp_evidence_take; evd=$EVD; esp_each zfs_rb_remove; os_clear
                zfs destroy "$(root_zfs)@$HOST_ZFS_SNAP" >/dev/null 2>&1 || log "WARN: could not destroy $(snap_label)"
                # the EFI partitions still hold the upgrade's kernels (and default to the newest): back in step with /boot
                proxmox-boot-tool refresh </dev/null >/dev/null 2>&1 || log "WARN: proxmox-boot-tool refresh failed"
                st=$(snap_now); esp=""
                merged="rolled back by zfs-initramfs at boot ($(grep -qw 'rollback=on' /proc/cmdline && echo 'rollback=on' || echo 'rollback=on NOT on the command line'), kernel $(uname -r)); EFI partitions refreshed; snapshot state: $st"
                log "$merged"
            fi
            # the merge started when root was activated at boot, but nothing polls it to the end: do that here
            if [ "$st" = merging ]; then
                read -r rvg rlv < <(root_lv)
                lvchange --poll y "${rvg:-$SNAP_VG}/${rlv:-root}" >/dev/null 2>&1
                for _ in $(seq 1 60); do st=$(snap_now); [ "$st" = none ] && break; sleep 5; done
                vgcfgbackup "${rvg:-$SNAP_VG}" >/dev/null 2>&1
                merged="merge finished: $st"; [ "$st" = none ] || merged="merge NOT finished after 5 min (state: $st): lvchange --poll y ${rvg:-$SNAP_VG}/${rlv:-root}"
                log "$merged"
            fi
            # a kernel the rollback has removed (GRUB took no orders, see host_snap_rollback): without its modules there is no
            # network bridge. /boot is the old one by now, so one more reboot starts a kernel that fits; never a third
            if [ "$rb" != rolled ] && [ "$st" = none ] && [ ! -d "/lib/modules/$(uname -r)/kernel" ] && [ ! -e "$RB_AGAIN" ]; then
                date -Is >"$RB_AGAIN"; log "rolled back, but running $(uname -r), which has no modules any more: rebooting once more"
                KEEP_CLUSTER_LOCK=1; sleep 5; systemctl reboot; exit 0
            fi
            rm -f "$RB_AGAIN"
            if [ -z "$esp" ] && [ "$rb" != rolled ] && rb_lv_take "$SNAP_VG"; then esp=$PP_STATE_DIR/evidence; fi
            [ -n "$esp" ] && [ -r "$esp/$ESP_NOTE" ] && { conf_load marker "$esp/$ESP_NOTE" || true; rm -f "$esp/$ESP_NOTE"; }
            if [ -n "$esp" ] && [ -s "$esp/$ESP_LOG" ]; then
                evd="$PP_STATE_DIR/evidence/host-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$evd" && mv "$esp/$ESP_LOG" "$evd/failed-boot.log" || evd=""
            fi
            # shellcheck disable=SC2086  # a list of IDs
            guests_start $RUNNING_BEFORE
            [ -z "$GS_BAD" ] || merged+="${merged:+$'\n'}Guests that ran before the update and don't start now: $GS_BAD"
            date -Is | tr -d '\n' >"$HOLD"; printf ' rolled back: %s\n' "$REASON" >>"$HOLD"
            rm -f "$SNAPINFO" "$PP_STATE_DIR/esp-backup.tar"
            # (after the hold is set: this can take HOST_NET_WAIT seconds)
            [[ $REASON != *"no network: "* || -z $NET_BEFORE ]] || merged+="${merged:+$'\n'}$(net_verdict "$REASON" "$NET_BEFORE")"
            [[ $REASON != *"hardware: "* || ! -r $HW_FILE ]] || merged+="${merged:+$'\n'}$(hw_verdict)"
            rm -f "$HW_FILE"
            log "POSTBOOT rolled back ($REASON); host updates on hold"
            if [ -r "$PLAN" ]; then   # the "all" test chain: this rollback was expected in step 2
                TEST=""; conf_load marker "$PLAN" || true; rm -f "$PLAN"
                ok=1
                if [ "$TEST" != fail ]; then ok=0; report "test FAILED: rolled back during step '$TEST' ($REASON)"; fi
                [[ $REASON == *"test: simulated"* ]] || { ok=0; report "unexpected rollback reason: $REASON"; }
                if [ -e /root/pve-patchpilot-rollback-test ]; then ok=0; report "the file written after the snapshot still exists: root was NOT rolled back"
                else report "file written after the snapshot is gone: root was rolled back"; fi
                report "${merged:-snapshot state after the rollback boot: $st}"
                [ "$st" = none ] || ok=0
                if [ -n "$evd" ]; then report "failed boot's log kept: $evd/failed-boot.log ($(grep -c . "$evd/failed-boot.log") lines; it was erased from / by the rollback)"
                else ok=0; report "no log of the failed boot found"; fi
                report "running kernel $(uname -r) (before: $KERNEL_BEFORE); guests running: $(running_guest_ids | paste -sd' ')"
                if [ "$ok" = 1 ]; then
                    rm -f "$HOLD"; report "test 2/2 PASSED; hold released (it was a test). ALL PASSED"
                    notify "$PT host: root snapshot test PASSED" default white_check_mark "$(cat "$REPORT")"
                else
                    report "FAILED; host updates stay on hold"
                    notify "$PT host: root snapshot test FAILED" high rotating_light "$(cat "$REPORT")"
                fi
                exit 0
            fi
            notify "$PT host: rolled back to the pre-update state" high rotating_light \
                "$(rb_why "$REASON")"$'\n'"The root filesystem is back to $SNAP_CREATED; running kernel $(uname -r). ${merged:-}"$'\n'"${evd:+Log of the failed boot: $evd/failed-boot.log}"$'\n'"Host updates are ON HOLD until you look at it: pve-patchpilot host --release-hold"
            exit 0
        fi
        if [ -e "$HOLD" ]; then   # e.g. a failed full-upgrade already kept the snapshot and said why
            notify "$PT host: updates still on hold" default pause_button \
                "$(cat "$HOLD")"$'\n'"Root snapshot from $SNAP_CREATED kept. Keep the current state: pve-patchpilot host --drop-root-snapshot"$'\n'"Go back: pve-patchpilot host --rollback-root (reboots); then --release-hold"
            log "POSTBOOT: root snapshot kept, host updates on hold: $(cat "$HOLD")"; exit 1
        fi
        date -Is | tr -d '\n' >"$HOLD"; printf ' interrupted update (root snapshot kept)\n' >>"$HOLD"
        notify "$PT host: an update was interrupted" high warning \
            "A root snapshot from $SNAP_CREATED exists, but the update never reached its reboot check (crash or power loss?)."$'\n'"Keep the current state: pve-patchpilot host --drop-root-snapshot"$'\n'"Go back: pve-patchpilot host --rollback-root (reboots)"$'\n'"Host updates are on hold until then (pve-patchpilot host --release-hold)."
        log "POSTBOOT interrupted update: root snapshot kept, hold set"; exit 1
    fi
    exit 0
fi

# ---------- weekly run ----------
if [ "$DRY_RUN" = 1 ]; then take_lock 0; else take_lock "$LOCK_WAIT_HOST"; fi
outbox_flush
if [ -e "$HOLD" ]; then
    log "host updates are on hold: $(cat "$HOLD")"
    if notify_due "host-hold"; then
        notify "$PT host: updates on hold" default pause_button "$(cat "$HOLD")"$'\n'"Look at it, then: pve-patchpilot host --release-hold (or: pve-patchpilot approve host)"
    fi
    exit 0
fi
if away_active; then   # away mode: no host upgrades or reboots while nobody is around
    log "away mode until $AWAY_TO: host updates paused"
    away_record host - "host run skipped"
    ping_send "${PING_URL_HOST:-}" success "$PT host: paused (away mode until $AWAY_TO)"
    exit 0
fi
body=""; prio=low; tags=white_check_mark; title="$PT host: no updates"; rc=0; stale=0
APT_OPTS=(-q -y -o Dpkg::Lock::Timeout=600 -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)
export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none

started=$(date +%FT%T%z)
log "pve-patchpilot host start: dry_run=$DRY_RUN $(product_version)"
[ "$DRY_RUN" = 1 ] || kt_dropin_fix
FAILED_PRE=$(host_failed_known | paste -sd' ')
DOWN_PRE=$(services_down | paste -sd' ')
net_measure
[ "$DRY_RUN" = 1 ] || hw_measure
CHECKS_PRE=""
if [ ${#HOST_CHECKS[@]} -gt 0 ]; then
    hc_now=$(hc_failing); CHECKS_PRE=$(hc_ids <<<"$hc_now")
    log "host checks: ${#HOST_CHECKS[@]} set${hc_now:+; failing already, not counted after a reboot: $(paste -sd';' <<<"$hc_now")}"
    [ -n "$hc_now" ] && body+="host check(s) already failing before the update (not counted after a reboot): $(paste -sd';' <<<"$hc_now")"$'\n'
fi
ping_send "$PING_URL_HOST" start "pve-patchpilot host started"
# apt_lists -> apt-get update, up to 3 times a minute apart (the next host run is a week away). rc 0: every list is fresh;
# 1: some are not (LISTS_WHY), although apt-get itself exits 0 when a server can't be reached; 2: apt-get failed
apt_lists() {
    local try out rc
    for try in 1 2 3; do
        out=$(apt-get -qq update 2>&1 >/dev/null); rc=$?
        [ -n "$out" ] && printf '%s\n' "$out"
        LISTS_WHY=$(grep -E '^(E: |W: Failed to fetch)' <<<"$out" | cut -c4- | short_error)
        [ "$rc" = 0 ] && [ -z "$LISTS_WHY" ] && return 0
        [ "$try" = 3 ] || { log "package lists not refreshed: ${LISTS_WHY:-apt-get exited $rc}; trying again in a minute"; sleep "${APT_LISTS_PAUSE:-60}"; }
    done
    [ "$rc" = 0 ] && return 1; return 2
}
# apt_fetch -> the updates downloaded, nothing installed yet; up to 3 times a minute apart; rc 1: FETCH_WHY. A step of its
# own: when it fails nothing has changed, so there is no root snapshot to keep and no reason to put host updates on hold
apt_fetch() {
    local try out
    for try in 1 2 3; do
        out=$(apt-get "${APT_OPTS[@]}" -d full-upgrade 2>&1 >/dev/null) && return 0
        FETCH_WHY=$(grep '^E: ' <<<"$out" | cut -c4- | short_error)
        [ "$try" = 3 ] || { log "updates not downloaded: ${FETCH_WHY:-apt-get failed}; trying again in a minute"; sleep "${APT_LISTS_PAUSE:-60}"; apt-get -qq update >/dev/null 2>&1; }
    done
    return 1
}
apt_lists; case $? in
    1) stale=1; body+="Updates may be missing: the package lists could not all be refreshed (3 tries): $LISTS_WHY"$'\n'"Look again by hand: pve-patchpilot host --dry-run"$'\n' ;;
    2) rc=1; body+="apt-get update FAILED: ${LISTS_WHY:-see the log}"$'\n' ;;
esac
if ! sim=$(apt-get -s full-upgrade 2>&1); then   # broken dependencies, an interrupted dpkg
    rc=1; body+="apt can't work out the updates: $(grep '^E: ' <<<"$sim" | cut -c4- | short_error)"$'\n'
fi
pkgs=$(awk '/^Inst /{print $2}' <<<"$sim")
npk=$(grep -c . <<<"$pkgs")
nsec=$(awk "$AWK_APT_COUNT" <<<"$sim" | awk '{print $2}')
removals=$(awk '/^Remv /{print $2}' <<<"$sim")
log "pending: $npk package(s), $nsec security${pkgs:+: $(tr '\n' ' ' <<<"$pkgs")}"
[ -n "$removals" ] && log "would remove: $(tr '\n' ' ' <<<"$removals")"

guard=""
# the default list is Proxmox VE's; on a Backup Server / Mail Gateway host its own main packages, unless set
[ "$PRODUCT" != pve ] && [ "$PROTECTED_HOST_PKGS" = "$(product_info protected pve)" ] && PROTECTED_HOST_PKGS=$(product_info protected)
for p in $PROTECTED_HOST_PKGS; do grep -qx "$p" <<<"$removals" && guard+="$p "; done

if [ -n "$guard" ]; then
    rc=1; body+="ABORTED: full-upgrade would REMOVE $guard-- not touching it. Check repos."$'\n'
elif [ "$npk" -gt 0 ]; then
    if [ "$DRY_RUN" = 1 ]; then
        body+="would full-upgrade $npk package(s) ($nsec security): $(tr '\n' ' ' <<<"$pkgs")"$'\n'
    elif ! apt_fetch; then
        unfetched=1; log "updates not downloaded: ${FETCH_WHY:-apt-get failed}; nothing was installed"
        body+="$npk package(s) ($nsec security) NOT installed: they could not be downloaded (3 tries): ${FETCH_WHY:-see the log}"$'\n'"Nothing was changed. The next run tries again; by hand: pve-patchpilot host"$'\n'
    else
        gt_measure; snapped=0; host_snap_create && snapped=1
        if out=$(apt-get "${APT_OPTS[@]}" full-upgrade 2>&1); then
            upgraded=1
            body+="upgraded $npk package(s) ($nsec security): $(tr '\n' ' ' <<<"$pkgs")"$'\n'
            apt-get "${APT_OPTS[@]}" autoremove >/dev/null 2>&1
        else
            rc=1; body+="full-upgrade FAILED:"$'\n'"$(tail -n 20 <<<"$out")"$'\n'
            if [ "$snapped" = 1 ]; then
                date -Is | tr -d '\n' >"$HOLD"; printf ' full-upgrade failed (root snapshot kept)\n' >>"$HOLD"
                body+="root snapshot kept and host updates on hold: pve-patchpilot host --rollback-root (reboots) or --drop-root-snapshot, then --release-hold"$'\n'
            fi
        fi
    fi
fi

# ---------- reboot decision ----------
running_k=$(uname -r)
pinned=$(proxmox-boot-tool kernel list 2>/dev/null | pinned_kernel)
# our own pin (kernel trial, sdboot) only keeps the last good kernel as the default: it is not the user's choice
[ -n "$pinned" ] && [ "$pinned" = "$(kt_get OWN_PIN)" ] && pinned=""
newest_k=$(for k in /boot/vmlinuz-*-pve; do [ -e "$k" ] && printf '%s\n' "${k#/boot/vmlinuz-}"; done | sort -V | tail -n1)
target_k=${pinned:-$newest_k}
# running the kernel the admin pinned: GRUB's saved default follows, or it would boot the one from before once the pin is gone
if [ "$DRY_RUN" != 1 ] && [ -n "$pinned" ] && [ "$pinned" = "$running_k" ]; then case $(kt_backend) in grub|efigrub) kt_set_default "$running_k" ;; esac; fi
need_reboot=0; why=""
[ -n "$target_k" ] && [ "$target_k" != "$running_k" ] && { need_reboot=1; why="kernel $running_k -> $target_k"; }
# a kernel that failed its trial is not booted again (until a newer one is installed)
if [ "$need_reboot" = 1 ] && [ -r "$KT_HELD" ] && [ "$(cut -d' ' -f1 "$KT_HELD")" = "$target_k" ]; then
    need_reboot=0; why=""; log "kernel $target_k failed its trial boot on $(cut -d' ' -f2 "$KT_HELD"): not rebooting into it"
    target_k=$running_k   # a reboot for /run/reboot-required stays on the running kernel
fi
[ -f /run/reboot-required ] && { need_reboot=1; why+="${why:+, }/run/reboot-required"; }
log "kernel running=$running_k newest=$newest_k pinned=${pinned:-none} need_reboot=$need_reboot"

# ---------- major release detection (notify-only) ----------
cur_major=$(product_major); prepo=$(product_info repo)
if [ -z "$NEXT_DEBIAN_CODENAME" ]; then
    host_codename=$(. /etc/os-release; echo "${VERSION_CODENAME:-}")
    NEXT_DEBIAN_CODENAME=$(next_debian_codename "$host_codename")
    [ -z "$NEXT_DEBIAN_CODENAME" ] && log "WARN: no known successor for Debian '$host_codename'; set NEXT_DEBIAN_CODENAME (major check skipped)"
fi
next_major=$((cur_major + 1))
code=none; [ -n "$NEXT_DEBIAN_CODENAME" ] && [ -n "$cur_major" ] && code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "http://download.proxmox.com/debian/$prepo/dists/$NEXT_DEBIAN_CODENAME/Release")
log "major check: $(product_info name) $next_major suite '$NEXT_DEBIAN_CODENAME' -> HTTP $code"
if [ "$code" = 200 ]; then
    checker="${prepo}${cur_major}to${next_major}"
    if notify_due "$prepo-major:$next_major"; then
        msg="$(product_info name) $next_major repo ($NEXT_DEBIAN_CODENAME) is live. NOT upgrading (manual only)."
        if command -v "$checker" >/dev/null; then
            chk=$("$checker" --full 2>&1 | sed 's/\x1b\[[0-9;]*m//g')
            msg+=$'\n'"$checker --full summary:"$'\n'"$(grep -E '^(= SUMMARY|TOTAL|PASSED|SKIPPED|WARNINGS|FAILURES)' <<<"$chk")"$'\n'"$(grep -E '^(FAIL|WARN):' <<<"$chk" | head -n 25)"
        else
            msg+=$'\n'"$checker not installed yet (comes with a later $(product_info pkg) $cur_major.x update)."
        fi
        notify "$PT host: $(product_info name) $next_major available (notify-only)" default arrow_up "$msg"
    fi
fi

# ---------- summary + reboot ----------
if [ $rc -ne 0 ]; then title="$PT host: update FAILED"; prio=high; tags=rotating_light
elif [ "${unfetched:-0}" = 1 ]; then title="$PT host: $npk package(s) could not be downloaded"; prio=default; tags=warning
elif [ "$npk" -gt 0 ]; then title="$PT host: $npk package(s) $([ "$DRY_RUN" = 1 ] && echo pending || echo upgraded)"; prio=default; tags=package; fi
if [ "$stale" = 1 ] && [ "$rc" = 0 ]; then   # nothing found is not the same as nothing there
    prio=default; tags=warning
    if [ "$npk" -gt 0 ]; then title+=", more may be missing"; else title="$PT host: could not look for updates"; fi
fi

do_reboot=0; later=""   # later: goes into the title, which is all the weekly digest keeps
if [ "$need_reboot" = 1 ]; then
    if [ "$rc" -ne 0 ]; then body+="reboot needed ($why) but SKIPPED because the update failed"$'\n'
    elif [ "$HOST_REBOOT" != 1 ]; then body+="reboot needed ($why); HOST_REBOOT=0, reboot manually"$'\n'; by_hand=1; later=", reboot needed (by hand)"
    elif root_unlock_prompt; then
        body+="reboot needed ($why), NOT done: $UNLOCK_WHY, so an automatic reboot would wait there. Reboot by hand when you can type it (ROOT_UNLOCK_UNATTENDED=1 if it unlocks by itself)"$'\n'
        [ "${snapped:-0}" = 1 ] && body+="the root snapshot is dropped: that reboot will have no root rollback"$'\n'
        [ "$prio" = low ] && prio=default; by_hand=1; later=", reboot needed (by hand)"
    elif ! busy_wait; then
        body+="reboot needed ($why) but $(host_busy | sed 's/^$/something/') was still running after ${REBOOT_BUSY_WAIT_MIN:-60} min; deferred to next run"$'\n'; later=", reboot postponed"
        [ "${snapped:-0}" = 1 ] && body+="the root snapshot is dropped: that reboot will have no root rollback (the kernel trial still applies)"$'\n'
    elif is_cluster_node && ! cluster_reboot_check; then
        body+="reboot needed ($why) but deferred to the next run: $CLUSTER_WHY"$'\n'; later=", reboot postponed"
        [ "${snapped:-0}" = 1 ] && body+="the root snapshot is dropped: that reboot will have no root rollback (the kernel trial still applies)"$'\n'
        [ "$prio" = low ] && prio=default
    else
        do_reboot=1; body+="REBOOTING: $why"$'\n'
        noboot=""
        for id in $(running_guest_ids); do
            g_cfg "$id" | finds '^onboot: 1' || noboot+="$(g_label "$id")$id "
        done
        [ -n "$noboot" ] && body+="running without onboot (post-boot will start them): $noboot"$'\n'
    fi
fi
[ "$do_reboot" = 1 ] && later=", rebooting"
if [ "${upgraded:-0}" = 1 ] && [ "$do_reboot" != 1 ] && ! gt_check; then   # (with a reboot, the check after it starts the guests)
    rc=1; prio=high; tags=rotating_light; title="$PT host: guests can't start after the update"
    body+="After the update $GT_LOST. Before it, that worked. What runs now keeps running, but would not come back after a restart."$'\n'
    case $GT_DO in
        back) later=", rolling back"; body+="Rolling the host back: it reboots now."$'\n' ;;
        hold) later=""; body=$(grep -v '^the root snapshot is dropped' <<<"$body")$'\n'; date -Is | tr -d '\n' >"$HOLD"; printf ' guests can'"'"'t start after the update: %s (root snapshot kept)\n' "$GT_LOST" >>"$HOLD"
              body+="NOT rolled back by itself (that takes a reboot). Root snapshot kept and host updates on hold: pve-patchpilot host --rollback-root (reboots), or --drop-root-snapshot, then --release-hold"$'\n' ;;
        tell) later=""; body+="There is no root snapshot to go back to. Look at the log of the start, and at what was updated: /var/log/apt/history.log"$'\n' ;;
    esac
fi
title+=$later
[ "$DRY_RUN" = 1 ] && title="[dry-run] $title"
log "SUMMARY $title"
if [ "$prio" != low ] || [ "$NOTIFY_ON_NOOP" = 1 ] || [ "$do_reboot" = 1 ]; then notify_or_digest "$title" "$prio" "$tags" "${body:-nothing to do}"; fi
if [ "$DRY_RUN" != 1 ]; then
    res=$(mktemp); printf 'host=%s status=%s pkgs=%s sec=%s reboot=%s kernel_running=%s kernel_newest=%s\n' \
        "$NODE" "$([ $rc -eq 0 ] && echo ok || echo failed)" "$npk" "$nsec" "$do_reboot" "$running_k" "${pinned:-$newest_k}" >"$res"
    status_json "$PP_STATE_DIR/last-run-host.json" host "$started" "$res" /dev/null || log "WARN: could not write status json"
    metrics_write host "$res"
    rm -f "$res"
    [ "$do_reboot" = 1 ] || [ $rc -ne 0 ] || rm -f "$PP_STATE_DIR/host-problem"
    mqtt_send
fi
ping_send "$PING_URL_HOST" "$([ $rc -eq 0 ] && echo success || echo fail)" "$title"$'\n'"${body:-nothing to do}"

# the root snapshot is only kept across a reboot we check afterwards; otherwise it would just slow down writes
if [ "${snapped:-0}" = 1 ] && [ "${upgraded:-0}" = 1 ] && [ "$do_reboot" != 1 ] && [ -z "${GT_DO:-}" ]; then host_snap_drop "no reboot to check"; fi
if [ "${GT_DO:-}" = back ]; then   # does not return on success
    kuma_start "rollback of $(hostname)" "${KUMA_HOST_MONITORS[@]}"
    host_snap_rollback "guests: $GT_LOST"
    date -Is | tr -d '\n' >"$HOLD"; printf ' guests can'"'"'t start after the update, and the rollback failed (root snapshot kept)\n' >>"$HOLD"
    notify "$PT host: rollback did NOT start" high rotating_light "$GT_LOST"$'\n'"Host updates are on hold. Go back by hand: pve-patchpilot host --rollback-root (reboots)"
fi
# a reboot by hand has no trial boot: with the trial's setup the old kernel is the saved default and would boot again
if [ "${by_hand:-0}" = 1 ] && [ "$DRY_RUN" != 1 ] && [ "$target_k" != "$running_k" ] && { [ -e "$KT_DROPIN" ] || [ -n "$(kt_get OWN_PIN)" ]; }; then
    if kt_set_default "$target_k"; then log "reboot by hand: $target_k is now the default kernel (no trial boot)"
    else log "WARN: could not make $target_k the default; a reboot by hand would boot $running_k again"; fi
fi
if [ "$do_reboot" = 1 ]; then
    if [ "$DRY_RUN" = 1 ]; then log "DRY-RUN: would reboot now ($why)"; exit 0; fi
    trial=""
    if [ "$target_k" != "$running_k" ] && kt_ready; then
        kt_set_default "$running_k" && kt_arm "$target_k" && trial=$target_k   # GRUB keeps the old kernel; the trial boots the new one once
    fi
    if [ -z "$trial" ] && [ "$target_k" != "$running_k" ] && { [ -e "$KT_DROPIN" ] || [ -n "$(kt_get OWN_PIN)" ]; }; then
        # GRUB_DEFAULT=saved / our proxmox-boot-tool pin: without a trial the old kernel would boot; boot the new one directly instead
        if kt_set_default "$target_k"; then log "kernel trial not armed: booting $target_k directly (made the default)"
        else log "WARN: could not make $target_k the default; expecting $running_k after the reboot"; target_k=$running_k; fi
    fi
    kuma_start "reboot of $(hostname)" "${KUMA_HOST_MONITORS[@]}"
    kv "$MARKER" "EXPECTED_KERNEL=$target_k" "RUNNING_BEFORE=$(running_guest_ids | paste -sd' ')" "REBOOT_AT=$(date -Is)" \
        "FAILED_BEFORE=${FAILED_PRE:-}" "DOWN_BEFORE=${DOWN_PRE:-}" "CHECKS_DOWN=${CHECKS_PRE:-}" "NET_BEFORE=$NET_BEFORE" "KUMA_WIN=$KUMA_WIN" "TRIAL_KERNEL=$trial" "OLD_KERNEL=$running_k"
    log "rebooting host: $why"
    sleep 5
    systemctl reboot
fi
exit $rc
