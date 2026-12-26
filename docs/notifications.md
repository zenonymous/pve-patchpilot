# Notifications: what each one means and what to do

Every run sends one message (or, with `NOTIFY_STYLE=digest`, only what needs you now and the rest weekly). Priority
says how soon to look: **high** = today, **default** = when convenient, **low** = nothing to do.

## The nightly guest run

Title: `pve guests: N updated[, N HELD (rehearsal failed)][, N ROLLED BACK][, N FAILED]` (`stopped-guests` for the
monthly run of stopped guests, `[dry-run]` in front of a dry run). One line per guest follows, then the notices.

| Line says | Meaning | What to do |
|---|---|---|
| `status=updated` | updated, healthy afterwards | nothing |
| `status=ok` | nothing to update, healthy | nothing |
| `status=rolled-back reason="..."` | the update broke something and the guest is back on its pre-update snapshot; `reason` names what (`health: ...`: a port, a service, a container, a check; `update step failed`: the package manager itself failed). The failure details are attached (ntfy), with secrets masked | read the reason and the attachment. If an OS update did it, it was bisected (`BISECT=1`, the default): the bad package is held on all guests (`pve-patchpilot quarantine`) and the rest is installed. The next run tries again; to keep the guest as is meanwhile, tag it `patchpilot-exclude`. On LVM-thin, `pve-patchpilot inspect ID` copies the broken state into an offline guest to debug |
| `status=rehearsal-failed` | `REHEARSE=1`: the update broke the offline clone, so the real guest was **not** changed | as for a rollback; nothing to undo |
| `status=failed reason="...; ROLLBACK FAILED"` | the update broke the guest **and** the rollback failed | look now: `pve-patchpilot status`, then `pve-patchpilot rollback ID` |
| `status=failed detail="auto-rollback off; to restore: ..."` | broken, and no automatic rollback (`AUTO_ROLLBACK=0`, or a vzdump backup instead of a snapshot) | decide, then run the restore command it gives (or `pve-patchpilot rollback ID`) |
| `status=failed reason=...` other | not updated: a pool nearly full, the guest locked (`locked(backup)`), it didn't start, a config error (`config error: line N`) | fix the cause it names; `pve-patchpilot doctor` helps |
| `status=skipped reason=...` | not touched by design: `template`, `windows`, `ha` (cluster, HA-managed), `no-guest-agent` / `agent-not-responding` (VMs) | for VMs: install and enable the QEMU guest agent |
| `status=notify-only` / `status=excluded` | the `patchpilot-notify` / `patchpilot-exclude` tag (or `MODE`) | nothing |

The guest's Notes in the PVE GUI carry the same result, and a guest that needs a look gets the `patchpilot-failed` tag
(removed again by the next good run).

### Notices

Under the guest lines, things that are not failures but want a decision some day:

- **a new major version** of an app or package (never applied automatically): `pve-patchpilot held` lists it,
  `pve-patchpilot approve ID` lets it go ahead (or the Approve button in ntfy).
- **a test guest is no longer as healthy as it was** (tag `patchpilot-test`): what it got in the last days waits on the
  other guests. Fix it, or `approve` if it is meant to be like that. "doesn't get these updates, and other guests
  have been waiting for them": it is stopped or excluded, or the package is on hold in it.
- **a held image or script change**: a new container image that doesn't fit its compose file, or a helper-script
  update with changes to review. Same: `held`, then `approve`.
- **no security repository**: a Debian/Ubuntu guest or the host gets no security fixes, although it looks up to date.
  Add the line from the notice to its apt sources, then run `apt-get update` there.
- **a breaking change in the community scripts**: the project announced a change for one of your apps that can need
  something from you. The app waits; the notice has the steps to take first. Then `approve`.
- **the community scripts did not install it**: a new version of an app is out, but the script ended without installing
  it. The notice repeats why: the container is on an older Debian than the script wants (`pve-patchpilot
  release-upgrade ID` moves it), or the project switched the app off or removed it. The app and the guest's other
  updates are fine.
- **end of life** of a guest's distribution or of the host's PVE/Debian release; **patch debt**: security updates that
  keep waiting on a guest that isn't being updated.
- **an address moved** (a DHCP guest got a new IP) and **broken links** (a config points at an address that stopped
  answering): `pve-patchpilot links --dead` explains each.
- **space**: the pool is filling up and when it will be full at the current rate (`pve-patchpilot space`).
- **unit failed before the update**, **disk over N %**: was already so before this run.
- **updates may be missing**: a guest could not look for updates properly, so "nothing pending" doesn't mean up to date;
  or it found some and could not download them ("N package(s) could not be downloaded, nothing was installed").
  The reason is with it: no connection to its package servers (tried twice), a repository that is gone, packages that
  block each other, a full disk. The guest itself was not changed for it, and not rolled back. One notice for all guests concerned, and `os="updates may be missing: ..."` on each guest's line.
  Run the guest's own update command to see it (`pct exec ID -- apt-get update`), fix it, then `guests --guest ID`.

## The weekly host run

| Title | Meaning | What to do |
|---|---|---|
| `pve host: N package(s) upgraded` | updated, no reboot needed | nothing |
| `pve host: ..., rebooting` then `pve host: reboot OK (<kernel>)` | a new kernel, rebooted, healthy | nothing |
| `pve host: could not look for updates` / `..., more may be missing` | not every package server could be reached (three tries, a minute apart) | read the reason; later, by hand: `pve-patchpilot host` |
| `pve host: N package(s) could not be downloaded` | the connection broke off, or a mirror was in the middle of its own update (three tries); nothing was installed or changed | nothing: the next run tries again; sooner by hand: `pve-patchpilot host` |
| `pve host: ..., reboot needed (by hand)` | `HOST_REBOOT=0`, or the encrypted root asks for its passphrase at boot | reboot when it suits you |
| `pve host: ..., reboot postponed` | a backup or another node's reboot was in the way | nothing: the next run reboots |
| `pve host: PROBLEMS after reboot` | up again, but something is wrong (a service, storage, a guest that didn't start) | read the list; no rollback without a root snapshot |
| `pve host: ROLLING BACK` then `pve host: rolled back to the pre-update state` | unhealthy after the reboot, so it booted the pre-update root snapshot; host updates are now on hold | find the cause (the failed boot's log is kept under `/var/lib/pve-patchpilot/evidence/`), then `pve-patchpilot approve host` |
| `pve host: kernel <version> did not boot` | the new kernel's trial boot failed; it is back on the old one | wait for the next kernel, or look at the kernel's changelog |
| `pve host: updates on hold` / `updates still on hold` | an earlier problem holds host updates | as it says: `pve-patchpilot host --release-hold` (or `approve host`) once fixed |
| `pve host: rollback did NOT happen` / `an update was interrupted` | the safety net itself failed | look now, on the console if need be |
| `pve host: PVE <N> available (notify-only)` | a new Proxmox VE major release | upgrade by hand, with Proxmox's guide, when ready |

## The second check, hours after an update

`pve second check: CT105 web has a problem since its update` (high priority): the guest was updated during the night, was
fine right after, and isn't any more. The message lists what is wrong and when the update was. Nothing was changed. Is
the update to blame?

- **Yes, or you can't tell, and what was written since doesn't matter:** `pve-patchpilot rollback ID SNAPSHOT` as in the
  message. Then tag the guest `patchpilot-notify` until there is a fixed version.
- **No, or the new data matters:** repair it in the guest, then `pve-patchpilot second-check --guest ID` looks again.

The attached file has the logs, among them those of a service that keeps crashing. What it looks for exactly:
[operations](operations.md#the-second-check).

## Other messages

- `pve restore drills: N run, N not passed`: monthly with `RESTORE_DRILL=1`; a drill that failed means that backup
  would not have restored: `pve-patchpilot backups`.
- `CTn name: Debian N rehearsal passed / FAILED`, `now on Debian N`, `upgrade ROLLED BACK`: from
  `pve-patchpilot release-upgrade`, which only runs when you start it.
- `pve: welcome back`: away mode ended; what waited is listed.
- `Approved: ...`, `Snoozed: ...`: answers to the buttons in the ntfy app.
- `... config error, nothing was done` / `refused (cluster node)`: the timer ran but the config is broken, or the host
  is a cluster node without `ALLOW_CLUSTER=1`: `pve-patchpilot check-config`, `pve-patchpilot doctor`.

No message at all after a night? With `NOTIFY_ON_NOOP=0` a night with nothing to do stays quiet; otherwise check
`systemctl list-timers 'pve-patchpilot*'` and `journalctl -u pve-patchpilot-guests`. A dead-man's-switch ping
(`PING_URL`, healthchecks.io or Uptime Kuma) tells you when the run itself stops happening.
