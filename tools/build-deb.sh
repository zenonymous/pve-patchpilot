#!/bin/bash
# tools/build-deb.sh -- build pve-patchpilot_<version>_all.deb from a release built by tools/release.sh.
#
#   tools/build-deb.sh 0.1.0 [--dist DIR]      reads DIR/pve-patchpilot-0.1.0.tar.gz (default dist/), checked against
#                                              DIR/SHA256SUMS; writes the .deb into DIR and adds it to SHA256SUMS
#
# The package holds exactly the release tarball's files (so it can be checked against the published hash), laid out
# the Debian way: /usr/sbin/pve-patchpilot, /usr/lib/pve-patchpilot, units in /usr/lib/systemd/system, the example
# configs in /usr/share/pve-patchpilot (postinst writes /etc/pve-patchpilot/pve-patchpilot.conf only if it is missing:
# it is never a dpkg conffile, so upgrades never ask about or touch it). Timers are not enabled by the package.
# Reproducible: same tarball, same .deb (fixed mtimes from the tarball, root:root, sorted, SOURCE_DATE_EPOCH).
# Needs dpkg-deb (Debian/Ubuntu).
set -euo pipefail
umask 022   # the docs and generated files get their modes from it: the same .deb whatever the caller's umask is
# SPDX-License-Identifier: GPL-3.0-or-later

VERSION="" DIST=""
die() { echo "build-deb: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
    case $1 in
        --dist) DIST=${2:?--dist needs a directory}; shift ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) [ -z "$VERSION" ] || die "one version only"; VERSION=$1 ;;
    esac
    shift
done
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "usage: tools/build-deb.sh X.Y.Z[-suffix] [--dist DIR]"
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
DIST=$(cd "${DIST:-$ROOT/dist}" && pwd) || die "no dist directory"
command -v dpkg-deb >/dev/null || die "dpkg-deb is required (Debian/Ubuntu)"
NAME=pve-patchpilot-$VERSION
TGZ=$DIST/$NAME.tar.gz
[ -s "$TGZ" ] || die "$TGZ missing: run tools/release.sh $VERSION first"
(cd "$DIST" && grep -E "  $NAME\.tar\.gz\$" SHA256SUMS | sha256sum -c --quiet -) || die "$NAME.tar.gz does not match SHA256SUMS"

# Debian version: a release suffix sorts before the release itself (1.0.0~rc.1 < 1.0.0)
DEBVER=${VERSION/-/\~}
DEB=pve-patchpilot_${DEBVER}_all.deb

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
tar -xzf "$TGZ" -C "$W"
S=$W/$NAME P=$W/pkg
grep -q "^PP_VERSION=$VERSION\$" "$S/bin/pve-patchpilot" || die "the tarball is not version $VERSION"
EPOCH=$(stat -c %Y "$S/bin/pve-patchpilot")   # tools/release.sh packs every file with the tag's commit time

install -d "$P/DEBIAN" "$P/usr/sbin" "$P/usr/lib/pve-patchpilot" "$P/usr/lib/systemd/system" \
    "$P/usr/share/pve-patchpilot" "$P/usr/share/doc/pve-patchpilot"
install -m 755 "$S/bin/pve-patchpilot" "$P/usr/sbin/pve-patchpilot"
install -m 755 "$S"/lib/pve-patchpilot/*.sh "$P/usr/lib/pve-patchpilot/"
install -m 644 "$S"/lib/pve-patchpilot/*.py "$P/usr/lib/pve-patchpilot/"
install -d "$P/usr/lib/pve-patchpilot/recipes"; install -m 644 "$S"/lib/pve-patchpilot/recipes/*.conf "$P/usr/lib/pve-patchpilot/recipes/"
for f in "$P"/usr/lib/pve-patchpilot/*.sh; do head -c2 "$f" | grep -q '#!' || chmod 644 "$f"; done   # sourced, not run
for f in "$S"/systemd/*; do
    sed 's|/usr/local/sbin/pve-patchpilot|/usr/sbin/pve-patchpilot|' "$f" >"$P/usr/lib/systemd/system/${f##*/}"
done
chmod 644 "$P"/usr/lib/systemd/system/*
install -m 644 "$S/etc/pve-patchpilot.conf.example" "$P/usr/share/pve-patchpilot/pve-patchpilot.conf.example"
install -m 644 "$S/etc/guests.d/example.conf" "$P/usr/share/pve-patchpilot/guests.d-example.conf"
for f in README.md CHANGELOG.md SECURITY.md; do install -m 644 "$S/$f" "$P/usr/share/doc/pve-patchpilot/$f"; done
cp -r "$S/docs" "$P/usr/share/doc/pve-patchpilot/docs"
printf 'Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\nUpstream-Name: pve-patchpilot\nSource: https://github.com/zenonymous/pve-patchpilot\n\nFiles: *\nCopyright: 2026 pve-patchpilot contributors\nLicense: GPL-3.0-or-later\n On Debian systems the full text is in /usr/share/common-licenses/GPL-3.\n' \
    >"$P/usr/share/doc/pve-patchpilot/copyright"
grep -q '/usr/local' "$P"/usr/lib/systemd/system/*.service && die "a unit still points at /usr/local"
# Debian changelog (native package): one entry pointing at CHANGELOG.md, dated with the release, gzip without a timestamp
printf 'pve-patchpilot (%s) unstable; urgency=medium\n\n  * Release %s; see /usr/share/doc/pve-patchpilot/CHANGELOG.md.\n\n -- %s  %s\n' \
    "$DEBVER" "$VERSION" "$(sed -n 's/^Maintainer: //p' "$ROOT/packaging/deb/control.in")" "$(LC_ALL=C date -ud "@$EPOCH" -R)" |
    gzip -n -9 >"$P/usr/share/doc/pve-patchpilot/changelog.gz"

sed "s/@VERSION@/$DEBVER/" "$ROOT/packaging/deb/control.in" >"$P/DEBIAN/control"
# Installed-Size as dpkg-gencontrol counts it (KiB per file rounded up, 1 per directory): du would give the block size of
# the filesystem the build ran on, so the same tarball built on ZFS and on ext4 gave different .debs
printf 'Installed-Size: %s\n' "$(find "$P" -mindepth 1 -path "$P/DEBIAN" -prune -o -printf '%y %s\n' |
    awk '$1 == "f" {k += int(($2 + 1023) / 1024); next} {k += 1} END {print k}')" >>"$P/DEBIAN/control"
for f in postinst prerm postrm; do install -m 755 "$ROOT/packaging/deb/$f" "$P/DEBIAN/$f"; done
find "$P" -type d -exec chmod 755 {} +
find "$P" -exec touch -h -d "@$EPOCH" {} +

SOURCE_DATE_EPOCH=$EPOCH dpkg-deb --root-owner-group -Zxz --build "$P" "$DIST/$DEB" >/dev/null
(cd "$DIST" && grep -v "  $DEB\$" SHA256SUMS >SHA256SUMS.tmp || true; sha256sum "$DEB" >>SHA256SUMS.tmp; mv SHA256SUMS.tmp SHA256SUMS)
echo "wrote $DIST/$DEB"
sha256sum "$DIST/$DEB"
