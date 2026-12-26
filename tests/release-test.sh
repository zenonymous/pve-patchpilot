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

echo "== release.sh: a tag with changelog entries left behind, or with the old version in the install commands"
if git clone -q "$ROOT" "$T/tagged" 2>/dev/null; then
    cp "$ROOT/tools/release.sh" "$ROOT/tools/changelog.py" "$T/tagged/tools/"; mkdir -p "$T/tagged/changelog.d"
    printf '**Test**\n- An entry.\n' >"$T/tagged/changelog.d/zz-test.md"
    tagged() { git -C "$T/tagged" add -A && git -C "$T/tagged" -c user.name=t -c user.email=t@example.invalid commit -qm t && git -C "$T/tagged" tag -f v9.9.9 >/dev/null; }
    printf '\n## 9.9.9 (2026-01-01)\n\n- x\n' >>"$T/tagged/CHANGELOG.md"; tagged
    eq "refused" "1|1" "$("$T/tagged/tools/release.sh" 9.9.9 --out "$T/dt" --skip-checks >"$T/left.log" 2>&1; echo $?)|$(grep -c 'changelog.d/ still has entries' "$T/left.log")"
    git -C "$T/tagged" reset -q --hard HEAD~ && mkdir -p "$T/tagged/changelog.d" && printf '**Test**\n- An entry.\n' >"$T/tagged/changelog.d/zz-test.md"
    cp "$ROOT/tools/release.sh" "$ROOT/tools/changelog.py" "$T/tagged/tools/"; "$T/tagged/tools/changelog.py" release 9.9.9 >/dev/null; tagged
    cur=$(sed -n 's/^> Status: \*\*\([0-9.]*\)\*\*.*/\1/p' "$T/tagged/README.md")
    eq "refused: the install commands name the version before" "1|1" "$("$T/tagged/tools/release.sh" 9.9.9 --out "$T/dt" --skip-checks >"$T/old.log" 2>&1; echo $?)|$(grep -c "still names version $cur: put 9.9.9 there" "$T/old.log")"
    sed -i "s/${cur//./\\.}/9.9.9/g" "$T/tagged/README.md" "$T/tagged/docs/quickstart.md"; tagged
    eq "after tools/changelog.py release: built, with the entry in the section" "0|1" "$("$T/tagged/tools/release.sh" 9.9.9 --out "$T/dt" --skip-checks >/dev/null 2>&1; echo $?)|$(tar -xzOf "$T/dt/pve-patchpilot-9.9.9.tar.gz" pve-patchpilot-9.9.9/CHANGELOG.md | sed -n '/^## 9.9.9 /,/^## 0/p' | grep -c '^- An entry')"
else echo "  skip (not a git checkout)"; fi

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

echo "== apt repository (tools/apt-repo.sh), checked with apt-get itself"
if command -v apt-ftparchive >/dev/null && command -v gpg >/dev/null && command -v apt-get >/dev/null && command -v dpkg-deb >/dev/null; then
    AV=0.1.0-apt; AD=$T/apt; mkdir -p "$AD/g" && chmod 700 "$AD/g"
    "$ROOT/tools/release.sh" "$AV" --from-index --out "$AD/d" --skip-checks >/dev/null 2>&1 && "$ROOT/tools/build-deb.sh" "$AV" --dist "$AD/d" >/dev/null 2>&1
    DEBF=$(ls "$AD"/d/*.deb 2>/dev/null | head -n 1)
    GNUPGHOME=$AD/g gpg --batch --quiet --passphrase '' --quick-gen-key "pp release-test" ed25519 sign never >/dev/null 2>&1
    GNUPGHOME=$AD/g gpg --batch --armor --export >"$AD/pub.asc" 2>/dev/null
    GNUPGHOME=$AD/g "$ROOT/tools/apt-repo.sh" "$AD/repo" --pubkey "$AD/pub.asc" "$DEBF" >"$AD/log" 2>&1; rc=$?
    eq "repo built and signed" 0 $rc; [ $rc = 0 ] || { echo "     .deb: ${DEBF:-none built}"; sed 's/^/     | /' "$AD/log" | tail -n 15; }
    GNUPGHOME=$AD/g "$ROOT/tools/apt-repo.sh" "$AD/repo" --pubkey "$AD/pub.asc" "$DEBF" >>"$AD/log" 2>&1
    eq "same .deb again: skipped, still one version" "0|1" "$?|$(grep -c '^Package:' "$AD/repo/dists/stable/main/binary-amd64/Packages")"
    cp "$DEBF" "$AD/other.deb"; printf 'x' >>"$AD/other.deb"; mkdir -p "$AD/o"; cp "$AD/other.deb" "$AD/o/$(basename "$DEBF")"
    out=$(GNUPGHOME=$AD/g "$ROOT/tools/apt-repo.sh" "$AD/repo" --pubkey "$AD/pub.asc" "$AD/o/$(basename "$DEBF")" 2>&1)
    eq "same version, other bytes: refused" "1|1" "$?|$(grep -c 'never replaced' <<<"$out")"
    mkdir -p "$AD/g2" && chmod 700 "$AD/g2"
    GNUPGHOME=$AD/g2 gpg --batch --quiet --passphrase '' --quick-gen-key "pp other key" ed25519 sign never >/dev/null 2>&1
    out=$(GNUPGHOME=$AD/g2 "$ROOT/tools/apt-repo.sh" "$AD/repo" --pubkey "$AD/pub.asc" "$DEBF" 2>&1)
    eq "secret key not matching the published key: refused" "1|1" "$?|$(grep -c 'secret key for .* is not in GNUPGHOME' <<<"$out")"
    # apt-get in its own directories (no root, nothing of the system's apt state touched)
    A=$AD/aptroot; mkdir -p "$A/etc/sources.list.d" "$A/etc/preferences.d" "$A/etc/apt.conf.d" "$A/lists/partial" "$A/cache/archives/partial" "$A/dl"
    printf 'Types: deb\nURIs: file://%s\nSuites: stable\nComponents: main\nSigned-By: %s\n' "$AD/repo" "$AD/repo/pve-patchpilot.gpg" >"$A/etc/sources.list.d/pp.sources"
    AO=(-o Dir::Etc="$A/etc" -o Dir::Etc::SourceList=/dev/null -o Dir::Etc::SourceParts="$A/etc/sources.list.d" -o Dir::Etc::Parts="$A/etc/apt.conf.d"
        -o Dir::Etc::PreferencesParts="$A/etc/preferences.d" -o Dir::State::Lists="$A/lists" -o Dir::State::status=/dev/null -o Dir::Cache="$A/cache"
        -o Debug::NoLocking=1 -o APT::Architecture=amd64 -o APT::Sandbox::User="$(id -un)")
    apt-get "${AO[@]}" -q update >"$AD/apt.log" 2>&1; eq "apt-get update: signature and index accepted" "0|0" "$?|$(grep -ciE '^(W|E):' "$AD/apt.log")"
    eq "apt sees the version" "${AV/-/\~}" "$(apt-cache "${AO[@]}" policy pve-patchpilot 2>/dev/null | sed -n 's/^ *Candidate: //p')"
    (cd "$A/dl" && apt-get "${AO[@]}" -q download pve-patchpilot >/dev/null 2>&1)
    eq "apt-get download: the same bytes" "$(sha256sum <"$DEBF")" "$(sha256sum <"$A/dl/$(basename "$DEBF")" 2>/dev/null)"
    PK=$AD/repo/dists/stable/main/binary-amd64/Packages   # both forms: apt fetches whichever it prefers
    printf 'tampered\n' >>"$PK"; gzip -9nc "$PK" >"$PK.gz"; rm -rf "$A/lists"; mkdir -p "$A/lists/partial"
    apt-get "${AO[@]}" -q update >"$AD/apt2.log" 2>&1
    eq "apt-get update: a changed index is rejected" "1" "$([ "$(grep -ciE 'hash sum mismatch|^E:|^W:' "$AD/apt2.log")" -gt 0 ] && echo 1 || echo 0)"
else
    echo "  (apt-ftparchive, gpg, apt-get or dpkg-deb missing: apt repository tests skipped)"
fi

echo; echo "passed=$pass failed=$fail"
[ "$fail" -eq 0 ]
