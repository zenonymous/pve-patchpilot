**A second look hours later**
- `pve-patchpilot second-check`, daily at 09:30: looks once more at every guest that was updated during the night. Finds
  services and containers that keep crashing, memory that runs full or keeps growing, disks that fill up, and anything
  the health check would find, only later. It reports, with the command to roll back, and never changes anything.
- Its timer runs along with the nightly one, so there is nothing to enable. `SECOND_CHECK=0` turns it off.
