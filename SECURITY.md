# Security

pve-patchpilot runs as root on your Proxmox VE host and executes commands inside your guests. Please report
vulnerabilities **privately** through GitHub's "Report a vulnerability" (Security tab), not in public issues.

Things worth knowing:
- Config files (`/etc/pve-patchpilot/*.conf`, `guests.d/*.conf`) are **parsed, never executed** (`lib/pve-patchpilot/ppconf.py`:
  plain `KEY=value` / `KEY=(...)`, known keys only, no expansion). Still keep them root-owned: they decide what runs in your
  guests (`CHECKS` entries of the form `guest:<command>` run inside the guest). `install.sh` creates the main config with
  mode 600, since it can hold tokens.
- The `helper` app type runs community-scripts code fetched from GitHub (pinned to a commit at least
  `HELPER_COOLDOWN_DAYS` old by default). That is remote code by design; leave `helper` out of `APPS` if you don't want it.
- Tokens (`NTFY_TOKEN`, `GITHUB_TOKEN`, webhook headers) are never written to logs or notifications.
