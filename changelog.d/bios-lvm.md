**Host**
- Fixed: after a rollback of a host with legacy BIOS and its root on LVM, the reason and the log of the failed boot were
  lost, and the self-test `host --test-root-snapshot all` reported a failure. Both are kept now.
