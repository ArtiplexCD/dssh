# Spawn-time CDF plots per service and substrate
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/spawn_cdf_<service>.png files and matching summary text files.


import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
import os
import numpy as np
from common import load_data
from summary_utils import describe_values, fmt_stats, write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

events, _ = load_data()

target_modes = ['single', '5-concurrent', '25-concurrent']
substrates   = ['firecracker', 'docker', 'podman']
mode_styles  = {'single': '-', '5-concurrent': '--', '25-concurrent': ':'}
mode_colors  = {'single': '#1f77b4', '5-concurrent': '#ff7f0e', '25-concurrent': '#2ca02c'}
mode_labels  = {
    'single': 'single (solid, blue)',
    '5-concurrent': '5-concurrent (dashed, orange)',
    '25-concurrent': '25-concurrent (dotted, green)',
}

for service in sorted(events['service'].unique()):
    df = events[(events['service'] == service) &
                (events['mode'].isin(target_modes))].copy()
    df['spawn_s'] = df['total_spawn_ms'] / 1000

    # Force Docker and Podman panels to use the same x-range for direct comparison.
    dp_vals = df[df['substrate'].isin(['docker', 'podman'])]['spawn_s'].dropna()
    dp_xmax = None
    if not dp_vals.empty:
        dp_xmax = float(dp_vals.max()) * 1.05

    fig, axes = plt.subplots(1, 3, figsize=(14, 4), sharey=True)

    for ax, substrate in zip(axes, substrates):
        for mode in target_modes:
            vals = (df[(df['substrate'] == substrate) & (df['mode'] == mode)]
                    ['spawn_s'].dropna().sort_values())
            if vals.empty:
                continue
            cdf = np.arange(1, len(vals) + 1) / len(vals)
            ax.plot(vals, cdf, linestyle=mode_styles[mode], color=mode_colors[mode],
                    linewidth=1.8, label=mode_labels[mode])
        ax.set_title(substrate, fontsize=11)
        ax.set_xlabel('Spawn time (s)')
        ax.set_ylabel('CDF' if substrate == 'firecracker' else '')
        ax.set_ylim(0, 1.05)
        if substrate in ['docker', 'podman'] and dp_xmax is not None:
            ax.set_xlim(0, dp_xmax)

        legend_handles = [
            Line2D([0], [0], linestyle=mode_styles[m], color=mode_colors[m],
                   linewidth=1.8, label=mode_labels[m]) for m in target_modes
        ]
        ax.legend(handles=legend_handles, fontsize=8, title='mode')
        ax.grid(alpha=0.3)

    fig.suptitle(f'Spawn Time CDF by Mode — {service}',
                 fontsize=11, y=1.01)
    fig.tight_layout()
    out = os.path.join(FIGURES, f'spawn_cdf_{service}.png')
    fig.savefig(out, dpi=150, bbox_inches='tight')
    plt.close(fig)
    summary_lines = [
        f'Spawn Time CDF Summary — {service}',
        '',
    ]
    for substrate in substrates:
        summary_lines.append(f'[{substrate}]')
        for mode in target_modes:
            vals = (df[(df['substrate'] == substrate) & (df['mode'] == mode)]
                    ['spawn_s'].dropna())
            summary_lines.append(f'  {mode:<14} {fmt_stats(describe_values(vals), precision=3)}')
        summary_lines.append('')
    summary_path = write_summary(out, summary_lines)
    print(f'[+] Done — saved to {out}')
    print(f'[+] Summary — saved to {summary_path}')
