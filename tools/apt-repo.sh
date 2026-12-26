#!/bin/bash
# tools/apt-repo.sh -- add .deb files to the signed apt repository directory that GitHub Pages serves.
#
#   tools/apt-repo.sh DIR --pubkey KEY.asc DEB...
#
# DIR (created if missing):
#   pool/main/p/pve-patchpilot/*.deb                   every version ever published (a version is never replaced)
#   dists/stable/main/binary-amd64/Packages(.gz)       the index (the package is Architecture: all)
#   dists/stable/Release, InRelease, Release.gpg        signed with the secret key in GNUPGHOME whose public half is
#                                                       KEY.asc (the copy in the repository); the result is checked
#                                                       against KEY.asc alone (a gpg home holding only that key),
#                                                       so a wrong key is caught here
#   pve-patchpilot.asc, pve-patchpilot.gpg             that public key, armored and as a keyring for Signed-By
# A .deb already in the pool with the same name and the same bytes is skipped; with other bytes it is refused.
# Needs: apt-ftparchive (apt-utils), gpg, dpkg-deb. (Not gpgv: Debian 13 does not always have it, apt uses sqv.)
set -euo pipefail
# SPDX-License-Identifier: GPL-3.0-or-later
die() { echo "apt-repo: $*" >&2; exit 1; }

DIR=${1:-}; shift || true
[ -n "$DIR" ] && [ "${1:-}" = --pubkey ] && [ -n "${2:-}" ] || die "usage: tools/apt-repo.sh DIR --pubkey KEY.asc DEB..."
PUB=$(readlink -f "$2"); shift 2
[ $# -gt 0 ] || die "no .deb given"
[ -r "$PUB" ] || die "no public key $PUB"
for t in apt-ftparchive gpg dpkg-deb; do command -v "$t" >/dev/null || die "$t is not installed"; done

W=$(mktemp -d); trap 'GNUPGHOME=$W/v gpgconf --kill all 2>/dev/null; rm -rf "$W"' EXIT
grep -q -- "-----BEGIN PGP PUBLIC KEY BLOCK-----" "$PUB" || die "$PUB is not an armored public key"
gpg --batch --quiet --dearmor <"$PUB" >"$W/keyring.gpg"
FPR=$(gpg --batch --with-colons --show-keys "$W/keyring.gpg" 2>/dev/null | awk -F: '$1 == "fpr" {print $10; exit}')
[ -n "$FPR" ] || die "$PUB holds no public key"
gpg --batch --list-secret-keys "$FPR" >/dev/null 2>&1 || die "the secret key for $FPR is not in GNUPGHOME"

POOL=$DIR/pool/main/p/pve-patchpilot
mkdir -p "$POOL" "$DIR/dists/stable/main/binary-amd64"
for deb in "$@"; do
    [ "$(dpkg-deb -f "$deb" Package 2>/dev/null)" = pve-patchpilot ] || die "$deb is not a pve-patchpilot package"
    dst=$POOL/$(basename "$deb")
    if [ -e "$dst" ]; then
        cmp -s "$deb" "$dst" || die "$(basename "$deb") is already published with other bytes: a version is never replaced"
        echo "already published: $(basename "$deb")"
    else
        install -m 644 "$deb" "$dst"; echo "added: $(basename "$deb")"
    fi
done

cd "$DIR"
apt-ftparchive packages pool >dists/stable/main/binary-amd64/Packages
gzip -9nc dists/stable/main/binary-amd64/Packages >dists/stable/main/binary-amd64/Packages.gz
rm -f dists/stable/Release dists/stable/InRelease dists/stable/Release.gpg
apt-ftparchive -o APT::FTPArchive::Release::Origin=pve-patchpilot -o APT::FTPArchive::Release::Label=pve-patchpilot \
    -o APT::FTPArchive::Release::Suite=stable -o APT::FTPArchive::Release::Codename=stable \
    -o APT::FTPArchive::Release::Architectures=amd64 -o APT::FTPArchive::Release::Components=main \
    -o APT::FTPArchive::Release::Description="pve-patchpilot: safety-first unattended updates for Proxmox VE" \
    release dists/stable >"$W/Release"
mv "$W/Release" dists/stable/Release
gpg --batch --yes --quiet --local-user "$FPR!" --digest-algo SHA512 --clearsign -o dists/stable/InRelease dists/stable/Release
gpg --batch --yes --quiet --local-user "$FPR!" --digest-algo SHA512 --armor --detach-sign -o dists/stable/Release.gpg dists/stable/Release
# check against the published key only: a gpg home of its own that holds nothing else; a good signature by exactly $FPR
mkdir -m 700 "$W/v"; GNUPGHOME=$W/v gpg --batch --quiet --import "$W/keyring.gpg" 2>/dev/null
vfy() { GNUPGHOME=$W/v gpg --batch --status-fd 1 --verify "$@" 2>/dev/null | grep "^\[GNUPG:\] VALIDSIG $FPR " >/dev/null; }
vfy dists/stable/InRelease || die "InRelease does not verify against $PUB"
vfy dists/stable/Release.gpg dists/stable/Release || die "Release.gpg does not verify against $PUB"
cp "$W/keyring.gpg" pve-patchpilot.gpg; cp "$PUB" pve-patchpilot.asc
echo "signed by $FPR: $(grep -c '^Package:' dists/stable/main/binary-amd64/Packages) version(s) in $DIR"
