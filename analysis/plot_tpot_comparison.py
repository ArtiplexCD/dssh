# Compare T-Pot baseline against DSSH cowrie single mode
#
# Usage:
#   make analysis-tpot
#
# Summary:
#   Writes figures/tpot_comparison.png and a matching summary text file.

import sys, os, json, glob, re
sys.path.insert(0, os.path.dirname(__file__))
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import matplotlib.lines as mlines
import numpy as np
from common import load_data, RESULTS_DIR
from summary_utils import describe_values, fmt_stats, write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)



def load_tpot(results_dir=None):
    base = results_dir or RESULTS_DIR
    t_events, t_samples = [], []

    for bench_dir in sorted(os.listdir(base)):
        if not bench_dir.startswith('tpot_'):
            continue
        bench_path = os.path.join(base, bench_dir)
        if not os.path.isdir(bench_path):
            continue

        for round_dir in sorted(os.listdir(bench_path)):
            round_path = os.path.join(bench_path, round_dir)
            if not os.path.isdir(round_path):
                continue
            round_m = re.search(r'round_(\d+)', round_dir)
            round_id = round_m.group(1) if round_m else '00'

            for jsonl in glob.glob(f'{round_path}/*.metrics.jsonl'):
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

                t_events.append({
                    'round':          round_id,
                    'clone_id':       clone_id,
                    'total_spawn_ms': bm.get('total_spawn_ms', float('nan')),
                    'ts_start':       start_evt['ts'],
                })

                ts0 = start_evt['ts']
                for r in file_records:
                    if r['record_type'] != 'sample':
                        continue
                    cgroup = r.get('cgroup_mem_current_kib', 0) / 1024
                    vmrss  = r.get('vmrss_kib', 0) / 1024
                    t_samples.append({
                        'round':    round_id,
                        'clone_id': clone_id,
                        'ts':       r['ts'],
                        'time_s':   r['ts'] - ts0,
                        'mem_mib':  cgroup if cgroup > 0 else vmrss,
                        'cpu_pct':  r.get('cpu_pct', 0.0),
                    })

    return t_events, t_samples


t_events, t_samples = load_tpot()
if not t_events:
    print("[!] No T-Pot data found — exiting")
    sys.exit(1)

hn_events, hn_samples = load_data()
cowrie_single_e = hn_events[
    (hn_events['service'] == 'cowrie') & (hn_events['mode'] == 'single')
].copy()
cowrie_single_s = hn_samples[
    (hn_samples['service'] == 'cowrie') & (hn_samples['mode'] == 'single')
].copy()

if cowrie_single_e.empty:
    print("[!] No honeynet cowrie/single data found — exiting")
    sys.exit(1)

substrate_order = ['firecracker', 'docker', 'podman']

def stats(vals):
    v = vals.dropna()
    if v.empty:
        return 0.0, 0.0, float('nan')
    return float(v.mean()), float(v.std()), float(np.percentile(v, 95))



fig, axes = plt.subplots(1, 2, figsize=(10, 4))

x_labels  = ['T-Pot\n(Docker)', 'Firecracker\n(DSSH)', 'Docker\n(DSSH)', 'Podman\n(DSSH)']
x_pos     = np.arange(len(x_labels))
bar_color = ['#f28e2b', '#e15759', '#4e79a7', '#9467bd']

ax = axes[0]
tpot_spawn = np.array([r['total_spawn_ms'] for r in t_events], dtype=float) / 1000.0
tpot_spawn_stats = (tpot_spawn.mean(), tpot_spawn.std(),
                    np.percentile(tpot_spawn, 95))

spawn_means, spawn_stds, spawn_p95s = [tpot_spawn_stats[0]], [tpot_spawn_stats[1]], [tpot_spawn_stats[2]]
for sub in substrate_order:
    vals = cowrie_single_e[cowrie_single_e['substrate'] == sub]['total_spawn_ms'] / 1000.0
    m, s, p = stats(vals)
    spawn_means.append(m)
    spawn_stds.append(s)
    spawn_p95s.append(p)

ax.bar(x_pos, spawn_means, yerr=spawn_stds, color=bar_color, alpha=0.85,
       capsize=4, error_kw={'linewidth': 1.0})
ax.scatter(x_pos, spawn_p95s, marker='D', s=32, color=bar_color,
           edgecolors='black', linewidths=0.6, zorder=5)
ax.set_xticks(x_pos)
ax.set_xticklabels(x_labels, fontsize=9)
ax.set_ylabel('Spawn time (s)')
ax.set_ylim(bottom=0)
ax.set_title('Spawn time — cowrie, single instance')

ax = axes[1]
clone_key = ['round', 'clone_id']
tpot_peak = [max(s['mem_mib'] for s in t_samples if s['clone_id'] == e['clone_id'])
             for e in t_events]
tpot_peak = np.array(tpot_peak, dtype=float)
tpot_peak_stats = (tpot_peak.mean(), tpot_peak.std(),
                   np.percentile(tpot_peak, 95))

mem_means, mem_stds, mem_p95s = [tpot_peak_stats[0]], [tpot_peak_stats[1]], [tpot_peak_stats[2]]
for sub in substrate_order:
    sub_s = cowrie_single_s[cowrie_single_s['substrate'] == sub]
    peak  = sub_s.groupby(['round', 'clone_id'])['mem_mib'].max()
    m, s, p = stats(peak)
    mem_means.append(m)
    mem_stds.append(s)
    mem_p95s.append(p)

ax.bar(x_pos, mem_means, yerr=mem_stds, color=bar_color, alpha=0.85,
       capsize=4, error_kw={'linewidth': 1.0})
ax.scatter(x_pos, mem_p95s, marker='D', s=32, color=bar_color,
           edgecolors='black', linewidths=0.6, zorder=5)
ax.set_xticks(x_pos)
ax.set_xticklabels(x_labels, fontsize=9)
ax.set_ylabel('Peak memory (MiB)')
ax.set_ylim(bottom=0)
ax.set_title('Peak memory — cowrie, single instance')

p95_handle = mlines.Line2D([], [], marker='D', linestyle='None',
                           markerfacecolor='grey', markeredgecolor='black',
                           markersize=6, label='p95')
fig.legend(handles=[p95_handle], loc='upper right', fontsize=8)

fig.suptitle('T-Pot Cowrie (baseline) vs DSSH Honeynet\n'
             'error bars = std,  ◆ = p95', fontsize=10)
fig.tight_layout()
out = os.path.join(FIGURES, 'tpot_comparison.png')
fig.savefig(out, dpi=150, bbox_inches='tight')
plt.close(fig)
summary_lines = [
    'T-Pot Comparison Summary',
    '',
    'Spawn time (s)',
    f"  T-Pot (Docker)       {fmt_stats(describe_values(tpot_spawn), precision=3)}",
]
for sub, label in zip(substrate_order, ['Firecracker (DSSH)', 'Docker (DSSH)', 'Podman (DSSH)']):
    sv = cowrie_single_e[cowrie_single_e['substrate'] == sub]['total_spawn_ms'] / 1000.0
    summary_lines.append(f"  {label:<20} {fmt_stats(describe_values(sv), precision=3)}")
summary_lines.extend(['', 'Peak memory (MiB)', f"  T-Pot (Docker)       {fmt_stats(describe_values(tpot_peak), precision=1)}"])
for sub, label in zip(substrate_order, ['Firecracker (DSSH)', 'Docker (DSSH)', 'Podman (DSSH)']):
    sub_s = cowrie_single_s[cowrie_single_s['substrate'] == sub]
    pv = sub_s.groupby(['round', 'clone_id'])['mem_mib'].max()
    summary_lines.append(f"  {label:<20} {fmt_stats(describe_values(pv), precision=1)}")
summary_path = write_summary(out, summary_lines)
print(f'[+] Done — saved to {out}')
print(f'[+] Summary — saved to {summary_path}')
