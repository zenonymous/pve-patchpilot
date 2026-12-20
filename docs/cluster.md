# Cluster nodes (per-node mode)

pve-patchpilot refuses to run on a node in a Proxmox VE cluster unless you opt in with `ALLOW_CLUSTER=1` in
`/etc/pve-patchpilot/pve-patchpilot.conf` (or `--allow-cluster`). Opting in switches on **per-node mode**: install
pve-patchpilot on every node you want updated. Each node then updates itself and its own guests under these rules:

| | What happens on a cluster node |
|---|---|
| Guests | Only the guests on this node. Guests that migrate away are updated by the node they end up on. |
| HA-managed guests | **Skipped**, with a notice. The HA stack would start, migrate or recover them while pve-patchpilot stops, snapshots or rolls them back. Update them by hand, or take them out of HA. |
| Host update | As on a single node. |
| Host reboot | Only if all of these hold: (1) the cluster stays quorate without this node's votes; (2) no HA resource is running on this node, unless `datacenter.cfg` has `ha: shutdown_policy=migrate`; (3) this node holds the **cluster reboot lock**, so one node reboots at a time. Otherwise the reboot waits for the next run. The report says why. |

## The reboot lock

The lock is the directory `/etc/pve/pve-patchpilot/reboot-lock`, which holds the node name and the time.
- **Atomic across the cluster:** creating a directory in the cluster file system is atomic cluster-wide (PVE's own locks work the same way), and it fails without quorum.
- **Waiting:** a node that needs to reboot while another node holds the lock waits up to `CLUSTER_LOCK_WAIT_MIN` (90) and then checks everything again. So nodes on the same schedule reboot one after the other instead of a week apart.
- **Release:** the post-boot check releases it once the node is back and healthy. If that check rolls the host back, the node keeps the lock through the rollback reboot.
- **Take-over:** a lock older than `CLUSTER_LOCK_MAX_H` (6 hours) is taken over with a warning, for when its node never came back.
- To see who holds it: `pve-patchpilot doctor`, or `cat /etc/pve/pve-patchpilot/reboot-lock/owner`.

## Quorum

The rule is: total votes now, minus this node's votes, must be at least the quorum.
- **Three nodes**, all up: a node may reboot. If one is already down, nobody reboots.
- **Two nodes:** a reboot is never allowed, because the survivor would lose quorum. Add a
  [QDevice](https://pve.proxmox.com/wiki/Cluster_Manager#_corosync_external_vote_support) (`pvecm qdevice setup`) and it is.
- `doctor` shows the numbers.

## Recommendations

- Stagger the schedules a little (`systemctl edit pve-patchpilot-host.timer` on each node), even though the lock
  serialises the reboots.
- With HA, set `ha: shutdown_policy=migrate` in Datacenter → Options, so that HA resources move away during a reboot.
- Guest settings (`guests.d/ID.conf`) live on the node in `/etc/pve-patchpilot`. A guest that migrates keeps its VMID, but
  its settings file must exist on the new node too. Keep `/etc/pve-patchpilot` the same on every node (rsync, config
  management).

## Not handled

- Ceph: OSD flags (`noout`) during a reboot. Set them yourself, or leave `HOST_REBOOT=0` on Ceph nodes and reboot by
  hand.
- Rolling *cluster* upgrades across PVE major versions: pve-patchpilot never does major upgrades.
