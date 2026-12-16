# DSSH: Dynamic Self-Scaling Honeynet

DSSH gives every new attacker connection its own freshly spawned honeypot. An OS-Ken OpenFlow controller sits inside an isolated `honeynet` network namespace. When the first packet of a new flow arrives, it spawns a clone of the honeypot, steers the flow to it and tears the clone down once the flow goes idle. Clones can run as **Firecracker microVMs** restored from a snapshot, or as **Docker** or **Podman** containers. Each clone gets its own network namespace and per-clone NAT, so many clones can share one guest image while appearing as separate hosts.

Supported services: **Cowrie** and **sshesame** (SSH honeypots), plus an **nginx** baseline used to measure the cost of the clone path itself.

> I built this as my final-year project for a BSc (Hons) in Cyber Security at Lancaster University (November 2025 to April 2026). This repository is a cleaned public release of my original private development repository.

## Why

A traditional honeypot is one long-lived decoy that every attacker shares, so sessions can contaminate each other and one compromise affects everyone who comes after. DSSH spawns a decoy per connection instead, which raises two questions this project measures:

1. **Can a clone be ready fast enough** that the attacker doesn't notice? The target was about one second.
2. **Which isolation technology gives the best trade-off** between speed, footprint and containment?

All three backends run behind the same controller and the same metrics pipeline, so any difference in the results comes from the isolation technology rather than from the surrounding code.

## How it works

```mermaid
flowchart LR
    A[Attacker / test traffic] -->|first packet| GW[Public IP in the<br/>honeynet namespace]
    GW --> OVS[Open vSwitch br0]
    OVS -->|PacketIn| C[OS-Ken controller]
    C -->|spawn| B{Backend}
    B --> FC[Firecracker:<br/>restore snapshot]
    B --> D[Docker:<br/>start container]
    B --> P[Podman:<br/>start container]
    C -->|install forward and<br/>reverse flows| OVS
    OVS -->|per-clone NAT| CL[Clone running<br/>Cowrie / sshesame / nginx]
    OVS -.->|idle timeout:<br/>FlowRemoved| C
    C -.->|teardown| CL
    CL --> M[Metrics collector<br/>JSONL events and samples]
```

- **`controller.py`**: an OS-Ken (OpenFlow 1.3) app. It answers ARP for the public address, spawns a clone on `PacketIn`, and installs forward and reverse flows with an idle timeout. When the last flow for a clone is removed, it tears the clone down. Concurrent packets from the same flow trigger only one spawn.
- **`scripts/`**: one set of scripts per backend. The Firecracker scripts build the root filesystem, boot a parent VM and snapshot it, then restore clones from that snapshot. Every backend creates each clone's network namespace, veth pair, OVS port and SNAT/DNAT rules, and tears them down again.
- **`metrics/`**: the collector. It records boot-phase events (snapshot load, VM resume, service ready) and samples memory and CPU every 2 seconds for the lifetime of each clone.
- **`benchmarks/`**: the benchmark modes: single clone, 5 and 25 concurrent clones, sustained sessions, and a phased ramp (1 → 5 → 10 → 25 clones). A T-Pot Cowrie container is included as an external baseline.
- **`analysis/`**: rebuilds every figure and summary from the raw JSONL with one command, plus normality, Kruskal–Wallis and pairwise Mann–Whitney U tests.

## Results

All results come from a single lab host, driven by synthetic trigger traffic from a test namespace. Spawn time runs from the controller receiving the first packet to the honeypot accepting connections.

**Cowrie spawn time**, mean (p95) in seconds:

| Mode | Firecracker | Docker | Podman |
|---|---|---|---|
| Single clone | **1.01** (1.19) | 2.00 (2.08) | 1.64 (1.76) |
| 5 concurrent | **1.61** (2.37) | 4.78 (7.37) | 5.32 (6.31) |
| 25 concurrent | **6.68** (10.74) | 26.07 (30.10) | 31.24 (33.88) |

- **The one-second target was met at the mean by snapshot-restored Firecracker clones for every service** at single concurrency: Cowrie 1.01 s, sshesame and nginx 0.98 s. The p95 sits just above one second (1.05 to 1.19 s).
- **Under burst load the containers degrade much faster.** At 25 concurrent clones, Cowrie took 6.7 s on Firecracker against 26 to 31 s on Docker and Podman. In the phased run, container spawn time was strongly correlated with arrival order (r = 0.85 to 0.87), which points to clone creations being serialised on the host rather than to a fixed start-up cost.
- **Containers are competitive for light services at low concurrency.** For the nginx baseline at a single clone, Docker (0.90 s) and Podman (0.91 s) were marginally faster than Firecracker (0.98 s).
- **Against T-Pot**, Firecracker's Cowrie (1.01 s) was faster than T-Pot's Cowrie container (1.32 s). Per-clone memory for Cowrie stayed nearly constant across concurrency levels (about 65 MiB for Firecracker and about 68 MiB for the containers), so total memory scales linearly with the number of clones.

![Cowrie spawn time by backend and concurrency](figures/spawn_bars_cowrie.png)

![Spawn time against arrival order in the phased benchmark](figures/spawn_scatter.png)

![T-Pot Cowrie against DSSH Cowrie clones, single instance](figures/tpot_comparison.png)

### Limitations

These results need to be read with the following caveats.

- **Proof of concept.** It ran on one host with synthetic traffic and was never exposed to live attackers, so real scanner behaviour (bursty arrivals, malformed packets, long sessions) wasn't tested.
- **Memory isn't directly comparable across backends.** Firecracker reports the VMM's resident set, which includes guest memory. The containers report cgroup memory. Compare trends within a backend, not absolute values between backends.
- **Not every Firecracker clone completed under burst load.** In the 25-concurrent runs, 46 of 75 Cowrie clones and 49 of 75 nginx clones reached readiness, so the burst-load advantage is partly a reliability trade-off.
- **The T-Pot baseline is small and warm.** It's 5 runs of a pre-built container being restarted, not a first launch.
- **The backends don't start the same way.** Firecracker resumes a pre-warmed snapshot, while the containers cold-start on every trigger.
- **Podman ran privileged, not rootless.** The custom networking needed privileged namespace entry, so Docker and Podman offer roughly equal isolation here.
- **Container CPU reads close to zero.** That's a measurement gap: the collector tracks the process subtree rather than the cgroup's CPU counters. It doesn't mean the containers used no CPU.

### What I'd do next

- **A pool of pre-resumed Firecracker VMs** to keep p95 below one second under bursts.
- **A warm pool or checkpoint/restore for containers.**
- **Rootless Podman**, which needs networking redesigned to fit an unprivileged user namespace.
- **cgroup-based CPU accounting.**
- **A run against live traffic**, behind proper containment.

## Repository layout

```text
.
├── controller.py         OS-Ken OpenFlow controller (clone on traffic, teardown on idle)
├── namespace_*.sh        honeynet namespace, OVS and test-namespace setup and cleanup
├── scripts/              per-backend clone, teardown, rootfs, parent and snapshot scripts
├── docker/ podman/       container images for Cowrie, sshesame and nginx
├── metrics/              per-clone event and sample collector
├── benchmarks/           benchmark harness (single, concurrent, sustained, phased, T-Pot)
├── analysis/             figure, summary and statistics generation from JSONL results
├── figures/              headline figures used in this README
└── docs/                 controller and namespace notes
```

# Setup and usage

## Prerequisites

- Linux with network namespaces
- Open vSwitch
- Firecracker (for microVM backend)
- Docker / Podman (for container backends)
- Python 3.10+ with OS-Ken (`pip install -r requirements.txt`)

## Host requirements

Linux host with:

- sudo, bash, curl, wget, tar, rsync, nc
- ip, iptables
- docker
- podman
- python3
- osken-manager
- Open vSwitch: ovs-vsctl, ovsdb-server, ovs-vswitchd
- KVM for Firecracker

For Firecracker host setup, KVM, and permissions, use Firecracker's getting-started guide:

https://github.com/firecracker-microvm/firecracker/blob/main/docs/getting-started.md

## Required directory layout

The scripts expect:

- the Firecracker repo one level above this project
- the Firecracker binary at:
	- ../firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug/firecracker
- the kernel at:
	- images/vmlinux-6.1.155
- Firecracker rootfs images in images/

Example:

```text
parent-dir/
├── firecracker/
└── DSSH/
		├── images/
		├── scripts/
		├── benchmarks/
		└── Makefile
```

## Clone both repos

```bash
cd ..
git clone https://github.com/firecracker-microvm/firecracker.git
cd DSSH
```

## Firecracker binary

Build from source:

```bash
cd ../firecracker
tools/devtool build
cd ../DSSH
```

Or use a release binary (preferable):

```bash
ARCH="$(uname -m)"
release_url="https://github.com/firecracker-microvm/firecracker/releases"
latest=$(basename $(curl -fsSLI -o /dev/null -w %{url_effective} ${release_url}/latest))
curl -L ${release_url}/download/${latest}/firecracker-${latest}-${ARCH}.tgz | tar -xz
mv release-${latest}-$(uname -m)/firecracker-${latest}-${ARCH} firecracker
chmod +x firecracker
mkdir -p ../firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug
mv firecracker ../firecracker/build/cargo_target/x86_64-unknown-linux-musl/debug/firecracker
```

## Firecracker kernel

Place a compatible kernel at:

```bash
mkdir -p images
# put the kernel here:
# DSSH/images/vmlinux-6.1.155
```

The Firecracker scripts use that exact path.

## Namespace and OVS

Create the honeynet namespace and isolated OVS bridge:

```bash
make namespace_setup
```

This creates the honeynet namespace, br0, and the internal OVS DB/socket setup.

Optional test namespace:

```bash
make namespace_test
```

That creates testns with source IP 192.168.1.50 for manual testing.

Cleanup:

```bash
make namespace_cleanup
```

## Service names and Firecracker IDs


| Service | Firecracker ID | Port |
|---------|----------------|------|
| cowrie | a | 2222 |
| sshesame | b | 2222 |
| nginx | c | 8080 |

## Firecracker rootfs build

You must build the rootfs before using Firecracker:

```bash
make firecracker_build_cowrie_rootfs
make firecracker_build_sshesame_rootfs
make firecracker_build_nginx_rootfs
```

These create:

- images/cowrie.ext4
- images/sshesame.ext4
- images/nginx.ext4

## Firecracker snapshot preparation

Firecracker needs a parent VM and snapshot first.

Generic flow:

```bash
make firecracker_build_<service>_rootfs (only needs to be created once)
make namespace_setup
make firecracker_parent <id>
make firecracker_snapshot <id>
make firecracker_teardown <id>
```

Examples:

```bash
make firecracker_build_cowrie_rootfs
make namespace_setup
make firecracker_parent a
make firecracker_snapshot a
make firecracker_teardown a

make firecracker_build_sshesame_rootfs
make namespace_setup
make firecracker_parent b
make firecracker_snapshot b
make firecracker_teardown b

make firecracker_build_nginx_rootfs
make namespace_setup
make firecracker_parent c
make firecracker_snapshot c
make firecracker_teardown c
```

## Running each backend

Docker / Podman

Build image:

```bash
make <backend>_<service>_image
```

Where:

- backend = docker or podman
- service = cowrie, sshesame, nginx

Examples:

```bash
make docker_cowrie_image
make podman_nginx_image
make docker_sshesame_image
```

Start controller:

```bash
make <backend>_<service>_controller
```

Examples:

```bash
make docker_cowrie_controller
make podman_sshesame_controller
make docker_nginx_controller
```

Firecracker

After the snapshot exists:

```bash
make firecracker_<service>_controller
```

Examples:

```bash
make firecracker_cowrie_controller
make firecracker_sshesame_controller
make firecracker_nginx_controller
```

## Manual connectivity check to clones

SSH services:

```bash
sudo ip netns exec testns nc -zv 192.168.1.10 2222
```

nginx:

```bash
sudo ip netns exec testns nc -zv 192.168.1.10 8080
```

## Benchmarks

All services for one backend:

ARGS is optional 

```bash
make benchmark-all-services
make benchmark-all-services ARGS="--backend <backend> --skip-tpot"
```

Examples:

```bash
make benchmark-all-services ARGS="--backend docker --skip-tpot"
make benchmark-all-services ARGS="--backend podman --skip-tpot"
make benchmark-all-services ARGS="--backend firecracker --skip-tpot"
```

Per service / per mode:

Cowrie:

```bash
make benchmark-single     ARGS="--backend <backend>"
make benchmark-concurrent ARGS="--backend <backend>"
make benchmark-sustained  ARGS="--backend <backend>"
make benchmark-phased     ARGS="--backend <backend>"
```

sshesame:

```bash
make benchmark-sshesame-single     ARGS="--backend <backend>"
make benchmark-sshesame-concurrent ARGS="--backend <backend>"
make benchmark-sshesame-sustained  ARGS="--backend <backend>"
make benchmark-sshesame-phased     ARGS="--backend <backend>"
```

nginx:

```bash
make benchmark-nginx-single     ARGS="--backend <backend>"
make benchmark-nginx-concurrent ARGS="--backend <backend>"
make benchmark-nginx-sustained  ARGS="--backend <backend>"
make benchmark-nginx-phased     ARGS="--backend <backend>"
```

Replace <backend> with docker, podman, or firecracker.

## Cleanup

Basic cleanup:

```bash
make clean
```

Full cleanup:

```bash
make full_clean
```

Removes images and rootfs 

## Short backend summary

Docker / Podman:

```bash
make namespace_setup
make <backend>_<service>_image
make <backend>_<service>_controller
```

Firecracker:

```bash
make firecracker_build_<service>_rootfs
make namespace_setup
make firecracker_parent <id>
make firecracker_snapshot <id>
make firecracker_teardown <id>
make firecracker_<service>_controller
```

## Important note

- Docker/Podman: image build only
- Firecracker: rootfs build + parent VM + snapshot required before controller start

## Quick start

Each backend has a one-shot target that sets up the namespace and launches the controller. For Firecracker, build the required rootfs first:

```bash
# Firecracker
make firecracker_build_<service>_rootfs
make firecracker_cowrie_honeynet
make firecracker_sshesame_honeynet
make firecracker_nginx_honeynet

# Docker
make docker_cowrie_honeynet
make docker_sshesame_honeynet
make docker_nginx_honeynet

# Podman
make podman_cowrie_honeynet
make podman_sshesame_honeynet
make podman_nginx_honeynet
```

## Manual workflow (Firecracker Cowrie)

```bash
# 1. Build the rootfs image
make firecracker_build_cowrie_rootfs

# 2. Set up the honeynet namespace and OVS bridge
make namespace_setup

# 3. Boot the parent VM, snapshot it, then stop it
make firecracker_parent a
make firecracker_snapshot a
make firecracker_teardown a

# 4. Start the controller (runs in the foreground)
make firecracker_cowrie_controller
```

The controller listens on `br0` inside `honeynet` and spawns a clone from the snapshot on the first packet to `PUBLIC_IP` (default `192.168.1.10`).

## Testing connectivity

```bash
make namespace_test
sudo ip netns exec testns nc -zv 192.168.1.10 2222
```

The first connection triggers clone spawn; subsequent packets are forwarded by the installed OpenFlow rules.

## Cleanup

```bash
make clean          # tear down VMs/containers and namespaces
make full_clean     # also remove built images and rootfs files
```

## Make targets reference

### Namespace

| Target | Description |
|--------|-------------|
| `make namespace_setup` | Create `honeynet` namespace and OVS bridge |
| `make namespace_cleanup` | Tear down `honeynet` namespace |
| `make namespace_test` | Create `testns` namespace for triggering traffic |

### Firecracker rootfs

| Target | Description |
|--------|-------------|
| `make firecracker_build_cowrie_rootfs` | Build `images/cowrie.ext4` |
| `make firecracker_build_sshesame_rootfs` | Build `images/sshesame.ext4` |
| `make firecracker_build_nginx_rootfs` | Build `images/nginx.ext4` |
| `make firecracker_remove_<service>_rootfs` | Remove built rootfs and build dir |

### Firecracker lifecycle

| Target | Description |
|--------|-------------|
| `make firecracker_parent <id>` | Boot parent microVM with given ID |
| `make firecracker_snapshot <id>` | Snapshot running parent VM |
| `make firecracker_clone <id> [n]` | Restore n clones from snapshot |
| `make firecracker_teardown [id]` | Tear down all VMs, or specific parent/clone |

### Docker / Podman images

| Target | Description |
|--------|-------------|
| `make docker_cowrie_image` | Build `cowrie:latest` Docker image |
| `make docker_sshesame_image` | Build `sshesame-docker:latest` |
| `make docker_nginx_image` | Build `nginx-baseline:latest` |
| `make podman_cowrie_image` | Build `cowrie-podman:latest` Podman image |
| `make podman_sshesame_image` | Build `sshesame-podman:latest` |
| `make podman_nginx_image` | Build `nginx-baseline-podman:latest` |

### Docker / Podman clone lifecycle

| Target | Description |
|--------|-------------|
| `make docker_clone [n]` | Spawn Docker clone(s) |
| `make docker_teardown [id]` | Tear down Docker clone(s) |
| `make podman_clone [n]` | Spawn Podman clone(s) |
| `make podman_teardown [id]` | Tear down Podman clone(s) |

### Benchmarks

See [benchmarks/README.md](benchmarks/README.md).

### Analysis

See [analysis/README.md](analysis/README.md).

## Networking overview

Each clone gets a unique **Clone Address (CA)** so multiple clones can share the same internal guest IP (`192.168.241.2/29`) while appearing as distinct hosts:

- **SNAT**: guest IP -> CA on outbound packets
- **DNAT**: CA -> guest IP on inbound packets
- A host route in `honeynet` directs CA traffic into the clone's network namespace

CA addressing: `CA_NET_CLASS.<idx/30>.<(idx%30)*8 + 3>` (default `CA_NET_CLASS=192.168`)

Key environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `VETH_NET_CLASS` | `10` | First octet of veth subnets |
| `CA_NET_CLASS` | `192.168` | First two octets of clone addresses |
| `GUEST_IP` | `192.168.241.2/29` | Guest IP inside the snapshot |
| `PUBLIC_IP` | `192.168.1.10` | IP the controller listens on |
