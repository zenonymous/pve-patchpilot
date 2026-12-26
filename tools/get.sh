#!/bin/bash
# get.sh -- download a tagged pve-patchpilot release, verify its checksum, and install it.
#
#   curl -fsSLO https://github.com/zenonymous/pve-patchpilot/releases/download/v0.1.0/get.sh
#   less get.sh                                   # read it first: it runs as root
#   bash get.sh 0.1.0 [--sha256 <hash from the release notes>] [-- <install.sh options, e.g. --enable>]
#
#   VERSION         X.Y.Z of a published release (no "latest": you choose what you install)
#   --sha256 HASH   also require the tarball to have this SHA-256 (taken from the release notes, i.e. from a
#                   different place than the download: protects against a swapped release asset)
#   --base-url URL  where the release files are (default: the GitHub release of tag vVERSION); file:// works
#   --keep DIR      keep the verified, unpacked release in DIR instead of a temp directory
#
# Refuses on any mismatch: missing SHA256SUMS entry, wrong checksum, unexpected archive layout. Then runs the
# release's own install.sh (which never overwrites an existing config and does not enable timers unless asked).
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

PP_REPO=${PP_REPO:-zenonymous/pve-patchpilot}   # forks: set PP_REPO=owner/name or use --base-url
VERSION="" PIN="" BASE="" KEEP="" INSTALL_ARGS=()
die() { echo "get.sh: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
    case $1 in
        --sha256) PIN=${2:?--sha256 needs a hash}; shift ;;
        --base-url) BASE=${2:?--base-url needs a URL}; shift ;;
        --keep) KEEP=${2:?--keep needs a directory}; shift ;;
        --) shift; INSTALL_ARGS=("$@"); break ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        -*) die "unknown option $1 (install.sh options go after --)" ;;
        *) [ -z "$VERSION" ] || die "one version only"; VERSION=${1#v} ;;
    esac
    shift
done
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "usage: get.sh X.Y.Z [--sha256 HASH] [-- install options]"
[ -z "$PIN" ] || [[ $PIN =~ ^[0-9a-f]{64}$ ]] || die "--sha256 must be 64 lowercase hex characters"
if [ -z "$BASE" ]; then
    [[ $PP_REPO == *"<owner>"* ]] && die "this get.sh has no repository set; use --base-url"
    BASE="https://github.com/$PP_REPO/releases/download/v$VERSION"
fi
for c in curl sha256sum tar; do command -v "$c" >/dev/null || die "$c is required"; done

NAME=pve-patchpilot-$VERSION
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
echo "downloading $NAME from $BASE"
curl -fsSL --proto '=https,file' -o "$W/$NAME.tar.gz" "$BASE/$NAME.tar.gz" || die "download failed: $BASE/$NAME.tar.gz"
curl -fsSL --proto '=https,file' -o "$W/SHA256SUMS" "$BASE/SHA256SUMS" || die "download failed: $BASE/SHA256SUMS"

want=$(awk -v f="$NAME.tar.gz" '$2==f || $2=="*"f {print $1}' "$W/SHA256SUMS")
[[ $want =~ ^[0-9a-f]{64}$ ]] || die "SHA256SUMS has no valid entry for $NAME.tar.gz"
have=$(sha256sum "$W/$NAME.tar.gz" | cut -d' ' -f1)
[ "$have" = "$want" ] || die "checksum mismatch for $NAME.tar.gz (expected $want, got $have): not installing"
if [ -n "$PIN" ]; then
    [ "$have" = "$PIN" ] || die "the tarball does not match --sha256 $PIN (it is $have): not installing"
    echo "verified: sha256 $have (matches SHA256SUMS and the pinned hash)"
else
    echo "verified: sha256 $have (matches SHA256SUMS; add --sha256 from the release notes to pin it)"
fi

bad=$(tar -tzf "$W/$NAME.tar.gz" | grep -vE "^$NAME/" | head -n 1 || true)
[ -z "$bad" ] || die "unexpected path in the archive: $bad"
tar -tzf "$W/$NAME.tar.gz" | grep -E '(^|/)\.\.(/|$)' >/dev/null && die "archive contains '..' paths"
D=${KEEP:-$W/src}
mkdir -p "$D"
tar -xzf "$W/$NAME.tar.gz" -C "$D" --no-same-owner
[ -x "$D/$NAME/install.sh" ] || die "$NAME/install.sh missing in the archive"
grep -q "^PP_VERSION=$VERSION\$" "$D/$NAME/bin/pve-patchpilot" || die "archive is not version $VERSION"
echo "installing $NAME"
"$D/$NAME/install.sh" "${INSTALL_ARGS[@]}"
[ -n "$KEEP" ] || echo "(the unpacked release is removed again; to uninstall later: bash get.sh $VERSION --keep DIR -- --uninstall)"
