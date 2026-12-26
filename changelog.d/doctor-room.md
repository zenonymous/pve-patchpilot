**Host**
- `doctor` says whether there is enough free space for the root snapshot before a host update, and warns if there isn't:
  without it a failed update can't be rolled back. It used to look only at a volume group named `pve`, and not at ZFS.
