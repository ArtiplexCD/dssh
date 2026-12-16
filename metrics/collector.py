"""
metrics/collector.py
====================
Per-clone resource metrics collector for the dynamic honeynet.

Memory collection strategy
--------------------------
Firecracker
    /proc/<fc_pid>/status → VmRSS.  The Firecracker process is the sole owner
    of all guest memory pages so VmRSS == actual container memory cost.

Docker / Podman
    cgroup memory.current (v2) or memory.usage_in_bytes (v1), resolved via
    /proc/<container_pid>/cgroup.  This counts ALL processes inside the
    container cgroup and is exactly what 'docker stats' reports.  It avoids
    the ~22% over-count that /proc/<pid>/status VmRSS produces for containers
    because shared library pages (libc, libpython, …) are charged only once
    per physical page, not once per container process.

    Three cgroup memory fields are written per sample:
        cgroup_mem_current_kib  total (anon + page cache)
        cgroup_mem_anon_kib     working set; freed on container stop
        cgroup_mem_cache_kib    reclaimable page cache

    If the cgroup path cannot be resolved (unexpected kernel config),
    the collector falls back silently to /proc/<pid>/status VmRSS and
    logs a warning.

Network / I/O collection
------------------------
Network stats still come from /proc/<pid>/net/dev, which resolves to the
container's network namespace for all three backends — no nsenter needed.
I/O stats come from /proc/<pid>/io as before.

CPU collection
--------------
CPU% is still derived from /proc/<pid>/stat jiffies.  For Docker/Podman this
measures the init-process subtree because Linux propagates child CPU time
upward in /proc; for a single-process container (twistd) this is exact.  Full
cgroup cpu.stat collection is a future improvement.
"""

import json
import logging
import os
import time
from dataclasses import asdict, dataclass
from typing import Any, Dict, Optional

from os_ken.lib import hub

logger = logging.getLogger(__name__)


# ── /proc readers ──────────────────────────────────────────────────────────────

def _read_proc_status(pid: int) -> Dict[str, Any]:
    result: Dict[str, Any] = {}
    _WANT = {
        "VmRSS":                      "vmrss_kib",
        "VmSize":                     "vmsize_kib",
        "VmPeak":                     "vmpeak_kib",
        "VmSwap":                     "vmswap_kib",
        "Threads":                    "threads",
        "voluntary_ctxt_switches":    "voluntary_ctxt_switches",
        "nonvoluntary_ctxt_switches": "nonvoluntary_ctxt_switches",
    }
    try:
        with open(f"/proc/{pid}/status") as fh:
            for line in fh:
                parts = line.split()
                if not parts:
                    continue
                key = parts[0].rstrip(":")
                dest = _WANT.get(key)
                if dest and len(parts) >= 2:
                    try:
                        result[dest] = int(parts[1])
                    except ValueError:
                        pass
    except (FileNotFoundError, ProcessLookupError, PermissionError):
        pass
    return result


def _read_proc_stat_cpu(pid: int):
    try:
        with open(f"/proc/{pid}/stat") as fh:
            raw = fh.read()
        rparen = raw.rfind(")")
        if rparen == -1:
            return None, None
        fields = raw[rparen + 2:].split()
        return int(fields[11]), int(fields[12])
    except (FileNotFoundError, ProcessLookupError, PermissionError,
            ValueError, IndexError):
        return None, None


def _read_system_total_jiffies() -> int:
    try:
        with open("/proc/stat") as fh:
            line = fh.readline()
        return sum(int(x) for x in line.split()[1:])
    except (FileNotFoundError, ValueError):
        return 0


def _read_proc_io(pid: int) -> Dict[str, int]:
    result: Dict[str, int] = {}
    _WANT = {"rchar", "wchar", "read_bytes", "write_bytes", "syscr", "syscw"}
    try:
        with open(f"/proc/{pid}/io") as fh:
            for line in fh:
                key, _, val = line.partition(":")
                key = key.strip()
                if key in _WANT:
                    try:
                        result[key] = int(val.strip())
                    except ValueError:
                        pass
    except (FileNotFoundError, ProcessLookupError, PermissionError):
        pass
    return result


def _read_net_dev(pid: int) -> Dict[str, Dict[str, int]]:
    """Read /proc/<pid>/net/dev.

    This resolves to the network namespace of the process:
    - For a Firecracker clone PID: the fc<N> namespace (shows tap_parent_a, veth0)
    - For a Docker container PID: the container's namespace (shows eth0, lo)
    - For a Podman container PID: the container's namespace (shows eth0, lo)

    In all cases we get per-clone network statistics without nsenter.
    """
    result: Dict[str, Dict[str, int]] = {}
    try:
        with open(f"/proc/{pid}/net/dev") as fh:
            lines = fh.readlines()
        for line in lines[2:]:
            line = line.strip()
            if not line:
                continue
            iface, _, rest = line.partition(":")
            iface = iface.strip()
            fields = rest.split()
            if len(fields) >= 10:
                result[iface] = {
                    "rx_bytes":   int(fields[0]),
                    "rx_packets": int(fields[1]),
                    "tx_bytes":   int(fields[8]),
                    "tx_packets": int(fields[9]),
                }
    except (FileNotFoundError, ProcessLookupError, PermissionError, ValueError):
        pass
    return result


# ── cgroup readers ─────────────────────────────────────────────────────────────

def _resolve_cgroup_dir(pid: int) -> str:
    """Find the cgroup directory for a PID via /proc/<pid>/cgroup.

    Works for both cgroup v2 (unified hierarchy) and cgroup v1 (memory
    controller).  Returns the filesystem path to the cgroup directory, or an
    empty string if it cannot be resolved.

    Examples:
        v2: /sys/fs/cgroup/system.slice/docker-<id>.scope
        v2: /sys/fs/cgroup/machine.slice/libpod-<id>.scope
        v1: /sys/fs/cgroup/memory/docker/<id>
    """
    try:
        with open(f"/proc/{pid}/cgroup") as fh:
            lines = fh.readlines()
    except (FileNotFoundError, ProcessLookupError, PermissionError):
        return ""

    # ── cgroup v2: single line "0::<relative_path>" ───────────────────────────
    for line in lines:
        parts = line.strip().split(":", 2)
        if len(parts) == 3 and parts[0] == "0" and parts[1] == "":
            rel = parts[2].lstrip("/")
            if not rel or rel == ".":
                continue
            path = f"/sys/fs/cgroup/{rel}"
            if os.path.isdir(path):
                return path

    # ── cgroup v1: look for the memory controller ──────────────────────────────
    for line in lines:
        parts = line.strip().split(":", 2)
        if len(parts) == 3 and "memory" in parts[1]:
            rel = parts[2].lstrip("/")
            # v1 memory controller mount: /sys/fs/cgroup/memory/<rel>
            path = f"/sys/fs/cgroup/memory/{rel}"
            if os.path.isdir(path):
                return path

    return ""


def _read_cgroup_memory(cgroup_dir: str) -> Dict[str, int]:
    """Read memory metrics from a cgroup directory.

    Supports both cgroup v2 (memory.current + memory.stat) and cgroup v1
    (memory.usage_in_bytes + memory.stat).

    Returns a dict with keys:
        current_bytes   total memory used (anon + page cache)
        anon_bytes      anonymous (heap/stack) — freed on container stop
        cache_bytes     page cache — reclaimable
    """
    result: Dict[str, int] = {}
    if not cgroup_dir:
        return result

    # ── cgroup v2 ──────────────────────────────────────────────────────────────
    mem_current_path = os.path.join(cgroup_dir, "memory.current")
    mem_stat_path    = os.path.join(cgroup_dir, "memory.stat")

    if os.path.exists(mem_current_path):
        try:
            result["current_bytes"] = int(
                open(mem_current_path).read().strip()
            )
        except (ValueError, OSError):
            pass

        if os.path.exists(mem_stat_path):
            try:
                with open(mem_stat_path) as fh:
                    for line in fh:
                        k, _, v = line.partition(" ")
                        k = k.strip()
                        if k == "anon":
                            result["anon_bytes"] = int(v.strip())
                        elif k == "file":
                            # "file" is the page cache key in cgroup v2
                            result["cache_bytes"] = int(v.strip())
            except (ValueError, OSError):
                pass
        return result

    # ── cgroup v1 ──────────────────────────────────────────────────────────────
    mem_usage_path  = os.path.join(cgroup_dir, "memory.usage_in_bytes")
    mem_stat_v1_path = os.path.join(cgroup_dir, "memory.stat")

    if os.path.exists(mem_usage_path):
        try:
            result["current_bytes"] = int(
                open(mem_usage_path).read().strip()
            )
        except (ValueError, OSError):
            pass

        if os.path.exists(mem_stat_v1_path):
            try:
                with open(mem_stat_v1_path) as fh:
                    for line in fh:
                        k, _, v = line.partition(" ")
                        k = k.strip()
                        if k == "cache":
                            result["cache_bytes"] = int(v.strip())
                        elif k == "rss":
                            # v1 "rss" ≈ v2 "anon"
                            result["anon_bytes"] = int(v.strip())
            except (ValueError, OSError):
                pass

    return result


# ── sample dataclass ───────────────────────────────────────────────────────────

@dataclass
class ProcSample:
    """One periodic snapshot.  Field semantics are technology-neutral.

    Memory fields
    -------------
    vmrss_kib               VmRSS of the tracked process (/proc/<pid>/status).
                            Accurate for Firecracker; may include shared library
                            pages for Docker/Podman — use cgroup_mem_* instead.

    cgroup_mem_current_kib  Cgroup memory.current (all procs + page cache).
                            Docker/Podman only; 0 for Firecracker.
    cgroup_mem_anon_kib     Cgroup anonymous memory (working set).
    cgroup_mem_cache_kib    Cgroup page cache (reclaimable).

    Network fields
    --------------
    primary_iface tracks the main network interface:
        Firecracker  → tap_parent_a  (guest ↔ hypervisor)
        Docker       → eth0          (wired by docker_clone.sh)
        Podman       → eth0          (wired by podman_clone.sh)
    secondary_iface tracks the host-facing veth:
        Firecracker  → veth0
        Docker/Podman→ lo  (not useful but keeps the schema consistent)

    All network stats are stored under the "tap_*" / "veth_*" keys so that
    report.py can process all three backends without modification.
    """
    ts: float
    pid: int

    # ── Memory — /proc ─────────────────────────────────────────────────────────
    vmrss_kib:  int = 0
    vmsize_kib: int = 0
    vmpeak_kib: int = 0
    vmswap_kib: int = 0
    threads:    int = 0

    # ── Memory — cgroup (Docker/Podman only; 0 for Firecracker) ────────────────
    cgroup_mem_current_kib: int = 0   # memory.current ÷ 1024
    cgroup_mem_anon_kib:    int = 0   # anon (non-reclaimable working set)
    cgroup_mem_cache_kib:   int = 0   # file/cache (reclaimable page cache)

    # ── CPU (raw jiffies + derived %) ──────────────────────────────────────────
    utime:                int = 0
    stime:                int = 0
    system_total_jiffies: int = 0
    cpu_pct:            float = 0.0

    # ── I/O (cumulative bytes) ──────────────────────────────────────────────────
    io_rchar:       int = 0
    io_wchar:       int = 0
    io_read_bytes:  int = 0
    io_write_bytes: int = 0

    # ── Network — primary interface ────────────────────────────────────────────
    tap_rx_bytes:   int = 0
    tap_rx_packets: int = 0
    tap_tx_bytes:   int = 0
    tap_tx_packets: int = 0

    # ── Network — secondary interface ──────────────────────────────────────────
    veth_rx_bytes:   int = 0
    veth_rx_packets: int = 0
    veth_tx_bytes:   int = 0
    veth_tx_packets: int = 0


# ── per-clone collector ────────────────────────────────────────────────────────

class CloneCollector:
    """Samples /proc (and cgroup for containers) for one clone and writes JSONL.

    Interface mapping:
        Firecracker:   primary=tap_parent_a, secondary=veth0
        Docker:        primary=eth0,         secondary=lo
        Podman:        primary=eth0,         secondary=lo

    Memory mapping:
        Firecracker:   vmrss_kib from /proc/<pid>/status
        Docker/Podman: cgroup_mem_current_kib from cgroup memory.current
                       (vmrss_kib still recorded for reference)
    """

    def __init__(
        self,
        clone_id: str,
        state_dir: str,
        sample_interval: float = 2.0,
        technology: str = "firecracker",
    ) -> None:
        self.clone_id        = clone_id
        self.state_dir       = state_dir
        self.sample_interval = sample_interval
        self.technology      = technology

        # Network interface names per backend
        if technology in ("docker", "podman"):
            self.primary_iface   = "eth0"
            self.secondary_iface = "lo"
        else:
            # Firecracker (and any future VM backend)
            self.primary_iface   = "tap_parent_a"
            self.secondary_iface = "veth0"

        self._metrics_path  = os.path.join(state_dir, f"clone_{clone_id}.metrics.jsonl")
        self._greenlet      = None
        self._running       = False
        self._pid: Optional[int]           = None
        self._cgroup_dir: str              = ""   # resolved in start()
        self._prev_sample: Optional[ProcSample] = None
        self._start_ts: float              = 0.0
        self._log = logging.getLogger(f"{__name__}.{clone_id}")

    def start(self, pid: int, boot_metrics: Optional[Dict[str, Any]] = None) -> None:
        self._pid      = pid
        self._start_ts = time.time()
        self._running  = True

        # Resolve cgroup path for container backends
        if self.technology in ("docker", "podman"):
            self._cgroup_dir = _resolve_cgroup_dir(pid)
            if self._cgroup_dir:
                self._log.info(
                    "Cgroup memory source: %s/memory.current", self._cgroup_dir
                )
            else:
                self._log.warning(
                    "Could not resolve cgroup dir for PID %d — "
                    "falling back to /proc VmRSS for memory", pid
                )

        self._write_event(
            "collector_start",
            pid=pid,
            technology=self.technology,
            primary_iface=self.primary_iface,
            secondary_iface=self.secondary_iface,
            cgroup_dir=self._cgroup_dir,
            boot_metrics=boot_metrics or {},
        )
        self._greenlet = hub.spawn(self._sample_loop)
        self._log.info(
            "Metrics collection started for clone %s (PID %d, backend=%s, "
            "iface=%s, cgroup=%s)",
            self.clone_id, pid, self.technology, self.primary_iface,
            self._cgroup_dir or "none (using proc)",
        )

    def stop(self) -> None:
        if not self._running:
            return
        self._running = False
        if self._greenlet is not None:
            self._greenlet.kill()   # parentheses required — kill is a method call
            self._greenlet = None
        self._write_event(
            "collector_stop",
            lifetime_s=round(time.time() - self._start_ts, 3),
        )
        self._log.info("Metrics collection stopped for clone %s", self.clone_id)

    def record_event(self, event_type: str, **kwargs: Any) -> None:
        self._write_event(event_type, **kwargs)

    # ── sampling greenlet ──────────────────────────────────────────────────────

    def _sample_loop(self) -> None:
        while self._running:
            try:
                self._take_sample()
            except Exception as exc:
                self._log.debug("Sample error for clone %s: %s", self.clone_id, exc)
            hub.sleep(self.sample_interval)

    def _take_sample(self) -> None:
        pid = self._pid
        if pid is None:
            return

        now          = time.time()
        status       = _read_proc_status(pid)
        utime, stime = _read_proc_stat_cpu(pid)

        if utime is None:
            self._running = False
            self._write_event("process_gone", pid=pid, ts=now)
            return

        sys_jiffies = _read_system_total_jiffies()
        io          = _read_proc_io(pid)
        net         = _read_net_dev(pid)

        primary   = net.get(self.primary_iface,   {})
        secondary = net.get(self.secondary_iface, {})

        # ── cgroup memory (Docker/Podman) ──────────────────────────────────────
        cgroup_mem_current_kib = 0
        cgroup_mem_anon_kib    = 0
        cgroup_mem_cache_kib   = 0

        if self._cgroup_dir:
            cg = _read_cgroup_memory(self._cgroup_dir)
            cgroup_mem_current_kib = cg.get("current_bytes", 0) // 1024
            cgroup_mem_anon_kib    = cg.get("anon_bytes",    0) // 1024
            cgroup_mem_cache_kib   = cg.get("cache_bytes",   0) // 1024

        sample = ProcSample(
            ts=now, pid=pid,
            # /proc memory (accurate for Firecracker; kept as reference for containers)
            vmrss_kib  = status.get("vmrss_kib",  0),
            vmsize_kib = status.get("vmsize_kib", 0),
            vmpeak_kib = status.get("vmpeak_kib", 0),
            vmswap_kib = status.get("vmswap_kib", 0),
            threads    = status.get("threads",    0),
            # cgroup memory (Docker/Podman only; 0 for Firecracker)
            cgroup_mem_current_kib = cgroup_mem_current_kib,
            cgroup_mem_anon_kib    = cgroup_mem_anon_kib,
            cgroup_mem_cache_kib   = cgroup_mem_cache_kib,
            # CPU
            utime=utime, stime=stime,
            system_total_jiffies=sys_jiffies,
            # I/O
            io_rchar       = io.get("rchar",       0),
            io_wchar       = io.get("wchar",       0),
            io_read_bytes  = io.get("read_bytes",  0),
            io_write_bytes = io.get("write_bytes", 0),
            # Primary network interface
            tap_rx_bytes   = primary.get("rx_bytes",   0),
            tap_rx_packets = primary.get("rx_packets", 0),
            tap_tx_bytes   = primary.get("tx_bytes",   0),
            tap_tx_packets = primary.get("tx_packets", 0),
            # Secondary network interface
            veth_rx_bytes   = secondary.get("rx_bytes",   0),
            veth_rx_packets = secondary.get("rx_packets", 0),
            veth_tx_bytes   = secondary.get("tx_bytes",   0),
            veth_tx_packets = secondary.get("tx_packets", 0),
        )

        if self._prev_sample is not None:
            prev       = self._prev_sample
            delta_proc = (sample.utime + sample.stime) - (prev.utime + prev.stime)
            delta_sys  = sample.system_total_jiffies - prev.system_total_jiffies
            sample.cpu_pct = (
                round(100.0 * delta_proc / delta_sys, 3) if delta_sys > 0 else 0.0
            )

        self._prev_sample = sample
        self._write_record("sample", asdict(sample))

    # ── JSONL writers ──────────────────────────────────────────────────────────

    def _write_event(self, event_type: str, **kwargs: Any) -> None:
        record: Dict[str, Any] = {
            "record_type": "event",
            "event":       event_type,
            "ts":          time.time(),
            "clone_id":    self.clone_id,
        }
        record.update(kwargs)
        self._write_raw(record)

    def _write_record(self, record_type: str, data: Dict[str, Any]) -> None:
        record: Dict[str, Any] = {"record_type": record_type, "clone_id": self.clone_id}
        record.update(data)
        self._write_raw(record)

    def _write_raw(self, record: Dict[str, Any]) -> None:
        try:
            with open(self._metrics_path, "a") as fh:
                fh.write(json.dumps(record) + "\n")
        except OSError as exc:
            self._log.warning(
                "Failed to write metrics for clone %s: %s", self.clone_id, exc
            )


# ── registry ───────────────────────────────────────────────────────────────────

class MetricsRegistry:
    """Manages CloneCollector instances for all active clones.

    Usage in controller.py:

        self.metrics_registry.start_clone(
            clone.clone_id, fc_pid, boot_metrics, technology=self.backend
        )
        self.metrics_registry.stop_clone(clone_id)

    No changes to the calling API are required.  The collector now resolves
    the cgroup path internally from the PID on start().
    """

    def __init__(self, state_dir: str, sample_interval: float = 2.0) -> None:
        self._state_dir       = state_dir
        self._sample_interval = sample_interval
        self._collectors: Dict[str, CloneCollector] = {}

    def start_clone(
        self,
        clone_id: str,
        pid: int,
        boot_metrics: Optional[Dict[str, Any]] = None,
        technology: str = "firecracker",
    ) -> 'CloneCollector':
        """Create and start a collector for a newly-spawned clone."""
        collector = CloneCollector(
            clone_id, self._state_dir, self._sample_interval,
            technology=technology,
        )
        collector.start(pid, boot_metrics)
        self._collectors[clone_id] = collector
        return collector

    def stop_clone(self, clone_id: str) -> None:
        collector = self._collectors.pop(clone_id, None)
        if collector is not None:
            collector.stop()

    def stop_all(self) -> None:
        for collector in list(self._collectors.values()):
            collector.stop()
        self._collectors.clear()

    def get(self, clone_id: str) -> Optional[CloneCollector]:
        return self._collectors.get(clone_id)