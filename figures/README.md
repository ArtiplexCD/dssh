# Figures

Only the three headline figures used in the main README are committed here:

| PNG | Benchmark mode(s) | Description |
|---|---|---|
| `spawn_bars_cowrie.png` | single, 5-concurrent, 25-concurrent | Cowrie spawn time per backend, mean ± std with p95 markers |
| `spawn_scatter.png` | phased (1 → 5 → 10 → 25 clones) | Spawn time against clone arrival order, with LOWESS trends |
| `tpot_comparison.png` | single (Cowrie) plus T-Pot baseline | Spawn time and peak memory, T-Pot Cowrie against DSSH Cowrie |

To regenerate the full set of figures and their `.summary.txt` files from your own benchmark results, run:

```bash
make analysis-all
```

See `analysis/README.md` for which script produces which figure.
