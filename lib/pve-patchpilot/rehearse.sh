# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-or-later
# rehearse.sh -- functions only, sourced by guests.sh: rehearsals: update an offline clone of the pre-update snapshot first.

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
    local only="" what=full-upgrade   # OS_ONLY (testfirst.sh): just these
    [ -z "${OS_ONLY:-}" ] || only="${OS_ONLY#-} ${MAJOR_TARGETS:-}"
    [ -z "$only" ] || what="install --only-upgrade $only"
    case $2 in
        apt-get) gsh "$1" "apt-get $APT_OPTS -d $what" >/dev/null 2>&1 || return 1 ;;
        dnf|yum) gsh "$1" "$2 -y upgrade --downloadonly${only:+ $only}" >/dev/null 2>&1 || return 1 ;;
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
            [ "${IMAGE_MIN_AGE_DAYS:-0}" -gt 0 ] && break   # downloaded images may still be waiting: only the OS update is rehearsed
            case $a in compose:*|immich:*|pin:*) gsh "$id" 'cd "$1" && docker compose up -d --pull never' "$(app_dir "$a")" >/dev/null 2>&1 ;; esac
        done
        # a new kernel or libc: reboot the clone too, so it is checked the way the real guest will run
        if g_reboot_needed "$id"; then g_reboot "$id" 9>&-; sleep 5; rh_wait "$id" || { echo "the clone did not come back after its reboot" >"$RUN_DIR/rh.$id"; exit 1; }; fi
        hook_post "$id" quiet   # the clone was made after PRE_UPDATE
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
        sec, st = held, ("could not be downloaded" if kv.get("os", "").startswith("updates may be missing") else
                         "held: quarantined" if kv.get("held") or not kv.get("waits") else "waiting for a test guest")
    if (st in waiting or st in ("held: quarantined", "could not be downloaded", "waiting for a test guest")) and sec.isdigit() and int(sec) > 0:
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
