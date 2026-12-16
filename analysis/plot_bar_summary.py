# Combined peak memory and mean CPU bar summary
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/bar_summary.png and a matching summary text file.

import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import pandas as pd
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import numpy as np
from common import load_data
from summary_utils import describe_values, fmt_stats, write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

_, samples = load_data()

clone_key = ['service', 'substrate', 'mode', 'round', 'clone_id']

base_modes = ['single', '5-concurrent', '25-concurrent']
base = samples[samples['mode'].isin(base_modes)].copy()

sust = samples[samples['mode'] == 'sustained'].copy()

clone_end = sust.groupby(clone_key)['time_s'].max().rename('time_s_max')
sust = sust.join(clone_end, on=clone_key)

sust_start  = sust[sust['time_s'] <= 10].copy()
sust_steady = sust[sust['time_s'] >= sust['time_s_max'] - 60].copy()

sust_start['mode']  = 'sust-start'
sust_steady['mode'] = 'sust-steady'

df = pd.concat([base, sust_start, sust_steady], ignore_index=True)

mem_peak = df.groupby(clone_key)['mem_mib'].max().reset_index()
cpu_mean = df.groupby(clone_key)['cpu_pct'].mean().reset_index()

services   = sorted(df['service'].unique())
substrates = ['firecracker', 'docker', 'podman']
colors     = {'firecracker': '#e15759', 'docker': '#4e79a7', 'podman': '#9467bd'}

target_modes = base_modes + ['sust-start', 'sust-steady']
x_labels     = ['single', '5-conc', '25-conc', 'sust\nstart', 'sust\nsteady']

metrics = [
    (mem_peak, 'mem_mib', 'Peak memory (MiB)'),
    (cpu_mean, 'cpu_pct', 'Mean CPU (%)'),
]

fig, axes = plt.subplots(len(metrics), len(services),
                         figsize=(5 * len(services), 4 * len(metrics)),
                         sharey='row', squeeze=False)

x     = np.arange(len(target_modes))
width = 0.25

for row, (src, col_name, ylabel) in enumerate(metrics):
    for col, service in enumerate(services):
        ax = axes[row][col]
        median_legend_added = False
        for i, sub in enumerate(substrates):
            means, stds, medians = [], [], []
            for mode in target_modes:
                grp = src[(src['service'] == service) & (src['substrate'] == sub) &
                          (src['mode'] == mode)][col_name]
                means.append(grp.mean()   if not grp.empty else 0)
                stds.append(grp.std()     if not grp.empty else 0)
                medians.append(grp.median() if not grp.empty else 0)
            bar_pos = x + i * width
            ax.bar(bar_pos, means, width, yerr=stds, label=sub,
                   color=colors[sub], alpha=0.85, capsize=3)
            median_label = 'median' if not median_legend_added else '_nolegend_'
            ax.plot(bar_pos, medians, 'k_', markersize=10,
                    markeredgewidth=1.8, label=median_label)
            median_legend_added = True
        ax.axvline(len(base_modes) - 0.5 + width, color='grey',
                   linestyle=':', linewidth=0.8, alpha=0.6)
        ax.set_xticks(x + width)
        ax.set_xticklabels(x_labels, fontsize=7)
        ax.set_ylabel(ylabel if col == 0 else '')
        ax.set_title(service, fontsize=10)
        if row == 0 and col == 0:
            ax.legend(fontsize=8)

fig.suptitle('Per-clone peak memory and mean CPU — short-lived and sustained windows\n'
             '(sust-start = first 10 s, sust-steady = last 60 s)', fontsize=10)
fig.tight_layout()
out = os.path.join(FIGURES, 'bar_summary.png')
fig.savefig(out, dpi=150, bbox_inches='tight')
summary_lines = [
    'Peak Memory and Mean CPU Summary',
    '',
]
for service in services:
    summary_lines.append(f'[{service}]')
    for metric_name, src, col_name, precision in [
        ('peak memory (MiB)', mem_peak, 'mem_mib', 2),
        ('mean CPU (%)', cpu_mean, 'cpu_pct', 2),
    ]:
        summary_lines.append(f'  {metric_name}')
        for mode in target_modes:
            summary_lines.append(f'    [{mode}]')
            for sub in substrates:
                grp = src[(src['service'] == service) & (src['substrate'] == sub) &
                          (src['mode'] == mode)][col_name]
                summary_lines.append(f'      {sub:<11} {fmt_stats(describe_values(grp), precision=precision)}')
            summary_lines.append('')
    summary_lines.append('')
summary_path = write_summary(out, summary_lines)
print(f'[+] Done — saved to {out}')
print(f'[+] Summary — saved to {summary_path}')
