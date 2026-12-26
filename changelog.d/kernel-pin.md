**Host**
- Fixed: a kernel pinned with `proxmox-boot-tool kernel pin` was not booted on hosts with the kernel trial set up that
  start with plain GRUB (ext4 or xfs, UEFI). The setup's GRUB setting overruled the pin until the next host run.
  Existing hosts are corrected by their next host run.
- With such a pin gone, GRUB stays on the kernel that was pinned until a host run starts the newest one. It used to go
  back to the kernel from before the pin.
