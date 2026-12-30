# Changelog

## 0.3.0 (2026-12-30)

Host rollback on legacy-BIOS ZFS hosts, a backup gate, encrypted guest data, Podman's own updater, and the host routine
on Proxmox Backup Server and Mail Gateway. Plus fixes for updates that were reported or rolled back wrongly.

**When you upgrade**
- Installed from the apt repository, this version comes with the next weekly host run. (Or now: `apt update && apt install
  pve-patchpilot`.)
- Nothing new is switched on for guests: the backup gate and `podman-auto` are opt-in, and your configuration keeps
  working unchanged.
- Different without any setting:
  - A failed Pi-hole update is now reported as failed and rolled back (it used to say `updated`).
  - When a guest or the host can't reach its package servers, the report says that updates may be missing, and why (it
    used to say there were none).
  - When packages or images can't be downloaded, the guest or host is left alone and the next run tries again. Guests used
    to be rolled back for it, and host updates put on hold.
  - A guest with one package source that no longer exists gets the updates from its other sources (it used to be rolled
    back every night).
  - A community script that installs nothing on purpose (the project holds a version back, or wants a newer Debian first)
    gets a notice with its reason. The guest used to be rolled back for it every night, OS updates included.
  - Failed units and containers of rootless Podman users with lingering now count in the health check.
  - A host whose root asks for a passphrase at boot is no longer rebooted automatically; you are told instead. If yours
    unlocks by itself (TPM, Tang), set `ROOT_UNLOCK_UNATTENDED=1`, or its automatic reboots stop.
  - With the kernel trial set up and `HOST_REBOOT=0`, the new kernel becomes the default after an upgrade, so your own
    reboot starts it (without a trial boot). It used to start the old kernel again.
  - A main host service (such as `pveproxy`) that was already down before an upgrade is reported after the reboot, but the
    host is no longer rolled back for it. The same for a unit that failed at the previous boot too, and for a failed job
    that a timer starts again (a download, say).
  - A host with `/usr`, `/etc` or `/var` on a file system of its own no longer gets a root snapshot: a rollback would have
    mixed old and new files.
  - ZFS-root hosts on legacy BIOS now get a root snapshot, and an automatic rollback if the check after boot fails.

**New settings**

| Setting | Default | What it does |
|---|---|---|
| `BACKUP_GATE_DAYS` | `0` (off) | only update a guest that has a backup at most this many days old |
| `BACKUP_GATE_VERIFIED` | `0` | that backup must also have passed verification on a Proxmox Backup Server |
| `ROOT_UNLOCK_UNATTENDED` | `0` | `1`: the encrypted root unlocks by itself, so automatic reboots are fine |
| `MAIL_TO` | `root` | recipient of the new `mail` notification backend |
| `APPS=("podman-auto")` | - | run `podman auto-update` inside the snapshot and health check |

**Tested on real hosts** (nested VMs with real reboots, 2026-12-22 to 30)
- Proxmox VE 9.3.1 on a single ZFS disk, a ZFS mirror, ZFS on legacy BIOS (a single disk and a mirror) and ext4 on LVM: root
  rollback, kernel trial, and about 160 guest checks each. All guest scenarios (about 275 checks) on ext4 and ZFS.
- ext4 on LVM with legacy BIOS: root rollback (the kernel trial is not available there).
- Backup Server 4.2 on ext4 and ZFS, Mail Gateway 9.1 on ext4: root rollback and kernel trial.
- An xfs root on LVM: root rollback and kernel trial. A VM on a CIFS share: snapshot, rollback and a real update.
- Real host updates with a new kernel on Proxmox VE (ext4 and ZFS, with UEFI and legacy BIOS; xfs), Backup Server and Mail Gateway:
  a failed download, a failed install, a rollback after the reboot, and a good run.
- Encrypted guest data with the key not loaded (the three ZFS setups); the backup gate with missing, unverified and damaged backups.
- Podman Quadlet, rootful and rootless; Immich 3.3 -> 3.4, Pi-hole core 6.6 -> 6.7, Gotify 3.1 -> 3.2 (community-scripts).
- Upgrade from 0.2.0 through the apt repository and back, and from install.sh to the package (in CI).
- A host run that upgrades pve-patchpilot itself from 0.2.0 together with a new kernel, on ext4 and ZFS with the kernel trial set
  up. The new kernel passed its trial boot; the old one, pinned afterwards, was booted. In a second test, without the kernel
  trial, the check after the reboot failed, and the host was rolled back, pve-patchpilot 0.2.0 included.
- One week of release candidates on a production host (2026-12-23 to 30; ext4 on LVM, containers): seven nights of guest
  updates and a host update with a new kernel. One guest was rolled back without need (a Docker container in it had no
  restart policy, see "Updates"). The fix for that, and a few others made after the last candidate, were tested on nested
  VMs only.

**Not covered**: Secure Boot (root rollback and kernel trial on ZFS), an encrypted ZFS root, clusters beyond one node at a time.

**Updates**
- Fixed: a guest or host that couldn't reach its package servers was reported as up to date. It is now tried again, and
  if that fails too, the report says that updates may be missing, and why. The same for broken package dependencies and
  for guests in which no command can be run.
- Fixed: one package source that is gone, so that `apt-get update` fails for it, made every update of that guest a
  failed one: it was rolled back, and restarted several more times to look for the package to blame. The updates from
  the other sources are installed now, and the report says that some may be missing.
- Fixed: a guest was also rolled back when its packages could not be downloaded, although nothing had been installed.
  They are downloaded first now, in two tries. If that fails, nothing is changed, the report says why, and the next run
  tries again.
- Fixed: a guest with a running container that has no restart policy was rolled back when an update needed a restart of
  the guest (or of Docker): the container stayed down, and the update got the blame, night after night. pve-patchpilot
  now starts such a container again, after a rollback too, and says how to give it a restart policy.
- Fixed: a program that a command in a container left running (a Podman container started by a hook or an app update,
  for example) could keep pve-patchpilot's lock: every later run waited for it and then gave up.
- Fixed: a guest that could not look for its updates still got "up to date" in its Notes, and counted as a success in
  the metric `pve_patchpilot_guest_last_success_timestamp_seconds`.
- Fixed: the config history (`history`) of AlmaLinux and Rocky Linux containers stayed empty, because their images come
  without `tar`.

**Host**
- Host root rollback and the kernel trial now also work on ZFS-root hosts that boot legacy BIOS (GRUB managed by
  `proxmox-boot-tool`). Both use GRUB's own one-time boot: an entry in `grub/custom.cfg` on every EFI partition,
  selected once by `next_entry` in `grub/grubenv`. Tested with real reboots on nested PVE 9.3.1 hosts
  (SeaBIOS, a single ZFS disk and a ZFS mirror). Secure Boot is still refused.
- No root snapshot any more when `/usr`, `/etc` or `/var` is on a file system of its own: a rollback would have left the
  new programs, or apt's list of the new versions, there.
- No root snapshot any more when the root is on LVM and `proxmox-boot-tool` manages the EFI partitions: a rollback would
  have left the new kernel there.
- An encrypted btrfs root that asks for its passphrase at boot holds the reboot, as LVM and ZFS roots do.
- The title of the message says when a reboot is needed by hand or was postponed.
- After `host --rollback-root` the messages say that it was rolled back by hand, not that a check failed.
- Fixed: rolling the host back after an update with a new kernel (root on LVM, kernel trial not set up) started that new
  kernel once more, by then without its modules: no network until another reboot. The kernel from before the update is
  started now.
- Fixed: when the updates could not be downloaded, host updates were put on hold and the root snapshot was kept,
  although nothing had been installed. They are downloaded first now, with three tries; if that fails, you're told and
  the next run tries again.
- Fixed: reasons to roll the host back that had nothing to do with the update: a Proxmox service that is still starting
  (it gets 3 minutes), a guest whose storage is not there yet (tried again for 5 minutes), a unit that failed at the
  previous boot too.
- Fixed: a job with a timer that failed after the reboot was a reason to roll the host back. A Mail Gateway downloads
  its virus signatures at every boot, for example: with their server down, a good update was undone. Such a job is
  reported now, nothing more.
- Fixed: after a rollback of a host with legacy BIOS and its root on LVM, the reason and the log of the failed boot were
  lost, and the self-test `host --test-root-snapshot all` reported a failure. Both are kept now.
- Fixed: a kernel pinned with `proxmox-boot-tool kernel pin` was not booted on hosts with the kernel trial set up that
  start with plain GRUB (ext4 or xfs, UEFI). The setup's GRUB setting overruled the pin until the next host run.
  Existing hosts are corrected by their next host run.
- With such a pin gone, GRUB stays on the kernel that was pinned until a host run starts the newest one. It used to go
  back to the kernel from before the pin.
- `doctor` says whether there is enough free space for the root snapshot before a host update, and warns if there isn't:
  without it a failed update can't be rolled back. It used to look only at a volume group named `pve`, and not at ZFS.

**Backups**
- Backup gate (`BACKUP_GATE_DAYS=N`, opt-in, per guest too): a guest is only updated when it has a backup at most N
  days old (from a backup job or made by hand) that did not fail verification on a Proxmox Backup Server; with
  `BACKUP_GATE_VERIFIED=1` it must have passed verification. Otherwise it is skipped with a notice saying why, and
  `doctor` lists the guests the gate would stop. `pve-patchpilot backups` now shows which backups are verified and
  warns about a newest backup that failed verification.

**Encryption**
- After a host reboot, a guest that can't start because its encrypted ZFS storage's key isn't loaded yet is reported
  with the `zfs load-key` to run, instead of failing the check after boot (which rolled the host back). The guest run
  skips such guests (`reason=key-not-loaded`) and `doctor` lists datasets whose key isn't loaded.
- A root that asks for a passphrase at boot (ZFS `keylocation=prompt`, LUKS without a key file) no longer gets an
  automatic reboot that would wait at the prompt: the reboot is held and you are told. `ROOT_UNLOCK_UNATTENDED=1` for
  roots that unlock by themselves. The recommended setup (unencrypted root, encrypted guest data) is in the safety
  model.

**Podman**
- New app `podman-auto`: Podman's own updater (`podman auto-update`) for Quadlet units with `AutoUpdate=registry` and
  other units with the `io.containers.autoupdate` label, rootful and rootless (each user with lingering, as that user),
  run inside pve-patchpilot's snapshot and health check. A container Podman had to roll back fails the update, so the
  guest is rolled back too. `discover` suggests it; an enabled `podman-auto-update.timer` gets a notice.
- Rootless containers count in the health check: failed systemd user units (`USER:unit`) and running containers
  (`USER/NAME`) of users with lingering.
- Fixed: a pod's helper container that gets a new name at each start (Quadlet `.kube` units) counted as a container that
  stopped, which rolled a good update back.

**Backup Server and Mail Gateway hosts**
- The host routine (weekly upgrade, root snapshot and rollback, kernel trial, check after boot) now also runs on a
  Proxmox Backup Server 4 or Mail Gateway 9 host. The check after boot looks at that product's services, a Backup
  Server's reboot waits for its running tasks, its own main packages are protected from removal, and its next major
  is reported. Guest commands say they don't apply. The `.deb` depends on PVE 9, PBS 4 or PMG 9.
- New notification backend `mail` (the local `sendmail`, to `MAIL_TO`): the default on hosts without PVE's
  notification system.
- The check after boot no longer rolls a host back for one of its main services that was already down before the
  upgrade; it reports it (on PVE hosts too), and so does `doctor`.
- A host run that starts right after a boot waits for the main services. One that had not started yet counted as
  switched off, and an update that broke it would not have been rolled back.
- Fixed: with `NOTIFY_STYLE=digest` nothing but failures was ever sent there. Each weekly run sends its message now.

**Cluster**
- Fixed: `doctor` printed a shell error on a cluster without high-availability resources.

**Apps**
- Fixed: a failed Pi-hole update was reported as `updated`. `pihole -up` exits 0 whatever happened, so the versions are
  now read again afterwards: still behind, or no answer, is a failed update (and rolled back).
- Fixed: images that could not be downloaded (a registry's rate limit, a network error) rolled the guest back, which
  restarted it for nothing. The download is now tried three times; if it still fails, nothing is changed (a version pin
  in `.env` goes back), a notice says so, and the next run tries again.
- Fixed: the check after a rollback looked once, right after the boot, and reported `STILL UNHEALTHY` while containers
  were still starting. It now waits like the check after an update (`HEALTH_TIMEOUT`, `RETRY_WAIT`).

**Community scripts**
- Fixed: a community script that installs nothing on purpose counted as a failed update, so the guest was rolled back
  with its OS updates, every night again. That happened when the project holds a new version back or has switched the
  app off, or when the container runs an older Debian than the script wants. The guest is left alone now, and a notice
  repeats the script's reason.
- Fixed: the same rollback when the script itself could not be downloaded.
- Fixed: `HELPER_COOLDOWN_DAYS` set for one guest was ignored when another guest's app was updated first in the same
  run: the scripts of that guest's delay were used for both.
- Fixed: with `HELPER_SOURCE=upstream` an app update ended the guest's part of the run half-way (since 0.1.0). The app
  was not updated, and the health check, the rollback and the guest's line in the report were missing. The default
  (`cooldown`) was not affected.

**Reports**
- If a guest's part of the run ever breaks off half-way, the report says so and names the snapshot to go back to. Until
  now the guest was missing from the report without a word.

**Releases**
- Every release file (tarball, `get.sh`, `.deb`, `SHA256SUMS`) gets a signed build provenance attestation (Sigstore,
  keyless): `gh attestation verify FILE -R zenonymous/pve-patchpilot` shows it was built by the release workflow from
  the tag.
- Fixed: a `.deb` built from source under a strict `umask` had documentation that only root could read, and so other
  bytes than the published one.
- After an upgrade, the listener for the approve buttons runs the new version at once, not only after a reboot.

**Metrics**
- The Prometheus textfile also has, per guest, when it last ended `updated` or `ok`
  (`pve_patchpilot_guest_last_success_timestamp_seconds`, kept while later runs fail: alert on a guest that hasn't been
  updated for a week), and the host run's own result: `pve_patchpilot_host_status`, `_host_pending_updates`,
  `_host_security_updates` and `_host_kernel_outdated`. Before, the host run wrote only its timestamp.
- Fixed: `host_kernel_outdated` was 0 while the newest kernel was held after a failed trial boot.

**Docs**
- The safety model recommended a shared host folder (bind mount) for data that must not be lost, without saying that
  Proxmox VE can't snapshot a container that has one: it gets a backup instead, and no automatic rollback.
- `discover` explains better why a stack made in Portainer is left out: its compose file isn't on the guest's disk.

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
