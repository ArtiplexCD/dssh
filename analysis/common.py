# Shared result loader for analysis scripts
#
# Usage:
#   Imported by analysis scripts and Make analysis targets.
#
# Summary:
#   Builds events_df and samples_df from results JSONL with normalized mode labels.

import json, glob, os, re
import pandas as pd

RESULTS_DIR = os.environ.get(
    "ANALYSIS_RESULTS_DIR",
    os.path.join(os.path.dirname(__file__), '..', 'results')
)

_SERVICE_RE = re.compile(r'^(sshesame|nginx|tpot|cowrie)_')

MODE_LABELS = {
    'single':          'single',
    'immediate':       '5-concurrent',
    'large':           '25-concurrent',
    'long_session':    'sustained',
    'keepalive':       'keepalive',
    'phase_1_clones':  'phased-1',
    'phase_5_clones':  'phased-5',
    'phase_10_clones': 'phased-10',
    'phase_25_clones': 'phased-25',
}


def _service_from_dirname(dirname):
    m = _SERVICE_RE.match(dirname)
    return m.group(1) if m else 'cowrie'


def load_data(results_dir=None):
    """Return (events_df, samples_df) parsed from all JSONL files.

    events_df columns: service, substrate, mode, round, clone_id,
                       total_spawn_ms, ts_start, t_snapshot_load_ms,
                       t_vm_resumed_ms, t_guest_ready_ms
    samples_df columns: service, substrate, mode, round, clone_id,
                        ts, time_s, vmrss_mib, vmpeak_mib, mem_mib,
                        cgroup_mem_mib, cpu_pct
    """
    base = results_dir or RESULTS_DIR
    events, samples = [], []

    for bench_dir in sorted(os.listdir(base)):
        bench_path = os.path.join(base, bench_dir)
        if not os.path.isdir(bench_path):
            continue
        service = _service_from_dirname(bench_dir)

        for substrate in ('firecracker', 'docker', 'podman'):
            sub_path = os.path.join(bench_path, substrate)
            if not os.path.isdir(sub_path):
                continue

            for mode_dir in os.listdir(sub_path):
                mode = MODE_LABELS.get(mode_dir)
                if mode is None:
                    continue
                mode_path = os.path.join(sub_path, mode_dir)
                if not os.path.isdir(mode_path):
                    continue

                for jsonl in glob.glob(f'{mode_path}/**/*.jsonl', recursive=True):
                    round_m = re.search(r'round_(\d+)', jsonl)
                    round_id = round_m.group(1) if round_m else '00'

                    file_records = []
                    for line in open(jsonl):
                        try:
                            file_records.append(json.loads(line))
                        except json.JSONDecodeError:
                            continue

                    start_evt = next(
                        (r for r in file_records
                         if r['record_type'] == 'event' and r['event'] == 'collector_start'),
                        None
                    )
                    if start_evt is None:
                        continue

                    bm = start_evt.get('boot_metrics', {})
                    clone_id = start_evt.get('clone_id', '?')

                    events.append({
                        'service':             service,
                        'substrate':           substrate,
                        'mode':                mode,
                        'round':               round_id,
                        'clone_id':            clone_id,
                        'total_spawn_ms':      bm.get('total_spawn_ms', float('nan')),
                        'ts_start':            start_evt['ts'],
                        't_snapshot_load_ms':  bm.get('t_snapshot_load_ms', 0),
                        't_vm_resumed_ms':     bm.get('t_vm_resumed_ms', 0),
                        't_guest_ready_ms':    bm.get('t_guest_ready_ms', float('nan')),
                    })

                    ts0 = start_evt['ts']
                    for r in file_records:
                        if r['record_type'] != 'sample':
                            continue
                        samples.append({
                            'service':       service,
                            'substrate':     substrate,
                            'mode':          mode,
                            'round':         round_id,
                            'clone_id':      clone_id,
                            'ts':            r['ts'],
                            'time_s':        r['ts'] - ts0,
                            'vmrss_mib':     r.get('vmrss_kib', 0) / 1024,
                            'vmpeak_mib':    r.get('vmpeak_kib', 0) / 1024,
                            'cgroup_mem_mib': r.get('cgroup_mem_current_kib', 0) / 1024,
                            'cpu_pct':       r.get('cpu_pct', 0.0),
                        })

    events_df  = pd.DataFrame(events)
    samples_df = pd.DataFrame(samples)
    samples_df['mem_mib'] = samples_df['cgroup_mem_mib'].where(
        samples_df['cgroup_mem_mib'] > 0, samples_df['vmrss_mib']
    )
    return events_df, samples_df
