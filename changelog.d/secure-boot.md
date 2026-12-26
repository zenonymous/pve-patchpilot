**Secure Boot**
- Host root rollback on ZFS now works with Secure Boot on (GRUB managed by `proxmox-boot-tool`).
- The kernel trial now works with Secure Boot on, on ZFS and on ext4 (there through a one-time GRUB entry). If Secure
  Boot was turned on after the setup, new kernels are booted without a trial, instead of being held back as broken.
- Fixed: host commands printed `No such file or directory` on UEFI hosts that boot GRUB through `proxmox-boot-tool`.
