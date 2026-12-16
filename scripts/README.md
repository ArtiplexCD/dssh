# scripts/

Core infrastructure scripts. All are invoked via the root Makefile — see the main [README.md](../README.md) for usage.

## Script reference

### Firecracker lifecycle

| Script | Make target | Description |
|--------|-------------|-------------|
| `firecracker_parent.sh <id>` | `make firecracker_parent <id>` | Boot a parent microVM; creates `tap_parent_<id>`, writes `tmp/parent_<id>.{socket,log,pid}` |
| `firecracker_snapshot.sh <id>` | `make firecracker_snapshot <id>` | Pause and snapshot a running parent; writes `snapshots/parent_<id>.{snap,mem}` |
| `firecracker_clone.sh <id> [n]` | `make firecracker_clone <id> [n]` | Restore n clones from a snapshot; sets up per-clone namespace, veth pair, SNAT/DNAT, and host route |
| `firecracker_teardown.sh [all\|<id>]` | `make firecracker_teardown [id]` | Stop Firecracker processes; remove namespaces, OVS ports, NAT rules, and tmp artifacts |

### Rootfs builders

| Script | Make target | Output |
|--------|-------------|--------|
| `firecracker_build_cowrie_rootfs.sh` | `make firecracker_build_cowrie_rootfs` | `images/cowrie.ext4` |
| `firecracker_build_sshesame_rootfs.sh` | `make firecracker_build_sshesame_rootfs` | `images/sshesame.ext4` |
| `firecracker_build_nginx_rootfs.sh` | `make firecracker_build_nginx_rootfs` | `images/nginx.ext4` |

### Docker

| Script | Make target | Description |
|--------|-------------|-------------|
| `docker_clone.sh [n]` | `make docker_clone [n]` | Spawn Docker container clone(s) with veth/NAT wiring |
| `docker_teardown.sh [all\|<id>]` | `make docker_teardown [id]` | Remove Docker clones, veth devices, NAT rules |

### Podman

| Script | Make target | Description |
|--------|-------------|-------------|
| `podman_clone.sh [n]` | `make podman_clone [n]` | Spawn Podman container clone(s) with veth/NAT wiring |
| `podman_teardown.sh [all\|<id>]` | `make podman_teardown [id]` | Remove Podman clones, veth devices, NAT rules |

### T-Pot

| Script | Make target | Description |
|--------|-------------|-------------|
| `tpot_start.sh` | `make tpot_setup` | Pull and start the T-Pot Cowrie container |
| `tpot_stop.sh` | `make tpot_teardown` | Stop the T-Pot Cowrie container |

## Directory conventions

| Path | Contents |
|------|----------|
| `images/` | Kernel binary, rootfs ext4 images, build staging dirs |
| `snapshots/` | Snapshot state (`.snap`) and memory (`.mem`) files |
| `tmp/` | Runtime sockets, logs, PID files, clone index files |

## Clone output format

`firecracker_clone.sh` emits one machine-readable line per clone for the controller to parse:

```
clone_id=... netns=... host_veth=... host_ip=... ns_ip=... tap_name=... guest_ip=... ca_ip=...
```
