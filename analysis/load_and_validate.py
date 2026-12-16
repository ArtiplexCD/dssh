# Validate loaded analysis data and report outliers
#
# Usage:
#   make analysis-validate
#
# Summary:
#   Prints data quality checks and spawn/memory summary tables to stdout.

import sys, os
sys.path.insert(0, os.path.dirname(__file__))
import numpy as np
import pandas as pd
from common import load_data

events, samples = load_data()

print(f"Loaded {len(events)} clone records, {len(samples)} sample records\n")

flagged = []
for (svc, sub, mode), grp in events.groupby(['service', 'substrate', 'mode']):
    q1, q3 = grp['total_spawn_ms'].quantile(0.25), grp['total_spawn_ms'].quantile(0.75)
    iqr = q3 - q1
    thresh = q3 + 3 * iqr
    bad = grp[grp['total_spawn_ms'] > thresh]
    for _, row in bad.iterrows():
        flagged.append((svc, sub, mode, row['round'], row['clone_id'],
                        row['total_spawn_ms'], f'spawn > Q3+3xIQR ({thresh:.0f} ms)'))

zero_mem_fc  = samples[(samples['mem_mib'] == 0) & (samples['substrate'] == 'firecracker')]
zero_mem_ctr = samples[(samples['mem_mib'] == 0) & (samples['substrate'] != 'firecracker')]
for _, row in zero_mem_fc.iterrows():
    flagged.append((row['service'], row['substrate'], row['mode'],
                    row['round'], row['clone_id'], 0, 'mem_mib = 0 (firecracker — unexpected)'))
if not zero_mem_ctr.empty:
    n = len(zero_mem_ctr['clone_id'].unique())
    print(f"[*] {len(zero_mem_ctr)} container sample(s) across {n} clone(s) have mem_mib=0 "
          f"(cgroup not wired — expected)")

null_count = events['total_spawn_ms'].isna().sum()
if null_count:
    print(f"[!] {null_count} rows with missing total_spawn_ms")

if flagged:
    print("Flagged rows:")
    hdr = f"{'service':<12} {'substrate':<12} {'mode':<16} {'round':<6} {'clone':<6} {'value':>12}  reason"
    print(hdr)
    print('-' * len(hdr))
    for f in flagged:
        svc, sub, mode, rnd, cid, val, reason = f
        print(f"{svc:<12} {sub:<12} {mode:<16} {rnd:<6} {cid:<6} {val:>12.1f}  {reason}")
else:
    print("No outliers found.\n")

spawn_outlier_pct = len([f for f in flagged if 'spawn' in f[6]]) / max(len(events), 1) * 100
if spawn_outlier_pct > 10:
    print(f"\n[!] {spawn_outlier_pct:.1f}% of spawn rows flagged (> 10%) — downstream scripts may be unreliable")

print("\nSummary: spawn time (ms)")
print("─" * 90)
grp = events.groupby(['service', 'substrate', 'mode'])['total_spawn_ms']
summary = grp.agg(
    count='count',
    mean='mean',
    median='median',
    std='std',
    p95=lambda x: np.percentile(x.dropna(), 95)
).round(1)
with pd.option_context('display.max_rows', 200, 'display.width', 120):
    print(summary.to_string())

print("\nSummary: peak memory (MiB)")
print("─" * 90)
peak = samples.groupby(['service', 'substrate', 'mode', 'round', 'clone_id'])['mem_mib'].max().reset_index()
grp2 = peak.groupby(['service', 'substrate', 'mode'])['mem_mib']
summary2 = grp2.agg(
    count='count',
    mean='mean',
    median='median',
    std='std',
    p95=lambda x: np.percentile(x.dropna(), 95)
).round(2)
with pd.option_context('display.max_rows', 200, 'display.width', 120):
    print(summary2.to_string())

print("\n[+] Done — load_and_validate complete")
