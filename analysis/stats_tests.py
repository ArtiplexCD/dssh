# Non-parametric and regression statistical checks
#
# Usage:
#   make analysis-stats
#
# Summary:
#   Prints hypothesis test and regression outputs to stdout.

import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import numpy as np
import pandas as pd
from scipy import stats
from itertools import combinations
from common import load_data

events, samples = load_data()

target_modes = ['single', '5-concurrent', '25-concurrent']
substrates   = ['firecracker', 'docker', 'podman']

for mode in target_modes:
    sub = events[events['mode'] == mode]
    groups = [sub[sub['substrate'] == s]['total_spawn_ms'].dropna().values
              for s in substrates]
    if any(len(g) < 2 for g in groups):
        print(f"\n{mode}: insufficient data")
        continue
    print(f"\n{mode}:")
    for s, g in zip(substrates, groups):
        if len(g) >= 3:
            _, p_norm = stats.shapiro(g[:50])
            note = ' (non-normal)' if p_norm < 0.05 else ''
            print(f"  Shapiro-Wilk {s}: p={p_norm:.4g}{note}")

    H, p = stats.kruskal(*groups)
    sig = '**' if p < 0.01 else ('*' if p < 0.05 else '')
    print(f"  Kruskal–Wallis: H={H:.2f}, p={p:.4g} {sig}")

    print(f"  Pairwise Mann–Whitney U (Bonferroni corrected, n={len(list(combinations(substrates,2)))} tests):")
    pairs = list(combinations(range(len(substrates)), 2))
    bonf  = len(pairs)
    for i, j in pairs:
        U, p2 = stats.mannwhitneyu(groups[i], groups[j], alternative='two-sided')
        p2_corr = min(p2 * bonf, 1.0)
        sig2 = '**' if p2_corr < 0.01 else ('*' if p2_corr < 0.05 else 'ns')
        n1, n2 = len(groups[i]), len(groups[j])
        r = 1 - (2 * U) / (n1 * n2)
        mag = 'large' if abs(r) >= 0.5 else ('medium' if abs(r) >= 0.3 else 'small')
        print(f"    {substrates[i]} vs {substrates[j]}: U={U:.0f}, p_adj={p2_corr:.4g} [{sig2}], r={r:.3f} ({mag})")

sust = samples[samples['mode'] == 'sustained'].copy()
print(f"{'substrate':<13} {'service':<10} {'slope MiB/s':>12} {'p-value':>10} {'R²':>8}  flag")
print("-" * 60)
for (sub, svc), grp in sust.groupby(['substrate', 'service']):
    grp = grp.sort_values('time_s')
    x, y = grp['time_s'].values, grp['mem_mib'].values
    if len(x) < 3:
        continue
    slope, intercept, r, p, se = stats.linregress(x, y)
    r2 = r ** 2
    flag = ''
    if abs(slope) > 0.1 or p < 0.05:
        flag = '⚠  possible memory leak' if slope > 0 else '⚠  significant'
    print(f"{sub:<13} {svc:<10} {slope:>12.5f} {p:>10.4g} {r2:>8.4f}  {flag}")

phase_map = {'phased-1': 1, 'phased-5': 5, 'phased-10': 10, 'phased-25': 25}
phase_s = samples[samples['mode'].isin(phase_map.keys())].copy()
phase_s['n_clones'] = phase_s['mode'].map(phase_map)

peak = phase_s.groupby(['substrate', 'service', 'mode', 'round', 'clone_id'])['mem_mib'].max()
peak = peak.reset_index()
peak['n_clones'] = peak['mode'].map(phase_map)
agg  = peak.groupby(['substrate', 'service', 'n_clones'])['mem_mib'].mean().reset_index()

print(f"{'substrate':<13} {'service':<10} {'slope MiB/clone':>16} {'R²':>8}  flag")
print("-" * 60)
for (sub, svc), grp in agg.groupby(['substrate', 'service']):
    grp = grp.sort_values('n_clones')
    if len(grp) < 2:
        continue
    x, y = grp['n_clones'].values.astype(float), grp['mem_mib'].values
    slope, _, r, p, _ = stats.linregress(x, y)
    r2 = r ** 2
    flag = '⚠  super-linear (R² < 0.9)' if r2 < 0.9 else ''
    print(f"{sub:<13} {svc:<10} {slope:>16.4f} {r2:>8.4f}  {flag}")

fc = events[events['substrate'] == 'firecracker'].copy()
fc['phase_disk_io_ms']   = fc['t_snapshot_load_ms']
fc['phase_vm_boot_ms']   = fc['t_vm_resumed_ms']  - fc['t_snapshot_load_ms']
fc['phase_svc_start_ms'] = fc['t_guest_ready_ms'] - fc['t_vm_resumed_ms']
fc['phase_overhead_ms']  = fc['total_spawn_ms']   - fc['t_guest_ready_ms']
phase_cols = ['phase_disk_io_ms', 'phase_vm_boot_ms', 'phase_svc_start_ms', 'phase_overhead_ms']
for col in phase_cols:
    fc[col] = fc[col].clip(lower=0)
with pd.option_context('display.width', 100):
    print(fc[phase_cols].describe().round(1).to_string())

print("\n[+] Done — all statistical tests complete")
