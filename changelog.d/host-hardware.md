**Host updates**
- New: the hardware is compared before and after a host update. A network card, disk, GPU or USB controller that is gone
  after the reboot or has lost its driver, or a missing device that a running guest uses, means a rollback
  (`HOST_HW_WAIT`; `0` turns this off). Other missing devices, such as a USB printer, are only mentioned.
