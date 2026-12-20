# Releasing

1. `make check` passes; for changes to update/snapshot/rollback paths also `make e2e` on a PVE node.
2. Move the `## X.Y.Z (unreleased)` heading in CHANGELOG.md to `## X.Y.Z (YYYY-MM-DD)`, commit.
3. Tag: `git tag -a vX.Y.Z -m vX.Y.Z` (signed: `-s`), push the tag.
4. Build: `tools/release.sh X.Y.Z` → `dist/pve-patchpilot-X.Y.Z.tar.gz`, `dist/get.sh`, `dist/SHA256SUMS`.
   It builds from the tag with `git archive` (only committed files), stamps the version into `bin/pve-patchpilot`, runs
   the unit tests and shellcheck on the archive contents, and packs it reproducibly (sorted names, the tag's commit
   time, owner 0, `gzip -n`): building the same tag again gives the same bytes, so anyone can check a release.
5. Create the GitHub release for the tag, upload the three files, and put the tarball's SHA-256 in the release notes
   (users pass it to `get.sh --sha256`, so a swapped asset is caught even if SHA256SUMS was swapped with it).

`get.sh` only installs a named version (no "latest"), refuses on a missing or wrong checksum, on a mismatch with
`--sha256`, and on archive paths outside `pve-patchpilot-X.Y.Z/`, then runs that release's `install.sh`.
`tests/release-test.sh` covers all of this offline and runs in CI.

Not yet: signed release files (minisign/Sigstore). Until then the checksum pinned from the release notes is what ties a
download to the release.
