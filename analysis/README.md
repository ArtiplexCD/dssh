# analysis/

Post-benchmark analysis suite. Reads JSONL results from `results/` and writes figures to `figures/`.

Each figure script also writes a matching `*.summary.txt` file next to the PNG with the key descriptive statistics used in the plot.

## Requirements

```bash
pip install pandas numpy matplotlib seaborn scipy statsmodels
```

## Running

```bash
make analysis-validate      # validate data and report outliers
make analysis-plots         # generate all figures
make analysis-stats         # run statistical tests (Kruskal-Wallis, Mann-Whitney U)
make analysis-tpot          # T-Pot vs DSSH comparison figure
make analysis-all           # all of the above in sequence
```

## Scripts

| Script | Output |
|--------|--------|
| `common.py` | Shared loader returning `(events_df, samples_df)` — no output |
| `load_and_validate.py` | Outlier report and summary tables -> stdout |
| `plot_spawn_boxplots.py` | `figures/spawn_bars_<service>.png` + `.summary.txt` |
| `plot_spawn_cdf.py` | `figures/spawn_cdf_<service>.png` + `.summary.txt` |
| `plot_spawn_scatter.py` | `figures/spawn_scatter.png` + `.summary.txt` — phased load with LOWESS trend |
| `plot_memory_cpu_timeseries.py` | `figures/timeseries_<substrate>.png` + `.summary.txt` |
| `plot_bar_summary.py` | `figures/bar_summary.png` + `.summary.txt` — peak memory and CPU per mode |
| `plot_phases.py` | `figures/phases_<backend>.png` + `.summary.txt` — stacked phase breakdown |
| `plot_memory_cpu_dual.py` | `figures/memory_cpu_dual_<service>.png` + `.summary.txt` |
| `plot_tpot_comparison.py` | `figures/tpot_comparison.png` + `.summary.txt` |
| `stats_tests.py` | Statistical test results -> stdout |

## Notes

`mem_mib` is substrate-aware: Docker and Podman use `cgroup_mem_current_kib` (container working set); Firecracker falls back to `vmrss_kib` (process RSS). Memory figures are not directly comparable across substrates.
