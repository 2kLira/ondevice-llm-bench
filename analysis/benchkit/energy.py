"""Parse `powermetrics --format plist` captures and integrate power over time.

Clock alignment
---------------
`scripts/power_capture.py` runs powermetrics on a pseudo-terminal and
writes, next to each ``.plist`` capture, an ``.arrivals`` file with the unix
time at which each sample was read. Reading can only be late, never early,
and several samples can arrive in one read. So arrival times are not used
directly: within each chunk of ``CHUNK`` consecutive samples, the clock offset
is the smallest (arrival - cumulative elapsed) in the chunk, i.e. the
least-delayed sample, and every sample in the chunk is placed by its own
``elapsed_ns``. A late read therefore shifts nothing. Where samples are missing
the timeline has a hole, and a run inside it gets no energy value rather
than a wrong one (``energy_between`` requires 98 % coverage).

Power per sample
----------------
One method per capture, chosen from the first sample and required for all:
  1. processor.combined_power (mW), CPU + GPU + ANE
  2. cpu_power + gpu_power + ane_power (mW)
This is SoC power, not wall power. Display, SSD and the rest of the board are
not included, and the methodology says so wherever J/token is shown.
"""

from __future__ import annotations

import plistlib
from dataclasses import dataclass
from pathlib import Path

CHUNK = 50
MIN_COVERAGE = 0.98


class CaptureError(ValueError):
    pass


@dataclass(frozen=True)
class Segment:
    t0: float
    t1: float
    watts: float


def _method(proc: dict) -> str | None:
    if "combined_power" in proc:
        return "combined"
    if "cpu_power" in proc and "gpu_power" in proc:
        return "components"
    return None


def _watts(proc: dict, method: str) -> float:
    if method == "combined":
        return float(proc["combined_power"]) / 1000.0
    return (float(proc["cpu_power"]) + float(proc["gpu_power"]) + float(proc.get("ane_power", 0.0))) / 1000.0


def parse_capture(data: bytes, arrivals: list[float], *, name: str = "capture") -> list[Segment]:
    samples = [plistlib.loads(c) for c in (x.strip() for x in data.split(b"\0")) if c]
    if len(samples) != len(arrivals):
        raise CaptureError(f"{name}: {len(samples)} samples but {len(arrivals)} arrival times")
    if not samples:
        return []
    method = _method(samples[0].get("processor", {}))
    if method is None:
        raise CaptureError(f"{name}: no power fields; run powermetrics with --samplers cpu_power,gpu_power")
    elapsed, watts = [], []
    for i, s in enumerate(samples):
        proc = s.get("processor", {})
        if _method(proc) != method:
            raise CaptureError(f"{name}: sample {i} reports power differently from sample 0")
        e = s.get("elapsed_ns")
        if not e or e <= 0:
            raise CaptureError(f"{name}: sample {i} has no elapsed_ns")
        elapsed.append(e / 1e9)
        watts.append(_watts(proc, method))
    cum = []
    total = 0.0
    for e in elapsed:
        total += e
        cum.append(total)  # end of sample k, relative to the capture start
    segments: list[Segment] = []
    for c0 in range(0, len(samples), CHUNK):
        idx = range(c0, min(c0 + CHUNK, len(samples)))
        # Re-estimated per chunk: summed elapsed_ns slowly falls behind wall
        # time (sampling overhead), so one offset for hours would drift.
        offset = min(arrivals[k] - cum[k] for k in idx)
        for k in idx:
            t1 = offset + cum[k]
            t0 = t1 - elapsed[k]
            if segments and t0 < segments[-1].t1:
                t0 = segments[-1].t1
            if t1 > t0:
                segments.append(Segment(t0, t1, watts[k]))
    return segments


def load_captures(raw_dir: Path) -> list[Segment]:
    """Captures directly inside ``raw_dir``; overlapping ones (a copied file) are refused."""
    segments: list[Segment] = []
    for plist_path in sorted(raw_dir.glob("powermetrics*.plist")):
        arr_path = plist_path.with_suffix(".arrivals")
        if not arr_path.exists():
            raise FileNotFoundError(f"{plist_path} has no {arr_path.name}; cannot align its clock")
        arrivals = [float(x) for x in arr_path.read_text().split()]
        segments.extend(parse_capture(plist_path.read_bytes(), arrivals, name=str(plist_path)))
    segments.sort(key=lambda s: s.t0)
    for a, b in zip(segments, segments[1:]):
        if b.t0 < a.t1 - 1e-9:
            raise CaptureError(
                f"power captures overlap at t={b.t0:.3f}; two files cover the same time "
                "(a copied capture?), refusing to double count"
            )
    return segments


def energy_between(segments: list[Segment], t0: float, t1: float) -> float | None:
    """Joules between t0 and t1, or None if under MIN_COVERAGE of it has samples."""
    if not t1 > t0:
        return None
    covered = 0.0
    joules = 0.0
    for s in segments:
        if s.t1 <= t0 or s.t0 >= t1:
            continue
        overlap = min(s.t1, t1) - max(s.t0, t0)
        covered += overlap
        joules += s.watts * overlap
    if covered < MIN_COVERAGE * (t1 - t0):
        return None
    # Segments never overlap (load_captures enforces it), so covered <= t1 - t0
    # and this only fills the <2 % of tiny gaps at the observed mean power.
    return joules * (t1 - t0) / covered


def mean_power_between(segments: list[Segment], t0: float, t1: float) -> float | None:
    j = energy_between(segments, t0, t1)
    return None if j is None else j / (t1 - t0)
