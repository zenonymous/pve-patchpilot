**Host updates**
- New: a host that comes back from its update without network is rolled back. Until now it counted as fine: Proxmox VE
  starts without its network card too, and nobody could reach it any more. If the default router answered before the
  update, it must do so again within 10 minutes after the reboot (`HOST_NET_WAIT`; `0` turns this off).
