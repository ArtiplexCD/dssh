# Shared helpers for writing and formatting summary files
#
# Usage:
#   Imported by analysis plotting scripts.
#
# Summary:
#   Provides summary path, write helper, and descriptive stats formatting utilities.

from __future__ import annotations

from pathlib import Path
from typing import Iterable, Mapping, Sequence, Any

import numpy as np
import pandas as pd


def summary_path(output_path: str | Path) -> Path:
    return Path(output_path).with_suffix('.summary.txt')


def write_summary(output_path: str | Path, lines: Sequence[str] | str) -> Path:
    path = summary_path(output_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    text = lines if isinstance(lines, str) else '\n'.join(lines)
    path.write_text(text.rstrip() + '\n', encoding='utf-8')
    return path


def describe_values(values: Iterable[Any]) -> dict[str, float]:
    series = pd.Series(list(values), dtype='float64').dropna()
    if series.empty:
        return {
            'count': 0,
            'mean': float('nan'),
            'std': float('nan'),
            'median': float('nan'),
            'p95': float('nan'),
            'min': float('nan'),
            'max': float('nan'),
        }

    return {
        'count': int(series.count()),
        'mean': float(series.mean()),
        'std': float(series.std()),
        'median': float(series.median()),
        'p95': float(np.percentile(series, 95)),
        'min': float(series.min()),
        'max': float(series.max()),
    }


def fmt_stats(stats: Mapping[str, Any], precision: int = 2) -> str:
    if stats.get('count', 0) == 0:
        return 'n=0'

    def _fmt(key: str) -> str:
        value = stats.get(key)
        if value is None or (isinstance(value, float) and np.isnan(value)):
            return 'nan'
        if isinstance(value, int):
            return str(value)
        return f'{value:.{precision}f}'

    return (
        f"n={stats.get('count', 0)} "
        f"mean={_fmt('mean')} "
        f"std={_fmt('std')} "
        f"median={_fmt('median')} "
        f"p95={_fmt('p95')} "
        f"min={_fmt('min')} "
        f"max={_fmt('max')}"
    )
