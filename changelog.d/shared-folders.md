**Docs**
- The safety model recommended a shared host folder (bind mount) for data that must not be lost, without saying that
  Proxmox VE can't snapshot a container that has one: it gets a backup instead, and no automatic rollback.
- `discover` explains better why a stack made in Portainer is left out: its compose file isn't on the guest's disk.
