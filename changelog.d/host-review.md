**Host**
- Fixed: when the updates could not be downloaded, host updates were put on hold and the root snapshot was kept,
  although nothing had been installed. They are downloaded first now, with three tries; if that fails, you're told and
  the next run tries again.
- Fixed: reasons to roll the host back that had nothing to do with the update: a Proxmox service that is still starting
  (it gets 3 minutes), a guest whose storage is not there yet (tried again for 5 minutes), a unit that failed at the
  previous boot too.
- No root snapshot any more when `/usr`, `/etc` or `/var` is on a file system of its own: a rollback would have left the
  new programs, or apt's list of the new versions, there.
- An encrypted btrfs root that asks for its passphrase at boot holds the reboot, as LVM and ZFS roots do.
- The title of the message says when a reboot is needed by hand or was postponed.
- After `host --rollback-root` the messages say that it was rolled back by hand, not that a check failed.

**Backup Server and Mail Gateway**
- Fixed: with `NOTIFY_STYLE=digest` nothing but failures was ever sent there. Each weekly run sends its message now.

**Metrics**
- Fixed: `host_kernel_outdated` was 0 while the newest kernel was held after a failed trial boot.
