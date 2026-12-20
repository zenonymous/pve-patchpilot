#!/bin/bash
# tests/release-test.sh -- offline test of tools/release.sh and tools/get.sh (no root, no network, nothing installed
# outside a temp dir): reproducible builds, verified install, and refusal of tampered or mismatching downloads.
set -uo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
pass=0; fail=0
eq() { if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "  ok   $1"; else fail=$((fail + 1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi; }
V=0.1.0-test
GET=$T/d1/get.sh   # the get.sh shipped in the release, as a user would run it

echo "== release.sh"
"$ROOT/tools/release.sh" "$V" --from-index --out "$T/d1" --skip-checks >"$T/build1.log" 2>&1; eq "build 1 rc" 0 $?
"$ROOT/tools/release.sh" "$V" --from-index --out "$T/d2" --skip-checks >"$T/build2.log" 2>&1; eq "build 2 rc" 0 $?
eq "reproducible: identical tarballs" "$(sha256sum <"$T/d1/pve-patchpilot-$V.tar.gz")" "$(sha256sum <"$T/d2/pve-patchpilot-$V.tar.gz")"
# with the checks (unit tests leave __pycache__ behind): still the same bytes, nothing from the test run packed
"$ROOT/tools/release.sh" "$V" --from-index --out "$T/d3" >"$T/build3.log" 2>&1; eq "build with checks rc" 0 $?
eq "reproducible: running the checks changes nothing" "$(sha256sum <"$T/d1/pve-patchpilot-$V.tar.gz")" "$(sha256sum <"$T/d3/pve-patchpilot-$V.tar.gz" 2>/dev/null)"
# the umask (root keeps git archive's 0664, a user's umask turns it into 0644) must not change the bytes
(umask 0002; "$ROOT/tools/release.sh" "$V" --from-index --out "$T/d4" --skip-checks >/dev/null 2>&1)
(umask 0077; "$ROOT/tools/release.sh" "$V" --from-index --out "$T/d5" --skip-checks >/dev/null 2>&1)
eq "reproducible: same bytes under umask 0002 and 0077" "$(sha256sum <"$T/d1/pve-patchpilot-$V.tar.gz")|$(sha256sum <"$T/d1/pve-patchpilot-$V.tar.gz")" \
   "$(sha256sum <"$T/d4/pve-patchpilot-$V.tar.gz" 2>/dev/null)|$(sha256sum <"$T/d5/pve-patchpilot-$V.tar.gz" 2>/dev/null)"
eq "no group- or world-writable entries" "0" "$(tar tvzf "$T/d1/pve-patchpilot-$V.tar.gz" | awk '$1 ~ /^.....w/ || $1 ~ /^........w/' | wc -l)"
eq "SHA256SUMS lists tarball + get.sh" "pve-patchpilot-$V.tar.gz get.sh" "$(awk '{print $2}' "$T/d1/SHA256SUMS" | paste -sd' ')"
eq "SHA256SUMS is correct" "0" "$(cd "$T/d1" && sha256sum -c --quiet SHA256SUMS >/dev/null 2>&1; echo $?)"
eq "version stamped" "PP_VERSION=$V" "$(tar -xzOf "$T/d1/pve-patchpilot-$V.tar.gz" "pve-patchpilot-$V/bin/pve-patchpilot" | grep '^PP_VERSION=')"
eq "only one top directory" "pve-patchpilot-$V" "$(tar -tzf "$T/d1/pve-patchpilot-$V.tar.gz" | cut -d/ -f1 | sort -u)"
eq "no dev junk in the archive" "" "$(tar -tzf "$T/d1/pve-patchpilot-$V.tar.gz" | grep -E '\.bak-|__pycache__|/dist/|\.git/' || true)"
eq "a tag that does not exist is refused" "1" "$("$ROOT/tools/release.sh" 9.9.9 --out "$T/dx" >/dev/null 2>&1; echo $?)"
eq "bad version string refused" "1" "$("$ROOT/tools/release.sh" banana --from-index --out "$T/dx" >/dev/null 2>&1; echo $?)"

echo "== get.sh: verified install"
SUM=$(sha256sum "$T/d1/pve-patchpilot-$V.tar.gz" | cut -d' ' -f1)
bash "$GET" "$V" --base-url "file://$T/d1" --sha256 "$SUM" -- --destdir "$T/root" >"$T/get.log" 2>&1; eq "install rc" 0 $?
eq "installed binary reports the version" "pve-patchpilot $V" "$("$T/root/usr/local/sbin/pve-patchpilot" version 2>&1)"
eq "config written" "yes" "$([ -s "$T/root/etc/pve-patchpilot/pve-patchpilot.conf" ] && echo yes)"
eq "log says verified + pinned" "1" "$(grep -c 'matches SHA256SUMS and the pinned hash' "$T/get.log")"

echo "== get.sh: refusals (nothing may be installed)"
refused() { # NAME DIR EXPECTED-MESSAGE [get.sh args...]
    local name=$1 dir=$2 msg=$3 out rc; shift 3
    out=$(bash "$GET" "$V" --base-url "file://$dir" "$@" -- --destdir "$T/never" 2>&1); rc=$?
    eq "$name: refused" "1|1" "$rc|$(grep -c -- "$msg" <<<"$out")"
    eq "$name: nothing installed" "no" "$([ -e "$T/never" ] && echo yes || echo no)"
}
cp -r "$T/d1" "$T/tamper"; printf 'x' >>"$T/tamper/pve-patchpilot-$V.tar.gz"
refused "modified tarball" "$T/tamper" "checksum mismatch"
refused "wrong pinned hash" "$T/d1" "does not match --sha256" --sha256 "$(printf '0%.0s' {1..64})"
cp -r "$T/d1" "$T/nosum"; sed -i '/tar.gz/d' "$T/nosum/SHA256SUMS"
refused "tarball missing from SHA256SUMS" "$T/nosum" "no valid entry"
mkdir -p "$T/evil/x/pve-patchpilot-$V"; echo hi >"$T/evil/x/pve-patchpilot-$V/README"; echo pwn >"$T/evil/x/outside"
tar -C "$T/evil/x" -czf "$T/evil/pve-patchpilot-$V.tar.gz" "pve-patchpilot-$V" outside
(cd "$T/evil" && sha256sum "pve-patchpilot-$V.tar.gz" >SHA256SUMS)
refused "file outside the top directory" "$T/evil" "unexpected path"
refused "missing release" "$T/does-not-exist" "download failed"
eq "no 'latest' or bare names" "1" "$(bash "$GET" latest --base-url "file://$T/d1" >/dev/null 2>&1; echo $?)"
eq "placeholder repo needs --base-url" "1|1" "$(out=$(PP_REPO='<owner>/pve-patchpilot' bash "$GET" "$V" 2>&1); echo "$?|$(grep -c 'no repository set' <<<"$out")")"

echo; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
