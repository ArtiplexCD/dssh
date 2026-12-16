# Spawn-time bars with variability and p95 markers
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/spawn_bars_<service>.png files and matching summary text files.

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import matplotlib.lines as mlines
import os
import numpy as np
from common import load_data
from summary_utils import describe_values, fmt_stats, write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

events, _ = load_data()

target_modes   = ['single', '5-concurrent', '25-concurrent']
substrate_order = ['firecracker', 'docker', 'podman']
mode_colors    = {'single': '#4e79a7', '5-concurrent': '#e15759', '25-concurrent': '#59a14f'}
mode_labels    = {'single': 'single', '5-concurrent': '5-conc', '25-concurrent': '25-conc'}

df = events[events['mode'].isin(target_modes)].copy()
df['spawn_s'] = df['total_spawn_ms'] / 1000

x     = np.arange(len(substrate_order))
width = 0.25

for service in sorted(df['service'].unique()):
    df_svc = df[df['service'] == service]
    fig, ax = plt.subplots(figsize=(7, 4))

    for i, mode in enumerate(target_modes):
        means, stds, p95s = [], [], []
        for sub in substrate_order:
            vals = df_svc[(df_svc['substrate'] == sub) &
                          (df_svc['mode'] == mode)]['spawn_s'].dropna()
            means.append(vals.mean()              if not vals.empty else 0)
            stds.append(vals.std()               if not vals.empty else 0)
            p95s.append(np.percentile(vals, 95)  if len(vals) >= 2  else np.nan)

        offset = (i - 1) * width
        ax.bar(x + offset, means, width, yerr=stds,
               label=mode_labels[mode], color=mode_colors[mode],
               alpha=0.85, capsize=4, error_kw={'linewidth': 1.0})
        ax.scatter(x + offset, p95s, marker='D', s=28,
                   color=mode_colors[mode], edgecolors='black',
                   linewidths=0.6, zorder=5)

    ax.set_xticks(x)
    ax.set_xticklabels(substrate_order)
    ax.set_ylabel('Spawn time (s)')
    ax.set_ylim(bottom=0)
    ax.set_title(f'Clone Spawn Time — {service}', fontsize=12)

    bar_handles, bar_labels = ax.get_legend_handles_labels()
    p95_handle = mlines.Line2D([], [], marker='D', linestyle='None',
                               markerfacecolor='grey', markeredgecolor='black',
                               markersize=6, label='p95')
    ax.legend(handles=bar_handles + [p95_handle], fontsize=9)

    fig.tight_layout()
    out = os.path.join(FIGURES, f'spawn_bars_{service}.png')
    fig.savefig(out, dpi=150, bbox_inches='tight')
    plt.close(fig)
    summary_lines = [
        f'Spawn Time Summary — {service}',
        '',
    ]
    for mode in target_modes:
        summary_lines.append(f'[{mode}]')
        for sub in substrate_order:
            vals = df_svc[(df_svc['substrate'] == sub) &
                          (df_svc['mode'] == mode)]['spawn_s'].dropna()
            summary_lines.append(f'  {sub:<11} {fmt_stats(describe_values(vals), precision=3)}')
        summary_lines.append('')
    summary_path = write_summary(out, summary_lines)
    print(f'[+] Done — saved to {out}')
    print(f'[+] Summary — saved to {summary_path}')
