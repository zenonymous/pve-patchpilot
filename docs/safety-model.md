# Safety model

What pve-patchpilot does to your system, when, and what a rollback costs. If anything here surprises you, don't enable the timers.

## Before touching a guest
A guest is **skipped** (nothing changes) when:
- it is tagged `patchpilot-exclude` or has `MODE=exclude`, is a template, or is locked (backup, migration, snapshot in progress);
- it is a VM without a responding QEMU guest agent;
- a storage pool behind any of its disks is over the limit: LVM-thin data ≥ `THIN_MAX_DATA_PCT` (90) or metadata ≥
  `THIN_MAX_META_PCT` (80), zpool capacity ≥ `ZFS_MAX_CAP_PCT` (85). A snapshot on a full thin pool can take every guest on it down;
- the node is part of a cluster (unless `ALLOW_CLUSTER=1`: per-node mode, [cluster.md](cluster.md)). In that mode HA-managed
  guests are skipped, and a host reboot needs quorum without this node, no HA resource running here (or
  `shutdown_policy=migrate`) and the cluster-wide reboot lock.

`MODE=notify` / `patchpilot-notify` guests are only checked and reported, never changed.

## Snapshot
- Containers: `pct fstrim` first (returns freed blocks to the pool, so the snapshot doesn't pin them), then
  `pct snapshot <id> patchpilot-YYYYMMDD-HHMM`. VMs: `qm snapshot` without RAM state (the agent freezes the filesystems).
- Storage that can't snapshot: a full `vzdump` backup to `VZDUMP_STORAGE` with the notes `pve-patchpilot <name>`. Then
  **automatic rollback is off** for that guest; a failure is reported with the exact restore command. No backup is taken
  when nothing is pending.
- The same goes for a container with a shared host folder (a bind mount such as `mp0: /tank/media,mp=/media`), whatever
  its storage: Proxmox VE can't snapshot such a container. `vzdump` leaves the shared folder out of the backup.
- Retention: `KEEP_SNAPSHOTS` (5) per guest. Only names matching `patchpilot-YYYYMMDD-HHMM` and backups with those notes are
  ever deleted. Your own snapshots and backups are never touched.

## Update
- OS: `apt-get full-upgrade` (keeps existing config files), `dnf upgrade`, `apk upgrade`; `OS_UPDATE=security` limits it to
  security updates. Distribution releases are detected and reported, never applied.
- Apps (only those you list in `APPS`, or that `discover` drafted and you kept): compose pull/up; version pins bumped only
  within the policy (default: same major), only to releases older than `PIN_MIN_AGE_DAYS`, and not when the release notes
  mention compose/env changes or breaking changes until you acknowledge them (`PIN_ACK_<VAR>`); helper-script apps only
  within the same major, run from a community-scripts commit at least `HELPER_COOLDOWN_DAYS` old.
- **Vendor packages stay on their major version** (`VENDOR_MAJOR_GUARD=1`): an update from a vendor's repository
  (Jellyfin, ntfy, Docker, NodeSource, a PPA; not the distribution's own archive) that jumps to a new major version is
  held; the newest version of the current major is installed instead (Jellyfin 10.11.6 -> 10.11.11, not 12.4), and a
  notice says what waits and how to allow it (`PKG_ALLOW_MAJOR`). The same rule as for helper scripts and pins.
- If the guest asks for a reboot (`/var/run/reboot-required`), it is rebooted. Containers that ran before and that nothing
  starts again after a restart (Docker: no restart policy; Podman: no unit for them) are started again by the health
  check, after a rollback too: it was the restart that stopped them, not the update. A notice says which ones, because
  any other restart leaves them down.
- Also not the update's fault, so no reason to roll back: a program that someone had started by hand (in a shell or tmux,
  or a service that is not enabled) and that such a restart ended, and a Docker container that finished its work while
  the update ran. A notice names the first, because it has to be started again.
- **Security radar** (`SECURITY_RADAR=1`): a pinned app whose installed version has a published high or critical
  advisory gets the fixing release without waiting `PIN_MIN_AGE_DAYS` (pin policy and release-note checks still apply).
  Everything else the radar finds (CVEs fixed, advisories, end of life) is reported, never acted on.
- **Updates take effect** (`RESTART_OUTDATED=auto`): services that still run replaced libraries or binaries after the
  update are restarted; if PID 1 or dbus is affected, the guest is rebooted instead, unless something that runs now would
  not come back (a container without a restart policy, a service started by hand): then services only, and the reboot
  is reported. The health check runs after that, so a service that breaks on restart is caught tonight, not at some
  later reboot.
- **Helper-script review** (`HELPER_REVIEW=1`): helper apps run community-scripts code pinned to commits at least
  `HELPER_COOLDOWN_DAYS` old. Before a newer commit runs on a guest, the changes since the commits of that guest's
  last successful run are compared (GitHub compare API; only *added* lines; the old versions of the changed files are
  fetched so a host they already used doesn't count as new). In the app's own script (`ct/<app>.sh`,
  `install/<app>-install.sh`) any finding holds the update; in the shared library (`core`: `lib/`, `misc/`, ...) new
  download hosts are only reported, while piping into a shell from a foreign host, hidden code (decoded and run),
  remote access (`/dev/tcp`, `authorized_keys`, new users) and destructive commands hold it. A held update is not run;
  the notice lists the lines and the exact `HELPER_ACK="..."` to allow it (it names the findings: a new finding needs a new
  ack). A file GitHub sends no diff for (too large, or 300+ files changed) holds too. The first run on a guest records
  the baseline.
- **Breaking changes in the community scripts** (`HELPER_BREAKING=1`): a change the project announced as breaking for an
  app holds that app's update until you approved it. The project's own check lets most of them through with a warning in
  an unattended update, and it looks back 30 days only. The list is used to hold updates, never to run anything; its
  texts are shown with control characters removed and lengths limited.

## Health check and rollback
OS updates are downloaded first, in a step of their own (apt, dnf). If that fails (no connection, a server that no longer
has the file, a full disk), nothing has been installed: the guest stays as it is and running, a notice says why, and the
next run tries again. Only an update that began to install can fail and be rolled back.

After updating, for up to `HEALTH_TIMEOUT` (180 s), then once more after `RETRY_WAIT` (60 s). It fails on:
- a systemd unit that failed and wasn't failed before (OpenRC: a newly crashed service);
- a Docker container that is not running or reports unhealthy (except `DOCKER_HEALTH_IGNORE`);
- any of your `CHECKS` (HTTP status/body, TCP connect, DNS answer, a command inside the guest);
- **anything that worked before the update and doesn't after** (`FINGERPRINT=1`, no configuration needed). Just before
  updating, it records the guest's listening TCP ports, the running services that are enabled at boot (not services started
  on demand by a timer, a socket or D-Bus: those come and go, and a broken one shows up as a failed unit anyway), the running containers, and which reachable ports answer HTTP. A port that stopped listening, a
  service or container that stopped running, or a web port that now gives 5xx or no answer fails the check. New things
  are fine. Exceptions: `FINGERPRINT_IGNORE="port:8080 svc:foo* ctr:bar"`. Not counted: the helper container of a Podman
  pod (`<pod ID>-infra`), which gets a new name each time the pod is created.
- a **data check** (`CANARIES`) whose count dropped more than allowed, to zero, or can't be measured any more
  (measured last, once everything else passed).

Before a Docker container moves to a new image, the **image preflight** (`COMPOSE_PREFLIGHT=1`) compares the new image
with the compose file; a service whose new image wouldn't fit (healthcheck program gone, another user with volumes,
volumes or ports moved) keeps its current container, so there is nothing to roll back. See operations.md.

On failure, before rolling back:
- a **diagnostics bundle** goes to `/var/lib/pve-patchpilot/evidence/<id>-<time>/`: what was lost, the update output,
  the package diff, failed units with their status, journal warnings, Docker status and logs. `KEEP_EVIDENCE` (5) per guest.
- on LVM-thin storage, the **broken state is kept as a snapshot** `patchpilot-failed-<time>` (`KEEP_FAILED`, 1 per
  guest), so you can look at it later: `pve-patchpilot inspect <id>` copies it into a new guest **without network**
  (bind mounts and passed-through devices removed too, tagged so updates never touch it). On ZFS this is skipped:
  ZFS can't roll back past a newer snapshot.

**Finding the culprit (`BISECT=1`, apt and dnf guests, OS updates only):** instead of giving up, it rolls back and
retries with half of the pending updates (exact versions), then a quarter, and so on, each round a rollback plus a health
check. When one update explains the failure, it checks the full update without it; only if *that* is healthy does it keep
the result: everything installed except the culprit, the guest reported as `updated` with `held=`. Up to
`BISECT_MAX_CULPRITS` (2) packages, `BISECT_MAX_ROUNDS` (20) rounds and `BISECT_MAX_MINUTES` (60). If it can't explain
the failure (app updates involved, an interaction of several packages, a failure that isn't package-related), it rolls
back everything as below. Holds are applied for that one run (`apt-mark hold` then `unhold`, or `dnf --exclude`) and
are never left in the guest; your own apt holds are respected.
The culprit's version goes into the **quarantine** (`/var/lib/pve-patchpilot/quarantine.tsv`): every guest holds back
exactly that version for `QUARANTINE_DAYS` (14), or until a newer one appears. `pve-patchpilot quarantine` lists it,
`pve-patchpilot quarantine release <name>` installs it again on the next run.
Not for Alpine (apk has no per-run exclude): those guests are rolled back as below.

**Test guests first (tag `patchpilot-test`, apt and dnf guests):** the health check looks at the first minutes after an
update. With a test guest, the others with the same OS release also wait until it has run a package version for
`TEST_DAYS` (3) and is still healthy. This limits the damage of a bad package to one guest; it can't promise that the
test guest shows the problem. Not covered: security updates (unless `TEST_SECURITY=1`), packages the test guest doesn't
have, and packages that another update needs: they are installed with it. Details: [operations](operations.md#test-guests-first).

**Rehearsal (`REHEARSE=1`, guests on LVM-thin or ZFS with apt/dnf, running guests):** before anything is installed, the real
guest only *downloads* its updates (`apt-get -d`, `dnf --downloadonly`) and pulls new Compose images. After the
pre-update snapshot, a thin clone of that snapshot (LVM-thin snapshot or `zfs clone`) is created as a new, temporary container: no network (so no
duplicate services, alerts or IP clashes), no bind mounts or devices (so no access to your real data), tagged so updates
skip it. The clone boots, its own baseline is taken, the update is installed from the cache offline and the Compose
stacks are started; then the same health checks run (failed units, fingerprint, Compose health; `CHECKS` and web
probes need a network and are skipped). Pass: the clone is removed and the real guest is updated as usual (and still
protected by the snapshot and rollback). Fail: the clone is removed after its evidence is saved, the real guest is
**not changed at all**, and the result is `rehearsal-failed` (high-priority notification, `patchpilot-failed` tag).
Not rehearsed: helper-script apps (they download during the update), stopped guests, VMs, other storage types.

Then: `pct/qm rollback` to the pre-update snapshot, the guest is started again if it was running, and checked again.
The notification says `ROLLED BACK` with the reason and where the evidence is. The snapshot is kept.

**Hours later**, if you turned that on (`SECOND_CHECK=1`), each guest updated that night is looked at once more at 09:30: is all of that still so,
does a service keep crashing, does memory or a disk run full? That check never changes anything. It reports, with the
command to roll back, because by then only you can weigh the update against the data written since. Up to that moment a
problem of this kind goes unnoticed, and afterwards the decision is yours.

**What a rollback loses:** everything written to the guest since the snapshot, which is minutes in an unattended run, but
includes app data: uploads, database writes, logs. If a guest holds data that must never be lost, use `MODE=notify` for
it, or keep that data outside the guest's disks, for example on a network share that is mounted inside the guest. A shared
host folder (bind mount) keeps it out of a rollback too, but then the container gets a backup instead of a snapshot, and
no automatic rollback (see [Snapshot](#snapshot)).

## What it writes to your guests' configuration
- **Snapshots** (above) and nothing else in the guest's disks except the updates themselves.
- **Notes** (`NOTES_STATUS=1`): a status block at the end of the guest's Notes, between two invisible marker lines. Your
  own text outside the block is never changed. Notes are limited to 8 KB; if the block would not fit, it isn't written.
- **Tags** (`TAG_STATUS=1`): `patchpilot-failed` while the last update failed or was rolled back, removed after the next
  good run. Other tags are kept as they are. Writes use the config digest, so a change made at the same moment in the
  GUI is never overwritten.
- Templates, excluded and skipped guests are not touched.

## The host
- Weekly `apt-get full-upgrade`. Aborted if it would remove any of `PROTECTED_HOST_PKGS` (proxmox-ve, pve-manager, ...).
- The packages are downloaded first. If that fails (three tries), nothing has changed: no snapshot, no hold, you're told,
  and the next run tries again.
- Reboot only when a newer kernel was installed (or `/run/reboot-required`), `HOST_REBOOT=1`, and no vzdump is running
  (a running backup is waited for up to an hour; after that the reboot is deferred to the next run, without the root
  snapshot).
  After the reboot a one-shot service checks the running kernel, starts the guests that were running, lists failed units
  and notifies you. It gives a slow start time: up to 3 minutes for the Proxmox services, and 5 for a guest whose storage
  comes from another guest that is still booting. A unit that was failed before the update, or that failed at the previous
  boot too (a network drive whose server starts later, say), is listed but is no reason to roll back. Neither is a job that
  a timer starts (a certificate renewal, a download of virus signatures): it fails for its own reasons, and runs again.
- **The network after a host update.** A new kernel can give the network card another name, or its driver can fail. The
  host and its guests start all the same, but nobody can reach the host any more. So before an update the default router is
  asked for an answer (its hardware address: one that ignores pings counts too). If it gave one, it must do so again after
  the reboot, within 10 minutes (`HOST_NET_WAIT`); otherwise the check after boot has failed. After the rollback it is
  asked once more, and the message says whether the network is back or the update was not the cause.
- **The hardware after a host update.** A new kernel can lose a network card, an NVMe drive or a GPU, often because of a
  driver that was built for the old one. What is there before the update must be there again within 3 minutes after the
  reboot (`HOST_HW_WAIT`): network cards, storage and USB controllers and GPUs, each with a driver; internal disks; and the
  devices the running guests use, such as `/dev/dri/renderD128` or a Zigbee stick. Otherwise the check after boot has
  failed. Anything else that is missing (a USB disk or printer, sound, Wi-Fi) is only mentioned. After a rollback the
  message says whether the hardware is back or the update was not the cause.
- **Guests after a host update without a reboot.** An update of LXC, AppArmor or QEMU can keep every guest from starting, and
  nobody notices: the running ones just keep running, until their next restart. So a throwaway container and a throwaway VM
  are started before such an update and again after it, and removed (only the kinds that run on the host;
  `HOST_GUEST_TEST=0`: no test). The container is 64 MB on the storage of a running one, has no address and contains only the
  host's own shell. The VM has no disk, and the link of its network card is down. If one started before the update and
  doesn't after it, twice, the host is rolled back like after a failed check, and reboots for that. Where it may not
  reboot by itself (`HOST_REBOOT=0`, `HOST_ROLLBACK=0`, a passphrase at boot, a cluster that can't miss it), the root
  snapshot is kept, host updates go on hold and you get the two commands to choose from.
- **Host root snapshot** (`HOST_ROOT_SNAPSHOT=1`, root on a linear LVM volume, as on a default PVE install, with free
  space in its volume group; `/boot` not a separate partition, and no EFI partitions managed by `proxmox-boot-tool`: a
  rollback of `/` would leave the new kernel there without its modules; for the same reason `/usr`, `/etc` and `/var` not
  on file systems of their own: the new programs or apt's list of installed versions would stay behind there): before the
  upgrade, `/` is snapshotted (`pve/pp-root-snap`, min(16 GB, free - 1 GB)) and the EFI partition is backed up. No reboot
  needed: the snapshot is dropped right after the upgrade, once guests have shown that they still start. Reboot: the check after boot (kernel, PVE services, guests
  started, *new* failed units, the hardware, the network, your own `HOST_CHECKS`) decides:
  - fine: the snapshot is dropped;
  - failed (`HOST_ROLLBACK=1`): the EFI partition is restored, the failed boot's journal is saved to the EFI partition,
    the snapshot is merged back and the host reboots into its pre-update state. Then host updates are **on hold**
    until `pve-patchpilot host --release-hold`; the failed boot's log is kept in `/var/lib/pve-patchpilot/evidence/`.
    With legacy BIOS there is no EFI partition in use: the journal waits in a 4 MB volume next to the root
    (`pve/pp-rollback-log`, removed again after that boot). GRUB at the start of the disk stays the updated one; it can
    load the older modules in `/boot/grub` (compared for GRUB 2.06 to 2.14).
    That reboot starts the kernel from before the update (`grub-reboot`). GRUB runs before the merge and still sees the
    updated `/boot`; by itself it would start the new kernel, whose modules the merge then takes away. Should another
    kernel start anyway, the check after boot finds its modules missing and reboots once more, by then from the old `/boot`.
  - a crash or power loss during the upgrade (snapshot, but no reboot check): hold + notification, you decide
    (`--rollback-root` or `--drop-root-snapshot`).
  **What a host rollback loses:** everything written to `/` after the snapshot, which includes `/etc/pve` changes (guest
  configs) and files in `/var/lib/vz` made during the upgrade window (minutes). Guest disks are not on `/` and are not
  touched. Btrfs root: not supported (no snapshot, the upgrade still runs with the post-boot check).
- **Host root snapshot on ZFS root** (`rpool/ROOT/pve-1` on `/`, booted through `proxmox-boot-tool`: UEFI with
  systemd-boot, or GRUB on legacy BIOS and with Secure Boot on, which is what the PVE installer sets up for
  "ZFS (RAID0/1/...)"). The same check after boot decides; what differs:
  - Snapshot: `zfs snapshot rpool/ROOT/pve-1@pve-patchpilot-pre-update`, the **root dataset only**. `rpool/data`
    (guest disks), `rpool/var-lib-vz` (ISOs, templates, backups) and any other dataset are never snapshotted or
    rolled back. A ZFS snapshot reserves no space: it grows with every block the upgrade rewrites, so the pool needs
    `HOST_SNAP_MIN_GB` free and must be below 90 % full. `/boot` lives in the root dataset here, so the snapshot holds
    the pre-update kernels and their modules; the EFI partitions are not backed up (they are rebuilt from `/boot`).
  - Rollback: `/` can't be rolled back while it is mounted, so it happens during the next boot, in the initramfs. The
    pre-update kernel, initrd and `/etc/kernel/cmdline` are copied out of the snapshot (`/.zfs/snapshot/...`) to every
    EFI partition (`\EFI\pp-rollback\`) with a loader entry that boots `root=ZFS=rpool/ROOT/pve-1@pve-patchpilot-pre-update
    rollback=on`; Debian's zfs-initramfs then runs `zfs rollback -Rf` on the dataset before mounting it. That entry is
    booted **once**: through systemd-boot's one-shot variable (`LoaderEntryOneShot`), which the boot loader deletes
    itself before starting it, so a rollback boot that fails can't repeat; a reset boots normally. A flag written
    after the snapshot tells the check after that boot whether `/` really was rolled back. If it was: the entry and
    the snapshot are removed and `proxmox-boot-tool refresh` puts the EFI partitions back in step with the rolled-back
    `/boot` (the upgrade's new kernel disappears from them), then the usual hold. If it wasn't: hold, snapshot kept,
    notification, never armed again by itself.
  - `-R` also destroys snapshots of the root dataset taken *after* ours (only possible in the upgrade window).
  - The failed boot's journal goes to every EFI partition (they are mounted only for that moment) and ends up in
    `/var/lib/pve-patchpilot/evidence/`, as on LVM: the rollback erases the journal on `/`.
  - Legacy BIOS or Secure Boot (GRUB via `proxmox-boot-tool`): the same, with GRUB's own one-time boot instead of systemd-boot's:
    the entry is a marked block in `grub/custom.cfg` on every EFI partition (grub.cfg sources it; `proxmox-boot-tool
    refresh` leaves it alone) and `next_entry` in `grub/grubenv` there selects it; GRUB clears `next_entry` before it
    starts the kernel, so the next boot after that is a normal one. The kernel options are the pre-update kernel's own
    from `grub.cfg` (`/etc/default/grub`), with `root=ZFS=...@pve-patchpilot-pre-update rollback=on`. Verified on
    nested PVE 9.3.1 VMs with SeaBIOS (ZFS RAID0, 2026-12-22; ZFS mirror with two EFI partitions, 2026-12-26):
    `--test-root-snapshot all` ALL PASSED; the same with Secure Boot on (OVMF, Microsoft's keys, 2026-12-24). The rollback
    boots Proxmox's own signed kernel, so Secure Boot accepts it.
  - Not done (no snapshot, logged; the upgrade still runs with the post-boot check): an encrypted root dataset, child
    datasets under the root dataset, a separate `/boot`, `/usr`, `/etc` or `/var`, EFI partitions without room for one
    more kernel + initrd.
  - Verified on a real host (nested PVE 9.3.1 VM, ZFS RAID0, systemd-boot 257 via `proxmox-boot-tool`, one EFI
    partition, 2026-12-20): `--check-root-snapshot`, `--test-root-snapshot all` (ALL PASSED), a real upgrade with a
    new kernel (snapshot dropped after the good boot), a real upgrade whose check failed (rolled back to the
    pre-update kernel and root, hold, notifications), and `--rollback-root` / `--drop-root-snapshot` by hand. A ZFS
    mirror, with an EFI partition on each disk, passed the same self-tests (nested, 2026-12-21).
- **Kernel trial boot** (UEFI, after the one-time `pve-patchpilot host --setup-kernel-trial`): a new kernel is not
  made the default by the upgrade. GRUB keeps booting the last good kernel (`GRUB_DEFAULT=saved`), or the one you pinned
  with `proxmox-boot-tool kernel pin`; the reboot after the upgrade uses the firmware's one-time `BootNext` to start the
  new kernel directly (its EFI stub, copied with its initrd to `\EFI\pp-trial\`). If the check after boot passes, it
  becomes GRUB's default. If it panics (`panic=30` makes it reboot) or hangs and is reset, the firmware boots normally,
  i.e. the old kernel: the new one is held back until a newer one is installed, and you get a notification. This also
  covers a kernel that doesn't boot at all, which the root rollback can't. A kernel that hangs without panicking still
  needs a reset (power button or a watchdog).
  With Secure Boot on, the firmware doesn't start a Proxmox kernel directly, so GRUB does it: while a trial is pending,
  `/boot/grub/custom.cfg` holds an entry for the kernel in `\EFI\pp-trial\`, chosen by a flag in `grubenv` next to it.
  GRUB clears that flag before it starts the kernel, and boots the old kernel if it can't. Afterwards all of it is
  removed; your own lines in `custom.cfg` stay. If you turn Secure Boot on later, run `--remove-kernel-trial` and
  `--setup-kernel-trial` again: until then new kernels are booted without a trial, and the log says so.
- **Kernel trial with `proxmox-boot-tool` + systemd-boot** (ZFS-root installs): the setup adds `panic=30` to
  `/etc/kernel/cmdline` and runs `proxmox-boot-tool refresh`; nothing else is installed. Before the reboot the previous
  kernel is kept as the default with `proxmox-boot-tool kernel pin <previous>` (remembered as pve-patchpilot's own pin:
  it is not mistaken for yours in the reboot decision) and the new kernel's entry is set as systemd-boot's one-shot
  entry (`LoaderEntryOneShot`). Not `kernel pin --next-boot`: that changes the default in `loader.conf` and only a
  service in the booted system reverts it, so a kernel that panics before that would be booted again and again. If the
  check after boot passes, the pin is removed (or the new kernel pinned, when it isn't the newest installed one);
  if the new kernel doesn't come up, the old one stays pinned and the new one is held as above.
  Verified with `--test-kernel-trial` (ALL PASSED, including the deliberately broken trial: panic, back on the default
  after 30 s) and a real upgrade on the host named above.
- **Kernel trial with `proxmox-boot-tool` + GRUB** (ZFS-root installs on legacy BIOS or with
  Secure Boot on): the setup changes nothing on the
  system. The trial entry is a block in `grub/custom.cfg` on every EFI partition: `proxmox-boot-tool`'s copy of the
  new kernel with its own options from `grub.cfg` plus `panic=30`; `next_entry` in `grub/grubenv` boots it once
  (GRUB clears it first). The previous kernel stays the default through a `proxmox-boot-tool kernel pin`, as above.
  Verified with `--test-kernel-trial` on nested PVE 9.3.1 VMs with SeaBIOS (ZFS RAID0, 2026-12-22; ZFS mirror,
  2026-12-26): ALL PASSED, including the broken trial; the same with Secure Boot on (OVMF, 2026-12-24).
  Undo: `pve-patchpilot host --remove-kernel-trial`. Try it: `pve-patchpilot host --check-root-snapshot` (no
  reboot), `--test-root-snapshot all` (3 reboots, unattended, reports the result).
- **Encryption.** Recommended: leave the root unencrypted and encrypt the guest data instead, for example an encrypted
  dataset (`zfs create -o encryption=on -o keyformat=passphrase rpool/enc`) added as a ZFS storage for the guests whose
  data matters, with its key loaded by hand after a boot (`zfs load-key rpool/enc`, then start those guests). The host
  then reboots and rolls back unattended as usual, and the root holds nothing the guests' data doesn't (mind
  `/etc/pve/priv`: storage passwords and API tokens are there). pve-patchpilot handles the locked state: after a host
  reboot, a guest that was running but can't start because its key isn't loaded is reported (with the `zfs load-key`
  to run), not counted as a failed boot, so the host is not rolled back for it; the guest run skips such a guest
  (`status=skipped reason=key-not-loaded`, with a notice); `doctor` lists the datasets whose key isn't loaded.
  Tested with real reboots (nested PVE 9.3.1, ZFS RAID0, an encrypted dataset with a container on it, 2026-12-22): the host
  passes its check after boot, a forced rollback still works, and the guest run and `doctor` name the missing key.
  An encrypted root: no root snapshot or rollback (see above). If it asks for a passphrase at boot (ZFS
  `keylocation=prompt`, or LUKS without a key file in `/etc/crypttab`), the host run **holds the reboot** and tells you
  (an automatic reboot would wait at the prompt), and the self-tests refuse; `ROOT_UNLOCK_UNATTENDED=1` if yours
  unlocks by itself (TPM, Tang/clevis, a key in the initramfs).
- A new Proxmox VE major is reported, never installed.

## Approvals and the phone buttons
Nothing that waits for you (a new major, a script change held for review, a held compose service, a failed rehearsal)
goes ahead without a setting or an approval (`pve-patchpilot approve ID`), and an approval names exactly one item: that
major, those findings, that version. It doesn't start anything: the next run applies it with the same snapshot, checks
and rollback as any update. A quarantined version and the host hold are released on the command line only.

The ntfy buttons (optional) can do two things, approve an item or snooze its reminders, and only for commands this host
signed (HMAC-SHA256, key in `/var/lib/pve-patchpilot/command.key`, never sent anywhere), each valid for 14 days and
usable once. The host only reads the command topic (outbound, no open port). The token in a button can only post to
that topic; a leaked one lets someone post junk there, not approve anything. The listener service runs
`pve-patchpilot approve|snooze ID` and nothing else, with a read-only system except `/var/lib/pve-patchpilot`.

## Dry runs
`--dry-run` changes nothing on the host or in guests, with one exception: guests refresh their package indexes
(`apt-get update`, `dnf check-update`, `apk update`) to count pending updates.

## Undo by hand
`pve-patchpilot rollback <id>` rolls a guest back to its newest pre-update snapshot (or restores the newest backup) after
you type the ID; `--dry-run` shows exactly which commands it would run. Without the tool: `pct listsnapshot <id>`,
`pct rollback <id> patchpilot-YYYYMMDD-HHMM --start 1`. Tag the guest `patchpilot-exclude` to stop the next night's run
from updating it again.
