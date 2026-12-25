**Host**
- Fixed: rolling the host back after an update with a new kernel (root on LVM, kernel trial not set up) started that new
  kernel once more, by then without its modules: no network until another reboot. The kernel from before the update is
  started now.
- No root snapshot any more when the root is on LVM and `proxmox-boot-tool` manages the EFI partitions: a rollback would
  have left the new kernel there.
