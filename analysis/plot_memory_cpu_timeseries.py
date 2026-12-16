# Sustained-run memory and CPU time-series plots
#
# Usage:
#   make analysis-plots
#
# Summary:
#   Writes figures/timeseries_<substrate>.png files and matching summary text files.

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt
from matplotlib.lines import Line2D
import os
from common import load_data
from summary_utils import describe_values, fmt_stats, write_summary

FIGURES = os.path.join(os.path.dirname(__file__), '..', 'figures')
os.makedirs(FIGURES, exist_ok=True)

_, samples = load_data()

sust_samples = samples[samples['mode'] == 'sustained'].copy()

service_colors = {'cowrie': '#e15759', 'sshesame': '#4e79a7', 'nginx': '#59a14f'}
services = list(service_colors.keys())

for substrate in ['firecracker', 'docker', 'podman']:
    sub_samp = sust_samples[sust_samples['substrate'] == substrate]
    if sub_samp.empty:
        continue

    fig, axes = plt.subplots(1, len(services), figsize=(14, 4), sharey=False)
    legend_handles = [
     Line2D([0], [0], color='black', linewidth=1.8, linestyle='-',
         label='Memory (left y-axis, solid line)'),
         Line2D([0], [0], color='black', linewidth=1.4, linestyle=':',
             label='CPU (right y-axis, dotted line)'),
    ]

    for ax1, service in zip(axes, services):
        color = service_colors[service]
        ax2 = ax1.twinx()

        grp = sub_samp[sub_samp['service'] == service].sort_values('time_s')
        mem_ylim_min = 0
        mem_ylim_max = 1
        cpu_ylim_max = 1
        cpu_ylim_min = -0.05
        if not grp.empty:
            grp_agg = grp.groupby(grp['time_s'].round(0))[['mem_mib', 'cpu_pct']].mean()
            mem_min = float(grp_agg['mem_mib'].min())
            mem_max = float(grp_agg['mem_mib'].max())
            cpu_min = float(grp_agg['cpu_pct'].min())
            cpu_max = float(grp_agg['cpu_pct'].max())

            # Keep memory scaling relevant for each subplot, including near-flat traces.
            if abs(mem_max - mem_min) < 1e-9:
                pad = max(0.02, abs(mem_max) * 0.005)
                mem_ylim_min = max(0.0, mem_max - pad)
                mem_ylim_max = mem_max + pad
            else:
                span = mem_max - mem_min
                pad = max(0.02, span * 0.1)
                mem_ylim_min = max(0.0, mem_min - pad)
                mem_ylim_max = mem_max + pad

            # Keep CPU scaling relevant for each subplot, including flat or zero-only traces.
            if abs(cpu_max - cpu_min) < 1e-9:
                if abs(cpu_max) < 1e-9:
                    # Place a flat zero CPU trace in the lower part of the panel
                    # so it does not visually overlap near-flat memory traces.
                    cpu_ylim_min, cpu_ylim_max = -0.02, 0.08
                else:
                    pad = max(0.02, abs(cpu_max) * 0.1)
                    cpu_ylim_min = cpu_max - pad
                    cpu_ylim_max = cpu_max + pad
            else:
                span = cpu_max - cpu_min
                pad = max(0.02, span * 0.1)
                cpu_ylim_min = min(0.0, cpu_min - pad)
                cpu_ylim_max = max(0.0, cpu_max + pad)

            ax1.plot(
                grp_agg.index,
                grp_agg['mem_mib'],
                color=color,
                linewidth=1.8,
                label='Memory (left y-axis, solid line)'
            )
            ax2.plot(grp_agg.index, grp_agg['cpu_pct'], color=color,
                     linewidth=1.4, linestyle=':', alpha=0.9,
                     zorder=6,
                     label='CPU (right y-axis, dotted line)')

        ax1.set_ylim(mem_ylim_min, mem_ylim_max)
        ax2.set_ylim(cpu_ylim_min, cpu_ylim_max)

        ax1.set_xlim(left=0)
        ax1.set_xlabel('Time since spawn (s)')
        ax1.set_ylabel('Memory (MiB)')
        ax2.set_ylabel('CPU (%)', color='grey')
        ax2.tick_params(axis='y', labelcolor='grey')

        ax1.set_title(service, fontsize=11)

    actual_dur = sub_samp['time_s'].max()
    if actual_dur < 120:
        title = f'Sustained Session — {substrate}  ⚠ only {actual_dur:.0f} s of data (target 180 s)'
    else:
        title = f'Sustained Session — {substrate}'
    fig.suptitle(title, fontsize=11, y=0.98)
    fig.legend(handles=legend_handles, loc='lower center', ncol=2,
               fontsize=8, frameon=False, bbox_to_anchor=(0.5, 0.02))
    fig.tight_layout(rect=[0, 0.08, 1, 0.92])
    out = os.path.join(FIGURES, f'timeseries_{substrate}.png')
    fig.savefig(out, dpi=150, bbox_inches='tight')
    plt.close(fig)
    summary_lines = [
        f'Memory and CPU Time Series Summary — {substrate}',
        '',
    ]
    for service in services:
        grp = sub_samp[sub_samp['service'] == service]
        summary_lines.append(f'[{service}]')
        summary_lines.append(f"  duration_s={grp['time_s'].max():.1f} samples={len(grp)}")
        summary_lines.append(f"  memory  {fmt_stats(describe_values(grp['mem_mib']), precision=2)}")
        summary_lines.append(f"  cpu     {fmt_stats(describe_values(grp['cpu_pct']), precision=2)}")
        summary_lines.append('')
    summary_path = write_summary(out, summary_lines)
    print(f'[+] Done — saved to {out}')
    print(f'[+] Summary — saved to {summary_path}')
