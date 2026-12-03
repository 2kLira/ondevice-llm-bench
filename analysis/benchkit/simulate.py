"""Why this benchmark analyses blocks, not runs: a coverage simulation.

A typical benchmark reports "median of 20 runs, 95 % bootstrap interval".
Here the 20 runs come in blocks (one model load each), and blocks differ a
little from each other (load placement, thermal history, background work).
This simulation measures how often each method's "95 %" interval for the
4-bit / 8-bit speed ratio contains the true ratio, as that block-to-block
noise grows. "Block noise" is the standard deviation (on the log scale, so
about a percentage) of one load's speed around the variant's true speed. Part
of it, a quarter of the variance, is shared by the two blocks of an ABBA pair
(they run back to back), which is what pairing exploits:

  run-level   ratio of medians, percentile bootstrap over the 20 runs per side
  block-level this repository's method: t interval over 4 ABBA pairs

The noise levels are assumptions, not measurements. Once devices have been
measured, results/summary/burst.csv reports the real spread between loads
(column block_sd_pct) for every variant, so readers can see which regime real
devices are in. Fixed seed: the output is identical on
every machine.
"""

from __future__ import annotations

from pathlib import Path

import numpy as np
import pandas as pd

from . import stats

SEED = 7
N_SIMS = 2000
N_BOOT = 1000
PAIRS = 4
RUNS_PER_BLOCK = 5
RUN_NOISE = 0.01  # within-block, relative
BLOCK_NOISE_LEVELS = (0.0, 0.01, 0.02, 0.04)


def _one(rng, block_noise):
    a_runs, b_runs, a_med, b_med = [], [], [], []
    shared_sd = block_noise / 2  # a quarter of the variance
    own_sd = block_noise * np.sqrt(3) / 2  # so that shared_sd**2 + own_sd**2 == block_noise**2
    for _ in range(PAIRS):
        shared = rng.normal(0, shared_sd)
        for runs, meds in ((a_runs, a_med), (b_runs, b_med)):
            block = 40 * np.exp(shared + rng.normal(0, own_sd) + rng.normal(0, RUN_NOISE, RUNS_PER_BLOCK))
            runs.extend(block)
            meds.append(np.median(block))
    a_runs, b_runs = np.array(a_runs), np.array(b_runs)
    # Run-level percentile bootstrap (vectorized resampling)
    ia = rng.integers(0, a_runs.size, (N_BOOT, a_runs.size))
    ib = rng.integers(0, b_runs.size, (N_BOOT, b_runs.size))
    boot = np.median(a_runs[ia], axis=1) / np.median(b_runs[ib], axis=1)
    lo, hi = np.percentile(boot, [2.5, 97.5])
    naive = lo <= 1.0 <= hi
    r = stats.paired_ratio(a_med, b_med)
    return naive, r.ci_lo <= 1.0 <= r.ci_hi


def run(out_dir: Path) -> pd.DataFrame:
    rng = np.random.default_rng(SEED)
    rows = []
    for noise in BLOCK_NOISE_LEVELS:
        naive = block = 0
        for _ in range(N_SIMS):
            n, b = _one(rng, noise)
            naive += n
            block += b
        rows.append({"block_noise_pct": 100 * noise, "run_level_coverage": naive / N_SIMS,
                     "block_level_coverage": block / N_SIMS, "simulations": N_SIMS})
    df = pd.DataFrame(rows)
    out_dir.mkdir(parents=True, exist_ok=True)
    df.to_csv(out_dir / "coverage.csv", index=False)
    return df
