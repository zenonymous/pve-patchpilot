# Operations

## Schedule
| unit | when | what |
|---|---|---|
| `pve-patchpilot-guests.timer` | daily 03:30 (+0-30 min) | running guests: snapshot, update, health check, rollback on failure |
| `pve-patchpilot-second-check.timer` | daily 09:30 (+0-15 min) | the guests updated since the last time: a [second look](#the-second-check), with `SECOND_CHECK=1`. Runs along with the nightly timer: nothing else to enable |
| `pve-patchpilot-guests-stopped.timer` | first Saturday of the month 02:00 (+0-15 min) | stopped guests: snapshot, start, update, check, stop |
| `pve-patchpilot-host.timer` | Sunday 05:00 (+0-30 min) | host full-upgrade; reboot only for a new kernel |
| `pve-patchpilot-postboot.service` | after a reboot pve-patchpilot scheduled | checks kernel, restarts guests, notifies |

All runs share `/run/pve-patchpilot.lock`; the host run waits for a guest run to finish. Change times with
`systemctl edit pve-patchpilot-guests.timer` (`[Timer]` / `OnCalendar=`).

## Everyday commands
```bash
pve-patchpilot status                          # what happened, newest restore point per guest, next runs
pve-patchpilot guests --dry-run                # what the next run would do
pve-patchpilot guests --guest 102              # update one guest now (stopped guests: start, update, stop)
pve-patchpilot guests --guest 102 --guest 103  # several guests now (in the usual run order)
pve-patchpilot guests --guest 106 --simulate-health-failure   # real update + forced rollback (to test the safety net)
pve-patchpilot rollback 102 --dry-run          # show the rollback plan
pve-patchpilot rollback 102                    # roll back (asks you to type the ID)
pve-patchpilot second-check --dry-run          # look again at the guests updated last night, without a message
pve-patchpilot second-check --guest 102        # look again at one guest, for example after you repaired it
pve-patchpilot held                            # everything that waits for you, with an ID each
pve-patchpilot approve 3f4d9f                  # let it go ahead with the next run
pve-patchpilot snooze 3f4d9f 14                # no reminders about it for 14 days
pve-patchpilot quarantine                      # package versions held back on all guests after breaking one
pve-patchpilot quarantine release libfoo       # let the next run install it again
pve-patchpilot host --check-root-snapshot      # can the host's / be snapshotted here? (takes + drops one, no reboot)
pve-patchpilot host --release-hold             # host updates paused after a rollback: allow them again
pve-patchpilot host --setup-kernel-trial       # UEFI, or a ZFS root: new kernels get a one-time trial boot first (undo: --remove-kernel-trial)
pve-patchpilot doctor                          # check the whole setup, with fixes (exit 0 ok / 1 warnings / 2 problems)
systemctl list-timers 'pve-patchpilot*'
```

## Excluding or limiting guests
PVE tags (GUI → guest → Tags, or `pct set <id> --tags "existing;patchpilot-exclude"`; note `--tags` replaces the list):
`patchpilot-exclude`, `patchpilot-notify` (report only), `patchpilot-security` (security updates only),
`patchpilot-last` (update after the others). Or per file: `echo 'MODE=exclude' > /etc/pve-patchpilot/guests.d/<id>.conf`.

## Test guests first
Some updates pass every check and still cause trouble a day later. To find that out on one guest instead of all of them,
tag it `patchpilot-test`:
```bash
pct set 105 --tags "web;patchpilot-test"     # --tags replaces the list: name the guest's other tags too
pve-patchpilot doctor                        # shows which guests wait for it, and which have no test guest
```
- The test guest is updated first in each run. The other guests **with the same OS release** (Debian 13, say) install a
  package version once it has run there for `TEST_DAYS` (3) and the test guest is still healthy.
- Every night it is checked against its last healthy night: failed units, services, ports, containers, `CHECKS`. If
  something is gone, you get a message, and what it got in the last three days stays off the other guests until it is
  fixed, and then three days more. Something you removed or switched off yourself doesn't count, nor does a program that
  was started by hand or a container that finished its work. If it is meant to be like that now: `pve-patchpilot approve <ID>`.
- With `SECOND_CHECK=1`, what only [the second check](#the-second-check) can see counts as well: a service that keeps crashing, memory or a disk
  that fills up. Once that is solved, `approve` it, or roll the guest back.
- Only packages the test guest has can be tested, everything else is updated as always. So choose one that has what you
  worry about (Docker, for example); you can have several, also with the same OS.
- **Security updates don't wait.** `TEST_SECURITY=1` makes them wait too.
- Apps have waiting periods of their own (`PIN_MIN_AGE_DAYS`, `HELPER_COOLDOWN_DAYS`). Alpine's packages don't wait, and
  each cluster node looks at its own guests only.

You notice yourself that the test guest has a problem since an update:
```bash
pve-patchpilot quarantine add 105 containerd.io   # hold that package back on all guests (14 days, or until a newer one)
pve-patchpilot rollback 105                       # and undo the update there
```
What waits is in the summary, in the guest's Notes and in `status`: `waits="12 package(s) for test guest CT105, until
2026-12-27"`. To update a guest without waiting: `pve-patchpilot guests --guest 110 --no-wait`; to never let it wait:
`TEST_DAYS=0` in its `guests.d/110.conf`. A package that gets new versions all the time waits twice as long at most.
If the test guest doesn't get an update at all (stopped, or the package is on hold in it), you are told after ten days.

## Updating a guest on certain days only
A guest you want to have time for, such as Immich, can be updated on weekends only. In its `guests.d/102.conf`:
```bash
UPDATE_DAYS="Sat"          # or "Mon-Fri", "Tue,Sat"; for all guests: in pve-patchpilot.conf
```
- It is the day the nightly run starts on. At 03:30, `Sat` is the night from Friday to Saturday.
- On other days nothing is done in that guest. **Security updates and what you approved wait too.** Now instead:
  `pve-patchpilot guests --guest 102`.
- If the host is off or the run fails on that day, the guest waits for the next one. `PATCH_DEBT_DAYS` still warns about
  security updates that a run found and could not install.
- A test guest should be updated every night, or the guests that wait for it wait longer (`doctor` warns).
- The monthly run for stopped guests doesn't look at the day.

`status`, `doctor` and the guest's Notes show its days.

## Home Assistant
pve-patchpilot can show its results in Home Assistant. It needs the MQTT integration and its broker (the Mosquitto add-on,
for example). In `pve-patchpilot.conf`, with a login of its own on the broker:
```bash
MQTT_URL="mqtt://192.0.2.10:1883"
MQTT_USER="patchpilot"
MQTT_PASSWORD='...'
```
```bash
pve-patchpilot mqtt            # send the current state now; from then on each run does it
```
Home Assistant then has a device "Updates <host>" with:
- **Problem**: on while a guest's last update failed or was rolled back, or host updates are on hold; the list is in its
  attributes;
- **Waiting for you**: how much waits for an approval, and what;
- when the guests and the host last ran, how many guests were updated, and the last result of the host and of each guest.

It is one way: nothing can be started or approved from there. If the broker can't be reached, the run goes on and the next
one sends everything again. `mqtt://` is not encrypted, so keep that inside your own network, or use `mqtts://`.
To take it out again: `pve-patchpilot mqtt --remove`, then empty `MQTT_URL`.

## Logs and state
```bash
journalctl -t pve-patchpilot-guests -t pve-patchpilot-host --since today
journalctl -t pve-patchpilot-guests | grep -E 'RESULT|SUMMARY|NOTICE'
```
- `/var/lib/pve-patchpilot/last-run-{guests,stopped-guests,host}.json`: the last full run of each kind.
- `/var/lib/pve-patchpilot/guests/<id>.json`: the last result per guest.
- `/var/lib/pve-patchpilot/second/<id>/`: how the guest was before and after its last update, for the second check;
  `result.json`: what that found.
- `/var/lib/pve-patchpilot/notified.tsv`: when each notify-only item (release upgrade, major version, pool warning) was last sent;
  they repeat at most every `NOTIFY_REPEAT_DAYS`.

## Result statuses
| status | meaning |
|---|---|
| `updated` | something was updated and the health check passed |
| `ok` | nothing to do, health check passed |
| `rolled-back` | the health check failed after updating; the guest is back on its snapshot |
| `failed` | could not snapshot, start, update or roll back; read the reason (and `detail` for the restore command) |
| `skipped` / `excluded` | template, no guest agent, tag or `MODE=exclude` |
| `dry-run` | `--dry-run` |

## Metrics and patch debt
- Prometheus: with `prometheus-node-exporter` installed (its textfile directory exists), every full run writes
  `/var/lib/prometheus/node-exporter/pve-patchpilot.prom` (`METRICS_FILE` to choose another path, `""` to turn it off;
  the host, nightly and stopped-guests runs share it, each replacing only its own series and the guests it reported):
  `pve_patchpilot_last_run_timestamp_seconds{run}`, `pve_patchpilot_run_guests{run,status}`,
  `pve_patchpilot_guest_status{id,kind,name,status}`, `pve_patchpilot_guest_pending_updates{id,name}`,
  `pve_patchpilot_guest_security_updates{id,name}`, `pve_patchpilot_guest_last_success_timestamp_seconds{id,name}`
  (when the guest last ended `updated` or `ok` with no updates missing; kept while later runs fail), `pve_patchpilot_host_status{host,status}`,
  `pve_patchpilot_host_pending_updates{host}`, `pve_patchpilot_host_security_updates{host}`,
  `pve_patchpilot_host_kernel_outdated{host}` (1: running another kernel than the newest installed or the
  one you pinned, also when that newest kernel failed its trial boot and is held),
  `pve_patchpilot_quarantined_packages`, `pve_patchpilot_thin_pool_data_percent{pool}`. Single-guest runs (`--guest`)
  and dry runs don't write it. Useful alerts:
  - `time() - pve_patchpilot_last_run_timestamp_seconds{run="guests"} > 2*86400`: a missed run;
  - `time() - pve_patchpilot_guest_last_success_timestamp_seconds > 7*86400`: a guest that runs every night but hasn't
    been updated successfully for a week, or could not look for its updates;
  - `pve_patchpilot_run_guests{status=~"rolled-back|failed|rehearsal-failed"} > 0`, `pve_patchpilot_host_status{status="failed"} == 1`;
  - `pve_patchpilot_host_kernel_outdated == 1` for more than a few days: a reboot is due, or the newest kernel didn't boot.
- Patch debt: a guest whose security updates keep waiting (notify-only, rolled back, failed, held by a rehearsal, held
  back by the fleet quarantine: `sec_held=` on its result line) gets
  a notice once they have waited `PATCH_DEBT_DAYS` (14). State: `/var/lib/pve-patchpilot/patch-debt.tsv`.
- Address watch (`IP_WATCH=1`): the nightly run records each running guest's address and adds a notice when it
  changed and the guest gets its address by DHCP (or its address mode is unknown, e.g. a VM configured inside the guest).
  A host reboot can hand a DHCP guest a new address, which silently breaks bookmarks and links between services.
  `doctor` lists every DHCP guest and warns for 7 days after an address change. Fix: a fixed address
  (`pct set ID -net0 ...,ip=192.168.0.x/24,gw=...`) or a DHCP reservation. State: `/var/lib/pve-patchpilot/addresses.tsv`.

## Space: what snapshots really cost
`pve-patchpilot space` lists each thin pool's use, its trend and every snapshot by the space **only it** uses (what
deleting it frees; from `thin_ls`, read through a short-lived metadata snapshot of the pool that is always released).
Several snapshots of one disk can share blocks: deleting them together frees more than the sum. Each nightly run
records the pool's use; once there are 5 runs over 5 days, `doctor` shows the trend and the run sends a notice when the
pool is on course to reach `THIN_MAX_DATA_PCT` (when updates stop) within `POOL_FORECAST_DAYS` (21).
`SNAP_BUDGET_GB` (off): per guest, older update snapshots may hold at most this much space alone; the oldest are
dropped first, the newest is always kept, snapshots made by anything else are never touched.

## Vendor packages and major versions
Packages from a vendor's repository (`repo.jellyfin.org`, `archive.ntfy.sh`, `download.docker.com`, NodeSource, PPAs)
are updated within their major version only. When the repository offers a new major, the run installs the newest version
of the current major instead and sends a notice, e.g. *"CT107 jellyfin: jellyfin, jellyfin-server, jellyfin-web
10.11.6 -> 12.4 (from Jellyfin) is a new major version: held, 10.11.11 (same major) installed instead"*. To allow it,
read the vendor's release notes, then `pve-patchpilot approve <ID>` (the notice names it), or add what the notice
suggests to `guests.d/<id>.conf`: `PKG_ALLOW_MAJOR=("jellyfin*=12")` (that major only; `"name"` without `=` allows
every major). The distribution's own
packages are never held (`APT_DISTRO_ORIGINS`: the `o=` field of `apt-cache policy`; `DNF_DISTRO_REPOS`: repo ids).
On apt the choice is a pin file in the guest (`/etc/apt/preferences.d/pve-patchpilot-majors.pref`) that exists only
while the run works on that guest; on dnf the package is excluded and its same-major version installed explicitly.
`VENDOR_MAJOR_GUARD=0` turns it off (globally or per guest).

## Restarts after updates
An update replaces files on disk; running services keep the old code until they restart, so a security fix isn't in
use yet. After each update of a running guest (also on nights with nothing new), services that still map replaced
libraries or binaries are restarted (`RESTART_OUTDATED=auto`). If PID 1 or dbus is affected, or the guest has no
systemd, the guest is rebooted instead (seconds for a container); not if something running now wouldn't come back
after a reboot (a Docker container without a restart policy, a service started by hand): then only the services are
restarted and the result says a reboot is needed. Results show what was done (`restarted=` in the result line, the
guest's Notes). `units`: never reboot; `off`: only report. `doctor` lists what still runs old code, on the host too
(the host is only reported, never restarted).

## Security radar and end of life
Each run checks, per guest:
- **what tonight's update fixes** (`CVE_LOOKUP=osv`): the source packages and versions of the pending updates are looked
  up on OSV.dev (nothing else about the host or guest is sent); the result line says e.g. `fixes="12 CVE(s) (2 high)"`.
  A CVE that CISA lists as actively exploited (KEV) gets its own high-priority notice.
- **open security advisories of the apps** (`SECURITY_RADAR=1`): the GitHub security advisories of pinned apps
  (Immich, `pin:` apps), helper apps (`HELPER_REPO`), Pi-hole (Core/Web/FTL) and vendor packages
  (`ADVISORY_REPOS=("pkg=owner/repo")`; built in: Jellyfin, ntfy, Caddy, Traefik, Grafana, Gitea, Forgejo) are matched
  with the installed version. Each affecting advisory is a notice (repeated weekly). A high or critical one makes the
  fixing release of a pinned app skip `PIN_MIN_AGE_DAYS` (still within the pin policy).
- **end of life** (`EOL_RADAR=1`): the guest's OS release and the runtimes found in it (Node.js, PostgreSQL, also inside
  Docker containers, MariaDB, Redis, PHP, Docker Engine), and the host's Proxmox VE and Debian, against endoflife.date.
  Past its end -> a monthly notice; within 90 days -> a notice. The guest's Notes and `doctor` show both.
- **no security repository** (`SECURITY_REPO_CHECK=1`): a Debian or Ubuntu guest (or the host) whose apt sources have no
  security repository for the running release looks up to date while it gets no security fixes. Also found: one left at
  the previous release after an upgrade, and one whose package list was never downloaded. A monthly notice says which
  line to add; pve-patchpilot never edits apt sources. Testing and sid are not checked. If your security updates come from
  a mirror under another suite name, set `SECURITY_REPO_CHECK=0` for that guest.
Downloads are cached in `/var/lib/pve-patchpilot/radar` (a day for advisories and KEV, a week for end-of-life data); with
no network the cache is used, without a cache the check is skipped.

## Docker image preflight
Between `docker compose pull` and `up`, each service whose image changed is compared with its new image
(`COMPOSE_PREFLIGHT=1`). A service is **held** (keeps its current container; the others are updated) when its
healthcheck runs a program the old image had and the new one hasn't, when the image runs as another user and the
service has volumes, when a path it mounts is no longer the image's volume, or when a port it publishes is no longer
exposed. Reported only: another base system (e.g. a move to distroless), no shell any more, a new entrypoint.
A held service gets one notice with the reason and how to accept it (`pve-patchpilot approve <ID>`, or
`COMPOSE_PREFLIGHT_ACK="svc@<image-id>"` in `guests.d/ID.conf`); fixing the compose file (e.g. a healthcheck that works
with the new image) also clears it.

## A waiting period for Docker images
Tags such as `latest` get a new image as soon as it is published, broken ones too. With `IMAGE_MIN_AGE_DAYS=3` (globally or
per guest; 0 = off, the default) a service of a `compose:` app keeps its current image until the new one was first seen 3
days ago.
- The image must stay the same that long: a corrected image that replaces it starts the wait again. A tag that changes all
  the time is updated after 14 days at the latest.
- The age counts from the first run that saw the image, not from the date inside it (often missing or fixed).
- Services of one project that use different images may be updated on different nights.
- **Security fixes in images wait too.** Keep it short, and set 0 for apps that are open to the internet.
- To update one app now: `docker compose up -d` in its folder; the new image is already downloaded. For the same reason
  any `docker compose up -d` by hand ends the wait.
- Pinned apps (`pin:`, `immich:`) have `PIN_MIN_AGE_DAYS` for their releases; the other images in their project follow this
  setting. Podman's own updater (`podman-auto`) has no waiting period.
- With `REHEARSE=1`, only the OS update is rehearsed while this is on.

## Podman instead of Docker

Compose apps (`compose:`, `pin:`, `immich:`) also work in guests that run **Podman** (rootful) instead of Docker. The
scripts pve-patchpilot runs in a guest are written for the docker CLI; in a guest with Podman and no usable Docker it
puts a `docker` that runs `podman` first on PATH (in `/run`, never part of a snapshot) and points `DOCKER_HOST` at
Podman's API socket. That needs **docker-compose as Podman's compose provider** and the socket switched on:

```bash
# in the guest (Fedora/Alma/Rocky: dnf; Debian/Ubuntu: apt install docker-compose or the docker-compose-plugin)
dnf install docker-compose
systemctl enable --now podman.socket
systemctl enable podman-restart.service     # containers come back after a reboot (and after a rollback)
```

Unlike Docker, Podman has no daemon that restarts containers at boot: only `podman-restart.service` does, and only
those with `restart: always` (Podman 5.4; `unless-stopped` and `on-failure` containers stay down). A rollback restarts
the guest, and so may an update that leaves old code running (`RESTART_OUTDATED=auto`): pve-patchpilot skips that
reboot (restarts services instead, and reports it) when a running container would not come back, and `discover`
says when `podman-restart.service` is off. Use `restart: always` for apps that must survive a reboot.

`podman-compose` is not enough: it lacks `compose ls`, `ps -a`, `pull -q` and `config --format json`, which project
discovery, the image preflight and old-image cleanup rely on. A guest using it gets a notice and its compose apps are
skipped (the OS update still runs); `doctor` and `discover` say what to install.

**Quadlet and `podman auto-update`** (`APPS=("podman-auto")`): for containers that are systemd units (Quadlet
`.container` files, or `podman generate systemd`) with auto-update turned on, pve-patchpilot runs Podman's own updater
inside its snapshot and health check, instead of Podman's daily timer outside them:

```ini
# /etc/containers/systemd/web.container (rootful) or ~/.config/containers/systemd/web.container (rootless)
[Container]
Image=docker.io/library/nginx:stable
AutoUpdate=registry
```

Rootless Podman in an LXC container needs `/dev/net/tun` for its network: `pct set ID --dev0
path=/dev/net/tun,mode=0666`, then restart the container. An unprivileged container also has only 65536 user IDs, too few
for a rootless user to unpack images with files owned by `nobody` (65534): "potentially insufficient UIDs or GIDs". Give
the container a larger ID range (`lxc.idmap`), or set `ignore_chown_errors = "true"` for the storage driver in that
user's `storage.conf` (all files then belong to the user).

Rootless containers belong to a user with lingering (`loginctl enable-linger alice`, so they run without a login);
pve-patchpilot asks root and every such user, each as itself. `podman-auto:alice` limits it to the users named (`root`
= the rootful containers). The plan (dry run, notify-only) lists the containers with a newer image; the real run lets
Podman pull, restart each unit and put back the old image if the unit doesn't come up, and treats that as a failed
update (the guest's snapshot is rolled back). Turn off `podman-auto-update.timer` (`systemctl disable --now
podman-auto-update.timer`, rootless: `systemctl --user -M alice@ disable --now podman-auto-update.timer`), or it keeps
updating outside the snapshot: a notice reminds you. Rootless containers and failed user units are part of the
health check for every guest, with or without `podman-auto`.

## Backup Server and Mail Gateway hosts
pve-patchpilot also runs on a Proxmox Backup Server 4 or Mail Gateway 9 host: bare metal, or a VM of its own that you
want treated like a host (a PBS/PMG that runs as a guest on your PVE host is already updated as a guest). There it does
the host routine only, since there are no guests: the weekly `full-upgrade`, the root snapshot with automatic rollback
(LVM or ZFS root, as on PVE), the kernel trial, and the check after the reboot. Install it the same way (the `.deb`
accepts either product) and enable only the host timer:

```bash
apt install pve-patchpilot      # from the apt repository (README), or ./install.sh
pve-patchpilot doctor
pve-patchpilot host --dry-run
systemctl enable --now pve-patchpilot-host.timer
```

What differs from a PVE host:
- **Checked after boot:** Backup Server: `proxmox-backup` and `proxmox-backup-proxy`; Mail Gateway: `pmgproxy`,
  `pmgdaemon`, `pmgpolicy`, `pmg-smtp-filter` and `postfix`; plus, as everywhere, no new failed units and the network. A service that was
  already down before the upgrade is reported, but is no reason to roll back; one that is still starting gets 3 minutes.
  A failed job with a timer is no reason either, such as the Mail Gateway's download of virus signatures
  (`clamav-freshclam-once.service`), which also runs at every boot: the server it asks may be down.
- **Reboots wait** on a Backup Server while tasks run (a backup into it, verify, garbage collection, sync), up to
  `REBOOT_BUSY_WAIT_MIN`, then the reboot moves to the next run. A Mail Gateway reboots right away (mail waits in the
  sending servers' queues and in its own, which survives the reboot).
- **Never removed:** a `full-upgrade` that would remove `proxmox-backup-server` / `proxmox-backup` or `pmg-api` /
  `proxmox-mailgateway` / `postfix` is refused (`PROTECTED_HOST_PKGS`, unless you set your own).
- **New majors** (PBS 5, PMG 10) are reported with `pbs4to5` / `pmg9to10`, never installed.
- **Notifications:** there is no PVE notification system, so without `NTFY_URL` or `WEBHOOK_URL` messages go by mail
  through the local `sendmail` to `MAIL_TO` (default `root`; check where root's mail goes in `/etc/aliases`).
  `NOTIFY_STYLE=digest` changes nothing here: it is one message a week anyway.
- Guest commands (`guests`, `rollback`, `discover`, ...) say they don't apply; `guests` exits 0 so a leftover guest timer
  is harmless.

## Your own checks of the host (HOST_CHECKS)
Checks in `pve-patchpilot.conf` that say whether the host still does its job after an update, for example whether the
NAS is mounted:

    HOST_CHECKS=("mount:/mnt/nas" "tcp:192.0.2.10:445" 'cmd:systemctl is-active --quiet smbd')

Kinds: `mount:/path` (mounted and answering), `http(s)://url|text`, `tcp:host:port`, `dns:server:name`, and `cmd:command`
(exit code 0 within 30 seconds).
- They are measured before the update and again after its reboot, once the guests are started. One that worked before and
  still fails after `HOST_CHECK_WAIT` (180) seconds counts like a Proxmox service that is down: the host is rolled back
  if it has a root snapshot (`HOST_ROLLBACK=1`), updates go on hold, and you are notified.
- One that already failed before the update is reported and never causes a rollback.
- **Choose checks that only this host can break.** A NAS that happens to be off after the reboot looks the same as a
  broken mount, and rolls the host back.
- `cmd:` runs as root on the host. It is refused when anyone but root can write the config file or its folder.
- They are only used around a reboot by pve-patchpilot: an update without a reboot has no check, nor a reboot by hand.
`pve-patchpilot doctor` runs them all and shows the result.

## When the host comes back without network
If the default router answered before a host update and doesn't after its reboot, the host is rolled back like after any
other failed check, and updates go on hold. The message says what was wrong, for example `no answer from the router
192.0.2.1 (vmbr0), network card enp1s0 is gone, new network card: enp2s0`, and whether the network works again now.
- **The card had another name:** pin the names, reboot at a moment that suits you, then release the hold. Proxmox VE:
  `pve-network-interface-pinning generate`; Backup Server and Mail Gateway: `proxmox-network-interface-pinning generate`.
- **The card has no link, or the router doesn't answer after the rollback either:** look at the cable, the switch and the
  router. The update was probably fine: `pve-patchpilot host --release-hold`.
- The router gets 10 minutes (`HOST_NET_WAIT=600`), so that one that restarts at the same moment, or that runs as a guest
  on this host, doesn't undo a good update. If yours is often off longer than that, raise it, or set `0` for no check.
  A router that is a guest on encrypted storage and waits for its key after a reboot is not waited for.
- It is only checked around a reboot by pve-patchpilot, and only if the router answered before the update. Whether it
  does now: `pve-patchpilot doctor`.

## When hardware is missing after a host update
A disk, network card or GPU that was there before a host update and isn't after its reboot, or has no driver any more, is
like any other failed check: the host is rolled back and updates go on hold. The message names it, for example
`hardware: VGA compatible controller NVIDIA AD107 has no driver any more (before: nvidia)`, and says whether it is back now.
- **Back after the rollback:** the update broke it. With a driver of your own (DKMS) look whether it supports the new kernel
  and whether that kernel's headers are installed (`proxmox-default-headers`); otherwise wait for a newer kernel. Then
  `pve-patchpilot host --release-hold`.
- **Still missing:** the update was probably fine; look at the device, its cable and its power.
- **You took it out yourself, or switched its driver off,** between the start of the update and the reboot: release the hold.
  A driver that is blacklisted in `/etc/modprobe.d` is only mentioned.
- What is compared now: `pve-patchpilot doctor`. No hardware check: `HOST_HW_WAIT=0`.

## When guests can't start after a host update
`guests can't start after the update` means: a throwaway container or VM that started just before the update doesn't start
after it. Your running guests keep running, but would not come back after a restart.
- **Rolled back by itself:** nothing to repair. Updates are on hold; a later version of the package probably fixes it. Try
  again with `pve-patchpilot host --release-hold`.
- **On hold, not rolled back:** the host may not reboot by itself. Don't restart guests. Go back with
  `pve-patchpilot host --rollback-root` (this reboots), or keep the update with `--drop-root-snapshot` once you have fixed it.
- The task list in the GUI shows these guests, `pve-patchpilot-start-test`, for a few seconds around every host update. No such
  test: `HOST_GUEST_TEST=0`.

## Apps it knows (recipes)
For some apps pve-patchpilot knows what healthy means, and which data must not get less: see `pve-patchpilot recipes`. It
recognises them in a guest by themselves (a container's image, a running service), without settings. Around an update it then
checks for example that Immich answers, and that no photos, albums or users are gone; otherwise the guest is rolled back.
- Your own `CHECKS` and `CANARIES` for a guest come first; a recipe only fills in the one you left empty.
- What fails or can't be counted before the update doesn't count after it, so a recipe that doesn't fit your setup does no
  harm. The log of the night says which recipe was used: `recipe: Immich (health checks: 1, data checks: 3)`.
- They only say how an app is checked. What is updated is still up to `APPS`.
- Off for all guests or one: `RECIPES=0`.

## Data checks (CANARIES)
Counts that must not drop during an update, measured before the update and after the health check passed. A drop of
more than `CANARY_MAX_DROP_PCT` (5; per check `NAME|SPEC|PCT`), any drop to zero, or a check that worked before and
can't be measured after fails the update: rollback, like any other failed check. Growth is always fine; a check that
can't be measured before the update is skipped and sends a notice (it protects nothing until it is fixed). A `cmd:`
command may contain shell pipes: `|` only separates a NAME without `:` in front and a number at the end.
`discover` suggests them for Immich and Pi-hole. Without any, a recipe (see above) may count for you.

## Commands before and after an update
Two settings in `guests.d/<id>.conf`, each one shell command that runs as root **inside the guest**, never on the host:

    PRE_UPDATE='pg_dumpall -U postgres > /var/backups/before-update.sql'
    POST_UPDATE='systemctl start myapp'

- `PRE_UPDATE` runs before the restore point is made, so a dump it writes is still there after a rollback. If it fails or
  takes longer than `GUEST_CMD_TIMEOUT`, the guest is **not updated** and the run reports it as failed. (A guest that was
  stopped is started from its restore point, so there a rollback removes the dump too.)
- `POST_UPDATE` runs before the health check. It also runs after a failed `PRE_UPDATE`, a failed update and a rollback
  (also `pve-patchpilot rollback`), so
  it can undo what `PRE_UPDATE` did, such as maintenance mode. During a bisect it runs once per round, so it must be safe to
  repeat. If it fails you get a notice; the health check decides about the update.
- Both run only when there may be something to do: package updates are pending, or the guest has `APPS` (those are looked
  up during the update, so with `APPS` set the commands run every night).
- Dry runs, notify-only guests and `release-upgrade` don't run them. For several commands use `&&`, or a script in the guest.
- With `REHEARSE=1`, `POST_UPDATE` also runs in the rehearsal clone, which has no network.
- If the host itself goes down in the middle of an update, `POST_UPDATE` doesn't run.

## Broken links between services
`pve-patchpilot links` reads each running guest's config files and tries every LAN address they point at from inside
that guest. Dead ones are explained: the old address of a guest (from the address watch), a network this host isn't on
(renumbered?), a guest that doesn't answer on that port, a name that doesn't resolve. Only file, line, setting name and
`scheme://host:port` are shown or stored, never the line itself (it may hold a password). The nightly run
(`LINK_CHECK=1`) sends a notice for each link that is dead now and wasn't last time; `LINK_IGNORE` leaves files or
targets out (`LINK_IGNORE` and `LINK_PATHS` work globally and per guest in `guests.d/ID.conf`).

## Disk space inside guests
Each run measures the guest's own filesystems (`df` inside the guest; Docker layers, memory filesystems and network
shares left out). At `GUEST_DISK_WARN_PCT` (90) you get a notice with the command to see what grew and the one to grow
the disk; from 98% it is urgent (sent at once, also in digest mode). Nothing is refused: a full disk isn't caused by an
update, and a failed update is still rolled back. `doctor` shows the last measurement. Per guest in `guests.d/ID.conf`
(`GUEST_DISK_WARN_PCT=0` = off). Containers: `pct resize ID rootfs +8G` works online; disks can't be shrunk.

## Services that were already down
The health check only fails an update for what the update broke: a unit that had failed before is left out. It is
still down, so it gets a notice (repeated weekly while it stays failed) with the commands to look at it. A unit you
know about: `FAILED_UNITS_IGNORE="name.service other-*"` (globally or in `guests.d/ID.conf`), or disable it in the guest.

## Config history
Every run copies each guest's `/etc` and app config files into `/var/lib/pve-patchpilot/history` (a local git repository,
0700, never pushed) before and after the update (`HISTORY=1`). Before copying, the values of password/token/key-like
settings, passwords in URLs and private keys are replaced by `<masked:xxxxxxxx>` (an HMAC with a key only this host has:
a changed secret still shows as a change); `/etc/shadow`, SSH host keys, private keys and databases are never copied.
`pve-patchpilot history ID` lists the commits ("changed since the last run (by someone or something else)" vs "after
the update run"); `--diff [N]` shows one. A failed update's evidence lists what changed since the last run.

## Backups and restore drills
`pve-patchpilot backups` (and `doctor`) show for every guest its newest backup, its age, the job that covers it and
where data exists in one place only. `pve-patchpilot restore-drill ID` restores the newest backup as an offline guest
(no network, no bind mounts or devices, not started at boot), boots it and compares it with the live guest: PASS,
PARTIAL (boots, something missing: listed) or FAIL; then it is destroyed (`--keep` leaves it). It refuses when the
restore would push the thin pool past `THIN_MAX_DATA_PCT`. `RESTORE_DRILL=1` drills every guest monthly (backups up to
`RESTORE_DRILL_MAX_GB`) after the stopped-guest run and sends one report.

**Backup gate** (`BACKUP_GATE_DAYS=N`, off by default; globally or per guest in `guests.d/ID.conf`): a guest is only
updated when it has a backup at most N days old, made by a backup job or by hand (pve-patchpilot's own pre-update
backups don't count), that did not fail verification on a Proxmox Backup Server. Otherwise it is skipped with a
notice that says why (no backup, the newest is from DATE, every recent one failed verification); the first run after
a good backup updates it. `BACKUP_GATE_VERIFIED=1` also requires that backup to have **passed** verification, which
only a Proxmox Backup Server does (set up a verify job there). `doctor` lists the guests the gate would stop tonight;
`pve-patchpilot backups` marks verified backups and warns about failed ones. Notify-only guests are not gated (they
aren't changed). Typical: nightly backups at 01:00, updates at 03:00, `BACKUP_GATE_DAYS=1`.
Tested against a real Backup Server (4.2, nested): no backup, not verified yet, verified, and damaged backups.

## Away mode
`pve-patchpilot away 2026-12-20..2027-01-04` (or `away until 2027-01-04`; the second date is the day you're back):
guests get security updates only (apt, dnf; apk guests wait), app updates are worked out but wait, host runs are
skipped, and only problems and urgent notices (an actively exploited CVE, a critical advisory) notify. The first run on the day you're back sends a welcome-back summary first: what was
installed, what went wrong, what waits. `away status` shows it so far; `away off` ends it early.

## Notifications
- `NTFY_URL` (+ `NTFY_TOKEN`): ntfy with priority and tags.
- `WEBHOOK_URL` (+ `WEBHOOK_AUTH_HEADER`): JSON `{"title","message","priority","severity","tags","host"}`.
- Neither set (or `NOTIFY_BACKENDS=pve`): Proxmox's notification system. Templates live in
  `/etc/pve/notification-templates/default/pve-patchpilot-{subject,body}.txt.hbs` (created on first use, never overwritten).
- Dead-man's switch: `PING_URL` (nightly), `PING_URL_STOPPED` (monthly), `PING_URL_HOST` (weekly): a healthchecks.io-style
  URL or an Uptime Kuma push URL. A missed run then alerts you, which a notification alone can't.
- **Quiet nights, weekly digest** (`NOTIFY_STYLE=digest`, `DIGEST_DAY=Sun`): a run notifies only when something needs
  you now: an update failed or was rolled back, a rehearsal held one, an urgent notice (tonight's update fixes an actively
  exploited CVE; a critical advisory), a host problem. Everything else is collected and sent once a week: what was
  updated (packages, app versions), what waits for you (what `held` lists, each with the ID to approve it; approved
  and snoozed items left out), CVEs fixed, restarts, open advisories, end of life, the host's runs, notices. `pve-patchpilot digest` shows what the next one would say; `--send` sends it now.
  `NOTIFY_STYLE=nightly` (default): a summary after every run, as before.
- **Details attached** (`NOTIFY_ATTACH=1`, ntfy): a notification about a failed, rolled-back or held update carries
  `details.txt`, readable on the phone (ntfy's iOS/Android apps): the reason, failed units with their status, the end of
  the journal, containers that stopped with their logs, which packages the update changed, the end of the update output.
  It is shortened (the full evidence stays in `/var/lib/pve-patchpilot/evidence/`) and masked like the config history:
  values of password/token/key settings, `key=value` secrets anywhere in a line, passwords in URLs and Bearer/Basic
  credentials become `<masked:...>`. The ntfy server must allow attachments: `base-url` and `attachment-cache-dir` set in its
  `server.yml` (sizes: `attachment-file-size-limit`, `attachment-total-size-limit`); a server that refuses gets the
  plain message instead. ntfy serves an attachment to anyone who has its link until it expires (`attachment-expiry-duration`, 3h by
  default): keep the topic private, or set `NOTIFY_ATTACH=0`.
- **Outbox**: a notification ntfy or the webhook didn't accept (server down, network) is kept in
  `/var/lib/pve-patchpilot/outbox` and sent with the next run, marked "(delayed from ...)". If messages keep failing for
  `NOTIFY_FALLBACK_HOURS` (12) and `NOTIFY_FALLBACK_URL` is set (e.g. `https://ntfy.sh/<long random topic>` you subscribe
  to), one alert without any details goes there: how many notifications wait since when. `doctor` shows the outbox.

## Uptime Kuma: no alerts during updates
With `KUMA_URL` and a login in `pve-patchpilot.conf`, monitors are in maintenance while their guest is updated:

    KUMA_URL="http://192.0.2.10:3001"        # pve-patchpilot.conf
    KUMA_USER="admin"
    KUMA_PASSWORD='...'
    KUMA_HOST_MONITORS=("Homelab")           # while the host reboots
    KUMA_MONITORS=("Jellyfin" "Media")       # guests.d/<id>.conf

- Names are the exact names of monitors or groups; a group covers everything in it.
- It is a maintenance window, not a pause: the window is closed after the update and otherwise ends by itself after
  `KUMA_WINDOW_MIN` (120) minutes, also if the host crashes. An app that is still down when it closes raises its alert.
- If Kuma can't be reached, the update goes on and the log says so. `pve-patchpilot doctor` tests the login and the names.
- With two-factor login, set `KUMA_TOKEN` instead: log in to Kuma in a browser with "Remember me", then copy `token` from
  the site's local storage (developer tools). It gives full access to Kuma, like the password, until that changes.
- Guests that were stopped get no window. Tested with Uptime Kuma 1.23 and 2.x; Kuma has no official API for this, so a
  later version may need a change here.

## Held items and approvals
Some updates wait for you on purpose: a vendor package's new major version, community-scripts changes held for review, a
breaking change the community scripts announced for an app,
a helper app's new major, a pinned app whose release notes need a look or whose new release is beyond its pin policy, a
compose service kept on its image by the preflight, an update that broke its rehearsal, a version quarantined after it
broke a guest, host updates paused after a rollback. Each notice says how to let it through; `held` lists them all:
```bash
pve-patchpilot held              # what waits, with an ID each (--all: snoozed ones too); `status` counts them
pve-patchpilot held 3f4d9f       # everything about one of them, such as the steps to take before you approve it
pve-patchpilot approve 3f4d9f    # let it go ahead with the next run (or now: pve-patchpilot guests --guest <id>)
pve-patchpilot snooze 3f4d9f     # no reminders about it for 7 days (snooze ID DAYS: 1-90); it stays listed
```
An approval is the same as the matching setting (`PKG_ALLOW_MAJOR`, `HELPER_ACK`, `PIN_ACK_*`, `COMPOSE_PREFLIGHT_ACK`)
and lets exactly that item through: that major, those findings, that version. It is kept in
`/var/lib/pve-patchpilot/approved.tsv`, not in your config; the settings keep working. The run that applies it still
snapshots, checks and rolls back as always. A pinned app approved past its policy can still stop at release notes that
need a look (a second approval). Approving a failed rehearsal lets the next run update without one, once. A quarantined
version is released early (as `quarantine release`) and the host hold lifted (as `host --release-hold`): those two only
on the command line, because both mean "look at what broke first". An item leaves the list once nothing waits any more.

### Tap-to-approve buttons (ntfy)
With `NTFY_COMMAND_TOPIC` and `NTFY_BUTTON_TOKEN` set and `pve-patchpilot-listen.service` running, each new waiting
item comes as its own message with **Approve** and **Snooze 7 days** buttons (`NOTIFY_STYLE=digest`: every waiting
item, together with the weekly digest; away mode: none). How it works:
- A button posts a command to the command topic, e.g. `pp1 approve 3f4d9f <expires> <nonce> <signature>`. This host
  signs each one with a key that never leaves it (`/var/lib/pve-patchpilot/command.key`); it expires after 14 days and
  works once.
- `pve-patchpilot listen` (the service) follows the command topic, outbound only (no port opens on the host), checks
  signature, expiry and that the command wasn't used before, and runs `pve-patchpilot approve|snooze ID --via phone`;
  nothing else. A short confirmation follows.
- The button token inside the message may only post to the command topic. Someone who can read your notifications
  could post junk there, which the listener ignores; a command it accepts can only come from this host.
- Buttons work while the phone reaches the ntfy server (home network or VPN), like opening the message itself.

Setup on the ntfy server, once (`pve-host` stands for the user whose token is `NTFY_TOKEN`):
```bash
ntfy user add --role=user pp-buttons                        # a user only for the buttons
ntfy access pp-buttons pp-cmd-<random> write-only           # it may only post commands
ntfy access pve-host pp-cmd-<random> read-only              # the host may read them
ntfy token add --label "pve-patchpilot buttons" pp-buttons  # -> NTFY_BUTTON_TOKEN
```
Then `NTFY_COMMAND_TOPIC="pp-cmd-<random>"` and `NTFY_BUTTON_TOKEN="tk_..."` in `pve-patchpilot.conf`
(`NTFY_LISTEN_TOKEN` if the host should read with another token than `NTFY_TOKEN`) and
`systemctl enable --now pve-patchpilot-listen.service`. `doctor` checks that the host can read the topic and that the
listener runs; `journalctl -u pve-patchpilot-listen` shows each command and what became of it.

## Release upgrades (Debian containers)
```bash
pve-patchpilot release-upgrade 101 --rehearse-only   # rehearsal on an offline clone; the guest is not changed
pve-patchpilot release-upgrade 101                   # rehearsal, then the real upgrade (asks for the ID)
```
The guest only downloads the new packages; a snapshot `patchpilot-pre-<release>-<date>` is taken; a thin clone of it
(no network, no bind mounts) upgrades, reboots and is health-checked. The result lists config files where Debian ships
new defaults (`*.dpkg-dist`, with diffs; your versions are kept). After a passed rehearsal the real guest gets the same
upgrade, a reboot and the full health check; on failure it is rolled back to the snapshot. The snapshot is kept until
you delete it (`pct delsnapshot <id> <name>`). Details: `/var/lib/pve-patchpilot/evidence/release-*`.

## Helper scripts held for review
The notice lists the changed lines and ends with `HELPER_ACK="pro0123456789 cor0123456789"`: one token per repository,
naming exactly the findings listed. Read the lines (the notice names the files;
`https://github.com/community-scripts/ProxmoxVE/compare/<old>...<new>` shows the full diff), then put that line into
`/etc/pve-patchpilot/guests.d/<id>.conf` (or `pve-patchpilot approve <ID>`, same effect) to let the next run install
it. The token stays valid while the cooldown commit
moves on, until a new finding turns up (then you get a new notice with a new token). A diff GitHub doesn't send (too
large, or 300+ files) is never passed unread: it holds, like a finding.

## The second check
The health check runs right after an update. Some problems need hours to show. With `SECOND_CHECK=1` (for all guests, or in
`guests.d/ID.conf` for one; off by default) each guest that was updated
and left running is looked at once more at 09:30 (`pve-patchpilot-second-check.timer`). It finds:

- what the health check finds, only later: a port, service, container or web page that is gone, a newly failed unit, one of
  your `CHECKS` or `CANARIES`;
- a service or container that **keeps crashing**: restarted by itself 3 times or more since the update, and more often
  than with the old version. Between two crashes it looks healthy;
- **memory**: processes killed because it ran out; nearly full (90 %) in a guest that stayed below 80 % before; or higher
  every hour since the update and full within a day at that rate;
- **disks**: over `GUEST_DISK_WARN_PCT` since the update, or full within a day at the rate since then;
- a guest that is no longer running although nobody stopped it, or in which commands no longer finish.

It only looks, it never rolls back: by then the guest holds hours of new data. The message says what is wrong, and gives
the command to go back and what that loses. `status` shows the problem until the guest's next update, or until
`second-check --guest ID` finds it fine. A guest you rolled back, restored or stopped in the meantime is left alone.

Another time: `systemctl edit pve-patchpilot-second-check.timer`.
Updates less than 2 hours old wait for the next day. VMs: memory growth is not judged, because the host can't tell a VM's
file cache from memory in use.

## Breaking changes in the community scripts
The community-scripts project announces changes that can need something from you: an app that was renamed, a new database, a
script that is gone. Its scripts show that when you run `update` by hand. In an unattended update they mostly write it into
the log and go on. pve-patchpilot holds the app's update instead (`HELPER_BREAKING=1`), and the notice has what the project
wrote: what changes, the steps to take first, and the pull request. The guest's other updates go on.
1. Read it (`pve-patchpilot held <ID>` shows it again) and take the steps, if there are any.
2. `pve-patchpilot approve <ID>`, or `HELPER_ACK="pr12345"` in `/etc/pve-patchpilot/guests.d/<id>.conf`. The next run
   updates the app, with a snapshot, the health check and a rollback as always.

Only changes that are new for the guest count: made after the scripts that ran on it last. A very recent one is held at once,
so that you have time to read it; approved early, the update waits until the scripts with that change are
`HELPER_COOLDOWN_DAYS` old. If the project's list can't be read, app updates from the community scripts wait up to three
days for it, then they go ahead and a notice says so.

## When an update failed
- If it was a single OS package (apt/dnf), the run usually fixed itself: the result is `updated` with `held=<package>=<version>`
  and a notice naming the package and what it broke. The guest has every other update. Look at the package's bug
  tracker; the hold ends after `QUARANTINE_DAYS` or when a newer version is published, or release it by hand.
- You found the package yourself, no check did: `pve-patchpilot quarantine add <id> <package>` holds it back everywhere.
- `pve-patchpilot status` shows the reason, the evidence directory and the kept broken state per guest; the guest's
  Notes in the GUI say the same, and it carries the `patchpilot-failed` tag until the next good run.
- Evidence: `/var/lib/pve-patchpilot/evidence/<id>-<time>/`: `summary.txt` (what was lost), `update.log`,
  `packages.diff`, `guest.txt` (failed units, their status, journal warnings, the whole journal since the update began),
  `docker.txt`, `fingerprint.before/.after`. The summary lists what was lost and what is new: a lost port next to a new
  one usually means a setting moved it.
- Look at the broken state without touching production: `pve-patchpilot inspect <id>` creates a copy without network
  (it asks first; `--dry-run` shows the commands). `pct start <new> && pct enter <new>`, and `pct destroy <new> --purge`
  when done.
- A fingerprint failure you consider fine (a port the new version doesn't use any more, a service that was replaced):
  add it to `FINGERPRINT_IGNORE` in `guests.d/<id>.conf`, e.g. `FINGERPRINT_IGNORE="port:8080 svc:old-name.service"`.

## Troubleshooting
- **"config: <file>:<line>: ..." / exit 78**: a config file has a typo or unsupported syntax; `pve-patchpilot check-config`
  lists every problem. A broken guest file only fails that guest (`status=failed reason="config error: ..."`).
- **"another pve-patchpilot run holds /run/pve-patchpilot.lock"**: a run is in progress (`systemctl status 'pve-patchpilot-*'`).
- **Refused: thin pool ... data=9x%**: free space (`pct fstrim`, delete old snapshots) or raise the limit knowingly.
- **A guest is rolled back every night**: the reason is in `status` and the notification; fix it, or tag the guest
  `patchpilot-notify` until you can. A failed unit that was already failed before the update does not count (it gets its own notice).
- **"updates may be missing: ..."**: the guest (or host) could not look for updates, or not download them; the reason
  follows. Updates from the package sources that do work are installed, and nothing is rolled back for it. It keeps its
  status (`ok` if it is healthy), but it may be behind. Usual causes: no DNS or internet in the guest, a third-party
  repository that is gone or whose key expired (with dnf, one of those hides the updates of all the others).
- **A new kernel makes trouble after all** (the host passed the check after the reboot, but a device or the network
  doesn't work): go back with Proxmox's own command and reboot. `proxmox-boot-tool kernel list` shows the installed
  kernels, `proxmox-boot-tool kernel pin <version>` pins one; on a ZFS root, run `proxmox-boot-tool refresh` as well. If
  you can't reach the host, choose the older kernel on its screen while it starts (GRUB: "Advanced options"), then pin it.
  As long as a kernel is pinned, pve-patchpilot installs newer ones but doesn't start them. When a better one is there:
  `proxmox-boot-tool kernel unpin`, and the next host run starts it.
- **VM skipped: agent not responding**: install and start `qemu-guest-agent` in the VM and enable it in the VM options.
