#!/bin/bash
# tests/deb-test.sh -- build the .deb from this checkout and run its whole life cycle with dpkg: install, upgrade,
# remove, purge. Needs root and dpkg: run it in a throwaway Debian/Ubuntu container (CI does), never on a real host.
# pve-manager (or PBS / PMG) is not installed there, so dpkg is told to ignore that dependency.
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
[ "$(id -u)" = 0 ] || { echo "deb-test: needs root (run it in a container)" >&2; exit 2; }
command -v dpkg >/dev/null || { echo "deb-test: needs dpkg" >&2; exit 2; }
[ -e /usr/sbin/pve-patchpilot ] && { echo "deb-test: pve-patchpilot is already installed here; refusing" >&2; exit 2; }
T=$(mktemp -d); trap 'rm -rf "$T"; dpkg --purge pve-patchpilot >/dev/null 2>&1' EXIT
pass=0; fail=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi; }
V=0.1.0-test DV=0.1.0~test
DEB=$T/d1/pve-patchpilot_${DV}_all.deb
DPKG=(dpkg --force-depends)

echo "== build"
"$ROOT/tools/release.sh" "$V" --from-index --out "$T/d1" --skip-checks >"$T/b.log" 2>&1; eq "release build" 0 $?
"$ROOT/tools/build-deb.sh" "$V" --dist "$T/d1" >>"$T/b.log" 2>&1; eq "deb build" 0 $?
"$ROOT/tools/release.sh" "$V" --from-index --out "$T/d2" --skip-checks >/dev/null 2>&1
(umask 0077; "$ROOT/tools/build-deb.sh" "$V" --dist "$T/d2" >/dev/null 2>&1)
eq "reproducible: identical .deb, also under umask 0077" "$(sha256sum <"$DEB")" "$(sha256sum <"$T/d2/pve-patchpilot_${DV}_all.deb" 2>/dev/null)"
eq "SHA256SUMS lists tarball, get.sh, .deb (and is correct)" "pve-patchpilot-$V.tar.gz get.sh pve-patchpilot_${DV}_all.deb|0" \
   "$(awk '{print $2}' "$T/d1/SHA256SUMS" | paste -sd' ')|$(cd "$T/d1" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1; echo $?)"
eq "control: name, version, arch, depends on PVE 9 or PBS 4 or PMG 9" "pve-patchpilot|$DV|all|1" \
   "$(dpkg-deb -f "$DEB" Package)|$(dpkg-deb -f "$DEB" Version)|$(dpkg-deb -f "$DEB" Architecture)|$(dpkg-deb -f "$DEB" Depends | grep -c 'pve-manager (>= 9) | proxmox-backup-server (>= 4) | pmg-api (>= 9)')"
LS=$(dpkg-deb -c "$DEB")
eq "files: binary, lib, units, examples" "1 1 1 1" \
   "$(for f in ./usr/sbin/pve-patchpilot ./usr/lib/pve-patchpilot/guests.sh ./usr/lib/systemd/system/pve-patchpilot-guests.timer ./usr/share/pve-patchpilot/pve-patchpilot.conf.example; do grep -c " $f\$" <<<"$LS" | tr '\n' ' '; done | sed 's/ $//')"
eq "nothing under /etc or /usr/local in the package (config is made by postinst)" "0" "$(grep -cE ' \./(etc|usr/local)/' <<<"$LS")"
eq "all files root:root" "0" "$(awk '$2 != "root/root"' <<<"$LS" | grep -c .)"
eq "units run /usr/sbin/pve-patchpilot" "0" "$(dpkg-deb --fsys-tarfile "$DEB" | tar -xO --wildcards './usr/lib/systemd/system/*.service' | grep -c /usr/local)"

echo "== install"
"${DPKG[@]}" -i "$DEB" >"$T/i.log" 2>&1; eq "dpkg -i" 0 $?
eq "binary on PATH reports the version" "pve-patchpilot $V" "$(/usr/sbin/pve-patchpilot version 2>&1)"
eq "finds its library (/usr/lib/pve-patchpilot)" "0" "$(/usr/sbin/pve-patchpilot check-config >/dev/null 2>&1; echo $?)"
eq "config written, mode 600" "600" "$(stat -c %a /etc/pve-patchpilot/pve-patchpilot.conf 2>/dev/null)"
eq "examples in /etc, state dir 700" "1 1 700" \
   "$([ -e /etc/pve-patchpilot/pve-patchpilot.conf.example ] && echo -n 1) $([ -e /etc/pve-patchpilot/guests.d/example.conf.sample ] && echo -n 1) $(stat -c %a /var/lib/pve-patchpilot 2>/dev/null)"
eq "first install prints the next steps" "1" "$(grep -c 'next: pve-patchpilot doctor' "$T/i.log")"
eq "config is not a dpkg conffile" "" "$(dpkg-query -W -f='${Conffiles}' pve-patchpilot 2>/dev/null | tr -d ' \n')"

echo "== upgrade (reinstall): the admin's config stays"
printf 'NTFY_URL="https://ntfy.example/mine"\n' >/etc/pve-patchpilot/pve-patchpilot.conf
"${DPKG[@]}" -i "$DEB" >"$T/u.log" 2>&1; eq "dpkg -i again" 0 $?
eq "config untouched" 'NTFY_URL="https://ntfy.example/mine"' "$(cat /etc/pve-patchpilot/pve-patchpilot.conf)"
eq "no first-install hint on upgrade" "0" "$(grep -c 'next: pve-patchpilot doctor' "$T/u.log")"

echo "== an install.sh copy alongside -> warned"
install -d /usr/local/sbin && : >/usr/local/sbin/pve-patchpilot
"${DPKG[@]}" -i "$DEB" >"$T/w.log" 2>&1
eq "warning about the install.sh copy" "1" "$(grep -c 'install.sh copy is still present' "$T/w.log")"
rm -f /usr/local/sbin/pve-patchpilot

echo "== remove keeps config + state, purge removes them"
: >/var/lib/pve-patchpilot/marker
dpkg -r pve-patchpilot >"$T/r.log" 2>&1; eq "dpkg -r" 0 $?
eq "program gone" "no" "$([ -e /usr/sbin/pve-patchpilot ] || [ -d /usr/lib/pve-patchpilot ] && echo yes || echo no)"
eq "config and state kept" "yes yes" "$([ -e /etc/pve-patchpilot/pve-patchpilot.conf ] && echo yes) $([ -e /var/lib/pve-patchpilot/marker ] && echo yes)"
dpkg --purge pve-patchpilot >"$T/p.log" 2>&1; eq "dpkg --purge" 0 $?
eq "config and state gone" "no no" "$([ -e /etc/pve-patchpilot ] && echo yes || echo no) $([ -e /var/lib/pve-patchpilot ] && echo yes || echo no)"

echo
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
