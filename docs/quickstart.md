# Quickstart

From nothing to nightly updates in about 15 minutes, on a Proxmox VE 9 host, as root. Each step changes nothing until
the last two, and step 6 touches only the one guest you pick.

## 1. Install

Look up the newest version on the [release page](https://github.com/zenonymous/pve-patchpilot/releases/latest), and put
it into these commands if it is a newer one:

```bash
curl -fsSLO https://github.com/zenonymous/pve-patchpilot/releases/download/v0.2.0/pve-patchpilot_0.2.0_all.deb
sha256sum pve-patchpilot_0.2.0_all.deb      # compare with SHA256SUMS on the release page
apt install ./pve-patchpilot_0.2.0_all.deb
```

The package installs the program and the config in `/etc/pve-patchpilot/`; it does not enable any timer. Other ways to
install: the signed apt repository (new releases come with `apt upgrade`), the verifying `get.sh`, a git checkout:
[README](../README.md#install).

## 2. Say where notifications go

Open `/etc/pve-patchpilot/pve-patchpilot.conf`. The one setting most people change first:

```bash
NTFY_URL="https://ntfy.sh/<a-long-random-topic>"   # or your own ntfy server; subscribe to it in the ntfy app
```

Leave it empty to use Proxmox's own notification system instead (Datacenter → Notifications: mail, Gotify, webhooks).
Every other setting is explained in the file itself. Then:

```bash
pve-patchpilot doctor --send-test
```

`doctor` checks the host, the storage, the guests and the config, and prints the fix for anything it doesn't like. With
`--send-test` you should also get a test notification. Fix what it reports before going on.

## 3. Let it find your apps (optional)

```bash
pve-patchpilot discover            # read-only: a draft config per running guest, on screen
pve-patchpilot discover --write    # saves them as guests.d/<id>.conf (<id>.conf.discovered if one exists: never overwrites)
```

`discover` looks into running guests (never starts one) for Docker/Podman compose projects, community helper-script
apps and the ports and web pages they serve, and tries candidate health checks from the host. Read the drafts: they
are a starting point, not a decision. Without any per-guest config, guests still get OS updates and the zero-config
health check.

## 4. Keep some guests out

Easiest in the PVE GUI, as tags on the guest:

| Tag | Effect |
|---|---|
| `patchpilot-exclude` | never touched |
| `patchpilot-notify` | checked and reported, never changed |
| `patchpilot-security` | security updates only |
| `patchpilot-last` | updated after all the others (a DNS server, say) |
| `patchpilot-test` | updated first; the other guests with the same OS wait three days for its verdict ([how](operations.md#test-guests-first)) |

## 5. Dry run

```bash
pve-patchpilot guests --dry-run    # what would be updated, per guest; refreshes package lists, changes nothing else
pve-patchpilot host --dry-run
```

## 6. One real run, on one guest

Pick a guest you could rebuild if you had to, and run it for real:

```bash
pve-patchpilot guests --guest 105
pve-patchpilot status
```

It takes a snapshot, updates, checks the guest's health and rolls back if anything that worked before stopped working.
The guest's Notes in the PVE GUI now carry a status block, and `status` shows the newest restore point. To see a
rollback happen once, on purpose:

```bash
pve-patchpilot guests --guest 105 --simulate-health-failure   # real update, then a forced failed check -> rollback
```

To go back by hand at any time: `pve-patchpilot rollback 105` (asks first; `--dry-run` shows the commands).

## 7. Turn it on

```bash
systemctl enable --now pve-patchpilot-guests.timer pve-patchpilot-guests-stopped.timer pve-patchpilot-host.timer
```

Running guests are updated nightly at 03:30, stopped guests on the first Saturday of the month, the host on Sundays at
05:00. The next morning there is one notification with what happened: [what each one means](notifications.md). At 09:30 the
updated guests are looked at once more; you only hear about that if something is wrong.

## Next

- [Safety model](safety-model.md): exactly what is snapshotted, when it rolls back, and what a rollback loses.
- [Operations](operations.md): logs, `held` / `approve`, away mode, troubleshooting.
- Before trusting the host updates with an automatic rollback, run its self-test once:
  `pve-patchpilot host --test-root-snapshot all` (it reboots the host three times).
