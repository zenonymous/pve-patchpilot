# How it works

Reference for the guest and host pipelines and every setting. For the guarantees and limits in plain words see
[safety-model.md](safety-model.md).

Code: `bin/pve-patchpilot` (dispatcher) runs `lib/pve-patchpilot/guests.sh` (the run: `process_guest` and `main`),
`host.sh` and `discover.sh`; all source `common.sh` (defaults, config loading, notifications, locking, pool guards).
`guests.sh` sources one file per part of a guest run: `gexec.sh` (commands in guests, the Podman shim), `checks.sh`
(health, data canaries, fingerprint), `evidence.sh` (evidence, Notes status), `updates.sh` (OS and app updates),
`vzdump.sh`, `bisect.sh`, `rehearse.sh`, `testfirst.sh` (test guests first), `updatedays.sh` (update days per guest), `secondcheck.sh` (the look some hours later),
and `commands.sh` (status, rollback, inspect, quarantine). `pinplan.py` decides
version-pin bumps from GitHub release JSON; `discover.py` holds the parsers for `discover`.

## Guest pipeline (`process_guest`, runs in a subshell per guest)
1. Load `guests.d/<id>.conf` (parsed by `ppconf.py`, never executed; an error fails just this guest with `reason="config error: line N: ..."`). Defaults: `MODE=auto OS_UPDATE=1 APPS=() CHECKS=() AUTO_ROLLBACK=1`.
   Then **PVE tags** override: `patchpilot-exclude` > `patchpilot-notify` > conf MODE; `patchpilot-security` sets
   `OS_UPDATE=security`. (A conf `MODE=exclude` can't be overridden back to notify by a tag.)
2. Skip if `MODE=exclude`, a template, or `lock:` is set (locked counts as failed).
3. **Stopped guest**: `pct fstrim` (FSTRIM=1, LXC only), pool guard, then snapshot, then `pct start`, then wait for systemd `running|degraded`.
4. Baseline: `systemctl --failed` list (OpenRC guests: `rc-status --crashed`, so a service that crashes after the update fails the health check; boot counts as settled in runlevel `default` with nothing `starting`). Detect the package manager (apt-get/dnf/yum/apk). Release check (notify-only). Warn about unconfigured compose projects or helper scripts.
5. Pending count `TOTAL SECURITY` (refreshes indexes). apt: an Inst line counts as security when its candidate origin (text
   after the first `(`) contains `-security` followed by space, comma or `]`; dnf: `check-update --security`. If `--dry-run` or `MODE=notify`: run app *plan*, run the health check once, report, stop here.
6. **Running guest**: `pct fstrim` (`trim_guest`, FSTRIM=1, LXC only: hands freed blocks back to the pool before the snapshot can pin them; the host's fstrim.timer never reaches CT volumes; a failure is only logged; VMs rely on their own fstrim.timer + `discard=on`), then pool guard (`pools_guard` -> `guest_pools_ok`: every storage backing rootfs/mpN; lvmthin data/meta %, zfspool capacity %, bind mounts and dir storages unguarded; `THIN_POOL` set = legacy single pool; at/over THIN_WARN_DATA_PCT/THIN_WARN_META_PCT/ZFS_WARN_CAP_PCT but below the MAX: a `pool-warn:<pool>` notice, repeated at most every NOTIFY_REPEAT_DAYS), then `pct snapshot <id> patchpilot-YYYYMMDD-HHMM[-n]` (vzdump fallback = backup only).
7. OS update. First only the download (`apt-get update`, then `full-upgrade -d`; `dnf upgrade --downloadonly`), tried
   twice, 30 s apart. If it fails, nothing has been installed (`os_update` returns 75): noted as `updates may be missing`,
   no rollback, no bisect. A package source that can't be refreshed doesn't stop the others.
   Then the install (`OS_UPDATE=security`: apt `install --only-upgrade <security pkgs>` / `dnf upgrade --security`): apt `full-upgrade && autoremove` with `--force-confdef/--force-confold`, `Dpkg::Lock::Timeout=600`, env `DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a LC_ALL=C.UTF-8 TERM=dumb`, stdin `/dev/null`, `timeout GUEST_CMD_TIMEOUT`.
8. Apps, in order:
   - `pin:<dir>:<VAR>:<owner/repo>[:patch|minor|major]`: GitHub releases -> `pinplan.py` (policy, `PIN_MIN_AGE_DAYS`,
     release-note keyword scan, `PIN_ACK_<VAR>`), `sed` VAR in `<dir>/.env` (v-prefix style preserved), then compose update.
     `immich:<dir>` = `pin:<dir>:IMMICH_VERSION:immich-app/immich:minor` (`IMMICH_ACK` still honoured).
   - `compose:<dir>`: `docker compose pull -q && up -d`. Counts containers on a new image. Removes (by ID) the project's
     untagged images no container uses (pulled from one of its image repositories, tag since moved on); with
     `COMPOSE_REMOVE_OLD_IMAGES=1` also the images its containers ran before, with `0` the ones this update replaced
     stay (one generation, for a quick `docker run` back). Other images in the guest are never touched.
   - `helper`: installed version (`helper_version`: `HELPER_VERSION_FILE`, fallback `/root/.<repo-name>`; none -> notice + skip; none after a successful run -> notice) vs `gh_latest_tag HELPER_REPO`. Major guard. Breaking changes (below). Then:
     `HELPER_SOURCE=cooldown` (default) resolves the newest commits older than `HELPER_COOLDOWN_DAYS` on
     community-scripts/ProxmoxVE and /core (cached per run), and runs `bash -c "$(curl <ProxmoxVE@sha>/ct/<app>.sh)"` with
     `COMMUNITY_SCRIPTS_URL` and `COMMUNITY_SCRIPTS_CORE_URL` pointing to those SHAs (verified: every engine module
     fetch goes through `_cs_remote_url`, and the remaining `main` strings are only `${VAR:-default}` fallbacks).
     `HELPER_SOURCE=upstream` runs `bash /usr/bin/update` (main). Success = rc 0 **and** the version file changed.
     rc 0 with the version unchanged = the scripts installed nothing (a version they hold back, an app they switched off,
     a guest on an older OS release than they want): no failure and no rollback; a notice repeats what they said, except
     for a version held back on purpose. A script that can't be downloaded: nothing is run, a notice, the next run tries again.
     Breaking changes (`HELPER_BREAKING=1`, `breaking_check`, `breaking.py`): only when a new version waits. Two lists of the
     project, once per run and whole (the site doesn't learn which apps you have): `api/breaking-changes` (JSON, the last 30
     days, with steps) and `api/breaking-changes/rss` (the last 40 of all apps); a guest whose last run is older than that
     list: the app's own feed (`?slug=`). A change counts when it was merged after the scripts that ran last on this guest
     (`helper_since`: `asof=` in `helper/<id>.sha`; updated by hand since: the time of the version file) -> `hold
     helper-breaking`, value `pr<number>...`. Not in the pinned scripts yet (younger than `HELPER_COOLDOWN_DAYS`): held at
     once, and also after the approval until they have it, because the new version may need the new script. Approved: the
     script runs with `var_force_breaking_update=1` (the scripts' own check would stop some unattended). Lists unreadable:
     the update waits; after 3 days it goes ahead with a notice, and the scripts' own check stays on.
   - `pihole`: `pihole -v` "Latest" differs, then `pihole -up`.
   - `podman-auto[:USER,...]`: Podman's own updater, `podman auto-update`, for root and each user with lingering (or the
     users named), run as that user (`runuser`, its `XDG_RUNTIME_DIR` and user bus). Plan: `--dry-run --format json`.
     Apply: Podman pulls, restarts each unit, and puts back the previous image if the unit doesn't come up; any
     container it reports `failed` or `rolled back` fails the app, so the guest's snapshot is rolled back too.
     Covers Quadlet `.container` files with `AutoUpdate=registry|local` and units carrying the
     `io.containers.autoupdate` label. An enabled `podman-auto-update.timer` gets a notice (it updates outside the
     snapshot); pve-patchpilot doesn't disable it. Parsing: `podauto.py` (pure, unit-tested).
   Each guest runs in a subshell and ends with one result line. A guest without one broke off half-way (a bug, or killed):
   `guest_run` reports it as failed with its snapshot, and shuts it down again if the run had started it.
9. `/var/run/reboot-required` in a running guest -> `pct reboot`.
   VMs also: `needs-restarting -r` (dnf/yum), the newest versioned `/boot/vmlinuz-<release>` is newer than `uname -r`,
   or the running kernel's `/lib/modules/<release>` is gone (flavor-named kernels such as Alpine's `vmlinuz-lts`).
9b. After the OS update: `systemctl reset-failed` for failed units with LOAD=not-found (stale after package upgrades).
10. Health: poll every 10 s up to `HEALTH_TIMEOUT`, wait `RETRY_WAIT`, then one final check. A check fails on:
    - new failed units (LOAD=not-found units excluded);
    - any `CHECKS` entry failing (`http(s)://...[|substring]`, `tcp:host:port`, `dns:server:name`, `guest:<cmd>`; `{ip}` = guest's primary IPv4);
    - any compose container not running or not healthy (except `DOCKER_HEALTH_IGNORE`);
    - the fingerprint (`FINGERPRINT=1`): the baseline is taken right after the failed-units baseline (step 4) by
      `GUEST_FP_SH` inside the guest (`ss -Htlnp` or busybox `netstat -tlnp`: TCP ports below the ephemeral range with
      the process and loopback/any scope; `systemctl show` on running services, keeping UnitFileState=enabled without
      TriggeredBy or BusName (on-demand services); OpenRC: started services in runlevel default; `docker ps`), plus HTTP probes from the host on up to
      10 reachable ports (`ok` = any answer below 500). Re-checks only probe the ports that answered `ok` before.
      `fp_diff` reports what was lost; `FINGERPRINT_IGNORE` takes `kind:name` glob patterns.
      A lost container is started again (`ctr_start_lost`) if it last started before the guest or Docker was restarted
      and nothing else brings it back; the next look tells whether it stays up. One that ended by itself is not.
11. OK: stop the guest again if it was stopped, prune to `KEEP_SNAPSHOTS`, record `updated|ok`.
    Fail: `collect_evidence` (bundle in `PP_STATE_DIR/evidence/<id>-<time>/`), `keep_failed_state` (snapshot
    `<SNAP_PREFIX>-failed-<time>` if every disk is on LVM-thin; pruned to `KEEP_FAILED`), then `pct rollback
    --start <was_running>`, health-check again, record `rolled-back` (or `failed`) with `evidence=` and `failstate=`,
    and prune to `KEEP_SNAPSHOTS` once the rolled-back guest is healthy again (this run's restore point always stays).
    In every other failure (rollback failed, still unhealthy, `AUTO_ROLLBACK=0`, vzdump fallback, a stopped guest) nothing
    is pruned: the guest may have been broken before this run, and the last good restore point must stay.
11a. Bisect (`BISECT=1`, `OS_UPDATE=1`, apt/dnf, no app changed or failed, snapshot not vzdump, not simulated): the
    pending list (`pending_pkgs`: `apt-get -s full-upgrade` Inst lines / `dnf check-update`, minus quarantined versions)
    is halved per round (`bisect_try`: rollback to the pre-update snapshot with --start 1, `os_apply_subset` with exact
    versions, `health_wait` against the same baselines). A single remaining suspect is verified by `bisect_try_without`
    (full update with the suspects held: `APT_HOLD_SH` / `--exclude`). Success: `q_add` to the quarantine, a notice, prune,
    result `updated held=...`. Limits: `BISECT_MAX_CULPRITS`, `BISECT_MAX_ROUNDS`, `BISECT_MAX_MINUTES`.
    Quarantine (every run, step 5): pending versions listed in `quarantine.tsv` for the same package family (apt/rpm)
    and not older than `QUARANTINE_DAYS` are held back (`q_active`, `q_match`) and reported as `held=`.
    `quarantine add ID NAME` puts one there by hand.
11aa. Test guests first (`testfirst.sh`; decisions: `testfirst.py`, pure, unit-tested). A **test guest** (tag
    `patchpilot-test` or `TEST_GUESTS`), before its own update: `tf_health` runs the health check of step 10 against its
    last healthy night (`testguests/<id>.units`, `.fp`), with a second look after `RETRY_WAIT`. A service no longer
    enabled or a container that no longer exists was removed on purpose and doesn't count. What only the second check
    can see (crash loops, memory, disks) counts too (`tf_second`): it is looked at again, and stays over the guest's next
    update, which makes it unmeasurable, until you approve it or roll the guest back. After its run, `tf_record`
    writes down what is installed since when (dpkg: the time of the package's `.list` file; rpm: `INSTALLTIME`), what it
    was offered but didn't get, and `apt-mark` holds. **Any other** apt/dnf guest, after the quarantine step: `tf_wait`
    takes out of the pending list what waits. A version may go in when a test guest with the same OS release (`ID` and
    `VERSION_ID`; RHEL family: the major) was healthy `TEST_DAYS` after it got it, or after it was repaired (12 h less:
    runs don't start at the same minute). No waiting: no test guest has the package, its sources don't have that version, a security update
    (unless `TEST_SECURITY=1`), `--no-wait`; and a package that keeps getting new versions waits `2 * TEST_DAYS` at most.
    The rest is installed by name (`OS_ONLY`; apt `install --only-upgrade`, dnf `upgrade <names>`), with what it needs,
    also in a rehearsal and a bisect. Reported as `waits=`, listed in `testguests/waiting.tsv`.
11b. Every real result also updates the guest's GUI status (`gui_update`): one `pvesh set .../config` with the digest,
    writing the Notes block (`notes_block`, merged by `notes_merge` between the `[//]: # (pve-patchpilot:...)` markers)
    and adding or removing the `<TAG_PREFIX>-failed` tag (`tags_with`). A manual `rollback` does the same.
12. End of run: `held_merge` updates the list of what waits for you (`held.py merge`: a guest the run saw through gets
    exactly the items it held tonight; a failed/rolled-back one keeps its older ones too), then `run_notify`: the summary
    via the notification backends (priority high if any failed or rolled back, default if anything changed or there are
    notices, low otherwise); with `NOTIFY_STYLE=digest` or in away mode only problems and urgent notices now, the rest
    collected. A failure carries `details.txt` (`failure_details`, masked by `history.py mask-log`). New held items get an
    approval request with buttons (`approval_requests`, signed by `listen.py sign`).
    Real full runs write `/var/lib/pve-patchpilot/last-run-{guests,stopped-guests}.json`; every real per-guest result also writes
    `/var/lib/pve-patchpilot/guests/<id>.json`. Ping: `PING_URL` (nightly) / `PING_URL_STOPPED` (monthly), start + success|fail.
    Exit 1 on any failure.

13. Hours later, `second-check` (its own timer and process, `secondcheck.sh`). Right before each update `second_before` takes a
    sample in the guest (`SECOND_SAMPLE_SH`: memory without file cache, `oom_kill`, `NRestarts` of all services, Docker's
    restart counts, disks); after a run that ended `updated` with the guest running, `second_note` takes another and keeps
    both in `PP_STATE_DIR/second/<id>/`, with the failed units, the fingerprint (only items that were there before the
    update as well) and the data counts. `second_guest` looks at each update that is at least 2 hours old, once: first the task log
    (rolled back, restored or stopped by someone: skipped), then `health_wait` against that state, then
    `secondcheck.py compare` on the samples and, for containers, on Proxmox's memory history of the last day (`rrddata`).
    `result.json` keeps the outcome (`ok|problem|skipped`); all problems of a run go into one notification.

Ordering (`order_guests`): test guests, the others ascending, then guests tagged `patchpilot-last`, then `ORDER_LAST` in that order. The token
`dns` in ORDER_LAST expands to `dns_guests` (guests whose static `net*: ip=` or, for DHCP, `lxc-info -i` address is a
nameserver in /etc/resolv.conf).

## Host pipeline
1. Waits on the shared lock (up to `LOCK_WAIT_HOST`).
2. `apt-get update`, then simulate `full-upgrade`. Abort if it would remove any `PROTECTED_HOST_PKGS`.
3. Download the packages (`-d full-upgrade`, up to three tries a minute apart). If that fails nothing has changed: no
   snapshot, no hold, a notification; the next run tries again. Then the root snapshot (LVM: `lvcreate -s`; ZFS root:
   `zfs snapshot` of the root dataset; see the [safety model](safety-model.md#the-host)) and the real `full-upgrade` +
   `autoremove` (confdef/confold).
4. Reboot needed if the newest `/boot/vmlinuz-*-pve` (or the pinned kernel) differs from `uname -r`, or `/run/reboot-required` exists.
5. Major detection: HTTP 200 on `download.proxmox.com/debian/pve/dists/$NEXT_DEBIAN_CODENAME/Release` -> notify once per `NOTIFY_REPEAT_DAYS`, including the `pveXtoY --full` summary if that checker is installed. **Never upgrades.**
   The host run also pings `PING_URL_HOST` (start, success|fail), counts security updates, and writes `last-run-host.json`.
6. Reboot (if update OK, `HOST_REBOOT=1`, no vzdump running):
   - writes `/var/lib/pve-patchpilot/host-reboot.pending` (expected kernel, running CTs), notifies, then `systemctl reboot`;
   - with the kernel trial set up, the new kernel boots once (UEFI `BootNext` + GRUB; with `proxmox-boot-tool`
     systemd-boot's one-shot entry, or GRUB's on legacy BIOS) while the old one stays the default;
   - after boot, `pve-patchpilot-postboot.service` (60 s delay) checks the kernel and the product's services (waits up to 3
     minutes for one that is still starting), starts missing guests (tried again for 5 minutes), lists failed units,
     waits for the default router to answer if it did before the update (up to 10 minutes), notifies;
     a failed check rolls the root back (LVM: merge at the next boot; ZFS: a one-shot boot whose initramfs runs `zfs rollback`).

## Config reference (`/etc/pve-patchpilot/pve-patchpilot.conf`)
`NOTIFY_BACKENDS(auto: ntfy if NTFY_URL, webhook if WEBHOOK_URL, else pve, else mail) MAIL_TO(root) WEBHOOK_URL WEBHOOK_AUTH_HEADER NTFY_URL NTFY_TOKEN NTFY_MAX_BYTES(3900) NOTIFY_ON_NOOP(1) NOTIFY_REPEAT_DAYS(7) PING_URL PING_URL_STOPPED PING_URL_HOST
PING_STYLE(auto) GITHUB_TOKEN TAG_PREFIX(patchpilot) HELPER_SOURCE(cooldown)
HELPER_COOLDOWN_DAYS(3) PIN_MIN_AGE_DAYS(3) PIN_ACK_<VAR> SNAP_PREFIX(patchpilot)
KEEP_SNAPSHOTS(5) THIN_POOL(""=auto) THIN_MAX_DATA_PCT(90) THIN_MAX_META_PCT(80) ZFS_MAX_CAP_PCT(85) THIN_WARN_DATA_PCT(80) THIN_WARN_META_PCT(70) ZFS_WARN_CAP_PCT(75) FSTRIM(1) VZDUMP_STORAGE(local) VZDUMP_NOTES_PREFIX("pve-patchpilot ")
GUEST_CMD_TIMEOUT(3600) HEALTH_TIMEOUT(180) RETRY_WAIT(60) BOOT_TIMEOUT(180) ORDER_LAST("dns")
APP_MAJOR_GUARD(1) VENDOR_MAJOR_GUARD(1) APT_DISTRO_ORIGINS DNF_DISTRO_REPOS RESTART_OUTDATED(auto) IMMICH_ACK(= PIN_ACK_IMMICH_VERSION) LOCK_WAIT_GUESTS(3600) LOCK_WAIT_HOST(14400) HOST_REBOOT(1) ROOT_UNLOCK_UNATTENDED(0)
NEXT_DEBIAN_CODENAME(""=host codename + 1: trixie -> forky) ALLOW_CLUSTER(0) CLUSTER_LOCK_WAIT_MIN(90) CLUSTER_LOCK_MAX_H(6) PROTECTED_HOST_PKGS`

Radar (global; the first three per guest too): `SECURITY_RADAR(1) EOL_RADAR(1) SECURITY_REPO_CHECK(1) CVE_LOOKUP(osv|off)`; per guest
`ADVISORY_REPOS=("pkg=owner/repo")`.

Watching and history (global): `COMPOSE_PREFLIGHT(1) RECIPES(1: apps it knows are checked without settings) CANARY_MAX_DROP_PCT(5) POOL_FORECAST_DAYS(21) SNAP_BUDGET_GB(0=off)
LINK_CHECK(1) LINK_IGNORE LINK_PATHS GUEST_DISK_WARN_PCT(90) FAILED_UNITS_IGNORE HISTORY(1) BACKUP_MAX_AGE_DAYS(8) BACKUP_GATE_DAYS(0=off; per guest too) BACKUP_GATE_VERIFIED(0; per guest too) RESTORE_DRILL(0) RESTORE_DRILL_MAX_GB(50) IP_WATCH(1)
PATCH_DEBT_DAYS(14)`. Away mode is set with `pve-patchpilot away`, not in the config.

Notifications (global): `NOTIFY_STYLE(nightly|digest) DIGEST_DAY(Sun) NOTIFY_ATTACH(1) NOTIFY_FALLBACK_URL
NOTIFY_FALLBACK_HOURS(12) NTFY_COMMAND_TOPIC NTFY_BUTTON_TOKEN NTFY_LISTEN_TOKEN(= NTFY_TOKEN)`. Hold sites call
`hold KIND GUEST VALUE KEY TEXT` (held.sh) instead of `notice`; their checks also accept `approved KIND GUEST`
(`$PP_STATE_DIR/approved.tsv`). `pve-patchpilot listen` (listen.py) follows `NTFY_COMMAND_TOPIC` and runs
`approve|snooze ID --via phone` for commands that pass `listen.py check` (HMAC with `command.key`, expiry, single use).

Per guest (`guests.d/<id>.conf`): `MODE OS_UPDATE(1|security|0) KEEP_SNAPSHOTS AUTO_ROLLBACK APPS CHECKS DOCKER_HEALTH_IGNORE
HEALTH_TIMEOUT HELPER_REPO HELPER_VERSION_FILE HELPER_ACK COMPOSE_PREFLIGHT_ACK CANARIES PRE_UPDATE POST_UPDATE KUMA_MONITORS PKG_ALLOW_MAJOR ADVISORY_REPOS`, plus these globals per guest: `RECIPES KEEP_SNAPSHOTS FSTRIM VZDUMP_STORAGE GUEST_CMD_TIMEOUT HEALTH_TIMEOUT RETRY_WAIT BOOT_TIMEOUT APP_MAJOR_GUARD VENDOR_MAJOR_GUARD RESTART_OUTDATED COMPOSE_REMOVE_OLD_IMAGES COMPOSE_PREFLIGHT CANARY_MAX_DROP_PCT LINK_IGNORE LINK_PATHS GUEST_DISK_WARN_PCT FAILED_UNITS_IGNORE HISTORY HELPER_SOURCE HELPER_COOLDOWN_DAYS PIN_MIN_AGE_DAYS IMMICH_ACK PIN_ACK_<VAR>`.

Host updates, storage and what is kept (`*` = per guest too):

| Setting | Default | What it does |
|---|---|---|
| `HOST_ROOT_SNAPSHOT` | 1 | Snapshot of `/` before a host upgrade, dropped after a good boot |
| `HOST_ROLLBACK` | 1 | Check after boot failed and that snapshot is valid: go back to it and hold further host updates |
| `HOST_SNAP_MIN_GB` | 2 | No root snapshot if less than this is free (volume group, or ZFS pool) |
| `HOST_SNAP_MAX_GB` | 16 | LVM: largest size of the root snapshot |
| `KERNEL_TRIAL` | 1 | Boot a new kernel once before it becomes the default; only after `host --setup-kernel-trial` |
| `HOST_CHECKS` | | Your own checks of the host after its reboot; one that worked before and fails now counts as a failed update |
| `HOST_CHECK_WAIT` | 180 | Seconds those checks get to succeed |
| `HOST_NET_WAIT` | 600 | Seconds the default router gets to answer again after a host update's reboot; no answer counts as a failed update. `0`: no network check |
| `HOST_GUEST_TEST` | 1 | Host update without a reboot: a throwaway container and VM are started before and after it. If they can't start any more, that counts as a failed update. `0`: no such test |
| `HOST_HW_WAIT` | 180 | Seconds a network card, disk or GPU that was there before a host update gets to turn up after its reboot; one still missing counts as a failed update. `0`: no hardware check |
| `STORAGE_MAX_PCT` | 92 | Storage other than LVM-thin and ZFS: no update above this use |
| `STORAGE_WARN_PCT` | 85 | The same storage: warn above this use |
| `IMAGE_MIN_AGE_DAYS` * | 0 | Install a new Docker image only after it stayed the same for this many days, at most 14 (0 = right away) |
| `REHEARSE` * | 0 | Try each apt/dnf update on an offline clone first (LVM-thin or ZFS) |
| `HELPER_REVIEW` * | 1 | Review what changed in the community scripts before a helper app runs a newer commit |
| `HELPER_BREAKING` * | 1 | A breaking change the community scripts announced for an app holds its update until you approved it |
| `KEEP_FAILED_STATE` * | 1 | Failed update: snapshot the broken state before rolling back (LVM-thin only) |
| `KEEP_FAILED` * | 1 | How many of those failed states are kept per guest |
| `KEEP_EVIDENCE` * | 5 | Diagnostics bundles kept per guest |
| `NOTES_STATUS` * | 1 | Status block in the guest's Notes; your own text stays |
| `TAG_STATUS` * | 1 | Tag guests whose last update failed or was rolled back |
| `FINGERPRINT` * | 1 | Ports, services, containers and web pages that worked before an update must work after it, or it counts as failed |
| `FINGERPRINT_IGNORE` * | | What that comparison leaves out (`kind:name` patterns) |
| `SECOND_CHECK` * | 0 | Look at updated guests once more, hours later: crash loops, memory, disks. It only reports |
| `BISECT` * | 1 | After a rollback, find the package that broke the guest and install the rest |
| `BISECT_MAX_ROUNDS` * | 20 | Limit of that search: rounds |
| `BISECT_MAX_MINUTES` * | 60 | Limit: minutes |
| `BISECT_MAX_CULPRITS` * | 2 | Limit: packages held back at most |
| `QUARANTINE_DAYS` | 14 | How long a package version that broke a guest is held back |
| `MQTT_URL` | | The MQTT broker Home Assistant uses, for the results of each run: `mqtt://` or `mqtts://` |
| `MQTT_USER`, `MQTT_PASSWORD`, `MQTT_CA` | | Its login, and the CA file for a certificate of your own |
| `KUMA_URL` | | Uptime Kuma's address, for maintenance windows during updates |
| `KUMA_USER`, `KUMA_PASSWORD`, `KUMA_TOKEN` | | Its login |
| `KUMA_HOST_MONITORS` | | Monitors or groups in maintenance while the host reboots |
| `KUMA_WINDOW_MIN` | 120 | A window ends by itself after this many minutes |
| `UPDATE_DAYS` * | | Days the nightly run updates a guest on: `Sat`, `Mon-Fri`, `Tue,Sat`. Empty: every day |
| `TEST_GUESTS` | | Test guests by ID, besides the ones tagged `patchpilot-test`: updated first, the others wait for them |
| `TEST_DAYS` * | 3 | How long a test guest must have run a package version, and still be healthy, before the others get it (0: don't wait) |
| `TEST_SECURITY` * | 0 | Security updates wait for the test guest too |
| `METRICS_FILE` | auto | Prometheus textfile; `auto` = in node-exporter's folder if that exists, empty = off |

Older names that still work: `KUMA_PUSH_URL` (now `PING_URL`) and `IMMICH_MIN_AGE_DAYS` (now `PIN_MIN_AGE_DAYS`).

Config syntax (`ppconf.py`): `KEY=value` (bare word), `KEY="..."` (no `$` `` ` `` `\\`), `KEY='...'`, `KEY=(item "item" ...)` over several lines, `#` comments. Unknown keys (with a "did you mean" hint), global keys in guest files and the reverse, and wrong types (whole numbers, 0/1, enums) are errors. A broken global config stops every command (exit 78, notification when run by systemd). `pve-patchpilot check-config` checks all files.
