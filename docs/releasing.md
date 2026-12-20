# Releasing

1. `make check` passes; for changes to update/snapshot/rollback paths also `make e2e` on a PVE node.
2. Move the `## X.Y.Z (unreleased)` heading in CHANGELOG.md to `## X.Y.Z (YYYY-MM-DD)`, commit.
3. Tag: `git tag -a vX.Y.Z -m vX.Y.Z` (signed: `-s`), push the tag (`git push origin vX.Y.Z`).
4. The `release` workflow (`.github/workflows/release.yml`) builds it with `tools/release.sh X.Y.Z` →
   `pve-patchpilot-X.Y.Z.tar.gz`, `get.sh`, `SHA256SUMS`. That builds from the tag with `git archive` (only committed
   files), stamps the version into `bin/pve-patchpilot`, runs the unit tests and shellcheck on the archive contents, and
   packs it reproducibly (sorted names, the tag's commit time, owner 0, `gzip -n`): building the same tag again gives the
   same bytes, so anyone can check a release by running `tools/release.sh X.Y.Z` themselves and comparing SHA256SUMS.
5. The workflow creates a **draft** release with the three files attached and the tarball's SHA-256 plus the install
   commands and the CHANGELOG section in the notes (users pass the hash to `get.sh --sha256`, so a swapped asset is
   caught even if SHA256SUMS was swapped with it). Review the draft, then publish it. Versions with a suffix
   (`1.0.0-rc.1`) become pre-releases.

The workflow also builds `pve-patchpilot_X.Y.Z_all.deb` from that tarball (`tools/build-deb.sh`: same files, Debian
layout under `/usr`, reproducible) and lists it in `SHA256SUMS`. `make deb-test` (root, in a throwaway container; CI
runs it on bookworm and trixie) installs, upgrades, removes and purges it with dpkg.

Without the workflow (forks, offline): run `tools/release.sh X.Y.Z` (and `tools/build-deb.sh X.Y.Z`) and upload the files from `dist/` by hand.

`get.sh` only installs a named version (no "latest"), refuses on a missing or wrong checksum, on a mismatch with
`--sha256`, and on archive paths outside `pve-patchpilot-X.Y.Z/`, then runs that release's `install.sh`.
`tests/release-test.sh` covers all of this offline and runs in CI.

Not yet: signed release files (minisign/Sigstore). Until then the checksum pinned from the release notes is what ties a
download to the release.
