# Compatibility

What pve-patchpilot supports, what has been tested, and what it refuses or skips.

- ✅ **tested**: covered by `tests/e2e.sh` on a real Proxmox VE host (throwaway guests), or by the built-in self-test
  named in the notes. Unit tests run in CI for everything.
- 🟡 **should work**: the code handles it, but there is no recorded run on a real host yet. A report (working or not)
  is very welcome: see [Reporting your setup](#reporting-your-setup).
- ⚠️ partly / with a manual step · ⛔ not supported, refused or skipped

## Host

| | Status | Notes |
|---|---|---|
| Proxmox VE 9 (Debian trixie) | ✅ tested | developed on it; unit tests run on trixie in CI |
| Proxmox VE 8 (Debian bookworm) | ⛔ not supported | not tested; `doctor` warns, and the `.deb` needs `pve-manager` 9 or later |
| Proxmox Backup Server 4, bare metal or as a VM of its own | ✅ the host routine only (nested PBS 4.2, ext4 on LVM and ZFS RAID0, 2026-12-22: rollback and kernel trial with real reboots; ext4, 2026-12-24: real updates with a new kernel, installed and rolled back) | weekly upgrade, root snapshot + rollback, kernel trial, check after boot (`proxmox-backup`, `proxmox-backup-proxy`); a reboot waits for running tasks (backups into it, verify, GC, sync). No guests; notifications by mail (local `sendmail`), ntfy or webhook. See [operations](operations.md#backup-server-and-mail-gateway-hosts) |
| Proxmox Mail Gateway 9, bare metal or as a VM of its own | ✅ the host routine only (nested PMG 9.1, ext4 on LVM, 2026-12-22 and 24: the same tests) | as above; checked after boot: `pmgproxy`, `pmgdaemon`, `pmgpolicy`, `pmg-smtp-filter`, `postfix`. A PMG cluster: not tested |
| Single node | ✅ tested | |
| Cluster node | 🟡 per-node mode, opt-in (`ALLOW_CLUSTER=1` / `--allow-cluster`) | each node updates itself and its own guests; HA-managed guests are skipped; a reboot needs quorum without the node and a cluster-wide lock, so nodes reboot one at a time. No real-cluster run yet. See [cluster.md](cluster.md) |
| Weekly host `full-upgrade` | ✅ tested: real updates with a new kernel (nested PVE 9.3.1 on ext4, ZFS, and ZFS on legacy BIOS, 2026-12-24; on xfs, 2026-12-25; ext4 and ZFS with Secure Boot on, 2026-12-25; on ext4 with legacy BIOS, 2026-12-26) | tested with a failed download, a failed install, a rollback after the reboot and a good run. Never a PVE major (that is detected and reported) |
| Host root snapshot + automatic rollback | ✅ root on LVM (nested PVE 9.3.1: ext4 install, 2026-12-20; xfs install, 2026-12-25; ext4 install with legacy BIOS, 2026-12-26); ✅ ZFS root with systemd-boot via `proxmox-boot-tool` (nested PVE 9.3.1, ZFS RAID0, one EFI partition, 2026-12-20; ZFS mirror, two EFI partitions, 2026-12-21); ✅ ZFS root, legacy BIOS with GRUB via `proxmox-boot-tool` (nested PVE 9.3.1, ZFS RAID0, 2026-12-22; ZFS mirror, two EFI partitions, 2026-12-26), and with Secure Boot on (2026-12-24); self-test: `host --test-root-snapshot all` | LVM: needs free space in the volume group, no separate `/boot`, `/usr`, `/etc` or `/var`, and no EFI partitions managed by `proxmox-boot-tool`. ZFS: the root dataset only (guest disks and `/var/lib/vz` are untouched), pool below 90 % full; refused with an encrypted root or child datasets under the root. Btrfs root: no snapshot (the upgrade still runs, with the post-boot check, but without automatic rollback) |
| Kernel trial (new kernel booted once first) | ✅ UEFI + GRUB (nested PVE 9.3.1: ext4 install, 2026-12-20; xfs install, 2026-12-25); ✅ systemd-boot via `proxmox-boot-tool` (ZFS-root install, nested PVE 9.3.1, 2026-12-20; ZFS mirror: the one-time entry on both EFI partitions, 2026-12-21); ✅ legacy BIOS with GRUB via `proxmox-boot-tool` (ZFS-root install, nested PVE 9.3.1, 2026-12-22; ZFS mirror, 2026-12-26), and with Secure Boot on (2026-12-24); self-test: `host --test-kernel-trial` | one-time setup: `host --setup-kernel-trial` (with `proxmox-boot-tool` + systemd-boot it adds `panic=30` to `/etc/kernel/cmdline`; with GRUB it changes nothing). Secure Boot on an ext4 root: a one-time GRUB entry instead of the UEFI one. Not available: root on LVM with legacy BIOS (GRUB can't undo a one-time choice there) |

## Guest storage

| | Snapshot + automatic rollback | Pool-full guard | Rehearsal (`REHEARSE=1`) |
|---|---|---|---|
| LVM-thin | ✅ tested | ✅ data + metadata | ✅ tested |
| ZFS (zfspool) | ✅ containers and VMs: e2e on `local-zfs` (nested PVE 9.3.1, 2026-12-20); rollback to the newest restore point only (a PVE limit) | ✅ zpool capacity | ✅ `zfs clone` of the snapshot (e2e `rehearse`) |
| Ceph RBD | 🟡 should work (PVE snapshots) | 🟡 `pvesm status` usage (`STORAGE_MAX_PCT`) | ⛔ |
| qcow2 on directory / NFS / CIFS | ✅ VMs: e2e `qcow2` (nested PVE 9.3.1; directory and NFS 4.2, 2026-12-21; CIFS from a Samba server, 2026-12-25); containers can't snapshot there (vzdump instead) | 🟡 `pvesm status` usage (`STORAGE_MAX_PCT`) | ⛔ |
| Raw on directory, LVM (thick), other non-snapshot storage | ⚠️ vzdump backup to `VZDUMP_STORAGE` instead (a Proxmox Backup Server storage works); rollback is manual (the restore command is reported) | 🟡 `pvesm status` usage (`STORAGE_MAX_PCT`) | ⛔ |
| Containers with a shared host folder (bind mount, `mp0: /host/folder,mp=...`), on any storage | ⚠️ vzdump backup instead, without the shared folder; rollback is manual (Proxmox VE can't snapshot such a container) | as for its storage | ⛔ |

`pve-patchpilot doctor` says per guest whether PVE can snapshot its storage.

## Guests

| | Status | Notes |
|---|---|---|
| Debian, Ubuntu containers (apt) | ✅ tested | security-only mode, bisect of a bad update, quarantine, vendor majors held |
| AlmaLinux / Rocky / Fedora containers (dnf, yum) | ✅ tested (AlmaLinux) | security-only mode where the repos publish advisories |
| Alpine containers (apk, OpenRC) | ✅ tested | no security-only mode (full update instead) |
| Linux VMs with the QEMU guest agent | ✅ tested (Debian) | the agent must be enabled in PVE and running in the VM; VMs without it are skipped |
| Other Linux (Arch, openSUSE, Void, Gentoo, NixOS, ...) | ⚠️ OS not updated | a notice and a `doctor` error say so; snapshots, apps and health checks still run |
| Windows VMs | ⛔ skipped | Windows Update's job; a notice once, tag `patchpilot-exclude` to silence it |
| `release-upgrade` (distribution upgrade) | Debian containers only | never automatic |
| Health: systemd, OpenRC | ✅ | other init systems: only the fingerprint (ports, containers, web) and your `CHECKS` |

## Apps inside guests

| | Status |
|---|---|
| Docker Compose stacks (`compose:<dir>`) | ✅ tested (e2e `docker`) |
| Stacks whose compose file isn't on the guest's own disk, such as those made in Portainer (it keeps them inside its own volume) | ⛔ not updated; `discover` says so |
| Version pins in a compose `.env` (`pin:...`, Immich preset) | ✅ e2e `immich`: Immich 3.3.6 -> 3.4.3 without its machine-learning service (nested PVE 9.3.1, 2026-12-22): update, rollback with the photos intact, unreachable registry. Major versions: never tested, and never automatic |
| community-scripts helper apps (`helper`) | ✅ e2e `helper`: Gotify 3.1.1 -> 3.2.0 (nested PVE 9.3.1, 2026-12-22): update and rollback; 🟡 other scripts: unit-tested against real script formats |
| Pi-hole (`pihole`) | ✅ e2e `pihole`: core 6.6 -> 6.7 (nested PVE 9.3.1, 2026-12-22): update, rollback, a failing `pihole -up`; own DNS records and block rules intact |
| Podman (rootful) with docker-compose as its compose provider and `podman.socket` on | ✅ e2e `podman`: Podman 5.4 in a Debian 13 container (nested PVE 9.3.1, 2026-12-21): discover, update, rollback of an image that exits. Enable `podman-restart.service` and use `restart: always`, or containers stay down after a reboot or rollback |
| Quadlet and `podman generate systemd` units with auto-update (`podman-auto`), rootful and rootless | ✅ Quadlet, rootful and rootless in one Debian 13 container: update, and rollback of a broken image (nested PVE 9.3.1, 2026-12-22); 🟡 `podman generate systemd` units: unit-tested. Rootless in LXC needs [some setup](operations.md) |
| Rootless Podman containers in the health check | failed systemd user units (as `USER:unit`) and running containers (as `USER/NAME`) of users with lingering |
| podman-compose | ⛔ a notice, compose apps skipped |
| Docker without Compose, Snap, Flatpak | ⛔ not handled (OS packages around them are) |

## Notifications

ntfy (also self-hosted), Proxmox VE's own notification system (mail, Gotify, webhooks, ... as configured in PVE), a JSON
webhook, and dead-man's-switch pings (healthchecks.io-style, Uptime Kuma push).

## Reporting your setup

Run `pve-patchpilot doctor --report` and paste its output into an issue. It contains only categories and counts:
versions, boot type, root filesystem type, storage *types*, guest OS families and which features are on. No host or
guest names, IDs, IP addresses, storage names, URLs or tokens. Read it before you paste it anyway.
