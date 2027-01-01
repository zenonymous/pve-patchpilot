**Host updates**
- New: after a host update that needs no reboot, a throwaway container and VM show whether guests can still start. If
  they could before the update and can't after it, the host is rolled back (`HOST_GUEST_TEST`; `0` turns this off).
