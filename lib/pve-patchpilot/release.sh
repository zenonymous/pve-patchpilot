#!/bin/bash
# pve-patchpilot release-upgrade -- move a Debian container to the next Debian release, rehearsed on an offline clone
# first. Never automatic: you start it, and the real guest is only touched after the rehearsal passed.
#
#   pve-patchpilot release-upgrade ID [--rehearse-only] [--yes]
#
#   1. the real guest only *downloads* the next release's packages (temporary copy of its APT sources; nothing installed,
#      its own sources unchanged)
#   2. snapshot <SNAP_PREFIX>-pre-<release>-<date> (kept until you delete it; retention never touches it)
#   3. rehearsal: an offline thin clone of that snapshot switches to the new release, upgrades from the download, reboots
#      and is health-checked against its own baseline; changed default config files (*.dpkg-dist) are listed with diffs
#   4. --rehearse-only stops here (clone and snapshot removed: the real guest is exactly as before); otherwise, after the
#      rehearsal passed: the same upgrade on the real guest, a reboot, the full health check, and on failure a rollback
#
# Debian containers on LVM-thin storage (the rehearsal clone needs thin snapshots). Your config files are kept
# (--force-confold); the new defaults land next to them as *.dpkg-dist for you to merge.
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
PP_LIB_DIR=${PP_LIB_DIR:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")}
. "$PP_LIB_DIR/guests.sh"   # functions + common.sh; its main() is guarded
PP_TAG=pve-patchpilot-release

# runs inside the guest: download the next release's packages with a temporary copy of the APT sources
# args: CURRENT NEXT -> prints the number of packages the upgrade touches
RELEASE_PREFETCH_SH='set -e
cur=$1 next=$2 d=/var/tmp/pp-release
rm -rf "$d"; mkdir -p "$d/etc/sources.list.d" "$d/lists/partial"
if [ -f /etc/apt/sources.list ]; then sed "s/\b$cur\b/$next/g" /etc/apt/sources.list >"$d/etc/sources.list"; else : >"$d/etc/sources.list"; fi
for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] && sed "s/\b$cur\b/$next/g" "$f" >"$d/etc/sources.list.d/${f##*/}"
done
O="-o Dir::Etc::SourceList=$d/etc/sources.list -o Dir::Etc::SourceParts=$d/etc/sources.list.d -o Dir::State::Lists=$d/lists"
apt-get -q $O update >/dev/null
n=$(apt-get -s $O full-upgrade 2>/dev/null | grep -c "^Inst" || true)
apt-get -q -y $O -d full-upgrade >/dev/null
touch "$d/stamp"
echo "$n"'
# runs inside the guest: switch the sources to NEXT and upgrade (OFFLINE=1: from the downloaded packages and lists)
# args: CURRENT NEXT OFFLINE
RELEASE_APPLY_SH='set -e
cur=$1 next=$2 off=$3 d=/var/tmp/pp-release b=/var/backups/pve-patchpilot
mkdir -p "$b"
for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    [ -f "$f" ] || continue
    grep -q "\b$cur\b" "$f" || continue
    cp -p "$f" "$b/$(echo "$f" | tr / _).pre-$next"
    sed -i "s/\b$cur\b/$next/g" "$f"
done
if [ "$off" = 1 ]; then
    find /var/lib/apt/lists -maxdepth 1 -type f ! -name lock -delete
    cp -p "$d"/lists/*_* /var/lib/apt/lists/ 2>/dev/null || true
    N=--no-download
else
    apt-get -q update
    N=""
fi
O="-q -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o Dpkg::Lock::Timeout=600 $N"
export DEBIAN_FRONTEND=noninteractive
apt-get $O upgrade --without-new-pkgs
apt-get $O full-upgrade
apt-get $O autoremove'
# runs inside the guest after the upgrade: release, config files whose new defaults were not applied (+ diffs)
RELEASE_REPORT_SH='. /etc/os-release; echo "now: $PRETTY_NAME"
for f in $(find /etc -name "*.dpkg-dist" -newer /var/tmp/pp-release/stamp 2>/dev/null | sort); do
    echo "--- ${f%.dpkg-dist}: new default kept as $f"
    diff -u "${f%.dpkg-dist}" "$f" 2>/dev/null | head -n 40
done'

release_main() {
    local id="" only=0 yes=0 kind name cur next os code free snap n n2 rc base ans ev
    while [ $# -gt 0 ]; do
        case $1 in
            --rehearse-only) only=1 ;;
            --yes|-y) yes=1 ;;
            -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; return 0 ;;
            -*) die "unknown option: $1" ;;
            *) [ -z "$id" ] || die "one guest only"; id=$1 ;;
        esac
        shift
    done
    [[ $id =~ ^[0-9]+$ ]] || die "usage: pve-patchpilot release-upgrade ID [--rehearse-only] [--yes]"
    g_cfg "$id" >/dev/null 2>&1 || die "guest $id does not exist on this node"
    kind=$(g_kind "$id"); GL=$(g_label "$id"); RK=${GL,,}; name=$(g_name "$id")
    [ "$kind" = lxc ] || die "$GL$id: release upgrades are for containers (VMs: not yet)"
    [ "$(g_status "$id")" = running ] || die "$GL$id is not running"
    # per-guest settings (APPS, CHECKS, ...) as the nightly run would use them
    MODE=auto; OS_UPDATE=1; APPS=(); CHECKS=(); DOCKER_HEALTH_IGNORE=""; AUTO_ROLLBACK=1; COMPOSE_PREFLIGHT_ACK=""; CANARIES=(); HELPER_REPO=""; HELPER_VERSION_FILE=""
    if [ -r "$PP_CONF_DIR/guests.d/$id.conf" ]; then conf_load guest "$PP_CONF_DIR/guests.d/$id.conf" || die "config error: $CONF_ERR"; fi
    os=$(gsh "$id" '. /etc/os-release; echo "$ID ${VERSION_CODENAME:-}"')
    [ "${os%% *}" = debian ] || die "$GL$id runs ${os%% *}: only Debian is supported (Ubuntu: not yet)"
    cur=${os#* }; next=$(next_debian_codename "$cur")
    [ -n "$next" ] || die "no known successor for Debian '$cur'"
    code=$(curl -s -m 15 -o /dev/null -w '%{http_code}' "http://deb.debian.org/debian/dists/$next/Release")
    [ "$code" = 200 ] || die "Debian $next is not published on deb.debian.org yet (HTTP $code)"
    rh_supported "$id" apt-get || die "$GL$id: the rehearsal needs all its disks on LVM-thin"
    free=$(gsh "$id" 'df -Pm /var/cache/apt/archives | awk "NR==2{print \$4}"')
    [ "${free:-0}" -ge 2500 ] || die "$GL$id has only ${free:-?} MB free in /var/cache/apt; the download needs ~2.5 GB"
    cat <<EOF
$GL$id $name: Debian $cur -> $next
  1. download the $next packages in $GL$id (temporary APT sources; nothing installed, its sources unchanged)
  2. snapshot $SNAP_PREFIX-pre-$next-$(date +%Y%m%d) of $GL$id
  3. rehearsal on an offline clone: upgrade, reboot, health check, list config files with new defaults
EOF
    if [ "$only" = 1 ]; then echo "  4. stop (--rehearse-only): clone and snapshot removed, $GL$id unchanged"
    else echo "  4. if the rehearsal passed: the same upgrade on $GL$id, reboot, health check; on failure roll back"; fi
    if [ "$yes" != 1 ]; then
        [ -t 0 ] || die "no terminal to confirm on; add --yes"
        read -r -p "Type the guest ID ($id) to start: " ans; [ "$ans" = "$id" ] || { echo "aborted"; return 1; }
    fi
    # across a release, packages rename and restructure their systemd units (e.g. postfix@-.service): a service
    # *name* disappearing is not a failure here. Ports, containers, web answers and new failed units still count.
    FINGERPRINT_IGNORE="${FINGERPRINT_IGNORE:+$FINGERPRINT_IGNORE }svc:*"
    take_lock "$LOCK_WAIT_GUESTS"
    RUN_DIR=$(mktemp -d /run/pve-patchpilot.XXXXXX); trap 'rm -rf "$RUN_DIR"' EXIT
    : >"$RUN_DIR/notices"
    log "release upgrade $GL$id $name: $cur -> $next$([ "$only" = 1 ] && echo ' (rehearsal only)')"

    n=$(gsh "$id" "$RELEASE_PREFETCH_SH" "$cur" "$next" 2>"$RUN_DIR/prefetch.err") || die "download failed: $(tail -n 3 "$RUN_DIR/prefetch.err")"
    log "  downloaded the $next packages ($n to install or upgrade)"
    snap="$SNAP_PREFIX-pre-$next-$(date +%Y%m%d)"; n2=2
    while snapshot_names "$id" | finds -xF "$snap"; do snap="$SNAP_PREFIX-pre-$next-$(date +%Y%m%d)-$n2"; n2=$((n2 + 1)); done
    lvm_quiet pct snapshot "$id" "$snap" --description "pve-patchpilot: before the Debian $next upgrade ($(date -Is))" 9>&- ||
        die "snapshot $snap failed (exists already? pct delsnapshot $id $snap)"
    log "  snapshot $snap"

    # ---- rehearsal on an offline clone ----
    ev="$PP_STATE_DIR/evidence/release-$id-$next-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$ev"
    rc=0
    if ! rh_clone "$id" "$snap"; then rc=2; echo "could not create the clone" >"$ev/summary.txt"
    else
        (
            id=$RH_ID; CHECKS=(); GL=CT; SIM_FAIL=0
            pct start "$id" >/dev/null 2>&1 || { echo "clone did not start" >"$RUN_DIR/rh"; exit 1; }
            wait_booted "$id" || true
            g_failed_units "$id" | sed '/^$/d' >"$RUN_DIR/base.$id"
            [ "$FINGERPRINT" = 1 ] && fp_take "$id" "" >"$RUN_DIR/fp.$id"
            if ! gsh "$id" "$RELEASE_APPLY_SH" "$cur" "$next" 1 >"$ev/rehearsal-upgrade.log" 2>&1; then
                echo "the upgrade failed in the clone: $(grep -m1 -E '^E:|Error' "$ev/rehearsal-upgrade.log")" >"$RUN_DIR/rh"; exit 1
            fi
            pct reboot "$id" >/dev/null 2>&1; sleep 5; wait_booted "$id" || true
            gsh "$id" "$RELEASE_REPORT_SH" >"$ev/rehearsal-report.txt" 2>&1
            health_wait "$id" "$RUN_DIR/base.$id" || { echo "$HEALTH_MSG" >"$RUN_DIR/rh"; exit 1; }
        ) || rc=1
        [ "$rc" = 1 ] && [ "${KEEP_EVIDENCE:-0}" -gt 0 ] && (GL=CT; collect_evidence "$RH_ID" "release-rehearsal-of-$id" "$(cat "$RUN_DIR/rh" 2>/dev/null)" >/dev/null 2>&1)
        rh_destroy "$RH_ID"
    fi
    {
        echo "$GL$id $name: Debian $cur -> $next rehearsal on an offline clone: $([ "$rc" = 0 ] && echo PASSED || echo "FAILED ($(sed -E 's/[; ]+$//' "$RUN_DIR/rh" 2>/dev/null))")"
        echo "packages: $n"; echo
        cat "$ev/rehearsal-report.txt" 2>/dev/null
    } >"$ev/summary.txt"
    local dists; dists=$(grep -c '^--- ' "$ev/rehearsal-report.txt" 2>/dev/null || true)
    if [ "$rc" != 0 ] || [ "$only" = 1 ]; then
        lvm_quiet pct delsnapshot "$id" "$snap" 9>&- && log "  snapshot $snap removed ($GL$id unchanged)"
        gsh "$id" 'rm -rf /var/tmp/pp-release; apt-get clean' || true   # the next release's packages are not needed now
        if [ "$rc" != 0 ]; then
            notify "$GL$id $name: Debian $next rehearsal FAILED" high rotating_light "$(head -c 3500 "$ev/summary.txt")"$'\n'"$GL$id was not changed. Details: $ev"
            log "  REHEARSAL FAILED: $(head -n 1 "$ev/summary.txt")"; echo "rehearsal FAILED; $GL$id unchanged. Details: $ev"; return 1
        fi
        notify "$GL$id $name: Debian $next rehearsal passed" default white_check_mark "$(head -c 3500 "$ev/summary.txt")"$'\n'"Apply: pve-patchpilot release-upgrade $id"
        echo "rehearsal PASSED (${dists:-0} config file(s) with new defaults; see $ev/summary.txt). Apply: pve-patchpilot release-upgrade $id"; return 0
    fi

    # ---- the real upgrade ----
    log "  rehearsal passed; upgrading $GL$id"
    base="$RUN_DIR/base.$id"; g_failed_units "$id" | sed '/^$/d' >"$base"
    [ "$FINGERPRINT" = 1 ] && fp_take "$id" "$(g_ip "$id")" >"$RUN_DIR/fp.$id"
    rc=0
    gsh "$id" "$RELEASE_APPLY_SH" "$cur" "$next" 0 >"$ev/upgrade.log" 2>&1 || { rc=1; HEALTH_MSG="the upgrade failed: $(grep -m1 -E '^E:|Error' "$ev/upgrade.log")"; }
    if [ "$rc" = 0 ]; then
        g_reboot "$id"; sleep 5; wait_booted "$id" || true
        gsh "$id" "$RELEASE_REPORT_SH" >"$ev/report.txt" 2>&1
        health_wait "$id" "$base" || rc=1
    fi
    if [ "$rc" != 0 ]; then
        log "  release upgrade FAILED ($HEALTH_MSG); rolling back to $snap"
        if ! rollback "$id" "$snap" 1; then
            log "  ROLLBACK FAILED: $GL$id is left as the failed upgrade made it"
            notify "$GL$id $name: Debian $next upgrade FAILED, ROLLBACK FAILED" high rotating_light \
                "$HEALTH_MSG"$'\n'"The guest may be half on Debian $next. Restore by hand: pct rollback $id $snap --start 1. Details: $ev"
            echo "upgrade FAILED and the ROLLBACK FAILED. Restore by hand: pct rollback $id $snap --start 1. Details: $ev"; return 1
        fi
        wait_booted "$id"
        # the guest is exactly the snapshot again: keep the evidence, drop the snapshot
        lvm_quiet pct delsnapshot "$id" "$snap" 9>&- && log "  snapshot $snap removed (the guest is back on it)"
        notify "$GL$id $name: Debian $next upgrade ROLLED BACK" high rotating_light "$HEALTH_MSG"$'\n'"Back on Debian $cur. Details: $ev"
        echo "upgrade FAILED and rolled back to $snap. Details: $ev"; return 1
    fi
    gsh "$id" 'rm -rf /var/tmp/pp-release' || true
    notify "$GL$id $name: now on Debian $next" default white_check_mark \
        "$(head -c 3000 "$ev/report.txt")"$'\n'"Snapshot $snap kept until you delete it: pct delsnapshot $id $snap"
    log "  $GL$id is on Debian $next; snapshot $snap kept"
    n=$(grep -c '^--- ' "$ev/report.txt" 2>/dev/null || true)
    echo "done: $GL$id on Debian $next. Config files with new defaults: ${n:-0} (see $ev/report.txt). Snapshot $snap kept."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then release_main "$@"; exit $?; fi
