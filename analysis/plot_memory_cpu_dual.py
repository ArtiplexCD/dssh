# Per-service memory bars with CPU trend overlays
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/memory_cpu_dual_<service>.png files and matching summary text files.

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import os
import pandas as pd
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
agg = mem_peak.merge(cpu_mean, on=clone_key)

services   = sorted(df['service'].unique())
substrates = ['firecracker', 'docker', 'podman']
colors     = {'firecracker': '#e15759', 'docker': '#4e79a7', 'podman': '#9467bd'}

target_modes = base_modes + ['sust-start', 'sust-steady']
x_labels     = ['single', '5-conc', '25-conc', 'sust\nstart', 'sust\nsteady']
x     = np.arange(len(target_modes))
width = 0.25

for service in services:
    fig, ax1 = plt.subplots(figsize=(9, 4))
    ax2 = ax1.twinx()

    for i, sub in enumerate(substrates):
        means_mem, means_cpu = [], []
        for mode in target_modes:
            grp = agg[(agg['service'] == service) & (agg['substrate'] == sub) & (agg['mode'] == mode)]
            means_mem.append(grp['mem_mib'].mean() if not grp.empty else 0)
            means_cpu.append(grp['cpu_pct'].mean() if not grp.empty else 0)
        bar_pos = x + i * width
        ax1.bar(bar_pos, means_mem, width, label=sub, color=colors[sub], alpha=0.85)
        ax2.plot(bar_pos, means_cpu, marker='o', linestyle='--',
                 color=colors[sub], linewidth=1.4, markersize=8, alpha=0.9,
                 markeredgecolor='black', markeredgewidth=0.8, zorder=5)

    ax1.axvline(len(base_modes) - 0.5 + width, color='grey', linestyle=':', linewidth=0.8, alpha=0.6)
    ax1.set_xticks(x + width)
    ax1.set_xticklabels(x_labels, fontsize=8)
    ax1.set_ylabel('Peak memory (MiB)')
    ax2.set_ylabel('Mean CPU (%)', color='grey')
    ax2.tick_params(axis='y', labelcolor='grey')
    ax1.set_title(f'Memory & CPU — {service}', fontsize=11)
    ax1.legend(fontsize=8)

    fig.tight_layout()
    out = os.path.join(FIGURES, f'memory_cpu_dual_{service}.png')
    fig.savefig(out, dpi=150, bbox_inches='tight')
    plt.close(fig)
    summary_lines = [
        f'Memory and CPU Summary — {service}',
        '',
    ]
    for mode in target_modes:
        summary_lines.append(f'[{mode}]')
        for sub in substrates:
            grp = agg[(agg['service'] == service) & (agg['substrate'] == sub) & (agg['mode'] == mode)]
            summary_lines.append(f"  {sub:<11} memory={fmt_stats(describe_values(grp['mem_mib']), precision=2)}")
            summary_lines.append(f"  {'':<11} cpu   ={fmt_stats(describe_values(grp['cpu_pct']), precision=2)}")
        summary_lines.append('')
    summary_path = write_summary(out, summary_lines)
    print(f'[+] Done — saved to {out}')
    print(f'[+] Summary — saved to {summary_path}')
