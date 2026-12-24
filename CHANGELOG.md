# Changelog

## Unreleased

**Security**
- New: a warning when a Debian or Ubuntu guest, or the host, has no security repository for its release (or one for
  another release, or one that was never downloaded). Such a system looks up to date but gets no security fixes.
  `SECURITY_REPO_CHECK=0` turns it off, also per guest.

**Host updates**
- New: `HOST_CHECKS`, your own checks of the host, such as "is the NAS mounted?". One that worked before a host update and
  fails after its reboot rolls the host back, like a Proxmox service that doesn't start.

**Docker apps**
- New: `IMAGE_MIN_AGE_DAYS`, a waiting period for ordinary images such as `latest`: a new image is installed once it has
  stayed the same for that many days, after 14 days at the latest. Off by default.

**Guest updates**
- New: `PRE_UPDATE` and `POST_UPDATE` per guest, commands that run inside the guest before and after an update, for example
  a database dump first. If the first one fails, nothing is updated; the second also runs after a failure or a rollback.

**Notifications**
- New: Uptime Kuma maintenance windows while a guest is updated (`KUMA_MONITORS`) and while the host reboots
  (`KUMA_HOST_MONITORS`), so planned restarts raise no alerts. They end by themselves if something goes wrong.

**Apps**
- Fixed: a failed Pi-hole update was reported as `updated`. `pihole -up` exits 0 whatever happened, so the versions are
  now read again afterwards: still behind, or no answer, is a failed update (and rolled back).
- Fixed: images that could not be downloaded (a registry's rate limit, a network error) rolled the guest back, which
  restarted it for nothing. The download is now tried three times; if it still fails, nothing is changed (a version pin
  in `.env` goes back), a notice says so, and the next run tries again.
- Fixed: the check after a rollback looked once, right after the boot, and reported `STILL UNHEALTHY` while containers
  were still starting. It now waits like the check after an update (`HEALTH_TIMEOUT`, `RETRY_WAIT`).

**Podman**
- New app `podman-auto`: Podman's own updater (`podman auto-update`) for Quadlet units with `AutoUpdate=registry` and
  other units with the `io.containers.autoupdate` label, rootful and rootless (each user with lingering, as that user),
  run inside pve-patchpilot's snapshot and health check. A container Podman had to roll back fails the update, so the
  guest is rolled back too. `discover` suggests it; an enabled `podman-auto-update.timer` gets a notice.
- Rootless containers count in the health check: failed systemd user units (`USER:unit`) and running containers
  (`USER/NAME`) of users with lingering.

**Backup Server and Mail Gateway hosts**
- The host routine (weekly upgrade, root snapshot and rollback, kernel trial, check after boot) now also runs on a
  Proxmox Backup Server 4 or Mail Gateway 9 host. The check after boot looks at that product's services, a Backup
  Server's reboot waits for its running tasks, its own main packages are protected from removal, and its next major
  is reported. Guest commands say they don't apply. The `.deb` depends on PVE 9, PBS 4 or PMG 9.
- The check after boot no longer rolls a host back for one of its main services that was already down before the
  upgrade; it reports it (on PVE hosts too), and so does `doctor`.
- New notification backend `mail` (the local `sendmail`, to `MAIL_TO`): the default on hosts without PVE's
  notification system.

**Encryption**
- After a host reboot, a guest that can't start because its encrypted ZFS storage's key isn't loaded yet is reported
  with the `zfs load-key` to run, instead of failing the check after boot (which rolled the host back). The guest run
  skips such guests (`reason=key-not-loaded`) and `doctor` lists datasets whose key isn't loaded.
- A root that asks for a passphrase at boot (ZFS `keylocation=prompt`, LUKS without a key file) no longer gets an
  automatic reboot that would wait at the prompt: the reboot is held and you are told. `ROOT_UNLOCK_UNATTENDED=1` for
  roots that unlock by themselves. The recommended setup (unencrypted root, encrypted guest data) is in the safety
  model.

**Host**
- Host root rollback and the kernel trial now also work on ZFS-root hosts that boot legacy BIOS (GRUB managed by
  `proxmox-boot-tool`). Both use GRUB's own one-time boot: an entry in `grub/custom.cfg` on every EFI partition,
  selected once by `next_entry` in `grub/grubenv`. Tested with real reboots on a nested PVE 9.3.1 host (SeaBIOS,
  ZFS RAID0). Secure Boot is still refused.

**Backups**
- Backup gate (`BACKUP_GATE_DAYS=N`, opt-in, per guest too): a guest is only updated when it has a backup at most N
  days old (from a backup job or made by hand) that did not fail verification on a Proxmox Backup Server; with
  `BACKUP_GATE_VERIFIED=1` it must have passed verification. Otherwise it is skipped with a notice saying why, and
  `doctor` lists the guests the gate would stop. `pve-patchpilot backups` now shows which backups are verified and
  warns about a newest backup that failed verification.

**Releases**
- Every release file (tarball, `get.sh`, `.deb`, `SHA256SUMS`) gets a signed build provenance attestation (Sigstore,
  keyless): `gh attestation verify FILE -R zenonymous/pve-patchpilot` shows it was built by the release workflow from
  the tag.

**Metrics**
- The Prometheus textfile also has, per guest, when it last ended `updated` or `ok`
  (`pve_patchpilot_guest_last_success_timestamp_seconds`, kept while later runs fail: alert on a guest that hasn't been
  updated for a week), and the host run's own result: `pve_patchpilot_host_status`, `_host_pending_updates`,
  `_host_security_updates` and `_host_kernel_outdated`. Before, the host run wrote only its timestamp.

## 0.2.0 (2026-12-22)

A signed apt repository, Podman fixes found by new real-host tests, a clear message for rolling back ZFS by hand,
and a quickstart. Tested on nested Proxmox VE 9.3.1 hosts on ZFS (single disk and mirror) and ext4.

**Rolling back by hand**
- `rollback ID SNAPSHOT` on a guest with a disk on ZFS, to a snapshot that is not the newest, now says why that can't
  work (Proxmox rolls ZFS back to the newest snapshot only), names the newer snapshots and the commands to delete them,
  or the newest one to roll back to, instead of failing in `pct`/`qm` with a generic error.

**Podman**
- Fixed: a reboot to load updated code (`RESTART_OUTDATED=auto`) left every Podman container stopped, so the update
  was rolled back and the rollback's restart left them stopped too. Podman starts containers with a restart policy at
  boot only through `podman-restart.service`, and only those with `restart: always`: when a running container would not
  come back, services are now restarted and the reboot is only reported, and `discover` says to enable the service.
- Fixed: the after-update check counted Podman's network helpers (`aardvark-dns`'s port 53,
  `netavark-firewalld-reload.service`) as lost when they stopped with the containers that use them, which rolled
  good updates back. Container names in the compose health message are no longer cut short under Podman.

**Testing**
- The nested-VM harness also builds a ZFS mirror host (two disks, two EFI partitions), and has e2e scenarios for a
  qcow2 VM on a directory and on an NFS storage, and for a Podman compose app. The weekly run covers all three host
  layouts.

**apt repository**
- Releases are published to a signed apt repository on GitHub Pages
  (`https://zenonymous.github.io/pve-patchpilot/apt`, suite `stable`); the README shows how to add it. Signing key
  fingerprint `0280 27B4 42BE 5032 09B5  2A68 E531 3254 E343 43FF`, public key in `packaging/apt/pve-patchpilot.asc`.

**Docs**
- docs/quickstart.md: from install to nightly updates, one guest first. docs/notifications.md: every message, what it
  means and what to do.

## 0.1.0 (2026-12-21)

First public cut of what ran privately as `autoupdate` since 2026-11-28. Developed and tested on a Proxmox VE 9 host:
unit tests (`make test`), release tests (`make release-test`) and end-to-end tests on real throwaway guests
(`tests/e2e.sh`: Debian, AlmaLinux, Alpine, a VM, a non-snapshot storage, bisect, rehearsals, release upgrades), and
the host reboot self-tests plus e2e in nested PVE 9.3.1 hosts with a ZFS and an ext4/LVM root (`tools/nested-test.sh`).

**Proxmox VE 9 only**
- PVE 8 is not supported: `doctor` warns on a PVE 8 host, the `.deb` depends on `pve-manager (>= 9)`, and CI no longer
  runs on Debian bookworm.

**Installing**
- Debian package `pve-patchpilot_X.Y.Z_all.deb` with each release (built from the release tarball, reproducible):
  program in `/usr`, units in `/usr/lib/systemd/system`; the config is created only if missing and never overwritten;
  timers are not enabled; `apt purge` removes config and state.

**Clusters**
- Per-node mode (`ALLOW_CLUSTER=1`): each node updates its own guests and skips HA-managed ones. A host reboot needs
  quorum without this node, no HA resource running on it (unless `shutdown_policy=migrate`) and a cluster-wide reboot
  lock in `/etc/pve`, so nodes reboot one at a time (`CLUSTER_LOCK_WAIT_MIN`, `CLUSTER_LOCK_MAX_H`). See docs/cluster.md.

**Using it elsewhere**
- `doctor --report`: a summary of the setup for bug reports (versions, boot type, root filesystem, storage types, guest
  OS families, features on), with no host or guest names, IDs, addresses, storage names or URLs.
- docs/compatibility.md: what is tested, what should work, what is refused or skipped. Issue templates. CI also runs
  in Debian trixie, the base of PVE 9.

**Updating guests**
- Podman: compose apps in guests with Podman (docker-compose as its compose provider, `podman.socket` on) are updated
  like Docker ones, through a `docker` shim in the guest's `/run`; with podman-compose or no socket, a notice says what
  to install and those apps are skipped. `discover` and `doctor` show it.
- Storage: a space guard for every storage type, not only LVM-thin and ZFS (`STORAGE_MAX_PCT`/`STORAGE_WARN_PCT` on
  `pvesm status` usage: directory/qcow2, NFS, CIFS, Ceph, ...); rehearsals also on ZFS (`zfs clone` of the snapshot);
  the vzdump fallback to a Proxmox Backup Server storage skips `--compress`; `doctor` checks `VZDUMP_STORAGE` exists.
- Guests it can't update are said so instead of counted as up to date: no apt, dnf/yum or apk -> `os=` on the result
  line, a notice and a `doctor` error (apps and health checks still run); Windows VMs are skipped with a notice.
- Snapshot, update (apt, dnf/yum, apk; security-only mode), apps (Docker Compose, version pins with policy/cooldown/
  release-note scan, community helper scripts on a commit cooldown, Pi-hole), health check, automatic rollback.
- Zero-config health check (fingerprint): ports, services, containers and web answers that worked before must work after.
- Bisect: a failed apt/dnf update is narrowed down to the package(s) that broke it; the rest is installed; the bad
  version is quarantined on all guests.
- Rehearsal (`REHEARSE=1`): the update runs first on an offline thin clone (containers and VMs on LVM-thin).
- `release-upgrade`: Debian containers to the next release, rehearsed first, with rollback.
- Helper-script review: community-scripts changes are checked before a newer commit runs.
- vzdump fallback when a storage can't snapshot; pool guards and early warnings; fstrim before container snapshots.

- Vendor packages stay on their major version: updates from vendor repositories (Jellyfin, ntfy, Docker, PPAs) are
  installed within the current major, a new major waits for `PKG_ALLOW_MAJOR` (notice with the exact line).
- Problems that aren't an update's fault are reported, not ignored: a guest filesystem at `GUEST_DISK_WARN_PCT` (90%;
  urgent from 98%) and a service that had already failed before the update each get a notice; `doctor` shows disk use.
- A failed health check names what is new next to what was lost (`lost: port 8080 ...; new: port 15264 ...`: a port
  that moved), and the evidence holds the guest's journal since the update began (restarts and app output are info level).
- `guests --guest ID` can be given more than once: those guests, each once, in the usual run order.
- Updates take effect: services still running replaced libraries or binaries are restarted after the update; PID 1 or
  dbus -> the guest is rebooted, unless something running wouldn't come back (`RESTART_OUTDATED`).

- Security radar: which CVEs an update fixes (OSV.dev; actively exploited ones per CISA KEV get a high-priority notice),
  open GitHub security advisories of apps (Immich, helper apps, Pi-hole, vendor packages) with a notice per advisory;
  a high/critical one lets a pinned app's fix skip the minimum age.
- End-of-life radar: guest OS releases, Node.js, PostgreSQL (also in containers), MariaDB, Redis, PHP, Docker Engine and
  the host's Proxmox VE, against endoflife.date.

- Notifications: quiet nights with a weekly digest (`NOTIFY_STYLE=digest`), failure details as an ntfy attachment
  (failed units, journal, containers, package changes; secrets masked), an outbox that resends what the notification
  server didn't take, plus an optional content-free fallback alert.
- One list of what waits for you (`held`), one way to let it through (`approve ID`) or quiet it (`snooze ID`), instead
  of a different setting per kind; optional ntfy buttons (Approve / Snooze) with signed, single-use commands that the
  host picks up from a command topic (`pve-patchpilot-listen.service`, outbound only).

**Host on ZFS root**
- Root snapshot + automatic rollback on ZFS-root hosts (`rpool/ROOT/pve-1`, UEFI + systemd-boot via
  `proxmox-boot-tool`): the root dataset only is snapshotted (`@pve-patchpilot-pre-update`; guest disks in `rpool/data`
  and `rpool/var-lib-vz` never are). A failed check after the reboot boots the pre-update kernel once, from the snapshot,
  with `rollback=on`: zfs-initramfs rolls the root back before mounting it; the EFI partitions are re-synced afterwards.
  One-shot by systemd-boot itself (`LoaderEntryOneShot`), so a failing rollback boot can't loop.
- Kernel trial on `proxmox-boot-tool` hosts: `--setup-kernel-trial` no longer refuses there. The new kernel boots once via
  systemd-boot's one-shot entry while a pin keeps the previous one as the default until the check passes.
- Fixed: on GRUB hosts the kernel trial set up by `--setup-kernel-trial` was never armed (its state file was misread).
- Verified on a nested PVE 9.3.1 ZFS-root host (systemd-boot 257, 2026-12-20): `--test-root-snapshot all`,
  `--test-kernel-trial`, a real upgrade with a new kernel, and a real upgrade rolled back after a failed check.

**Updating the host**
- Weekly full-upgrade, protected PVE packages, reboot only for a new kernel, post-boot check.
- Root snapshot (LVM root) with automatic rollback, the failed boot's log kept; kernel trial boot (UEFI BootNext).

**Seeing what happened**
- Notifications (ntfy, Proxmox's notification system, webhook), dead-man's-switch pings, status in the guests' Notes and
  a `patchpilot-failed` tag, evidence bundles + `inspect`, `status`, `rollback`, `quarantine`, `doctor`, Prometheus
  metrics, patch-debt notices, a notice when a DHCP guest's address changed.
- Docker image preflight (a new image that doesn't fit its compose file is held, with the reason), data checks
  (`CANARIES`: counts that must not drop; presets for Immich, Pi-hole, Jellyfin).
- `backups` (coverage: which guests have a backup, how old, which job) and `restore-drill` (restore offline, boot,
  compare with the live guest; optional monthly); `links` (config references to LAN addresses, dead ones explained);
  `space` (what each snapshot really holds, pool trend and forecast, optional snapshot budget); `history` (each guest's
  config in a local git repository, secrets masked, "who changed what"); `away` (security-only while you're away,
  welcome-back summary).
- Config files are parsed, never executed (`check-config`); PVE tags for exclude/notify/security/last; cluster nodes refused.
- When an update needs a guest reboot, the evidence keeps the journal from the update up to that reboot as its own
  section (and the notification shows its end), instead of a tail that was all shutdown messages. A guest without a
  persistent journal gets a hint that `mkdir /var/log/journal` keeps it.

**Testing**
- `tools/nested-test.sh`: real-host tests in a throwaway nested PVE VM (ZFS or ext4 install): unit tests, the host
  reboot self-tests and `tests/e2e.sh`, with a snapshot before every reboot. A weekly `nested` workflow runs it on a
  self-hosted runner with an API token limited to its own pool. e2e scenarios no longer depend on whether the
  template's updates need a reboot, and expect no kept failed state on storage other than LVM-thin.
