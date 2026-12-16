#!/usr/bin/env python3
"""
metrics/report.py
=================
Reads clone_*.metrics.jsonl files written by the collector and produces
a human-readable summary table plus a CSV block.

Usage
-----
    # Single file
    python -m metrics.report tmp/clone_001.metrics.jsonl

    # All files in a directory
    python -m metrics.report tmp/

    # Multiple specific files
    python -m metrics.report tmp/clone_001.metrics.jsonl tmp/clone_002.metrics.jsonl

    # Compare across technologies (Firecracker vs Docker vs Podman)
    python -m metrics.report results/firecracker/ results/docker/ results/podman/

    # CSV only (stdout)
    python -m metrics.report --csv-only results/firecracker/

    # Write CSV to a file (optionally combine with --csv-only)
    python -m metrics.report --csv-out results/csv/single_metrics.csv results/firecracker/

Output columns
--------------
  Clone ID          — padded clone identifier
  Technology        — firecracker | docker | podman  (from boot_metrics)
  Snapshot load ms  — time for FC API /snapshot/load to return (Firecracker only)
  VM resume ms      — time from clone_start to VM resumed (Firecracker only)
  Guest ready ms    — time from clone_start until Cowrie accepts connections
  Total spawn ms    — wall-clock from controller spawn_requested to guest ready
  Lifetime s        — how long the clone lived before teardown
  Mem source        — "vmrss" (Firecracker) or "cgroup" (Docker/Podman)
  Peak Mem          — highest memory seen: VmRSS for FC, cgroup current for containers
  Avg Mem           — mean memory across all samples
  Avg CPU%          — mean per-sample CPU% (relative to 1 CPU)
  Max CPU%          — peak per-sample CPU%
  TAP RX MB         — bytes received by clone via primary network interface
  TAP TX MB         — bytes transmitted by clone via primary network interface
  Logical reads MB  — total bytes through read() syscall (io_rchar)
  Logical writes MB — total bytes through write() syscall (io_wchar)
  Disk reads MB     — bytes that caused actual storage reads (io_read_bytes)
  Disk writes MB    — bytes that caused actual storage writes (io_write_bytes)
  Samples           — number of periodic samples collected

Memory source notes
-------------------
Firecracker:
  VmRSS from /proc/<pid>/status.  Accurate because the Firecracker process is
  the sole owner of all guest memory pages with no shared library overlap.

Docker / Podman:
  cgroup memory.current, which counts all processes in the container cgroup
  plus page cache.  This is what 'docker stats' reports and avoids the ~22%
  over-count from VmRSS (shared libc/libpython pages are charged only once).
  Falls back to VmRSS if cgroup was unavailable (mem_source="vmrss_fallback").

  cgroup_mem_anon is also available in the JSONL (working set only, no cache).

CPU% notes
----------
CPU% is derived from /proc/<pid>/stat jiffies relative to total system jiffies.
It is expressed as a fraction of ONE CPU core.  System utilisation across all
cores = cpu_pct / nproc.

I/O notes
---------
Logical reads/writes (io_rchar/io_wchar): total bytes through read()/write()
syscalls, including pages already in page cache.  Reflects application-level
I/O activity.

Disk reads/writes (io_read_bytes/io_write_bytes): bytes that caused actual
block device I/O.  Reflects storage pressure.  These are the same field as
previously labelled "Disk reads/writes".  Both are recorded in the JSONL
so you can choose which to graph.
"""

import json
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional


# ---------------------------------------------------------------------------
# Summary dataclass
# ---------------------------------------------------------------------------

@dataclass
class CloneSummary:
    clone_id: str
    technology: str          # firecracker | docker | podman
    metrics_file: str        # source file path

    # Boot / startup timing (milliseconds)
    snapshot_load_ms: Optional[int]    # FC API /snapshot/load duration
    vm_resume_ms:     Optional[int]    # clone_start → VM resumed
    guest_ready_ms:   Optional[int]    # clone_start → Cowrie accepting connections
    total_spawn_ms:   Optional[int]    # controller spawn_requested → guest ready

    # Lifetime
    lifetime_s: Optional[float]

    # Memory — source-aware (see docstring above)
    mem_source:    str    # "vmrss" | "cgroup" | "vmrss_fallback"
    peak_mem_mib:  float  # peak memory (source-appropriate field)
    avg_mem_mib:   float  # mean memory

    # CPU
    avg_cpu_pct: float
    max_cpu_pct: float

    # Network — primary interface (tap_parent_a for FC, eth0 for containers)
    tap_rx_mb: float
    tap_tx_mb: float

    # I/O — logical (all read()/write() syscall bytes including page cache hits)
    logical_read_mb:  float
    logical_write_mb: float

    # I/O — physical (bytes that caused actual block device I/O)
    disk_read_mb:  float
    disk_write_mb: float

    sample_count: int


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

def _mib(kib: int) -> float:
    return round(kib / 1_024, 2)


def _mb(b: int) -> float:
    return round(b / 1_048_576, 6)


def _fmt(val: Any, suffix: str = "", none_str: str = "n/a") -> str:
    if val is None:
        return none_str
    if isinstance(val, float):
        return f"{val:.2f}{suffix}"
    return f"{val}{suffix}"


def load_jsonl(path: str) -> List[Dict[str, Any]]:
    records: List[Dict[str, Any]] = []
    with open(path) as fh:
        for lineno, line in enumerate(fh, 1):
            line = line.strip()
            if not line:
                continue
            try:
                records.append(json.loads(line))
            except json.JSONDecodeError as exc:
                print(f"  Warning: {path}:{lineno}: JSON parse error: {exc}", file=sys.stderr)
    return records


# ---------------------------------------------------------------------------
# Summarise one file
# ---------------------------------------------------------------------------

def summarise(path: str, records: List[Dict[str, Any]]) -> CloneSummary:
    clone_id   = "unknown"
    technology = "firecracker"

    snapshot_load_ms: Optional[int]   = None
    vm_resume_ms:     Optional[int]   = None
    guest_ready_ms:   Optional[int]   = None
    total_spawn_ms:   Optional[int]   = None
    lifetime_s:       Optional[float] = None

    samples = [r for r in records if r.get("record_type") == "sample"]
    events  = [r for r in records if r.get("record_type") == "event"]

    if records:
        clone_id = str(records[0].get("clone_id", "unknown"))

    # ------------------------------------------------------------------
    # Extract data from event records
    # ------------------------------------------------------------------
    for ev in events:
        etype = ev.get("event")

        if etype == "collector_start":
            bm = ev.get("boot_metrics") or {}
            technology = str(bm.get("technology", "firecracker"))

            def _int(v: Any) -> Optional[int]:
                try:
                    return int(v) if v is not None else None
                except (TypeError, ValueError):
                    return None

            snapshot_load_ms = _int(bm.get("t_snapshot_load_ms"))
            vm_resume_ms     = _int(bm.get("t_vm_resumed_ms"))
            guest_ready_ms   = _int(bm.get("t_guest_ready_ms"))
            total_spawn_ms   = _int(bm.get("total_spawn_ms"))

        elif etype == "collector_stop":
            raw = ev.get("lifetime_s")
            try:
                lifetime_s = float(raw) if raw is not None else None
            except (TypeError, ValueError):
                lifetime_s = None

    # ── Normalise Firecracker-only fields for non-FC technologies ──────────────
    # docker_clone.sh and podman_clone.sh emit 0 (not absent) for FC-only fields.
    if technology != "firecracker":
        if snapshot_load_ms == 0:
            snapshot_load_ms = None
        if vm_resume_ms == 0:
            vm_resume_ms = None

    # ------------------------------------------------------------------
    # Memory — choose source based on technology and available data
    # ------------------------------------------------------------------
    mem_source   = "vmrss"
    mem_vals_kib: List[int] = []

    if technology in ("docker", "podman", "tpot"):
        # Prefer cgroup memory.current (accurate, accounts for all container procs)
        cgroup_vals = [
            s["cgroup_mem_current_kib"]
            for s in samples
            if s.get("cgroup_mem_current_kib", 0) > 0
        ]
        if cgroup_vals:
            mem_source   = "cgroup"
            mem_vals_kib = cgroup_vals
        else:
            # Older JSONL files (before cgroup collection was added) fall back
            # to VmRSS.  The report notes this clearly in the mem_source column.
            mem_source   = "vmrss_fallback"
            mem_vals_kib = [
                s["vmrss_kib"]
                for s in samples
                if s.get("vmrss_kib", 0) > 0
            ]
    else:
        # Firecracker: VmRSS is accurate
        mem_vals_kib = [
            s["vmrss_kib"]
            for s in samples
            if s.get("vmrss_kib", 0) > 0
        ]

    peak_mem_mib = _mib(max(mem_vals_kib))                        if mem_vals_kib else 0.0
    avg_mem_mib  = _mib(int(sum(mem_vals_kib) / len(mem_vals_kib))) if mem_vals_kib else 0.0

    # ------------------------------------------------------------------
    # CPU
    # ------------------------------------------------------------------
    cpu_vals = [s["cpu_pct"] for s in samples if s.get("cpu_pct") is not None]

    avg_cpu_pct = round(sum(cpu_vals) / len(cpu_vals), 3) if cpu_vals else 0.0
    max_cpu_pct = round(max(cpu_vals), 3)                 if cpu_vals else 0.0

    # ------------------------------------------------------------------
    # Network and I/O — use last sample (counters are cumulative)
    # ------------------------------------------------------------------
    last = samples[-1] if samples else {}

    tap_rx = last.get("tap_rx_bytes", 0)
    tap_tx = last.get("tap_tx_bytes", 0)

    logical_r = last.get("io_rchar", 0)
    logical_w = last.get("io_wchar", 0)
    disk_r    = last.get("io_read_bytes",  0)
    disk_w    = last.get("io_write_bytes", 0)

    return CloneSummary(
        clone_id         = clone_id,
        technology       = technology,
        metrics_file     = path,
        snapshot_load_ms = snapshot_load_ms,
        vm_resume_ms     = vm_resume_ms,
        guest_ready_ms   = guest_ready_ms,
        total_spawn_ms   = total_spawn_ms,
        lifetime_s       = lifetime_s,
        mem_source       = mem_source,
        peak_mem_mib     = peak_mem_mib,
        avg_mem_mib      = avg_mem_mib,
        avg_cpu_pct      = avg_cpu_pct,
        max_cpu_pct      = max_cpu_pct,
        tap_rx_mb        = _mb(tap_rx),
        tap_tx_mb        = _mb(tap_tx),
        logical_read_mb  = _mb(logical_r),
        logical_write_mb = _mb(logical_w),
        disk_read_mb     = _mb(disk_r),
        disk_write_mb    = _mb(disk_w),
        sample_count     = len(samples),
    )


# ---------------------------------------------------------------------------
# Printing
# ---------------------------------------------------------------------------

_COLUMNS = [
    # (header,           attr,              suffix)
    ("Clone ID",         "clone_id",         ""),
    ("Technology",       "technology",        ""),
    ("Snapshot load",    "snapshot_load_ms",  " ms"),
    ("VM resume",        "vm_resume_ms",      " ms"),
    ("Guest ready",      "guest_ready_ms",    " ms"),
    ("Total spawn",      "total_spawn_ms",    " ms"),
    ("Lifetime",         "lifetime_s",        " s"),
    ("Mem source",       "mem_source",        ""),
    ("Peak Mem",         "peak_mem_mib",      " MiB"),
    ("Avg Mem",          "avg_mem_mib",       " MiB"),
    ("Avg CPU%",         "avg_cpu_pct",       "%"),
    ("Max CPU%",         "max_cpu_pct",       "%"),
    ("TAP RX",           "tap_rx_mb",         " MB"),
    ("TAP TX",           "tap_tx_mb",         " MB"),
    ("Logical reads",    "logical_read_mb",   " MB"),
    ("Logical writes",   "logical_write_mb",  " MB"),
    ("Disk reads",       "disk_read_mb",      " MB"),
    ("Disk writes",      "disk_write_mb",     " MB"),
    ("Samples",          "sample_count",      ""),
]


def _cell(summary: CloneSummary, attr: str, suffix: str) -> str:
    val = getattr(summary, attr, None)
    if val is None:
        return "n/a"
    if isinstance(val, float):
        return f"{val:.4f}{suffix}"
    return f"{val}{suffix}"


def print_table(summaries: List[CloneSummary]) -> None:
    headers = [h for h, _, _ in _COLUMNS]
    rows: List[List[str]] = []
    for s in summaries:
        rows.append([_cell(s, attr, sfx) for _, attr, sfx in _COLUMNS])

    widths = [len(h) for h in headers]
    for row in rows:
        for i, cell in enumerate(row):
            widths[i] = max(widths[i], len(cell))

    sep     = "+" + "+".join("-" * (w + 2) for w in widths) + "+"
    fmt_row = lambda cells: "|" + "|".join(f" {c:<{w}} " for c, w in zip(cells, widths)) + "|"

    print(sep)
    print(fmt_row(headers))
    print(sep)
    for row in rows:
        print(fmt_row(row))
    print(sep)
    print(f"  {len(summaries)} clone(s) reported")


def print_csv(summaries: List[CloneSummary]) -> None:
    for line in csv_lines(summaries):
        print(line)


def csv_lines(summaries: List[CloneSummary]) -> List[str]:
    headers = [h for h, _, _ in _COLUMNS]
    lines = [",".join(headers)]
    for s in summaries:
        lines.append(",".join(_cell(s, attr, "") for _, attr, _ in _COLUMNS))
    return lines


def write_csv(path: str, summaries: List[CloneSummary]) -> None:
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text("\n".join(csv_lines(summaries)) + "\n", encoding="utf-8")


def print_boot_breakdown(summaries: List[CloneSummary]) -> None:
    print("\n--- Boot-time breakdown ---")
    tech_w = max(len(s.technology) for s in summaries)
    header = (
        f"  {'Technology':<{tech_w}}  {'Snapshot load':>14}  "
        f"{'VM resume':>10}  {'Guest ready':>12}  {'Total spawn':>12}"
    )
    print(header)
    print("  " + "-" * (len(header) - 2))
    for s in summaries:
        print(
            f"  {s.technology:<{tech_w}}"
            f"  {_fmt(s.snapshot_load_ms, ' ms'):>14}"
            f"  {_fmt(s.vm_resume_ms,     ' ms'):>10}"
            f"  {_fmt(s.guest_ready_ms,   ' ms'):>12}"
            f"  {_fmt(s.total_spawn_ms,   ' ms'):>12}"
            f"   [{s.clone_id}]"
        )


def print_memory_breakdown(summaries: List[CloneSummary]) -> None:
    print("\n--- Memory breakdown ---")
    tech_w = max(len(s.technology) for s in summaries)
    header = (
        f"  {'Technology':<{tech_w}}  {'Source':>16}  "
        f"{'Peak Mem':>10}  {'Avg Mem':>9}  {'Avg CPU%':>9}  {'Max CPU%':>9}"
    )
    print(header)
    print("  " + "-" * (len(header) - 2))
    for s in summaries:
        print(
            f"  {s.technology:<{tech_w}}"
            f"  {s.mem_source:>16}"
            f"  {_fmt(s.peak_mem_mib, ' MiB'):>10}"
            f"  {_fmt(s.avg_mem_mib,  ' MiB'):>9}"
            f"  {_fmt(s.avg_cpu_pct,  '%'):>9}"
            f"  {_fmt(s.max_cpu_pct,  '%'):>9}"
            f"   [{s.clone_id}]"
        )
    print()
    print("  Memory source key:")
    print("    vmrss          — Firecracker: /proc/<pid>/status VmRSS (accurate)")
    print("    cgroup         — Docker/Podman: cgroup memory.current (accurate)")
    print("    vmrss_fallback — Container with no cgroup data (old JSONL, ~22% over-count)")


# ---------------------------------------------------------------------------
# Path collection
# ---------------------------------------------------------------------------

def collect_paths(args: List[str]) -> List[str]:
    paths: List[str] = []
    for arg in args:
        p = Path(arg)
        if p.is_dir():
            found = sorted(str(x) for x in p.rglob("*.metrics.jsonl"))
            if not found:
                print(f"  Warning: no *.metrics.jsonl files in {arg}", file=sys.stderr)
            paths.extend(found)
        elif p.is_file():
            paths.append(str(p))
        else:
            print(f"  Warning: path not found: {arg}", file=sys.stderr)
    return paths


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main() -> int:
    raw_args = sys.argv[1:]
    if not raw_args:
        print(__doc__)
        return 0

    csv_only = False
    csv_out: Optional[str] = None
    args: List[str] = []

    i = 0
    while i < len(raw_args):
        arg = raw_args[i]
        if arg in ("-h", "--help"):
            print(__doc__)
            return 0
        if arg == "--csv-only":
            csv_only = True
            i += 1
            continue
        if arg == "--csv-out":
            if i + 1 >= len(raw_args):
                print("--csv-out requires a file path", file=sys.stderr)
                return 2
            csv_out = raw_args[i + 1]
            i += 2
            continue
        args.append(arg)
        i += 1

    if not args:
        print("No input paths provided.", file=sys.stderr)
        return 2

    paths = collect_paths(args)
    if not paths:
        print("No .metrics.jsonl files found.", file=sys.stderr)
        return 1

    summaries: List[CloneSummary] = []
    for path in paths:
        try:
            records = load_jsonl(path)
            if not records:
                print(f"  Skipping empty file: {path}")
                continue
            s = summarise(path, records)
            summaries.append(s)
            if not csv_only:
                print(f"  Loaded {len(records):>5} records from {path}")
        except Exception as exc:
            print(f"  Error loading {path}: {exc}", file=sys.stderr)

    if not summaries:
        print("No valid metrics found.", file=sys.stderr)
        return 1

    if csv_out:
        try:
            write_csv(csv_out, summaries)
        except OSError as exc:
            print(f"Failed to write CSV file {csv_out}: {exc}", file=sys.stderr)
            return 1
        if not csv_only:
            print(f"  CSV written to {csv_out}")

    if csv_only:
        print_csv(summaries)
        return 0

    print()
    print_table(summaries)
    print_boot_breakdown(summaries)
    print_memory_breakdown(summaries)

    print("\n--- CSV (paste into spreadsheet) ---")
    print_csv(summaries)

    return 0


if __name__ == "__main__":
    sys.exit(main())