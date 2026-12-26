# Releasing

1. `make check` passes, and the `nested` workflow (real-host tests, below) is green on the commit to release; run it
   by hand (Actions → nested → Run workflow) if the weekly run is older than the last change to update, snapshot,
   rollback or boot code. Always run the suites `hostupdate:selfback,self` on `ext4` and `zfs`: there the host run
   upgrades pve-patchpilot itself, from the published package to this commit, as on every host with the apt repository
   (`self`: with the kernel trial that the published version set up).
2. `tools/changelog.py release X.Y.Z` moves the entries from `changelog.d/` into a new section `## X.Y.Z (today)` of
   CHANGELOG.md. Read it and add an introduction. Put the new version into the install commands and the status line of
   README.md and docs/quickstart.md, and set `PP_VERSION=X.Y.Z-dev` in `bin/pve-patchpilot`. Commit. A tag with files left
   in `changelog.d/`, or whose install commands name another version, is refused.
3. Tag: `git tag -a vX.Y.Z -m vX.Y.Z` (signed: `-s`), push the tag (`git push origin vX.Y.Z`).
4. The `release` workflow (`.github/workflows/release.yml`) builds it with `tools/release.sh X.Y.Z` →
   `pve-patchpilot-X.Y.Z.tar.gz`, `get.sh`, `SHA256SUMS`. That builds from the tag with `git archive` (only committed
   files), stamps the version into `bin/pve-patchpilot`, runs the unit tests and shellcheck on the archive contents, and
   packs it reproducibly (sorted names, the tag's commit time, owner 0, `gzip -n`): building the same tag again gives the
   same bytes, so anyone can check a release by running `tools/release.sh X.Y.Z` themselves and comparing SHA256SUMS.
5. The workflow creates a **draft** release with these files and the Debian package (below) attached, and the tarball's
   SHA-256 plus the install commands and the CHANGELOG section in the notes (users pass the hash to `get.sh --sha256`, so
   a swapped asset is caught even if SHA256SUMS was swapped with it). Review the draft, then publish it. Versions with a
   suffix (`1.0.0-rc.1`) become pre-releases.

The workflow also builds `pve-patchpilot_X.Y.Z_all.deb` from that tarball (`tools/build-deb.sh`: same files, Debian
layout under `/usr`, reproducible) and lists it in `SHA256SUMS`. `make deb-test` (root, in a throwaway container; CI
runs it on trixie) installs, upgrades, removes and purges it with dpkg.

Without the workflow (forks, offline): run `tools/release.sh X.Y.Z` (and `tools/build-deb.sh X.Y.Z`) and upload the files from `dist/` by hand.

`get.sh` only installs a named version (no "latest"), refuses on a missing or wrong checksum, on a mismatch with
`--sha256`, and on archive paths outside `pve-patchpilot-X.Y.Z/`, then runs that release's `install.sh`.
`tests/release-test.sh` covers all of this offline and runs in CI.

Every release file also gets a build provenance attestation (`actions/attest-build-provenance`: Sigstore, keyless, no
key to keep), signed by the workflow's GitHub identity and recorded in Sigstore's public transparency log. Anyone can
check one with the GitHub CLI:

```bash
gh attestation verify pve-patchpilot_X.Y.Z_all.deb -R zenonymous/pve-patchpilot
```

It proves the file came out of this repository's `release` workflow for that tag. Together with the reproducible build,
anyone can also check that the workflow built what the tag contains. The pinned checksum from the release notes still
works without the GitHub CLI.

## Real-host tests: `tools/nested-test.sh`

`tools/nested-test.sh` installs Proxmox VE from the official ISO into a throwaway VM on a PVE host (`build ext4`, `xfs`,
`zfs` or `zfs-mirror`; with legacy BIOS: `ext4-bios`, or `zfs-bios`, a mirror too; with Secure Boot on: `ext4-sb` or
`zfs-sb`), or a Backup Server (`pbs`, `pbs-zfs`) or Mail Gateway (`pmg`), copies the checkout in (`prepare`) and runs suites (`run`):

- `unit`: the unit tests
- `host`: the host self-tests with real reboots (`--check-root-snapshot`, `--test-root-snapshot all`,
  `--test-kernel-trial`)
- `hostrun`: a host run with nothing to install, and `doctor`
- `hostupdate`: host runs with real packages and a new kernel to install: a failed download, a failed install, a
  rollback after the reboot with and without the kernel trial, and a good one
- `byhand`: reboots by hand with the kernel trial set up: into a pinned kernel, then into a new one with `HOST_REBOOT=0`
- `enc` (ZFS): a guest whose encryption key isn't loaded after a reboot
- `kuma`: maintenance windows on a real Uptime Kuma in a container of the test host
- `e2e:SCENARIOS`: `tests/e2e.sh` inside the VM

Before each reboot test it snapshots the VM and rolls it back if it doesn't come back.
If the internet connection drops, downloads wait and try again. A suite that needs the internet and fails while the
connection was down gets one second try, for the guest tests only the scenarios that need it. The summary shows both
tries: read the first one's log (`first-try-SUITE/`) before you trust the second.
It runs as root on the PVE host, or anywhere with an API token. It only ever touches one VM: its VMID range, its pool,
its tag, and it refuses to start when the storage is short of space. Addresses and the token live in
`/etc/pp-nested-test.conf`, never in the repo. See the header of the script for every setting.

The `nested` workflow runs it weekly (Sundays) and by hand on a self-hosted runner labelled `pve-nested`. It never
runs on pull requests. The runner lives in a container on a PVE host with an API token that only has rights on:

| Path | Role | Privileges |
|---|---|---|
| `/pool/pp-ci` | PPCIVM | VM.Allocate, VM.Audit, VM.Config.{CDROM,CPU,Disk,HWType,Memory,Network,Options}, VM.PowerMgmt, VM.Snapshot, VM.Snapshot.Rollback, Pool.Audit |
| `/storage/<guest storage>` | PPCIDisk | Datastore.AllocateSpace, Datastore.Audit |
| `/storage/pp-ci-iso` (a dir storage for ISOs only) | PPCIIso | Datastore.Allocate, Datastore.AllocateSpace, Datastore.AllocateTemplate, Datastore.Audit |
| `/sdn/zones/localnetwork/<bridge>` | PVESDNUser | SDN.Use |

The harness creates a bare VM in the pool first and configures it afterwards, so no ACL on `/vms/<id>` is needed
(PVE deletes such ACLs together with the VM). With `--privsep 1` the token's rights are the intersection of its own ACLs and its user's, so both get these.
Set the repo's fork pull request approval to "all external contributors" as well.

## The apt repository

Publishing a release (not a pre-release) starts the `apt` workflow: it downloads the release's `.deb`, checks it
against the release's `SHA256SUMS`, adds it to the repository on the `gh-pages` branch (`/apt`, served by GitHub
Pages) with `tools/apt-repo.sh`, signs `Release`/`InRelease`, pushes, and then installs the published repository in a
Debian 13 container to check it. `Actions → apt → Run workflow` with a tag (re)publishes an earlier release. Every
version stays in the pool; a version is never replaced by other bytes.

The signing key (ed25519, no expiry) exists only as the `APT_SIGNING_KEY` repository secret; its public half is
`packaging/apt/pve-patchpilot.asc`, and the script refuses to sign with a key that doesn't match it. There is no other
copy. If the secret is lost or the key must be replaced: generate a new key, set the secret, commit the new public
key, republish, and tell users to fetch the new key (the old one stops verifying the repository).
