**Updates**
- Fixed: a guest with a running container that has no restart policy was rolled back when an update needed a restart of
  the guest (or of Docker): the container stayed down, and the update got the blame, night after night. pve-patchpilot
  now starts such a container again, after a rollback too, and says how to give it a restart policy.
