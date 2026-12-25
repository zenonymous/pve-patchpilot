**Updates**
- Fixed: one package source that is gone, so that `apt-get update` fails for it, made every update of that guest a
  failed one: it was rolled back, and restarted several more times to look for the package to blame. The updates from
  the other sources are installed now, and the report says that some may be missing.
- Fixed: a guest was also rolled back when its packages could not be downloaded, although nothing had been installed.
  They are downloaded first now, in two tries. If that fails, nothing is changed, the report says why, and the next run
  tries again.
- Fixed: a guest that could not look for its updates still got "up to date" in its Notes, and counted as a success in
  the metric `pve_patchpilot_guest_last_success_timestamp_seconds`.

**Podman**
- Fixed: a pod's helper container that gets a new name at each start (Quadlet `.kube` units) counted as a container that
  stopped, which rolled a good update back.
