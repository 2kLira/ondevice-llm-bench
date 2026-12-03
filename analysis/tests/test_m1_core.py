"""Milestone 1: schema, ingest, energy, statistics.

Tests named ``test_review_*`` reproduce problems found by the external
reviewer of this milestone; each one failed before its fix.
"""

import math
import plistlib
import shutil

import numpy as np
import pytest

from benchkit import energy, ingest, stats
from benchkit.schema import SchemaError, validate

from . import fixtures as fx


# ---------------------------------------------------------------- schema

def test_schema_rejects_synthetic_origin_by_default():
    with pytest.raises(SchemaError, match="not the harness"):
        validate(fx.env())


def test_schema_accepts_synthetic_only_when_opted_in():
    validate(fx.env(), allow_synthetic=True)


def test_schema_rejects_missing_and_unexpected_fields():
    rec = fx.env()
    del rec["repo_commit"]
    with pytest.raises(SchemaError, match="repo_commit"):
        validate(rec, allow_synthetic=True)
    rec = fx.env()
    rec["device_kind_typo"] = 1
    with pytest.raises(SchemaError, match="unexpected"):
        validate(rec, allow_synthetic=True)


def test_schema_decode_rate_uses_n_minus_one_intervals():
    r = fx.run("b", "m", 4, 0, decode_tok_s=50.0, gen_tokens=256)
    assert r["decode_tok_s"] == pytest.approx(255 / r["decode_s"])
    validate(r, allow_synthetic=True)


@pytest.mark.parametrize(
    "field,value,match",
    [
        ("decode_tok_s", 55.0, "decode_tok_s"),
        ("ttft_s", 0.5, "ttft_s"),
        ("prefill_s", 0.01, "prefill_s"),
        ("decode_s", 1.0, "decode_s"),
        ("prefill_tok_s", 1e9, "prefill_tok_s"),
        ("ttft_s", float("nan"), "finite"),
        ("ttft_s", -0.1, ">= 0"),
        ("status", "OK", "status"),
        ("bits", 3, "bits"),
        ("bits", 4.0, "bits"),
        ("schema", True, "schema"),
    ],
)
def test_review_schema_holes_are_closed(field, value, match):
    r = fx.run("b", "m", 4, 0, decode_tok_s=50.0)
    r[field] = value
    with pytest.raises(SchemaError, match=match):
        validate(r, allow_synthetic=True)


def test_schema_rejects_unordered_timestamps():
    r = fx.run("b", "m", 4, 0, decode_tok_s=50.0)
    r["t_first_token"] = r["t_end"] + 1
    with pytest.raises(SchemaError):
        validate(r, allow_synthetic=True)


def test_review_m2_library_check_warmup_uses_harness_rate():
    # Warmups of the library_check suite are timed by the harness (no lib rate).
    r = fx.run("b", "m", 4, 0, decode_tok_s=50.0, suite="library_check", phase="warmup")
    validate(r, allow_synthetic=True)
    r["phase"] = "measured"
    with pytest.raises(SchemaError, match="without lib_decode_tok_s"):
        validate(r, allow_synthetic=True)


def test_review_m2_oom_after_ok_load_is_not_a_duplicate(tmp_path):
    recs = fx.burst_dataset()
    load = {"schema": 1, "origin": "synthetic-test", "kind": "load", "env_id": "env-test", "block_id": "m1-4-p0",
            "model_key": "m1", "bits": 4, "status": "ok", "load_s": 1.0, "footprint_after_bytes": 1,
            "os_available_after_bytes": None, "error": None}
    oom = dict(load, status="killed", load_s=None, error="killed")
    fx.write_jsonl(tmp_path / "raw" / "a.jsonl", recs + [load, oom])
    assert len(ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["loads"]) == 2


def test_review_library_check_cannot_carry_negative_decode():
    r = fx.run("b", "m", 4, 0, decode_tok_s=50.0, suite="library_check")
    r["lib_decode_tok_s"] = r["decode_tok_s"]
    validate(r, allow_synthetic=True)
    r["decode_s"] = -1.0
    with pytest.raises(SchemaError):
        validate(r, allow_synthetic=True)


def test_review_block_idle_window_must_be_ordered():
    b = fx.block("b", "m", 4, "g", 0, idle=(10.0, 5.0))
    with pytest.raises(SchemaError, match="idle_end"):
        validate(b, allow_synthetic=True)


def test_failed_run_is_kept_without_metric_checks():
    r = fx.run("b", "m", 8, 0, decode_tok_s=50.0, status="error")
    r["decode_tok_s"] = None
    validate(r, allow_synthetic=True)


# ---------------------------------------------------------------- ingest

def test_ingest_refuses_synthetic_data_without_opt_in(tmp_path):
    fx.write_jsonl(tmp_path / "raw" / "mac" / "a.jsonl", fx.burst_dataset())
    with pytest.raises(SchemaError, match="not the harness"):
        ingest.build_tables(tmp_path / "raw")


def test_ingest_joins_env_and_block_provenance_onto_every_run(tmp_path):
    fx.write_jsonl(tmp_path / "raw" / "mac" / "a.jsonl", fx.burst_dataset())
    t = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)
    runs = t["runs"]
    assert len(runs) == 40
    assert set(runs["device_model"]) == {"TestMac1,1"}
    # review finding 10: model id and HF revision on every run row
    for col in ("repo_commit", "model_id", "revision", "pair_group", "config_sha256"):
        assert runs[col].notna().all(), col


def test_review_duplicated_results_file_is_refused(tmp_path):
    src = fx.write_jsonl(tmp_path / "raw" / "mac" / "a.jsonl", fx.burst_dataset())
    (tmp_path / "raw" / "mac" / "old").mkdir()
    shutil.copy(src, tmp_path / "raw" / "mac" / "old" / "a.jsonl")
    with pytest.raises(SchemaError, match="duplicate"):
        ingest.build_tables(tmp_path / "raw", allow_synthetic=True)


def test_repeated_identical_env_header_is_fine(tmp_path):
    recs = fx.burst_dataset()
    fx.write_jsonl(tmp_path / "raw" / "a.jsonl", recs[:1] + recs[1:20])
    fx.write_jsonl(tmp_path / "raw" / "b.jsonl", recs[:1] + recs[20:])
    assert len(ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"]) == 40


def test_ingest_rejects_rows_without_env(tmp_path):
    recs = [r for r in fx.burst_dataset() if r["kind"] != "env"]
    recs.insert(0, fx.env(env_id="other"))
    fx.write_jsonl(tmp_path / "raw" / "a.jsonl", recs)
    with pytest.raises(SchemaError, match="unknown env_id"):
        ingest.build_tables(tmp_path / "raw", allow_synthetic=True)


def test_ingest_rejects_runs_without_block(tmp_path):
    recs = [r for r in fx.burst_dataset() if r["kind"] != "block"]
    fx.write_jsonl(tmp_path / "raw" / "a.jsonl", recs)
    with pytest.raises(SchemaError, match="no block record"):
        ingest.build_tables(tmp_path / "raw", allow_synthetic=True)


def test_ingest_rejects_conflicting_env_redefinition(tmp_path):
    e2 = fx.env()
    e2["os_version"] = "different"
    fx.write_jsonl(tmp_path / "raw" / "a.jsonl", [fx.env()])
    fx.write_jsonl(tmp_path / "raw" / "b.jsonl", [e2])
    with pytest.raises(SchemaError, match="redefined"):
        ingest.build_tables(tmp_path / "raw", allow_synthetic=True)


def test_ingest_reports_file_and_line_on_bad_json(tmp_path):
    p = tmp_path / "raw" / "a.jsonl"
    p.parent.mkdir(parents=True)
    p.write_text('{"kind": "env"\n')
    with pytest.raises(SchemaError, match=r"a.jsonl:1"):
        ingest.build_tables(tmp_path / "raw", allow_synthetic=True)


# ---------------------------------------------------------------- energy

def _capture(watts, elapsed_ms=100, start=1000.0, jitter=0.0):
    """Returns (plist bytes, arrival times) as power_capture.py would write them."""
    chunks, arrivals = [], []
    t = start
    for w in watts:
        t += elapsed_ms / 1000
        chunks.append(plistlib.dumps({"elapsed_ns": int(elapsed_ms * 1e6), "processor": {"combined_power": w * 1000.0}}))
        arrivals.append(t + jitter)
    return b"\0".join(chunks), arrivals


def _write_capture(dir_, name, data, arrivals):
    dir_.mkdir(parents=True, exist_ok=True)
    (dir_ / f"{name}.plist").write_bytes(data)
    (dir_ / f"{name}.arrivals").write_text("\n".join(repr(a) for a in arrivals))


def test_energy_integrates_constant_power_exactly():
    segs = energy.parse_capture(*_capture([10.0] * 50))
    assert energy.energy_between(segs, 1001.0, 1003.0) == pytest.approx(20.0)


def test_energy_handles_partial_samples():
    segs = energy.parse_capture(*_capture([10.0] * 10 + [20.0] * 10))
    assert energy.energy_between(segs, 1000.95, 1001.05) == pytest.approx(0.05 * 10 + 0.05 * 20)


def test_energy_returns_none_when_window_not_covered():
    segs = energy.parse_capture(*_capture([10.0] * 10))
    assert energy.energy_between(segs, 1000.5, 1005.0) is None


def test_review_overlapping_captures_in_one_directory_are_refused(tmp_path):
    data, arr = _capture([10.0] * 20)
    _write_capture(tmp_path, "powermetrics-1", data, arr)
    _write_capture(tmp_path, "powermetrics-2", data, arr)
    with pytest.raises(energy.CaptureError, match="overlap"):
        energy.load_captures(tmp_path)


def test_review_m3_capture_copied_elsewhere_does_not_touch_these_runs(tmp_path):
    _energy_dataset(tmp_path)
    data, arr = _capture([5.0] * 100 + [15.0] * 100, start=1000.0)
    _write_capture(tmp_path / "raw" / "mac", "powermetrics-1", data, arr)
    _write_capture(tmp_path / "raw" / "backup", "powermetrics-1", data, arr)
    row = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"].iloc[0]
    assert row["energy_decode_j_net"] == pytest.approx(10.0)


def test_review_m3_broken_capture_does_not_stop_ingest(tmp_path):
    _energy_dataset(tmp_path)
    (tmp_path / "raw" / "mac" / "powermetrics-1.plist").write_bytes(b"not a plist")
    (tmp_path / "raw" / "mac" / "powermetrics-1.arrivals").write_text("1.0\n")
    row = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"].iloc[0]
    assert row["energy_status"] == "capture_error"


def test_review_window_with_a_hole_is_not_covered(tmp_path):
    a, arr_a = _capture([10.0] * 20, start=1000.0)  # 1000 - 1002
    b, arr_b = _capture([10.0] * 20, start=1004.0)  # 1004 - 1006
    _write_capture(tmp_path, "powermetrics-1", a, arr_a)
    _write_capture(tmp_path, "powermetrics-2", b, arr_b)
    segs = energy.load_captures(tmp_path)
    assert energy.energy_between(segs, 1000.0, 1004.0) is None


def test_review_m3_late_reads_do_not_shift_samples():
    """Samples read late, or several in one read, keep their true times."""
    data, arr = _capture([5.0] * 30 + [15.0] * 30, start=1000.0)
    late = list(arr)
    for k in range(10, 20):
        late[k] = arr[19] + 0.15  # ten samples arrive together, 150 ms late
    late[40] += 0.4
    exact = energy.parse_capture(data, arr)
    shifted = energy.parse_capture(data, late)
    assert energy.energy_between(shifted, 1002.5, 1005.5) == pytest.approx(
        energy.energy_between(exact, 1002.5, 1005.5))


def test_fully_buffered_capture_is_still_placed_correctly():
    data, arr = _capture([10.0] * 10 + [20.0] * 10, start=1000.0)
    segs = energy.parse_capture(data, [arr[-1]] * len(arr))
    assert energy.energy_between(segs, 1000.95, 1001.05) == pytest.approx(0.05 * 10 + 0.05 * 20)


def test_small_arrival_jitter_is_tolerated():
    data, arr = _capture([10.0] * 10)
    arr = [a + (0.004 if i % 2 else -0.004) for i, a in enumerate(arr)]
    segs = energy.parse_capture(data, arr)
    assert len(segs) == 10


def test_energy_requires_arrivals_file(tmp_path):
    data, _ = _capture([1.0])
    (tmp_path / "powermetrics-1.plist").write_bytes(data)
    with pytest.raises(FileNotFoundError, match="arrivals"):
        energy.load_captures(tmp_path)


def test_energy_refuses_mixed_power_methods():
    s1 = plistlib.dumps({"elapsed_ns": int(1e8), "processor": {"combined_power": 1000.0}})
    s2 = plistlib.dumps({"elapsed_ns": int(1e8), "processor": {"cpu_power": 1.0, "gpu_power": 1.0}})
    with pytest.raises(energy.CaptureError, match="differently"):
        energy.parse_capture(s1 + b"\0" + s2, [0.1, 0.2])


def _energy_dataset(tmp_path, idle=(1000.0, 1010.0), run_start=1010.0, env_id="env-test", subdir="mac"):
    recs = [fx.env(env_id=env_id), fx.block("b1", "m1", 4, "g", 0, idle=idle, env_id=env_id)]
    recs.append(fx.run("b1", "m1", 4, 0, decode_tok_s=51.0, gen_tokens=52, t_start=run_start, env_id=env_id))
    fx.write_jsonl(tmp_path / "raw" / subdir / "a.jsonl", recs)
    return recs


def test_ingest_attaches_net_decode_energy(tmp_path):
    _energy_dataset(tmp_path)
    data, arr = _capture([5.0] * 100 + [15.0] * 100, start=1000.0)  # 5 W idle, 15 W from t=1010
    _write_capture(tmp_path / "raw" / "mac", "powermetrics-1", data, arr)
    runs = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"]
    row = runs.iloc[0]
    # decode lasts 1 s at 15 W; idle baseline 5 W -> 10 J over 51 intervals
    assert row["energy_status"] == "ok"
    assert row["energy_decode_j_net"] == pytest.approx(10.0)
    assert row["energy_j_per_token"] == pytest.approx(10.0 / 51)


def test_review_idle_window_after_the_run_is_rejected(tmp_path):
    _energy_dataset(tmp_path, idle=(1015.0, 1025.0), run_start=1002.0)
    data, arr = _capture([5.0] * 300, start=1000.0)
    _write_capture(tmp_path / "raw" / "mac", "powermetrics-1", data, arr)
    row = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"].iloc[0]
    assert row["energy_status"] == "bad_idle_window"
    assert math.isnan(row["energy_decode_j_net"])


def test_review_nonpositive_net_energy_is_not_published(tmp_path):
    _energy_dataset(tmp_path)
    data, arr = _capture([20.0] * 100 + [5.0] * 100, start=1000.0)  # idle hotter than decode
    _write_capture(tmp_path / "raw" / "mac", "powermetrics-1", data, arr)
    row = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"].iloc[0]
    assert row["energy_status"] == "nonpositive_net"
    assert math.isnan(row["energy_j_per_token"])


def test_review_idle_baseline_is_keyed_by_device_too(tmp_path):
    # Two devices with the same block_id must not share an idle baseline.
    _energy_dataset(tmp_path, env_id="env-a", subdir="a")
    recs = [fx.env(env_id="env-b", device_kind="iphone"), fx.block("b1", "m1", 4, "g", 0, idle=(2000.0, 2010.0), env_id="env-b")]
    fx.write_jsonl(tmp_path / "raw" / "b" / "a.jsonl", recs)
    data, arr = _capture([5.0] * 100 + [15.0] * 100, start=1000.0)
    _write_capture(tmp_path / "raw" / "a", "powermetrics-1", data, arr)
    runs = ingest.build_tables(tmp_path / "raw", allow_synthetic=True)["runs"]
    assert runs.iloc[0]["energy_decode_j_net"] == pytest.approx(10.0)


# ---------------------------------------------------------------- stats

def test_describe_spread():
    s = stats.describe(np.arange(1, 101, dtype=float))
    assert (s.n, s.median) == (100, 50.5)
    assert s.p10 < s.median < s.p90


def test_cluster_summary_uses_blocks_as_unit():
    values = [10, 10.1, 9.9, 20, 20.2, 19.8, 15, 15.1, 14.9]
    clusters = ["a"] * 3 + ["b"] * 3 + ["c"] * 3
    s = stats.cluster_summary(values, clusters)
    assert (s.n_runs, s.n_blocks) == (9, 3)
    assert s.value == pytest.approx((10 * 20 * 15) ** (1 / 3))
    # Wide, because the three blocks disagree: that is the honest answer.
    assert s.ci_lo < 10 and s.ci_hi > 20


def test_review_too_few_blocks_gives_no_interval():
    s = stats.cluster_summary([1.0, 2.0, 100.0], ["a", "a", "b"])
    assert math.isnan(s.ci_lo) and math.isnan(s.ci_hi)


def test_cluster_summary_is_deterministic():
    v = np.random.default_rng(2).normal(10, 1, 20)
    c = np.repeat(np.arange(4), 5)
    assert stats.cluster_summary(v, c) == stats.cluster_summary(v, c)


def test_review_nonpositive_values_are_refused():
    with pytest.raises(stats.StatsError):
        stats.cluster_summary([1.0, -2.0, 3.0], [0, 1, 2])
    with pytest.raises(stats.StatsError):
        stats.paired_ratio([1.0, 2.0, 3.0], [0.0, 2.0, 3.0])


def test_outliers_flagged_not_removed():
    x = [10.0] * 10 + [10.1, 9.9, 10.05, 9.95, 100.0]
    assert stats.describe(x).n_outliers == 1


def test_review_outlier_rule_matches_documented_scaled_mad():
    # median 1, MAD 1 -> threshold 5 * 1.4826 = 7.413 away from the median.
    assert not stats.outlier_mask(np.array([-1, 0, 1, 1, 2, 3, 8.0]))[-1]  # 7 away
    assert stats.outlier_mask(np.array([-1, 0, 1, 1, 2, 3, 9.0]))[-1]  # 8 away


def test_paired_ratio_detects_real_difference():
    rng = np.random.default_rng(3)
    b = rng.normal(40, 0.8, 4)
    a = b * 1.5 * (1 + rng.normal(0, 0.005, 4))
    r = stats.paired_ratio(a, b)
    assert r.ratio == pytest.approx(1.5, rel=0.01)
    assert r.detectable


def test_paired_ratio_says_no_difference_when_interval_crosses_one():
    r = stats.paired_ratio([40.0, 41.0, 39.0, 40.5], [40.2, 40.1, 40.0, 40.3])
    assert r.ci_lo <= 1.0 <= r.ci_hi
    assert r.verdict == "no detectable difference"


def test_paired_ratio_requires_equal_lengths_and_enough_pairs():
    with pytest.raises(stats.StatsError):
        stats.paired_ratio([1, 2, 3], [1, 2])
    assert stats.paired_ratio([1.0, 2.0], [1.0, 2.0]).verdict == "not enough data"


def test_review_paired_ratio_coverage_with_block_noise():
    """The reviewer's simulation: true ratio 1.0, between-block noise.

    Run-level resampling covered 1.0 only ~50 % of the time. With pairs as the
    unit, a 95 % interval must cover it close to 95 % of the time.
    """
    rng = np.random.default_rng(7)
    sims, covered = 2000, 0
    for _ in range(sims):
        a, b = [], []
        for _pair in range(4):
            shared = rng.normal(0, 0.03)  # thermal drift shared within a pair
            a.append(np.median(40 * np.exp(shared + rng.normal(0, 0.04) + rng.normal(0, 0.01, 5))))
            b.append(np.median(40 * np.exp(shared + rng.normal(0, 0.04) + rng.normal(0, 0.01, 5))))
        r = stats.paired_ratio(a, b)
        covered += r.ci_lo <= 1.0 <= r.ci_hi
    assert 0.93 <= covered / sims <= 0.97


def test_wilson_known_value_and_validation():
    lo, hi = stats.wilson(80, 100)
    assert lo == pytest.approx(0.7112, abs=1e-3)
    assert hi == pytest.approx(0.8666, abs=1e-3)
    with pytest.raises(stats.StatsError):
        stats.wilson(5, 3)


def test_mcnemar_two_discordant_is_not_significant():
    assert stats.mcnemar_exact(2, 0) == pytest.approx(0.5)
    assert stats.mcnemar_exact(0, 0) == 1.0
    assert stats.mcnemar_exact(20, 2) < 0.001


def test_review_m3_check_fails_when_anything_failed(tmp_path, capsys):
    from benchkit.__main__ import check
    recs = fx.burst_dataset()
    fx.write_jsonl(tmp_path / "ok" / "a.jsonl", recs)
    assert check(tmp_path / "ok", allow_synthetic=True) == 0
    bad = recs + [fx.run("m1-4-p0", "m1", 4, 999, decode_tok_s=1.0, status="error")]
    fx.write_jsonl(tmp_path / "bad" / "a.jsonl", bad)
    assert check(tmp_path / "bad", allow_synthetic=True) == 1
    assert "FAIL" in capsys.readouterr().out
