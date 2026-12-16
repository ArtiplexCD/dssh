# Spawn phase breakdown figure
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/phases_<backend>.png and matching summary files.

import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
import numpy as np
from common import load_data
from summary_utils import write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

events, _ = load_data()

phase_cols   = ['phase_disk_io_ms', 'phase_vm_boot_ms', 'phase_svc_start_ms', 'phase_overhead_ms']
phase_labels = ['disk I/O', 'VM boot', 'svc start', 'overhead']
phase_colors = ['#4e79a7', '#e15759', '#59a14f', '#b07aa1']
target_modes = ['single', '5-concurrent', '25-concurrent']
legend_order = ['overhead', 'svc start', 'VM boot', 'disk I/O']

for substrate in ['firecracker', 'docker', 'podman']:
    sub = events[events['substrate'] == substrate].copy()
    if sub.empty:
        print(f'[!] No rows for substrate={substrate} — skipping')
        continue

    snap = sub['t_snapshot_load_ms'].fillna(0)
    resume = sub['t_vm_resumed_ms'].fillna(0)
    ready = sub['t_guest_ready_ms'].fillna(0)
    total = sub['total_spawn_ms'].fillna(0)

    sub['phase_disk_io_ms'] = snap
    sub['phase_vm_boot_ms'] = resume - snap
    sub['phase_svc_start_ms'] = ready - resume
    sub['phase_overhead_ms'] = total - ready

    for col in phase_cols:
        n_neg = (sub[col] < 0).sum()
        if n_neg:
            print(f"[!] {n_neg} negative value(s) clipped in {col} for {substrate}")
        sub[col] = sub[col].clip(lower=0)

    sub_plot = sub[sub['mode'].isin(target_modes)]
    services = sorted(sub_plot['service'].unique())
    if not services:
        print(f'[!] No target modes for substrate={substrate} — skipping figure')
        continue

    fig, axes = plt.subplots(1, len(services), figsize=(5 * len(services), 4),
                             sharey=True, squeeze=False)

    for ax, service in zip(axes[0], services):
        grp = sub_plot[sub_plot['service'] == service]
        means = grp.groupby('mode')[phase_cols].mean().reindex(target_modes)

        x = np.arange(len(target_modes))
        bottom = np.zeros(len(target_modes))

        for phase, label, color in zip(phase_cols, phase_labels, phase_colors):
            vals = means[phase].fillna(0).values
            ax.bar(x, vals, bottom=bottom, label=label, color=color, alpha=0.85)
            bottom += vals

        ax.set_xticks(x)
        ax.set_xticklabels([m.replace('-', '\n') for m in target_modes], fontsize=8)
        ax.set_title(service, fontsize=11)
        ax.set_ylabel('Time (ms)' if service == services[0] else '')
        if service == services[0]:
            handles, labels = ax.get_legend_handles_labels()
            legend_map = {label: handle for handle, label in zip(handles, labels)}
            ordered_handles = [legend_map[label] for label in legend_order if label in legend_map]
            ax.legend(ordered_handles, legend_order, fontsize=8, loc='upper left')

    fig.suptitle(f'{substrate.capitalize()} spawn phase decomposition — mean per service and mode', fontsize=11)
    fig.tight_layout()
    out = os.path.join(FIGURES, f'phases_{substrate}.png')
    fig.savefig(out, dpi=150, bbox_inches='tight')
    plt.close(fig)

    summary_lines = [
        f'{substrate.capitalize()} Phase Breakdown Summary',
        '',
        'Overall phase statistics (ms)',
        sub[phase_cols].describe().round(1).to_string(),
        '',
        'Mean phase durations by service and mode (ms)',
        sub_plot.groupby(['service', 'mode'])[phase_cols].mean().round(1).to_string(),
    ]
    summary_path = write_summary(out, summary_lines)
    print(f'[+] Done — saved to {out}')
    print(f'[+] Summary — saved to {summary_path}')
