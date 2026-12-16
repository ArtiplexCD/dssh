# Honeynet namespace overview

The honeypot runs in a dedicated Linux network namespace called honeynet. Open vSwitch, the controller, and all clone networking stay inside that namespace to avoid touching the host's management network.

Never add the host's management NIC (for example, ens32) to the honeynet bridge. Keep the bridge isolated and only attach test veths or clone ports.

## Scripts

- namespace_setup.sh: creates the honeynet namespace, veth pair, OVS database and processes, and bridge br0 with 192.168.1.1/24.
- namespace_cleanup.sh: stops OVS, deletes the namespace and veths, removes OVS state directories, and clears leftover NAT rules.

## Setup and cleanup

```bash
sudo ./namespace_setup.sh
sudo ./namespace_cleanup.sh
```

## Test namespace to trigger clones

```bash
sudo ip netns add testns
sudo ip link add veth-test type veth peer name veth-br
sudo ip link set veth-br netns honeynet
sudo ip link set veth-test netns testns
sudo ip netns exec testns ip addr add 192.168.1.50/24 dev veth-test
sudo ip netns exec testns ip link set veth-test up
sudo ip netns exec testns ip link set lo up
sudo ip netns exec honeynet ovs-vsctl --db=unix:/var/run/openvswitch-hn/db.sock add-port br0 veth-br
sudo ip netns exec honeynet ip link set veth-br up
sudo ip netns exec testns ping -c 5 192.168.1.10
```

The first ICMP packet may be dropped while the controller spawns a clone and installs flows. You can watch ports appear with:

```bash
sudo ip netns exec honeynet ovs-vsctl --db=unix:/var/run/openvswitch-hn/db.sock list-ports br0
```
