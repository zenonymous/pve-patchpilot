**Host**
- Fixed: a job with a timer that failed after the reboot was a reason to roll the host back. A Mail Gateway downloads
  its virus signatures at every boot, for example: with their server down, a good update was undone. Such a job is
  reported now, nothing more.

**Backup Server and Mail Gateway**
- A host run that starts right after a boot waits for the main services. One that had not started yet counted as
  switched off, and an update that broke it would not have been rolled back.
