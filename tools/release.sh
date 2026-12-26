#!/bin/bash
# tools/release.sh -- build a release archive + checksums from a git tag (reproducible: same tag, same bytes).
#
#   tools/release.sh 0.1.0                  build from tag v0.1.0 (must exist; tests + lint run first)
#   tools/release.sh 0.1.0 --from-index     build from the staged files instead of a tag (local testing only)
#   options: --out DIR (default dist/)   --skip-checks
#
# Output in DIR: pve-patchpilot-<version>.tar.gz (top directory pve-patchpilot-<version>/, bin/pve-patchpilot stamped
# with the version), get.sh (the verifying installer), SHA256SUMS (both files). Upload all three to the GitHub release
# for tag v<version>, and put the tarball's SHA-256 in the release notes so users can pin it (get.sh --sha256).
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later

VERSION="" OUT="" FROM_INDEX=0 CHECKS=1
die() { echo "release: $*" >&2; exit 1; }
while [ $# -gt 0 ]; do
    case $1 in
        --out) OUT=${2:?--out needs a directory}; shift ;;
        --from-index) FROM_INDEX=1 ;;
        --skip-checks) CHECKS=0 ;;
        -h|--help) sed -n '2,/^[^#]/{/^#/p}' "$0"; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) [ -z "$VERSION" ] || die "one version only"; VERSION=$1 ;;
    esac
    shift
done
[[ $VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?$ ]] || die "usage: tools/release.sh X.Y.Z[-suffix] [--from-index] [--out DIR]"
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
cd "$ROOT"
command -v git >/dev/null || die "git is required"
OUT=$(mkdir -p "${OUT:-$ROOT/dist}" && cd "${OUT:-$ROOT/dist}" && pwd)
NAME=pve-patchpilot-$VERSION
TAG=v$VERSION

if [ "$FROM_INDEX" = 1 ]; then
    TREE=$(git write-tree)                       # exactly what is staged
    MTIME=$(date -d '2026-01-01T00:00:00Z' +%s)  # fixed, so repeated builds of the same index match
    echo "building $NAME from the git index (tree ${TREE:0:12}); for local testing only"
else
    git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || die "tag $TAG does not exist (git tag -a $TAG -m $TAG)"
    TREE=$TAG
    MTIME=$(git log -1 --format=%ct "$TAG")
    grep -qE "^## $VERSION( |\$)" CHANGELOG.md || die "CHANGELOG.md has no '## $VERSION' section"
    grep -qE "^## $VERSION .*unreleased" CHANGELOG.md && die "CHANGELOG.md still marks $VERSION as unreleased"
    [ -z "$(git ls-tree --name-only "$TAG" changelog.d/)" ] || die "changelog.d/ still has entries: run tools/changelog.py release $VERSION, commit, and tag that"
    # the install commands people copy; a pre-release (1.0.0-rc.1) isn't what they should install
    other=$(for f in README.md docs/quickstart.md; do git show "$TAG:$f"; done |
        grep -oE '(download/v|pve-patchpilot_|get\.sh |Status: \*\*)[0-9]+\.[0-9]+\.[0-9]+' | grep -oE '[0-9.]+$' | grep -vxF "$VERSION" | sort -u | paste -sd' ') || true
    [[ $VERSION == *-* ]] || [ -z "$other" ] || die "README.md or docs/quickstart.md still names version $other: put $VERSION there, commit, and tag that"
    echo "building $NAME from tag $TAG ($(git rev-parse --short "$TAG^{commit}"))"
fi

W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
git archive --format=tar --prefix="$NAME/" "$TREE" | tar -x -C "$W"
grep -q '^PP_VERSION=' "$W/$NAME/bin/pve-patchpilot" || die "bin/pve-patchpilot has no PP_VERSION line"
sed -i "s/^PP_VERSION=.*/PP_VERSION=$VERSION/" "$W/$NAME/bin/pve-patchpilot"

if [ "$CHECKS" = 1 ]; then
    # on a copy: running the tests leaves files behind (__pycache__/*.pyc), which must not end up in the tarball
    echo "checks: unit tests + lint on the archive contents"
    mkdir "$W/check" && cp -a "$W/$NAME" "$W/check/"
    bash "$W/check/$NAME/tests/run.sh" >"$W/tests.log" 2>&1 || { tail -20 "$W/tests.log"; die "unit tests failed"; }
    tail -n 1 "$W/tests.log"
    if command -v shellcheck >/dev/null; then
        (cd "$W/check/$NAME" && shellcheck -x -S warning -e SC1090,SC1091,SC2034 bin/pve-patchpilot lib/pve-patchpilot/*.sh \
            install.sh tools/*.sh tests/*.sh) || die "shellcheck failed"
    else
        echo "  (shellcheck not installed: lint skipped)"
    fi
fi

# reproducible tarball: sorted names, fixed mtime/owner/modes, no gzip timestamp. --mode: git archive writes 0664/0775;
# extracting as root keeps that, as a user the umask decides: always 0644/0755 here.
tar --sort=name --mtime="@$MTIME" --owner=0 --group=0 --numeric-owner --mode=u=rwX,go=rX --format=gnu \
    -C "$W" -cf - "$NAME" | gzip -n -9 >"$OUT/$NAME.tar.gz"
install -m 755 "$W/$NAME/tools/get.sh" "$OUT/get.sh"
(cd "$OUT" && sha256sum "$NAME.tar.gz" get.sh >SHA256SUMS)
echo "wrote $OUT/{$NAME.tar.gz,get.sh,SHA256SUMS}"
cat "$OUT/SHA256SUMS"
