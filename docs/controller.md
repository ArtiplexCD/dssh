# controller.py: OS-Ken clone controller

This controller runs inside the `honeynet` namespace, handles ARP and PacketIn events, spawns Firecracker clones, and installs OpenFlow rules to steer flows to a clone.

## Runtime model

- Controller process: `osken-manager controller.py` inside `honeynet`
- OVS bridge: `br0` inside `honeynet`
- Clone lifecycle: via `make firecracker_clone <snapshot_id> 1` and `make firecracker_teardown <clone_id>`
- Clone parser: reads machine-readable output from `scripts/firecracker_clone.sh`

## Effective configuration

The controller currently reads these settings:

- `SNAPSHOT_ID` (default `parent_cowrie`)
- `BRIDGE` (default `br0`)
- `PUBLIC_IP` (default `192.168.1.10`)
- `OVS_DB_SOCK` (default `unix:/var/run/openvswitch-hn/db.sock`)
- `ARP_MAC` (default `02:FC:00:00:00:FE`)
- `INSTALL_TABLE_MISS` (default `1`; set `0/false/no/off` to disable table-miss install)

## Start command

Recommended (same behavior as `make firecracker_cowrie_controller`):

```bash
sudo ip netns exec honeynet \
  env SNAPSHOT_ID=parent_cowrie \
      BRIDGE=br0 \
      PUBLIC_IP=192.168.1.10 \
      OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
  osken-manager controller.py
```

## Traffic flow behavior

When traffic targets `PUBLIC_IP`, the controller:

1. replies to ARP requests for `PUBLIC_IP` using `ARP_MAC`
2. spawns one clone from snapshot (`make firecracker_clone <snapshot_id> 1`)
3. ensures clone host veth is on `br0` and discovers `ofport`
4. installs OpenFlow rules:
   - forward flow: client ➜ `PUBLIC_IP` ➜ clone veth
   - reverse flow: clone **CA IP** ➜ client

Reverse matching uses clone CA (clone address), not guest IP, because clone NAT rewrites source IP from guest IP to CA.

## Teardown behavior

On flow removal / session teardown, controller runs `make firecracker_teardown <clone_id>`. Cleanup is handled by `scripts/firecracker_teardown.sh` and includes:

- clone process stop
- namespace cleanup (`fc<N>`)
- veth cleanup and OVS del-port in `honeynet`
- per-clone NAT/route cleanup

## Operational notes

- `PUBLIC_IP` is a trigger IP; ICMP may not be a reliable readiness signal. Prefer TCP test traffic (for example, port `22`).
- Verify controller attachment:

```bash
sudo ip netns exec honeynet ovs-vsctl --db=unix:/var/run/openvswitch-hn/db.sock get-controller br0
```

- Verify active flows:

```bash
sudo ip netns exec honeynet ovs-ofctl -O OpenFlow13 dump-flows br0
```

- Full cleanup:

```bash
make clean
```
