# pve-patchpilot

**Safety-first unattended updates for Proxmox VE homelabs.** Every night, for each guest: snapshot, update the OS and
the apps inside, health-check, and **roll back automatically** if anything broke. Then one notification with what happened.
Major versions and distribution upgrades are never done automatically; you get told about them instead.

> Status: **0.3.0**, an early release. Developed and run on a single Proxmox VE 9 node with LXC containers
> (Debian, Ubuntu, AlmaLinux, Alpine) and agent-enabled VMs. Expect rough edges; read the [safety model](docs/safety-model.md) first.

## What it does

| | |
|---|---|
| **Snapshot first** | `pct`/`qm snapshot` before every change (vzdump backup if the storage can't snapshot). Retention per guest. |
| **Update** | OS packages (apt, dnf/yum, apk; optional security-only), Docker Compose stacks, version-pinned compose apps (bump `.env` pins within a policy, after a cooldown, with a release-note scan), community helper-script apps (pinned to a commit at least N days old), Pi-hole. |
| **Health check** | Zero-config: any port, service, container or web page that worked before the update and doesn't after. Plus new failed systemd units / crashed OpenRC services, Docker container health, and your own checks (HTTP, TCP, DNS, a command in the guest). |
| **Look again later** | Some updates break hours later: a service that keeps crashing, memory that keeps growing, a log that fills the disk. At 09:30 every guest updated that night is looked at once more. A problem is one message with what is wrong and the command to roll back; nothing is rolled back by itself then, because that would lose the data written since. |
| **Rehearse first** | Opt-in per guest (`REHEARSE=1`): the update is first installed on an instant, offline thin clone of the pre-update snapshot, with no network, no bind mounts and no devices. Only if the clone stays healthy is the real guest updated; if not, the real guest is never touched. |
| **Release upgrades** | `pve-patchpilot release-upgrade <id>` moves a Debian container to the next release: rehearsed on an offline clone first (upgrade, reboot, health check, list of config files with new defaults), then the real guest, with a snapshot and automatic rollback. Never automatic. |
| **Review helper scripts** | Before a community-scripts helper update runs a newer script version, the changes are reviewed: new download hosts, pipes into a shell, hidden code, remote access or destructive commands hold the update until you acknowledge them. A breaking change the project announced for the app holds it too, and the notice has the steps to take first. |
| **Check images first** | Before a Docker container moves to a new image, the image is checked against its compose file: is the program its healthcheck runs still there, does it still run as the same user, are its volumes and ports where the compose file expects them? If not, that service keeps its current image (the rest of the project is updated) and you are told exactly why. |
| **Protect the data** | Data checks (`CANARIES`): counts that must not drop during an update, such as Immich's photos, Pi-hole's blocklists, Jellyfin's library or files in a folder. A "successful" update that loses data is rolled back like any other failure. |
| **Find the culprit** | When an OS update breaks a guest (apt, dnf), it doesn't just give up: it retries with halves of the updates (~8 rounds for 100 packages) until it knows which package did it, installs all the others, and holds that one version back on **every** guest for 14 days or until a newer version appears. One bad package no longer leaves your guests unpatched. |
| **Test guests first** | Optional: tag a guest `patchpilot-test`. It gets its OS updates first; the other guests with the same OS release install a package version once it has run there for 3 days and the guest is still healthy. That catches what no check right after an update can: the service that dies a day later, or the thing only you notice. Security updates don't wait, unless you say so. |
| **Roll back** | Any failed check: `pct rollback` to the pre-update snapshot, restart, check again. The evidence is kept first: a diagnostics bundle (what broke, logs, package diff) and, on LVM-thin, a snapshot of the broken state that `pve-patchpilot inspect` copies into an offline guest for debugging. |
| **Stay safe** | Refuses when the thin pool / zpool is nearly full, skips locked guests, never touches majors or distro releases, reboots cluster nodes one at a time and only with quorum to spare, updates the guests serving your DNS last. |
| **Host** | Weekly `full-upgrade` of the PVE host, reboot only for a new kernel, post-boot verification. Protected PVE packages are never removed. On the default LVM layout and on a ZFS root (booted through `proxmox-boot-tool`) `/` is snapshotted first: if the host isn't healthy after the reboot, or has lost its network, it rolls itself back and holds further host updates. After a one-time `host --setup-kernel-trial` (UEFI, or a ZFS root), a new kernel is booted once first and only becomes the default if the host is healthy on it; a kernel that panics or doesn't boot falls back to the old one by itself. |
| **Watch the setup** | Backups: which guests have one, how old, made by which job, and where data exists in one place only; restore drills prove a backup actually restores and boots (an offline copy, checked against the live guest). Links: config references to LAN addresses that stopped answering, explained (the old address of a guest, a network the host isn't on). Addresses: a guest whose DHCP address moved. Space: what each snapshot really costs, and when the thin pool fills up at the current rate. |
| **Remember** | Each guest's `/etc` and app configs go into a local git repository before and after every update (secrets masked), so "what changed since it last worked, and who changed it" has an answer. |
| **Away mode** | `pve-patchpilot away 2026-12-20..2027-01-04`: security updates only, app and host updates wait, only problems and urgent notices notify; a welcome-back summary when you return. |
| **Show you** | Each guest's Notes in the PVE GUI get a status block (last result, restore point, next run); a `patchpilot-failed` tag marks guests that need a look. Your own notes and tags are kept. |
| **Tell you** | One summary per run, or quiet nights and a weekly digest (problems and urgent notices at once), via ntfy (with the failure details attached, secrets masked), Proxmox's own notification system (mail, Gotify, webhooks, ...) or a JSON webhook. A message the server didn't take is sent again later. Optional dead-man's-switch pings (healthchecks.io, Uptime Kuma). |
| **Ask you** | Whatever waits for your decision (a new major, a script change held for review, a held image, a failed rehearsal) is in one list, `pve-patchpilot held`, and goes ahead with `pve-patchpilot approve ID`, or with the **Approve** button in the ntfy app (signed, single-use commands; the host only reads a command topic, no open port). |

What it will **never** do: upgrade Proxmox VE to a new major, upgrade a guest to a new distribution release, apply an app's
new major version, edit your `docker-compose.yml`, or delete snapshots and backups it did not create.

## Requirements
The full list of what is tested, what should work and what is skipped: [docs/compatibility.md](docs/compatibility.md).

- Proxmox VE 9 (PVE 8 is not supported), single node, or a cluster node in per-node mode ([docs/cluster.md](docs/cluster.md), opt-in), run as root on the host.
- Also on a Proxmox Backup Server 4 or Mail Gateway 9 host, for the host routine only (weekly upgrade, root snapshot,
  kernel trial, check after boot): [docs/operations.md](docs/operations.md#backup-server-and-mail-gateway-hosts).
- Guest storage that can snapshot (LVM-thin, ZFS, Ceph RBD, qcow2); otherwise a vzdump backup is taken (to `VZDUMP_STORAGE`,
  a Proxmox Backup Server storage works) and rollback is manual. That is also so for a container with a shared host
  folder (bind mount), which Proxmox VE can't snapshot. Updates are refused when the storage is nearly full:
  thin pool / zpool limits, and `pvesm status` usage for every other storage type.
- VMs only with the QEMU guest agent enabled and running.
- Host root snapshot + automatic host rollback: root on LVM (the default ext4/xfs install, free space in the volume
  group) or on ZFS (the installer's ZFS option, booted through `proxmox-boot-tool`: UEFI, with or without Secure Boot,
  or legacy BIOS, pool below 90 % full). Kernel trial: UEFI with GRUB on `/boot/efi`, or `proxmox-boot-tool` (systemd-boot or GRUB).
  Both also work with Secure Boot on. Not on Btrfs or on an encrypted ZFS root: there the host is updated and checked after
  the reboot, without automatic rollback. Details: [safety model](docs/safety-model.md#the-host).
- Compose apps: Docker with the compose plugin, or Podman with docker-compose as its compose provider and `podman.socket`
  enabled ([docs/operations.md](docs/operations.md#podman-instead-of-docker)); Quadlet and other auto-update units,
  rootful or rootless, through Podman's own updater (`podman-auto`).
- Guest OS packages via apt, dnf/yum or apk (Debian, Ubuntu, Fedora/RHEL family, Alpine, ...). A guest without one of
  these (Arch, openSUSE, ...) gets a notice that its OS is not updated; snapshots, apps and health checks still run.
  Windows VMs are skipped (Windows Update's job).
- `python3`, `curl`, `bash` (all present on PVE).

## Install
From the apt repository (signed; `apt upgrade` then brings new releases like any other package):
```bash
curl -fsSL https://zenonymous.github.io/pve-patchpilot/apt/pve-patchpilot.gpg -o /usr/share/keyrings/pve-patchpilot.gpg
gpg --show-keys /usr/share/keyrings/pve-patchpilot.gpg   # must be 0280 27B4 42BE 5032 09B5  2A68 E531 3254 E343 43FF
cat >/etc/apt/sources.list.d/pve-patchpilot.sources <<'EOF'
Types: deb
URIs: https://zenonymous.github.io/pve-patchpilot/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/pve-patchpilot.gpg
EOF
apt update && apt install pve-patchpilot      # program to /usr, config to /etc/pve-patchpilot, timers NOT enabled
```
The same public key is in this repository: [packaging/apt/pve-patchpilot.asc](packaging/apt/pve-patchpilot.asc).

Or from a release (verifies the SHA-256 before installing; take the hash from the release notes):
```bash
curl -fsSLO https://github.com/zenonymous/pve-patchpilot/releases/download/v0.3.0/get.sh
less get.sh                       # it runs as root: read it
bash get.sh 0.3.0 --sha256 <hash from the release notes>
```
Or as a Debian package from a release (`apt` handles upgrades and removal; check it against the release's `SHA256SUMS`):
```bash
curl -fsSLO https://github.com/zenonymous/pve-patchpilot/releases/download/v0.3.0/pve-patchpilot_0.3.0_all.deb
apt install ./pve-patchpilot_0.3.0_all.deb    # program to /usr, config to /etc/pve-patchpilot, timers NOT enabled
```
Or from a checkout:
```bash
git clone https://github.com/zenonymous/pve-patchpilot.git && cd pve-patchpilot
./install.sh                      # program to /usr/local, config to /etc/pve-patchpilot, timers installed but NOT enabled
# then, either way:
$EDITOR /etc/pve-patchpilot/pve-patchpilot.conf
pve-patchpilot discover --write   # optional: draft per-guest configs (apps, health checks) into guests.d/, review them
pve-patchpilot doctor            # checks everything and says what to fix
pve-patchpilot guests --dry-run   # what would happen (refreshes package indexes in guests, changes nothing else)
pve-patchpilot host --dry-run
systemctl enable --now pve-patchpilot-guests.timer pve-patchpilot-guests-stopped.timer pve-patchpilot-host.timer
```
Uninstall: `./install.sh --uninstall` (add `--purge` to remove config and state too), or `apt remove pve-patchpilot`
(`apt purge` removes config and state). Snapshots are left alone. Switching from `install.sh` to the package: run
`./install.sh --uninstall` first (config and state are kept), then install the package.

## Commands
```
pve-patchpilot guests [--dry-run] [--guest ID]... [--stopped] [--no-wait] [--simulate-health-failure]
pve-patchpilot host [--dry-run]
pve-patchpilot status                                   last runs, per guest: result + newest restore point
pve-patchpilot rollback ID [SNAPSHOT|BACKUP] [--dry-run] [--yes]
pve-patchpilot second-check [--guest ID]... [--dry-run]            look again at updated guests, hours later
pve-patchpilot inspect ID [FAILED-SNAPSHOT] [--dry-run] [--yes]   copy a failed update's broken state, offline
pve-patchpilot quarantine [list | release NAME[=VERSION]]          updates held back after breaking a guest
pve-patchpilot quarantine add ID NAME[=VERSION]                    hold one back that you found out about yourself
pve-patchpilot held [--all | ID]                                   everything that waits for you, with an ID each; one in full
pve-patchpilot approve ID | snooze ID [DAYS]                       let it go ahead | no reminders for DAYS (7)
pve-patchpilot digest [--preview | --send]                         the weekly digest (NOTIFY_STYLE=digest)
pve-patchpilot listen                                              tap-to-approve buttons (run by its own service)
pve-patchpilot mqtt [--show | --remove]                            results to Home Assistant now (each run does it too)
pve-patchpilot release-upgrade ID [--rehearse-only] [--yes]        Debian container -> next release, rehearsed first
pve-patchpilot doctor [--send-test]                                check the setup, with the fix for each problem
pve-patchpilot doctor --report                                     summary of the setup for bug reports (no names/addresses)
pve-patchpilot backups                                             which guests have a backup, how old, which job
pve-patchpilot restore-drill ID [--backup VOLID] [--keep]          prove a backup restores and boots (offline copy)
pve-patchpilot links [--guest ID] [--dead]                         config references to LAN addresses, dead ones explained
pve-patchpilot space [--guest ID]                                  pool use, trend, what each snapshot really holds
pve-patchpilot history ID [--diff [N]]                             each guest's config over time (who changed what)
pve-patchpilot away FROM..TO | until DATE | status | off          security-only updates while you're away
pve-patchpilot discover [--guest ID]... [--write]
pve-patchpilot recipes                                             the apps it knows, and what it checks for each
pve-patchpilot check-config                                        validate the config files
pve-patchpilot version | help
```
Schedule (systemd timers, all `Persistent=true`): running guests nightly 03:30 (with `SECOND_CHECK=1` a second look at the updated
ones at 09:30; with `UPDATE_DAYS` some of them on certain days only), stopped guests the first Saturday of the month 02:00 (start, update, check, stop again), host Sundays 05:00. All
runs share one lock.

## Configure
- Global: `/etc/pve-patchpilot/pve-patchpilot.conf` (every setting is commented in [the example](etc/pve-patchpilot.conf.example)).
- Per guest: `/etc/pve-patchpilot/guests.d/<vmid>.conf` ([example](etc/guests.d/example.conf)): `MODE`, `APPS`, `CHECKS`, ...
- Config files are parsed, never executed (plain `KEY=value`); `pve-patchpilot check-config` points at any mistake.
- Or just tag guests in the PVE GUI: `patchpilot-exclude`, `patchpilot-notify` (report only), `patchpilot-security`
  (security updates only), `patchpilot-last` (update at the end), `patchpilot-test` (update first; the other guests with
  the same OS get a package version three days later, if this one is still healthy).

Notifications: set `NTFY_URL` (ntfy) and/or `WEBHOOK_URL`; with neither, messages go to **Proxmox's notification system**
(Datacenter → Notifications), so whatever targets you configured there receive them. Matchers can select them with
`match-field exact:type=pve-patchpilot`; failed or rolled-back runs have severity `error`.

## Docs
- [Quickstart](docs/quickstart.md): install, first dry run, one real run, timers on.
- [Notifications](docs/notifications.md): what each message means and what to do about it.
- [Safety model](docs/safety-model.md): exactly when it snapshots, rolls back, reboots, and what a rollback loses.
- [How it works](docs/how-it-works.md): the guest and host pipelines step by step, and the config reference.
- [Operations](docs/operations.md): day-to-day commands, logs, rolling back, troubleshooting.

## Development
```bash
make test     # offline unit tests (PVE tools are stubbed; no root, no network)
make lint     # shellcheck + python syntax
make release-test   # reproducible release build, verifying installer, tamper refusal
```
Releasing: see [docs/releasing.md](docs/releasing.md).
CI runs all three on every push. `tests/e2e.sh` (`make e2e`, root on a PVE node, an hour or more) runs the real pipeline from the
checkout against throwaway guests (Debian, AlmaLinux and Alpine containers, a Debian cloud-image VM with the guest agent,
and a container on a storage without snapshots): forced rollbacks
with identical package sets afterwards, real updates, the stopped-guest flow, the vzdump fallback, `rollback`, retention,
`status`, the zero-config health check, evidence + `inspect`, GUI status, and bisect (a planted bad package among ~96 real
updates must be found, held and quarantined while the rest is installed); it removes everything it created.
Coming from the pre-release `autoupdate` scripts: `tools/migrate-from-autoupdate.sh` (dry run by default).

## License
[GPL-3.0-or-later](LICENSE). Not affiliated with Proxmox Server Solutions GmbH; "Proxmox" is their trademark.
