"""Statistics used in every published number.

The experimental unit is the BLOCK, not the run. A block is one model load
followed by several runs; runs inside a block share the load, the thermal
state and whatever the OS was doing, so they are not independent. Treating
them as independent makes intervals far too narrow (an early version of this
module did that; a simulated 95 % interval covered the truth about half the
time, see tests/test_m1_core.py::test_paired_ratio_coverage_with_block_noise).

So:
  * per-variant value: geometric mean of the block medians, with a Student t
    interval on the log scale over blocks (df = blocks - 1).
  * 4 vs 8 bit: each ABBA pair gives one log ratio of block medians; the
    ratio is the geometric mean of those, with a t interval over pairs. If the
    interval contains 1.0 the verdict is "no detectable difference".
  * run-level p10 / p90 are reported as spread, never as an interval.
  * outliers: |x - median| > 5 * 1.4826 * MAD (MAD scaled to estimate sigma);
    if MAD is 0, 1.2533 * mean absolute deviation instead. Flagged, kept.
No resampling is involved, so the report is exactly reproducible from the CSV.
"""

from __future__ import annotations

from dataclasses import dataclass

import numpy as np
from scipy import stats as _st

CONFIDENCE = 0.95
MAD_K = 5.0
MAD_SCALE = 1.4826
MIN_CLUSTERS = 3


class StatsError(ValueError):
    pass


def _finite(values) -> np.ndarray:
    arr = np.asarray(values, dtype=float)
    return arr[np.isfinite(arr)]


def outlier_mask(values) -> np.ndarray:
    arr = np.asarray(values, dtype=float)
    if arr.size == 0:
        return np.zeros(0, dtype=bool)
    med = np.median(arr)
    dev = np.abs(arr - med)
    scale = MAD_SCALE * np.median(dev)
    if scale == 0:
        scale = 1.2533 * np.mean(dev)
    if scale == 0:
        return np.zeros(arr.shape, dtype=bool)
    return dev > MAD_K * scale


@dataclass(frozen=True)
class Spread:
    n: int
    median: float
    p10: float
    p90: float
    n_outliers: int


def describe(values) -> Spread:
    arr = _finite(values)
    if arr.size == 0:
        nan = float("nan")
        return Spread(0, nan, nan, nan, 0)
    return Spread(
        n=int(arr.size),
        median=float(np.median(arr)),
        p10=float(np.percentile(arr, 10)),
        p90=float(np.percentile(arr, 90)),
        n_outliers=int(outlier_mask(arr).sum()),
    )


def _t_interval_log(logs: np.ndarray) -> tuple[float, float, float]:
    k = logs.size
    centre = float(np.mean(logs))
    if k < MIN_CLUSTERS:
        return float(np.exp(centre)), float("nan"), float("nan")
    se = float(np.std(logs, ddof=1)) / np.sqrt(k)
    t = float(_st.t.ppf(0.5 + CONFIDENCE / 2, df=k - 1))
    return float(np.exp(centre)), float(np.exp(centre - t * se)), float(np.exp(centre + t * se))


@dataclass(frozen=True)
class Summary:
    n_runs: int
    n_blocks: int
    value: float  # geometric mean of block medians
    ci_lo: float
    ci_hi: float
    p10: float
    p90: float
    n_outliers: int


def cluster_summary(values, clusters) -> Summary:
    """Central value and interval with blocks as the independent unit."""
    v = np.asarray(values, dtype=float)
    c = np.asarray(clusters)
    if v.shape != c.shape:
        raise StatsError("values and clusters must have the same length")
    keep = np.isfinite(v)
    v, c = v[keep], c[keep]
    if v.size and np.any(v <= 0):
        raise StatsError("cluster_summary needs strictly positive values (rates, times, bytes)")
    spread = describe(v)
    if v.size == 0:
        nan = float("nan")
        return Summary(0, 0, nan, nan, nan, nan, nan, 0)
    medians = np.array([np.median(v[c == k]) for k in sorted(set(c.tolist()))])
    value, lo, hi = _t_interval_log(np.log(medians))
    return Summary(int(v.size), int(medians.size), value, lo, hi, spread.p10, spread.p90, spread.n_outliers)


@dataclass(frozen=True)
class Ratio:
    n_pairs: int
    ratio: float
    ci_lo: float
    ci_hi: float

    @property
    def detectable(self) -> bool:
        return bool(np.isfinite(self.ci_lo) and not (self.ci_lo <= 1.0 <= self.ci_hi))

    @property
    def verdict(self) -> str:
        if not np.isfinite(self.ci_lo):
            return "not enough data"
        if not self.detectable:
            return "no detectable difference"
        return f"{self.ratio:.2f}x"


def paired_ratio(a_block_medians, b_block_medians) -> Ratio:
    """Ratio a/b from paired block medians: a[i] and b[i] are one ABBA pair."""
    a = np.asarray(a_block_medians, dtype=float)
    b = np.asarray(b_block_medians, dtype=float)
    if a.shape != b.shape:
        raise StatsError(f"paired_ratio needs equal lengths, got {a.shape} and {b.shape}")
    keep = np.isfinite(a) & np.isfinite(b)
    a, b = a[keep], b[keep]
    if np.any(a <= 0) or np.any(b <= 0):
        raise StatsError("paired_ratio needs strictly positive medians")
    if a.size == 0:
        nan = float("nan")
        return Ratio(0, nan, nan, nan)
    ratio, lo, hi = _t_interval_log(np.log(a) - np.log(b))
    return Ratio(int(a.size), ratio, lo, hi)


def wilson(k: int, n: int, z: float = 1.959963984540054) -> tuple[float, float]:
    ints = isinstance(k, (int, np.integer)) and isinstance(n, (int, np.integer))
    if not ints or n <= 0 or not 0 <= k <= n:
        raise StatsError(f"wilson needs integers 0 <= k <= n, n > 0; got k={k}, n={n}")
    p = k / n
    denom = 1 + z * z / n
    centre = (p + z * z / (2 * n)) / denom
    half = z * np.sqrt(p * (1 - p) / n + z * z / (4 * n * n)) / denom
    return float(centre - half), float(centre + half)


def mcnemar_exact(only_a: int, only_b: int) -> float:
    """Two-sided exact McNemar p-value from the discordant counts."""
    if only_a < 0 or only_b < 0:
        raise StatsError("discordant counts must be >= 0")
    n = only_a + only_b
    if n == 0:
        return 1.0
    return float(min(1.0, _st.binomtest(only_a, n, 0.5).pvalue))
