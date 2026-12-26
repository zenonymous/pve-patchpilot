#!/bin/bash
# tests/upgrade-test.sh -- upgrade from the PUBLISHED release to this checkout, the way a user does it:
#   1. apt: install the published version from the real apt repository (signature checked), customise the config, enable
#      timers, then `apt-get upgrade` to a build of this checkout: config, state and enabled timers must stay
#   2. apt: back to the published version (the undo): the same must hold
#   3. install.sh: a release installed with its install.sh, then switched to the package as the README says
# Needs root, systemd's systemctl (used offline), apt, curl and network: a throwaway Debian container only (CI), never a
# real host. pve-manager is an empty stand-in package, so apt resolves the dependencies for real.
#   PREV=0.2.0            the published version to start from (default: the newest in the apt repository)
#   PREV_INSTALL=0.1.0    the release for part 3
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
no() { echo "upgrade-test: $*" >&2; exit 2; }
if command -v pveversion >/dev/null || [ -d /etc/pve ]; then no "this is a Proxmox host; refusing"; fi
[ "$(id -u)" = 0 ] || no "needs root (run it in a container)"
[ "${CI:-}" = true ] || [ "${UPGRADE_TEST_THROWAWAY:-}" = 1 ] || no "it installs and purges packages: set UPGRADE_TEST_THROWAWAY=1 in a throwaway container"
for f in /usr/sbin/pve-patchpilot /usr/local/sbin/pve-patchpilot /etc/pve-patchpilot; do
    [ -e "$f" ] && no "$f is already here; refusing"
done
for t in apt-get dpkg-deb curl systemctl python3 git; do command -v "$t" >/dev/null || no "needs $t"; done
PAGES=https://zenonymous.github.io/pve-patchpilot/apt
RELEASES=https://github.com/zenonymous/pve-patchpilot/releases/download
PREV_INSTALL=${PREV_INSTALL:-0.1.0}
ETC=/etc/pve-patchpilot STATE=/var/lib/pve-patchpilot
export SYSTEMD_OFFLINE=1 DEBIAN_FRONTEND=noninteractive LC_ALL=C
mkdir -p /run/systemd/system   # the package scripts then call systemctl, as on a host (offline: files only)
T=$(mktemp -d); chmod 755 "$T"; trap 'rm -rf "$T" /usr/local/sbin/systemctl' EXIT
[ ! -e /usr/local/sbin/systemctl ] || no "/usr/local/sbin/systemctl is already here; refusing"
printf '#!/bin/sh\necho "$*" >>%s/systemctl.log\nexec /usr/bin/systemctl "$@"\n' "$T" >/usr/local/sbin/systemctl; chmod 755 /usr/local/sbin/systemctl
pass=0; fail=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi; }
run() { local d=$1 rc; shift; "$@" >"$T/log" 2>&1; rc=$?; eq "$d" 0 "$rc"; [ "$rc" = 0 ] || tail -20 "$T/log"; }
sums() { find "$ETC" "$STATE" -type f ! -name '*.example' ! -name '*.sample' -exec sha256sum {} + | sort -k2; }
modes() { stat -c '%a %n' "$ETC/pve-patchpilot.conf" "$STATE"; }
timers() { local t; for t in guests guests-stopped host; do printf '%s=%s ' "$t" "$(systemctl is-enabled "pve-patchpilot-$t.timer" 2>/dev/null)"; done; }
config_ok() { pve-patchpilot check-config >"$T/cc" 2>&1; echo $?; }
# the program a unit starts, from the unit file systemd would use (/etc wins over /usr/lib)
unit_exec() {
    local d
    for d in /etc /usr/lib; do
        [ -f "$d/systemd/system/$1" ] && { sed -n 's/^ExecStart=\([^ ]*\).*/\1/p' "$d/systemd/system/$1"; return; }
    done
    echo none
}
customise() {   # an admin's setup: global settings, a guest file, state from earlier runs
    sed -i -e 's|^NTFY_URL=.*|NTFY_URL="https://ntfy.example/mine"|' -e 's|^NTFY_TOKEN=.*|NTFY_TOKEN="tk_example"|' \
        -e 's|^KEEP_SNAPSHOTS=.*|KEEP_SNAPSHOTS=3|' -e 's|^NOTIFY_STYLE=.*|NOTIFY_STYLE=digest|' "$ETC/pve-patchpilot.conf"
    cat >"$ETC/guests.d/101.conf" <<'CONF'
OS_UPDATE=security
KEEP_SNAPSHOTS=2
APPS=("compose:/opt/stack" "immich:/opt/immich" pihole)
CHECKS=("http://{ip}:8080/health|ok" "guest:systemctl is-active nginx")
CANARIES=("immich:/opt/immich" "preset:pihole")
CONF
    printf 'testpkg\t1.2-3\t101\t%s\tnginx failed\t\n' "$(date +%s)" >"$STATE/quarantine.tsv"
    mkdir -p "$STATE/guests" "$STATE/history/101"
    echo '{"status":"ok"}' >"$STATE/guests/101.json"; echo v1 >"$STATE/history/101/marker"
}

echo "== build this checkout"
V=99.0.0-test DV=99.0.0~test
DEB=pve-patchpilot_${DV}_all.deb
run "release build" "$ROOT/tools/release.sh" "$V" --from-index --out "$T/dist" --skip-checks
run "deb build" "$ROOT/tools/build-deb.sh" "$V" --dist "$T/dist"
mkdir -p "$T/pm/DEBIAN" "$T/local"
printf 'Package: pve-manager\nVersion: 9.3.1\nArchitecture: all\nMaintainer: test <test@example.org>\nDescription: empty stand-in for the upgrade test\n' >"$T/pm/DEBIAN/control"
run "stand-in pve-manager: build" dpkg-deb --root-owner-group --build "$T/pm" "$T/pve-manager.deb"
run "stand-in pve-manager: install" dpkg -i "$T/pve-manager.deb"

echo "== 1. the published version, from the real apt repository"
curl -fsSL "$PAGES/pve-patchpilot.gpg" -o /usr/share/keyrings/pve-patchpilot.gpg || no "cannot fetch $PAGES (network?)"
printf 'Types: deb\nURIs: %s\nSuites: stable\nComponents: main\nSigned-By: /usr/share/keyrings/pve-patchpilot.gpg\n' "$PAGES" \
    >/etc/apt/sources.list.d/pve-patchpilot.sources
run "apt-get update accepts the signature" apt-get update -o APT::Update::Error-Mode=any
PREV=${PREV:-$(apt-cache policy pve-patchpilot | sed -n 's/^ *Candidate: //p')}
echo "  (published version: $PREV)"
run "apt-get install pve-patchpilot=$PREV" apt-get install -y "pve-patchpilot=$PREV"
eq "it is that version" "pve-patchpilot $PREV" "$(pve-patchpilot version 2>&1)"
customise
run "timers enabled" systemctl enable pve-patchpilot-guests.timer pve-patchpilot-host.timer
eq "old version accepts the config" 0 "$(config_ok)"
S0=$(sums) M0=$(modes) T0=$(timers)
eq "the monthly timer was left off" "guests=enabled guests-stopped=disabled host=enabled " "$T0"

echo "== upgrade with apt"
cp "$T/dist/$DEB" "$T/local/"
{ dpkg-deb -f "$T/local/$DEB"
  printf 'Filename: ./%s\nSize: %s\nSHA256: %s\n\n' "$DEB" "$(stat -c %s "$T/local/$DEB")" "$(sha256sum <"$T/local/$DEB" | cut -d' ' -f1)"
} >"$T/local/Packages"
echo "deb [trusted=yes] file:$T/local ./" >/etc/apt/sources.list.d/pp-local.list
run "apt-get update" apt-get update
eq "the new build is the upgrade candidate" "$DV" "$(apt-cache policy pve-patchpilot | sed -n 's/^ *Candidate: //p')"
rm -f "$T/systemctl.log"
# (apt gives dpkg a search path of its own, without /usr/local/sbin and so without the systemctl above)
run "apt-get upgrade" apt-get -y -o DPkg::Path=/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin upgrade; cp "$T/log" "$T/up.log"
eq "the listener for the approve buttons goes on with the new version, if it runs" 1 "$(grep -cx 'try-restart pve-patchpilot-listen.service' "$T/systemctl.log")"
eq "new version runs" "pve-patchpilot $V" "$(pve-patchpilot version 2>&1)"
eq "config and state unchanged" "$S0" "$(sums)"
eq "config still 600, state 700" "$M0" "$(modes)"
eq "timers as the admin left them" "$T0" "$(timers)"
eq "new version accepts the old config" 0 "$(config_ok)"; grep -i error "$T/cc" | head
eq "new version reads the old state (quarantine)" 1 "$(pve-patchpilot quarantine list 2>&1 | grep -c testpkg)"
eq "example config is the new one" "$(sha256sum <"$ROOT/etc/pve-patchpilot.conf.example")" "$(sha256sum <"$ETC/pve-patchpilot.conf.example")"
eq "no first-install hint, no stray-copy warning" "0 0" "$(grep -c 'next: pve-patchpilot doctor' "$T/up.log") $(grep -c WARNING "$T/up.log")"
eq "no library file of the old version left behind" "" \
   "$(comm -13 <(cd "$ROOT/lib/pve-patchpilot" && find . -type f | sort) <(cd /usr/lib/pve-patchpilot && find . -type f ! -path '*__pycache__*' | sort))"

echo "== 2. back to $PREV (undo)"
S1=$(sums)
run "apt-get install pve-patchpilot=$PREV --allow-downgrades" apt-get install -y --allow-downgrades "pve-patchpilot=$PREV"
eq "old version runs again" "pve-patchpilot $PREV" "$(pve-patchpilot version 2>&1)"
eq "config and state unchanged" "$S1" "$(sums)"
eq "timers unchanged" "$T0" "$(timers)"
eq "old version accepts the config" 0 "$(config_ok)"
run "purge" apt-get purge -y pve-patchpilot
eq "purge removed config, state and enabled timers" "0" "$(find /etc /var/lib/pve-patchpilot -name '*pve-patchpilot*' ! -path '/etc/apt/*' 2>/dev/null | wc -l)"

echo "== 3. install.sh of $PREV_INSTALL, then the package (README: uninstall, install the package)"
curl -fsSL "$RELEASES/v$PREV_INSTALL/pve-patchpilot-$PREV_INSTALL.tar.gz" | tar -xz -C "$T" || no "cannot fetch release $PREV_INSTALL"
run "install.sh $PREV_INSTALL" "$T/pve-patchpilot-$PREV_INSTALL/install.sh" --force
customise
run "timers enabled" systemctl enable pve-patchpilot-guests.timer pve-patchpilot-host.timer
S2=$(sums)
eq "the timer starts the /usr/local copy" /usr/local/sbin/pve-patchpilot "$(unit_exec pve-patchpilot-guests.service)"
run "this checkout's install.sh --uninstall" "$ROOT/install.sh" --uninstall --force
eq "uninstall keeps config and state" "$S2" "$(sums)"
eq "no unit or program left" "none 0" "$(unit_exec pve-patchpilot-guests.service) $(find /usr/local /etc/systemd/system -name 'pve-patchpilot*' | wc -l)"
run "apt-get install the new build" apt-get install -y "pve-patchpilot=$DV"; cp "$T/log" "$T/sw.log"
eq "no stray-copy warning" 0 "$(grep -c WARNING "$T/sw.log")"
eq "config and state unchanged" "$S2" "$(sums)"
eq "new version accepts the $PREV_INSTALL config" 0 "$(config_ok)"; grep -i error "$T/cc" | head
eq "the package leaves the timers off until enabled" "guests=disabled guests-stopped=disabled host=disabled " "$(timers)"
run "timers enabled again" systemctl enable pve-patchpilot-guests.timer pve-patchpilot-host.timer
eq "timers on, starting the package's program" "guests=enabled guests-stopped=disabled host=enabled |/usr/sbin/pve-patchpilot" "$(timers)|$(unit_exec pve-patchpilot-guests.service)"

echo
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
