#!/usr/bin/env python3
"""
Controller for dynamic honeypot clone orchestration across multiple backends.

Backend selection is controlled by HONEYNET_BACKEND:
    - firecracker (default)
    - docker
    - podman

Clone lifecycle operations are executed via Make targets.

Backend-specific differences are limited to clone spawn/teardown commands and
metrics PID-file naming/location conventions.
"""

import argparse
import logging
import os
import subprocess
import time
from dataclasses import dataclass
from typing import Any, Dict, Optional, Tuple

from os_ken.base import app_manager
from os_ken.controller import ofp_event
from os_ken.controller.handler import MAIN_DISPATCHER, CONFIG_DISPATCHER, set_ev_cls
from os_ken.lib import hub
from os_ken.ofproto import ofproto_v1_3
from os_ken.lib.packet import packet, ethernet, ipv4, tcp, arp
from os_ken.lib.packet import ether_types

from metrics.collector import MetricsRegistry

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s - %(name)s - %(levelname)s - %(message)s'
)
logger = logging.getLogger(__name__)

OVS_DB_SOCK_DEFAULT = 'unix:/var/run/openvswitch-hn/db.sock'

# Supported backend identifiers.
BACKEND_FIRECRACKER = 'firecracker'
BACKEND_DOCKER      = 'docker'
BACKEND_PODMAN      = 'podman' 
VALID_BACKENDS      = {BACKEND_FIRECRACKER, BACKEND_DOCKER, BACKEND_PODMAN} 


@dataclass
class CloneInfo:
    """Record for a spawned clone (Firecracker microVM, Docker container, or Podman container)."""
    clone_id: str
    host_veth: str
    host_ip: str
    tap_ip: str
    guest_ip: str
    ca_ip: str          # Clone-facing address used for DNAT/SNAT flow rewriting.
    ofport: str
    ns_veth_mac: str = ""
    t_snapshot_load_ms: Optional[int] = None
    t_vm_resumed_ms:    Optional[int] = None
    t_guest_ready_ms:   Optional[int] = None


def lookup_clone_info(
    clone_id: str,
    host_veth: str,
    host_ip: str,
    tap_ip: str,
    guest_ip: str,
    ca_ip: str,
    ovs_db_sock: str,
    ns_veth_mac: str = "",
) -> CloneInfo:
    """Query the ofport of an already-attached veth and return a CloneInfo record.

    Works for Firecracker (veth<N>), Docker (dveth<N>), and Podman (pveth<N>)
    because all backends attach their host-side veth to OVS br0 in the honeynet namespace.
    """
    result = subprocess.run(
        ['ovs-vsctl', '--db', ovs_db_sock, 'get', 'Interface', host_veth, 'ofport'],
        capture_output=True,
        text=True,
        check=True,
    )
    ofport = result.stdout.strip()
    return CloneInfo(clone_id, host_veth, host_ip, tap_ip, guest_ip, ca_ip, ofport, ns_veth_mac)


def parse_clone_output(output: str) -> Dict[str, Any]:
    """Parse clone.sh / docker_clone.sh / podman_clone.sh output.

    All three scripts emit an identical key=value line format:
        clone_id=NNN netns=... host_veth=... host_ip=... ns_ip=... ...
    This parser expects the machine-readable key=value metadata line.
    """
    metadata: Dict[str, Any] = {}
    lines = output.splitlines()

    for line in lines:
        if line.startswith("clone_id="):
            parts = line.strip().split()
            for part in parts:
                if "=" not in part:
                    continue
                k, v = part.split("=", 1)
                metadata[k] = v
            if "host_veth" in metadata:
                metadata["veth_host_name"] = metadata.get("host_veth")
            if "ns_ip" in metadata:
                metadata["namespace_ip"] = metadata.get("ns_ip")
            if "tap_name" in metadata:
                metadata["tap_name"] = metadata.get("tap_name")
            break

    if "clone_id" not in metadata:
        raise ValueError("clone_id missing in clone script output")

    if "pid" in metadata:
        try:
            metadata["pid"] = int(metadata["pid"])
        except (TypeError, ValueError):
            pass

    return metadata


def _parse_optional_int(v: Any) -> Optional[int]:
    try:
        return int(v) if v is not None else None
    except (TypeError, ValueError):
        return None


def _resolve_backend() -> str:
    raw = os.environ.get('HONEYNET_BACKEND', BACKEND_FIRECRACKER).strip().lower()
    if raw not in VALID_BACKENDS:
        logger.warning(
            "Unknown HONEYNET_BACKEND=%r, falling back to '%s'", raw, BACKEND_FIRECRACKER
        )
        return BACKEND_FIRECRACKER
    return raw


# ── spawn ──────────────────────────────────────────────────────────────────────

def spawn_clone_via_make(snapshot_id: str, bridge: str, ovs_db_sock: str, cwd: str) -> CloneInfo:
    """Spawn a clone using the appropriate Makefile target for the active backend.

    For HONEYNET_BACKEND=firecracker:
        make firecracker_clone <snapshot_id> 1

    For HONEYNET_BACKEND=docker:
        make docker_clone           (no snapshot_id; docker_clone.sh manages its own counter)

    For HONEYNET_BACKEND=podman:
        make podman_clone           (no snapshot_id; podman_clone.sh manages its own counter)

    In all cases the script emits a clone_id= line parsed by parse_clone_output.
    """
    backend = _resolve_backend()
    env = os.environ.copy()
    env['OVS_DB_SOCK'] = ovs_db_sock

    if backend == BACKEND_DOCKER:
        make_args = ['make', 'docker_clone']
        env['HN_SER'] = os.environ.get('HN_SER', 'cowrie')
        logger.info("Spawning Docker clone (cwd=%s)", cwd)
    elif backend == BACKEND_PODMAN: 
        logger.info("Spawning Podman clone (cwd=%s)", cwd) 
        make_args = ['make', 'podman_clone']
        env['HN_SER'] = os.environ.get('HN_SER', 'cowrie')
    else:
        env['SNAPSHOT_ID'] = snapshot_id
        env['N'] = '1'
        make_args = ['make', 'firecracker_clone', snapshot_id, '1']
        logger.info(
            "Spawning Firecracker clone via '%s' (cwd=%s, OVS_DB_SOCK=%s)",
            ' '.join(make_args), cwd, ovs_db_sock
        )

    cmd = ['nsenter', '--net=/proc/1/ns/net', '--'] + make_args
    proc = subprocess.run(
        cmd,
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )

    if proc.returncode != 0:
        stderr_lines = proc.stderr.splitlines()[:30]
        logger.error("Clone spawn failed (exit code %d)", proc.returncode)
        for line in stderr_lines:
            logger.error("  stderr: %s", line)
        raise RuntimeError(
            f"Clone spawn exited with code {proc.returncode}. "
            f"stderr: {proc.stderr[:500]}"
        )

    for line in proc.stdout.splitlines():
        if line.startswith("clone_id="):
            logger.info("Clone script output: %s", line)
            break

    parsed = parse_clone_output(proc.stdout)

    clone_id = parsed.get("clone_id")
    host_veth = parsed.get("veth_host_name") or parsed.get("host_veth")
    host_ip   = parsed.get("host_ip")
    tap_ip    = parsed.get("tap_ip") or "0.0.0.0"
    guest_ip  = parsed.get("guest_ip") or parsed.get("namespace_ip") or "0.0.0.0"
    ca_ip     = parsed.get("ca_ip")
    ns_veth_mac = parsed.get("ns_veth_mac", "")

    if not (clone_id and host_veth and host_ip and ca_ip):
        raise RuntimeError(
            f"Could not parse clone information from script output. "
            f"Got: clone_id={clone_id}, host_veth={host_veth}, "
            f"host_ip={host_ip}, ca_ip={ca_ip}. "
            f"Full output:\n{proc.stdout[:500]}"
        )

    info = lookup_clone_info(
        clone_id, host_veth, host_ip, tap_ip, guest_ip, ca_ip, ovs_db_sock, ns_veth_mac
    )

    info.t_snapshot_load_ms = _parse_optional_int(parsed.get('t_snapshot_load_ms'))
    info.t_vm_resumed_ms    = _parse_optional_int(parsed.get('t_vm_resumed_ms'))
    info.t_guest_ready_ms   = _parse_optional_int(parsed.get('t_guest_ready_ms'))

    return info


# ── teardown ───────────────────────────────────────────────────────────────────

def teardown_clone_via_make(clone_id: str, cwd: str) -> None:
    """Tear down a clone using the appropriate Makefile target for the active backend.

    For HONEYNET_BACKEND=firecracker: make firecracker_teardown <clone_id>
    For HONEYNET_BACKEND=docker:      make docker_teardown <clone_id>
    For HONEYNET_BACKEND=podman:      make podman_teardown <clone_id>
    """
    backend = _resolve_backend()
    env = os.environ.copy()

    if backend == BACKEND_DOCKER:
        make_target = 'docker_teardown'
    elif backend == BACKEND_PODMAN:
        make_target = 'podman_teardown'
    else:
        make_target = 'firecracker_teardown'

    logger.info(
        "Tearing down clone %s via '%s %s' (cwd=%s)",
        clone_id, make_target, clone_id, cwd
    )

    try:
        cmd = ['nsenter', '--net=/proc/1/ns/net', '--', 'make', make_target, clone_id]
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

        if proc.returncode != 0:
            for line in proc.stderr.splitlines()[:20]:
                logger.warning("  teardown stderr: %s", line)
            return

        logger.info("Successfully tore down clone %s", clone_id)

    except FileNotFoundError:
        logger.error("make command not found for teardown")
    except Exception as exc:
        logger.error("Teardown failed for clone %s: %s", clone_id, exc)



class HoneypotRyuController(app_manager.OSKenApp):
    OFP_VERSIONS = [ofproto_v1_3.OFP_VERSION]

    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)

        self.backend = _resolve_backend()

        self.snapshot_id     = os.environ.get('SNAPSHOT_ID', 'parent_cowrie')
        self.bridge          = os.environ.get('BRIDGE', 'br0')
        self.ovs_db_sock     = (
            os.environ.get('OVS_DB_SOCK', OVS_DB_SOCK_DEFAULT).strip()
            or OVS_DB_SOCK_DEFAULT
        )
        install_table_miss   = os.environ.get('INSTALL_TABLE_MISS', '1').strip().lower()
        self.install_table_miss = install_table_miss not in {'0', 'false', 'no', 'off'}
        self.public_ip       = os.environ.get('PUBLIC_IP', '192.168.1.10')
        self.arp_mac         = os.environ.get('ARP_MAC', '02:FC:00:00:00:FE')
        self.flow_idle_timeout = int(os.environ.get('FLOW_IDLE_TIMEOUT', '15'))

        self.project_root = os.path.dirname(os.path.abspath(__file__))

        self.logger.info(
            "Backend: %s | project_root: %s", self.backend.upper(), self.project_root
        )

        self.metrics_registry = MetricsRegistry(
            state_dir=os.path.join(self.project_root, 'tmp'),
            sample_interval=float(os.environ.get('METRICS_SAMPLE_INTERVAL', '2.0')),
        )
        self.logger.info(
            "Metrics registry ready (interval=%ss, output=tmp/clone_*.metrics.jsonl)",
            os.environ.get('METRICS_SAMPLE_INTERVAL', '2.0'),
        )

        self.flow_map:         Dict[Tuple[str, int, str, int], CloneInfo] = {}
        self.flow_cookie_map:  Dict[int, Tuple[str, int, str, int]] = {}
        self.flow_key_cookie:  Dict[Tuple[str, int, str, int], int] = {}
        self.clone_refcount:   Dict[str, int] = {}
        self._cookie_counter = 1
        self._pending_spawns: set = set()


    def _spawn_clone_async(self, ev, flow_key, clone_id_for_logging):
        msg        = ev.msg
        datapath   = msg.datapath
        ofproto    = datapath.ofproto
        parser     = datapath.ofproto_parser
        in_port    = msg.match['in_port']
        pkt        = packet.Packet(msg.data)
        eth        = pkt.get_protocol(ethernet.ethernet)
        client_mac = eth.src
        raw_data   = bytes(msg.data)

        spawn_requested_at = time.time()

        try:
            clone = spawn_clone_via_make(
                self.snapshot_id, self.bridge, self.ovs_db_sock, self.project_root
            )
            self.flow_map[flow_key] = clone
            self.clone_refcount[clone.clone_id] = (
                self.clone_refcount.get(clone.clone_id, 0) + 1
            )

            # Start metrics collection after resolving backend/service-specific file naming.
            if self.backend == BACKEND_DOCKER:
                svc = os.environ.get("HN_SER", "cowrie")
                if svc == "cowrie":
                    _pid_file = os.path.join(
                        self.project_root, 'tmp', f'docker_clone_{clone.clone_id}.pid'
                    )
                else:
                    _pid_file = os.path.join(
                        self.project_root, 'tmp', f'docker_{svc}_clone_{clone.clone_id}.pid'
                    )
            elif self.backend == BACKEND_PODMAN:
                svc = os.environ.get("HN_SER", "cowrie")
                if svc == "cowrie":
                    _pid_file = os.path.join(
                        self.project_root, 'tmp', f'podman_clone_{clone.clone_id}.pid'
                    )
                else:
                    _pid_file = os.path.join(
                        self.project_root, 'tmp', f'podman_{svc}_clone_{clone.clone_id}.pid'
                    )
            else:
                _pid_file = os.path.join(
                    self.project_root, 'tmp', f'clone_{clone.clone_id}.pid'
                )

            _proc_pid: Optional[int] = None
            try:
                with open(_pid_file) as _pf:
                    _proc_pid = int(_pf.read().strip())
            except (OSError, ValueError) as _exc:
                self.logger.warning(
                    "[Metrics] Could not read PID file %s: %s", _pid_file, _exc
                )

            if _proc_pid is not None:
                _boot_metrics: Dict[str, Any] = {
                    'technology':         self.backend,
                    'total_spawn_ms':     int((time.time() - spawn_requested_at) * 1000),
                    't_snapshot_load_ms': clone.t_snapshot_load_ms,
                    't_vm_resumed_ms':    clone.t_vm_resumed_ms,
                    't_guest_ready_ms':   clone.t_guest_ready_ms,
                }
                self.metrics_registry.start_clone(
                    clone.clone_id, _proc_pid, _boot_metrics,
                    technology=self.backend,
                )
                self.logger.info(
                    "[Metrics] Collection started for clone %s (PID %d) | "
                    "backend=%s  guest_ready=%sms  total_spawn=%dms",
                    clone.clone_id, _proc_pid, self.backend,
                    clone.t_guest_ready_ms,
                    _boot_metrics['total_spawn_ms'],
                )

            # Set the cookie before any yield so duplicate PacketIn events
            # for the same flow key can skip flow installation.
            cookie = self._cookie_counter
            self._cookie_counter += 1
            self.flow_cookie_map[cookie]    = flow_key
            self.flow_key_cookie[flow_key]  = cookie

            self.logger.info(
                "[AsyncSpawn] Clone ready: id=%s veth=%s ofport=%s host_ip=%s ca_ip=%s",
                clone.clone_id, clone.host_veth, clone.ofport,
                clone.host_ip, clone.ca_ip
            )

            ip_pkt  = pkt.get_protocol(ipv4.ipv4)
            tcp_pkt = pkt.get_protocol(tcp.tcp)

            fwd_kwargs: Dict[str, Any] = dict(
                in_port=in_port,
                eth_type=0x0800,
                ipv4_src=ip_pkt.src,
                ipv4_dst=self.public_ip,
                ip_proto=6,
                tcp_src=tcp_pkt.src_port,
                tcp_dst=tcp_pkt.dst_port,
            )
            rev_kwargs: Dict[str, Any] = dict(
                in_port=int(clone.ofport),
                eth_type=0x0800,
                ipv4_src=clone.ca_ip.split('/')[0],
                ipv4_dst=ip_pkt.src,
                ip_proto=6,
                tcp_src=tcp_pkt.dst_port,
                tcp_dst=tcp_pkt.src_port,
            )

            match_fwd  = parser.OFPMatch(**fwd_kwargs)
            actions_fwd = [
                parser.OFPActionSetField(eth_dst=clone.ns_veth_mac),
                parser.OFPActionSetField(ipv4_dst=clone.ca_ip.split('/')[0]),
                parser.OFPActionOutput(int(clone.ofport)),
            ]
            match_rev  = parser.OFPMatch(**rev_kwargs)
            actions_rev = [
                parser.OFPActionSetField(eth_dst=client_mac),
                parser.OFPActionSetField(eth_src=self.arp_mac),
                parser.OFPActionSetField(ipv4_src=self.public_ip),
                parser.OFPActionOutput(in_port),
            ]

            self.add_flow(
                datapath, priority=100, match=match_fwd, actions=actions_fwd,
                idle_timeout=self.flow_idle_timeout, cookie=cookie,
                flags=ofproto.OFPFF_SEND_FLOW_REM,
            )
            self.add_flow(
                datapath, priority=100, match=match_rev, actions=actions_rev,
                idle_timeout=self.flow_idle_timeout, cookie=cookie,
                flags=ofproto.OFPFF_SEND_FLOW_REM,
            )

            _collector = self.metrics_registry.get(clone.clone_id)
            if _collector is not None:
                _collector.record_event(
                    "flow_installed",
                    ms_since_spawn=int((time.time() - spawn_requested_at) * 1000),
                )

            # Re-inject the first packet so the initiating connection attempt is preserved.
            reinject = parser.OFPPacketOut(
                datapath=datapath,
                buffer_id=ofproto.OFP_NO_BUFFER,
                in_port=ofproto.OFPP_CONTROLLER,
                actions=actions_fwd,
                data=raw_data,
            )
            datapath.send_msg(reinject)

        except Exception as exc:
            self.logger.error(
                "[AsyncSpawn] Failed to spawn clone %s: %s",
                clone_id_for_logging, exc, exc_info=True
            )
            if flow_key in self.flow_map:
                del self.flow_map[flow_key]
            if flow_key in self.flow_key_cookie:
                cookie_to_remove = self.flow_key_cookie.pop(flow_key)
                self.flow_cookie_map.pop(cookie_to_remove, None)
        finally:
            self._pending_spawns.discard(flow_key)


    @set_ev_cls(ofp_event.EventOFPSwitchFeatures, CONFIG_DISPATCHER)
    def switch_features_handler(self, ev):
        if not self.install_table_miss:
            self.logger.info("Skipping table-miss flow (INSTALL_TABLE_MISS=0)")
            return
        datapath = ev.msg.datapath
        ofproto  = datapath.ofproto
        parser   = datapath.ofproto_parser

        match   = parser.OFPMatch()
        actions = [parser.OFPActionOutput(ofproto.OFPP_CONTROLLER, ofproto.OFPCML_NO_BUFFER)]
        self.logger.info("Installing table-miss flow on datapath %s", datapath.id)
        self.add_flow(datapath, 0, match, actions)

        match_arp   = parser.OFPMatch(eth_type=0x0806)
        actions_arp = [parser.OFPActionOutput(ofproto.OFPP_CONTROLLER, ofproto.OFPCML_NO_BUFFER)]
        self.add_flow(datapath, 10, match_arp, actions_arp)

    def add_flow(self, datapath, priority, match, actions,
                 idle_timeout=0, hard_timeout=0, cookie=0, flags=0):
        ofproto = datapath.ofproto
        parser  = datapath.ofproto_parser
        inst = [parser.OFPInstructionActions(ofproto.OFPIT_APPLY_ACTIONS, actions)]
        mod  = parser.OFPFlowMod(
            datapath=datapath, priority=priority, match=match, instructions=inst,
            idle_timeout=idle_timeout, hard_timeout=hard_timeout,
            cookie=cookie, flags=flags,
        )
        datapath.send_msg(mod)
        self.logger.debug("Flow installed: %s", match)


    @set_ev_cls(ofp_event.EventOFPPacketIn, MAIN_DISPATCHER)
    def packet_in_handler(self, ev):
        msg      = ev.msg
        datapath = msg.datapath
        ofproto  = datapath.ofproto
        parser   = datapath.ofproto_parser
        in_port  = msg.match['in_port']
        pkt      = packet.Packet(msg.data)
        eth      = pkt.get_protocol(ethernet.ethernet)
        if eth is None:
            return
        client_mac = eth.src

        if eth.ethertype == ether_types.ETH_TYPE_ARP:
            arp_pkt = pkt.get_protocol(arp.arp)
            if (arp_pkt
                    and arp_pkt.opcode == arp.ARP_REQUEST
                    and arp_pkt.dst_ip == self.public_ip):
                e = ethernet.ethernet(
                    dst=eth.src, src=self.arp_mac,
                    ethertype=ether_types.ETH_TYPE_ARP,
                )
                a = arp.arp(
                    opcode=arp.ARP_REPLY,
                    src_mac=self.arp_mac, src_ip=self.public_ip,
                    dst_mac=eth.src,      dst_ip=arp_pkt.src_ip,
                )
                reply_pkt = packet.Packet()
                reply_pkt.add_protocol(e)
                reply_pkt.add_protocol(a)
                reply_pkt.serialize()
                actions = [parser.OFPActionOutput(in_port)]
                out = parser.OFPPacketOut(
                    datapath=datapath,
                    buffer_id=ofproto.OFP_NO_BUFFER,
                    in_port=ofproto.OFPP_CONTROLLER,
                    actions=actions, data=reply_pkt.data,
                )
                datapath.send_msg(out)
            return

        if eth.ethertype != ether_types.ETH_TYPE_IP:
            return
        ip_pkt = pkt.get_protocol(ipv4.ipv4)
        if ip_pkt is None:
            return
        if ip_pkt.dst != self.public_ip:
            return

        # Only TCP traffic should trigger clone spawning.
        if ip_pkt.proto != 6:
            return

        tcp_pkt = pkt.get_protocol(tcp.tcp)
        if tcp_pkt is None:
            return

        flow_key = (ip_pkt.src, tcp_pkt.src_port, ip_pkt.dst, tcp_pkt.dst_port)
        raw_data = bytes(msg.data)
        clone    = self.flow_map.get(flow_key)

        if clone is None:
            if flow_key in self._pending_spawns:
                self.logger.debug(
                    "[PacketIn] Spawn in progress for %s:%d->%s:%d",
                    flow_key[0], flow_key[1], flow_key[2], flow_key[3]
                )
                return
            self.logger.info(
                "[PacketIn] Spawning %s clone for %s:%d->%s:%d",
                self.backend, flow_key[0], flow_key[1], flow_key[2], flow_key[3]
            )
            self._pending_spawns.add(flow_key)
            hub.spawn(self._spawn_clone_async, ev, flow_key, f"flow_{flow_key}")
            return

        if flow_key in self.flow_key_cookie:
            return

        cookie = self._cookie_counter
        self._cookie_counter += 1
        self.flow_cookie_map[cookie]   = flow_key
        self.flow_key_cookie[flow_key] = cookie

        fwd_kwargs: Dict[str, Any] = dict(
            in_port=in_port, eth_type=0x0800,
            ipv4_src=ip_pkt.src, ipv4_dst=self.public_ip,
            ip_proto=6, tcp_src=tcp_pkt.src_port, tcp_dst=tcp_pkt.dst_port,
        )
        rev_kwargs: Dict[str, Any] = dict(
            in_port=int(clone.ofport), eth_type=0x0800,
            ipv4_src=clone.ca_ip.split('/')[0], ipv4_dst=ip_pkt.src,
            ip_proto=6, tcp_src=tcp_pkt.dst_port, tcp_dst=tcp_pkt.src_port,
        )

        match_fwd   = parser.OFPMatch(**fwd_kwargs)
        actions_fwd = [
            parser.OFPActionSetField(eth_dst=clone.ns_veth_mac),
            parser.OFPActionSetField(ipv4_dst=clone.ca_ip.split('/')[0]),
            parser.OFPActionOutput(int(clone.ofport)),
        ]
        match_rev   = parser.OFPMatch(**rev_kwargs)
        actions_rev = [
            parser.OFPActionSetField(eth_dst=client_mac),
            parser.OFPActionSetField(eth_src=self.arp_mac),
            parser.OFPActionSetField(ipv4_src=self.public_ip),
            parser.OFPActionOutput(in_port),
        ]

        self.add_flow(
            datapath, priority=100, match=match_fwd, actions=actions_fwd,
            idle_timeout=self.flow_idle_timeout, cookie=cookie,
            flags=ofproto.OFPFF_SEND_FLOW_REM,
        )
        self.add_flow(
            datapath, priority=100, match=match_rev, actions=actions_rev,
            idle_timeout=self.flow_idle_timeout, cookie=cookie,
            flags=ofproto.OFPFF_SEND_FLOW_REM,
        )

    @set_ev_cls(ofp_event.EventOFPFlowRemoved, MAIN_DISPATCHER)
    def flow_removed_handler(self, ev):
        msg      = ev.msg
        cookie   = msg.cookie
        flow_key = self.flow_cookie_map.pop(cookie, None)
        if flow_key is None:
            return
        self.flow_key_cookie.pop(flow_key, None)
        clone = self.flow_map.pop(flow_key, None)
        if clone is None:
            return
        clone_id  = clone.clone_id
        remaining = self.clone_refcount.get(clone_id, 0) - 1
        if remaining <= 0:
            self.clone_refcount.pop(clone_id, None)
            self.logger.info("[FlowRemoved] Tearing down clone %s (refcount=0)", clone_id)
            self.metrics_registry.stop_clone(clone_id)
            try:
                teardown_clone_via_make(clone_id, self.project_root)
            except Exception as exc:
                self.logger.error(
                    "[FlowRemoved] Teardown failed for clone %s: %s", clone_id, exc,
                    exc_info=True
                )
        else:
            self.clone_refcount[clone_id] = remaining
            self.logger.debug(
                "[FlowRemoved] Clone %s refcount -> %d", clone_id, remaining
            )



def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Controller CLI helper")
    sub = p.add_subparsers(dest="command")

    spawn_p = sub.add_parser("spawn", help="Spawn a clone locally")
    spawn_p.add_argument("--snapshot-id",  default=os.environ.get('SNAPSHOT_ID', 'parent_cowrie'))
    spawn_p.add_argument("--bridge",       default=os.environ.get('BRIDGE', 'br0'))
    spawn_p.add_argument("--ovs-db-sock",  default=os.environ.get('OVS_DB_SOCK', OVS_DB_SOCK_DEFAULT))

    td_p = sub.add_parser("teardown", help="Tear down a clone locally")
    td_p.add_argument("clone_id")

    return p


def main() -> None:
    parser = build_arg_parser()
    args   = parser.parse_args()
    if not args.command:
        parser.print_help()
        return

    project_root = os.path.dirname(os.path.abspath(__file__))
    ovs_db_sock  = (
        os.environ.get('OVS_DB_SOCK', OVS_DB_SOCK_DEFAULT).strip()
        or OVS_DB_SOCK_DEFAULT
    )

    if args.command == "spawn":
        try:
            clone = spawn_clone_via_make(
                args.snapshot_id,
                args.bridge,
                (args.ovs_db_sock or "").strip() or ovs_db_sock,
                project_root,
            )
            logger.info(
                "CLI: Spawned clone %s (ofport=%s veth=%s ca_ip=%s)",
                clone.clone_id, clone.ofport, clone.host_veth, clone.ca_ip
            )
        except Exception as exc:
            logger.error("CLI: Spawn failed: %s", exc, exc_info=True)

    if args.command == "teardown":
        try:
            teardown_clone_via_make(args.clone_id, project_root)
            logger.info("CLI: Teardown complete for clone %s", args.clone_id)
        except Exception as exc:
            logger.error("CLI: Teardown failed for %s: %s", args.clone_id, exc, exc_info=True)


if __name__ == "__main__":
    main()