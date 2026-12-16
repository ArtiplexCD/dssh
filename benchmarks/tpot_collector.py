#!/usr/bin/env python3
"""
Standalone metrics collector for T-Pot Cowrie (or can work with any static Docker container).
Writes the same clone_*.metrics.jsonl format as metrics/collector.py so that
metrics/report.py works unchanged on T-Pot results.

Usage:
    make benchmark-tpot ARGS="--rounds 5 --duration 60 --interval 2"

The benchmark target calls this collector internally.
"""
import argparse, json, os, sys, time

def _proc_status(pid):
    want = {"VmRSS": "vmrss_kib", "VmSize": "vmsize_kib", "Threads": "threads"}
    result = {}
    try:
        with open(f"/proc/{pid}/status") as fh:
            for line in fh:
                parts = line.split()
                if not parts: continue
                key = parts[0].rstrip(":")
                if key in want and len(parts) >= 2:
                    try: result[want[key]] = int(parts[1])
                    except ValueError: pass
    except OSError: pass
    return result

def _proc_stat_cpu(pid):
    try:
        with open(f"/proc/{pid}/stat") as fh:
            raw = fh.read()
        rp = raw.rfind(")")
        if rp == -1: return None, None
        f = raw[rp+2:].split()
        return int(f[11]), int(f[12])
    except OSError: return None, None

def _system_jiffies():
    try:
        with open("/proc/stat") as fh:
            return sum(int(x) for x in fh.readline().split()[1:])
    except OSError: return 0

def _proc_io(pid):
    want = {"rchar", "wchar", "read_bytes", "write_bytes", "syscr", "syscw"}
    result = {}
    try:
        with open(f"/proc/{pid}/io") as fh:
            for line in fh:
                k, _, v = line.partition(":")
                k = k.strip()
                if k in want:
                    try: result[k] = int(v.strip())
                    except ValueError: pass
    except OSError: pass
    return result

def _resolve_cgroup(pid):
    try:
        with open(f"/proc/{pid}/cgroup") as fh:
            lines = fh.readlines()
    except OSError: return ""
    for line in lines:
        parts = line.strip().split(":", 2)
        if len(parts) == 3 and parts[0] == "0" and parts[1] == "":
            rel = parts[2].lstrip("/")
            if rel and rel != ".":
                p = f"/sys/fs/cgroup/{rel}"
                if os.path.isdir(p): return p
    for line in lines:
        parts = line.strip().split(":", 2)
        if len(parts) == 3 and "memory" in parts[1]:
            rel = parts[2].lstrip("/")
            p = f"/sys/fs/cgroup/memory/{rel}"
            if os.path.isdir(p): return p
    return ""

def _cgroup_memory(cgroup_dir):
    result = {}
    if not cgroup_dir: return result
    cur = os.path.join(cgroup_dir, "memory.current")
    sta = os.path.join(cgroup_dir, "memory.stat")
    if os.path.exists(cur):
        try: result["current_bytes"] = int(open(cur).read().strip())
        except OSError: pass
        if os.path.exists(sta):
            try:
                for line in open(sta):
                    k, _, v = line.partition(" ")
                    k = k.strip()
                    if k == "anon":   result["anon_bytes"]  = int(v.strip())
                    elif k == "file": result["cache_bytes"] = int(v.strip())
            except OSError: pass
    else:
        use = os.path.join(cgroup_dir, "memory.usage_in_bytes")
        if os.path.exists(use):
            try: result["current_bytes"] = int(open(use).read().strip())
            except OSError: pass
    return result

def collect(pid, clone_id, duration, interval, out_dir, technology, boot_ms):
    os.makedirs(out_dir, exist_ok=True)
    out_path = os.path.join(out_dir, f"clone_{clone_id}.metrics.jsonl")
    cgroup_dir = _resolve_cgroup(pid)

    def emit(record): 
        with open(out_path, "a") as fh:
            fh.write(json.dumps(record) + "\n")

    boot_metrics = {
        "technology":       technology,
        "total_spawn_ms":   boot_ms,
        "t_snapshot_load_ms": 0,
        "t_vm_resumed_ms":    0,
        "t_guest_ready_ms":   boot_ms,
    }
    emit({"record_type": "event", "event": "collector_start",
          "ts": time.time(), "pid": pid, "technology": technology,
          "clone_id": clone_id, "cgroup_dir": cgroup_dir,
          "boot_metrics": boot_metrics})

    start_ts   = time.time()
    prev_utime = prev_stime = prev_sys = None

    while (time.time() - start_ts) < duration:
        now     = time.time()
        status  = _proc_status(pid)
        utime, stime = _proc_stat_cpu(pid)
        if utime is None:
            emit({"record_type": "event", "event": "process_gone",
                  "ts": now, "pid": pid, "clone_id": clone_id})
            break

        sys_j = _system_jiffies()
        io    = _proc_io(pid)
        cg    = _cgroup_memory(cgroup_dir)

        cpu_pct = 0.0
        if prev_utime is not None and prev_sys is not None:
            delta_proc = (utime + stime) - (prev_utime + prev_stime)
            delta_sys  = sys_j - prev_sys
            cpu_pct    = (delta_proc / delta_sys * 100.0) if delta_sys > 0 else 0.0

        prev_utime, prev_stime, prev_sys = utime, stime, sys_j

        sample = {
            "record_type":            "sample",
            "clone_id":               clone_id,
            "ts":                     now,
            "elapsed_s":              round(now - start_ts, 2),
            "vmrss_kib":              status.get("vmrss_kib", 0),
            "vmsize_kib":             status.get("vmsize_kib", 0),
            "threads":                status.get("threads", 0),
            "cpu_pct":                round(cpu_pct, 3),
            "cgroup_mem_current_kib": cg.get("current_bytes", 0) // 1024,
            "cgroup_mem_anon_kib":    cg.get("anon_bytes",    0) // 1024,
            "cgroup_mem_cache_kib":   cg.get("cache_bytes",   0) // 1024,
            **{k: io.get(k, 0) for k in
               ("rchar","wchar","read_bytes","write_bytes","syscr","syscw")},
        }
        emit(sample)
        time.sleep(interval)

    lifetime_s = round(time.time() - start_ts, 3)
    emit({"record_type": "event", "event": "collector_stop",
          "ts": time.time(), "clone_id": clone_id, "lifetime_s": lifetime_s})
    print(f"[tpot_collector] Done — {out_path}  lifetime={lifetime_s}s")

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid",        type=int,   required=True)
    ap.add_argument("--clone-id",   default="tpot_001")
    ap.add_argument("--duration",   type=float, default=60.0)
    ap.add_argument("--interval",   type=float, default=2.0)
    ap.add_argument("--out-dir",    default="tmp/")
    ap.add_argument("--technology", default="tpot")
    ap.add_argument("--boot-ms",    type=int,   default=0)
    args = ap.parse_args()
    collect(args.pid, args.clone_id, args.duration, args.interval,
            args.out_dir, args.technology, args.boot_ms)