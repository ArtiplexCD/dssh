# Spawn time vs arrival order for phased runs
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/spawn_scatter.png and a matching summary text file.

import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
from statsmodels.nonparametric.smoothers_lowess import lowess
from common import load_data
from summary_utils import describe_values, fmt_stats, write_summary
import numpy as np

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

events, _ = load_data()

phased_modes = ['phased-1', 'phased-5', 'phased-10', 'phased-25']
df = events[events['mode'].isin(phased_modes)].copy()
df = df.sort_values('ts_start')
df['clone_index'] = df.groupby(['substrate', 'service', 'round']).cumcount()
df['spawn_s'] = df['total_spawn_ms'] / 1000

service_styles = {
    'cowrie': {'color': '#1f77b4', 'marker': 'o', 'linestyle': '-'},
    'sshesame': {'color': '#d62728', 'marker': 's', 'linestyle': '--'},
    'nginx': {'color': '#2ca02c', 'marker': '^', 'linestyle': ':'},
}

fig, axes = plt.subplots(1, 3, figsize=(15, 5), sharey=False)

for ax, substrate in zip(axes, ['firecracker', 'docker', 'podman']):
    sub = df[df['substrate'] == substrate]
    legend_handles = []
    for service in sorted(sub['service'].unique()):
        grp = sub[sub['service'] == service].sort_values('clone_index')
        x, y = grp['clone_index'].values, grp['spawn_s'].values
        style = service_styles.get(service, {'color': '#444444', 'marker': 'o', 'linestyle': '-'})
        ax.scatter(x, y, color=style['color'], marker=style['marker'],
                   s=20, alpha=0.65)
        if len(x) >= 4:
            sm = lowess(y, x, frac=0.4, return_sorted=True)
            ax.plot(sm[:, 0], sm[:, 1], color=style['color'], linewidth=2.0,
                    linestyle=style['linestyle'], alpha=0.95)

        legend_handles.append(
            Line2D([0], [0], color=style['color'], linestyle=style['linestyle'],
                   marker=style['marker'], markersize=5, linewidth=2.0, label=service)
        )
    ax.set_title(substrate, fontsize=11)
    ax.set_xlabel('Clone arrival order (phased run)')
    ax.set_ylabel('Spawn time (s)' if substrate == 'firecracker' else '')
    ax.legend(handles=legend_handles, fontsize=8, title='service')

fig.suptitle('Spawn Time vs Arrival Order - Phased Benchmark (1->5->10->25 clones) with LOWESS',
             fontsize=11, y=1.01)
fig.tight_layout()
out = os.path.join(FIGURES, 'spawn_scatter.png')
fig.savefig(out, dpi=150, bbox_inches='tight')
summary_lines = [
    'Spawn Time vs Arrival Order Summary',
    '',
]
for substrate in ['firecracker', 'docker', 'podman']:
    sub = df[df['substrate'] == substrate]
    summary_lines.append(f'[{substrate}]')
    for service in sorted(sub['service'].unique()):
        grp = sub[sub['service'] == service].sort_values('clone_index')
        spawn = grp['spawn_s'].dropna()
        corr = float(np.corrcoef(grp['clone_index'].astype(float), grp['spawn_s'].astype(float))[0, 1]) if len(grp) > 1 else float('nan')
        summary_lines.append(f'  {service:<10} {fmt_stats(describe_values(spawn), precision=3)} corr={corr:.3f}')
    summary_lines.append('')
summary_path = write_summary(out, summary_lines)
print(f'[+] Done — saved to {out}')
print(f'[+] Summary — saved to {summary_path}')
