"""Milestone 4: report, gates, headline rule, charts, README block.

Everything runs on SYNTHETIC data in a temporary directory. These tests never
touch results/ or README.md in the repository.
"""

import hashlib
import json
import shutil
from pathlib import Path

import numpy as np
import pandas as pd
import pytest

from benchkit import ingest, plots, quality, report

from . import fixtures as fx

REPO = Path(__file__).resolve().parents[2]
CONFIG_SHA = hashlib.sha256((REPO / "config" / "bench.json").read_bytes()).hexdigest()


def _env(env_id, kind, model, commit="a" * 40):
    e = fx.env(env_id=env_id, device_kind=kind, device_model=model)
    e.update(config_sha256=CONFIG_SHA, repo_commit=commit, os_version=f"{kind}OS 1.0",
             mlx_swift_lm_version="3.33.0@ca661dc6885f")
    return e


def _rec(kind, env_id, **kw):
    return {"schema": 1, "origin": "synthetic-test", "kind": kind, "env_id": env_id, **kw}


def device_records(env_id, kind, model, speed, *, selfcheck_drift=1.0, rng_seed=0, throttle=0.8, oom_8bit=None):
    """Burst (ABBA, 2 models, 3 lengths), self-check, library check, sustained, loads."""
    rng = np.random.default_rng(rng_seed)
    recs = [_env(env_id, kind, model)]
    seq, ordinal, t = 0, 0, 1000.0

    def block(bid, mkey, bits, group, suite="burst"):
        nonlocal ordinal, t
        b = fx.block(bid, mkey, bits, group, ordinal, env_id=env_id, idle=(t, t + 10), suite=suite)
        ordinal += 1
        t += 10
        recs.append(b)
        recs.append(_rec("load", env_id, block_id=bid, model_key=mkey, bits=bits, status="ok", load_s=1.0,
                         footprint_after_bytes=int(1e9 * bits / 4), os_available_after_bytes=None, error=None))

    def run(bid, mkey, bits, v, target, suite="burst", **extra):
        nonlocal seq, t
        r = fx.run(bid, mkey, bits, seq, decode_tok_s=v, ttft_s=0.05 + target / 4000 * bits / 4, prompt_target=target,
                   t_start=t, env_id=env_id, suite=suite)
        r["output_hash64"] = f"{mkey}-{bits}-{target}"
        r["os_available_start_bytes"] = int(3e9) if kind == "iphone" else None
        r.update(extra)
        recs.append(r)
        t = r["t_end"] + 0.5
        seq += 1

    models = {"small": 1.0, "big": 0.45}
    for mkey, size in models.items():
        for pair in range(4):
            for bits in ((4, 8) if pair % 2 == 0 else (8, 4)):
                bid = f"{env_id}-{mkey}-{bits}-p{pair}"
                block(bid, mkey, bits, f"{mkey}-p{pair}")
                bf = 1 + rng.normal(0, 0.01)
                base = speed * size * (1.6 if bits == 4 else 1.0)
                for target in (128, 512, 2048) * 5:
                    run(bid, mkey, bits, base * bf * (1 + rng.normal(0, 0.01)), target)
    for i, drift in enumerate((1.0, selfcheck_drift)):
        bid = f"{env_id}-sc{i}"
        block(bid, "small", 4, "selfcheck", suite="selfcheck")
        for _ in range(5):
            run(bid, "small", 4, speed * 1.6 * drift * (1 + rng.normal(0, 0.003)), 512, suite="selfcheck")
    for mkey, size in models.items():
        for bits in (4, 8):
            bid = f"{env_id}-lib-{mkey}-{bits}"
            block(bid, mkey, bits, "libcheck", suite="library_check")
            for _ in range(3):
                lib = speed * size * (1.6 if bits == 4 else 1.0) * 256 / 255
                r = fx.run(bid, mkey, bits, seq, decode_tok_s=lib, prompt_target=512, t_start=t, env_id=env_id,
                           suite="library_check")
                r.update(lib_decode_tok_s=r["decode_tok_s"], lib_gen_tokens=256)
                recs.append(r)
                t = r["t_end"] + 1
                seq += 1
    for mkey, size in models.items():
        for bits in (4, 8):
            if oom_8bit == mkey and bits == 8:
                recs.append(_rec("load", env_id, block_id=f"{env_id}-{mkey}-8-p0", model_key=mkey, bits=8,
                                 status="killed", load_s=None, footprint_after_bytes=None,
                                 os_available_after_bytes=None, error="killed"))
                continue
            for rep in range(3):
                sid = f"sus-{mkey}-{bits}-{rep}"
                recs.append(_rec("session", env_id, session_id=sid, model_key=mkey, bits=bits, rep=rep,
                                 duty_on_s=20.0, duty_off_s=10.0, duration_s=600.0, battery_start=0.8,
                                 battery_end=0.75, thermal_start=0, thermal_end=2, status="ok", error=None))
                for w in range(20):
                    frac = w / 19
                    v = speed * size * (1.6 if bits == 4 else 1.0) * (1 - (1 - throttle) * frac) * (1 + rng.normal(0, 0.01))
                    n = int(v * 20)
                    recs.append(_rec("sustained", env_id, session_id=sid, model_key=mkey, bits=bits, window_index=w,
                                     t_offset_s=30.0 * w, gen_tokens=n, gen_s=20.0, tok_s=n / 20.0,
                                     thermal=2 if frac > 0.6 else 0, footprint_bytes=int(1e9)))
    return recs


def quality_records(env_id, acc4, acc8, seed=0):
    rng = np.random.default_rng(seed)
    tasks = quality.generate_tasks()
    recs = []
    for mkey in ("small", "big"):
        for t in tasks:
            for bits, acc in ((4, acc4), (8, acc8)):
                right = rng.random() < acc
                out = json.dumps(t["answer"]) if t["kind"] == "json" else (
                    ", ".join(t["answer"]) if t["kind"] == "reverse" else str(t["answer"]))
                recs.append(_rec("quality", env_id, task_id=t["task_id"], model_key=mkey, bits=bits,
                                 output=out if right else "wrong", gen_tokens=5, status="ok"))
    return recs


@pytest.fixture
def workspace(tmp_path):
    readme = tmp_path / "README.md"
    readme.write_text(f"# Title\n\n{report.README_START}\nold\n{report.README_END}\n\nrest\n")
    (tmp_path / "config").mkdir()
    shutil.copy(REPO / "config" / "bench.json", tmp_path / "config" / "bench.json")
    (tmp_path / "quality").mkdir()
    shutil.copy(REPO / "quality" / "tasks.jsonl", tmp_path / "quality" / "tasks.jsonl")
    return tmp_path


def _publish(ws, records, *, enforce=True):
    raw = ws / "results" / "raw"
    fx.write_jsonl(raw / "data.jsonl", records)
    tables = ingest.build_tables(raw, allow_synthetic=True)
    ingest.write_tables(tables, ws / "results" / "csv")
    built = report.build(ws / "results", ws, enforce_gates=enforce)
    report.write_summary_md(ws / "results" / "SUMMARY.md", built)
    figs = plots.render_all(ws / "results" / "summary", ws / "results" / "csv", ws / "results" / "figures")
    t = built["tables"]
    block = report.readme_block(t["burst"], t["ratios_4_vs_8"], t["memory"], built["headline"], built["env"],
                                "results/figures", t["failures"])
    (ws / "README.md").write_text(report.replace_readme_block((ws / "README.md").read_text(), block))
    return built, figs


def full_dataset(**kw):
    return (device_records("mac-1", "mac", "Mac17,1", 100.0, rng_seed=1, throttle=0.97)
            + device_records("ios-1", "iphone", "iPhone18,1", 30.0, rng_seed=2, throttle=0.6, oom_8bit="big", **kw)
            + quality_records("mac-1", 0.85, 0.9))


def test_end_to_end_report(workspace):
    built, figs = _publish(workspace, full_dataset())
    t = built["tables"]
    # ABBA ratios recover the simulated 1.6x with intervals over 4 pairs
    dec = t["ratios_4_vs_8"]
    dec = dec[(dec["metric"] == "decode_tok_s") & (dec["prompt_target"] == 512)]
    assert len(dec) == 4
    assert np.allclose(dec["ratio_4_over_8"], 1.6, rtol=0.03)
    assert (dec["n_pairs"] == 4).all()
    # library check agrees once N/(N-1) is corrected
    assert (t["library_check"]["status"] == "ok").all()
    # iPhone throttling is detected; the OOM is reported, not hidden
    sus = t["sustained"]
    ios = sus[sus["env_id"] == "ios-1"]
    assert (ios["ci_hi"] < 1).all()
    assert t["memory"]["killed"].astype(bool).sum() == 1
    f = t["failures"]
    assert len(f) == 1 and f["status"].iloc[0] == "killed" and f["model_key"].iloc[0] == "big"
    # same synthetic tokens on both devices
    assert t["output_hashes"]["identical_across_devices"].all()
    # the headline exists and comes from the rule, not from a person
    assert built["headline"] is not None
    # 5 charts x 2 themes
    assert len(figs) == 10 and all(p.stat().st_size > 10_000 for p in figs)
    readme = (workspace / "README.md").read_text()
    assert readme.startswith("# Title") and readme.rstrip().endswith("rest")
    assert "headline-dark.png" in readme and built["headline"].sentence in readme
    assert "old" not in readme


def test_every_readme_number_is_traceable_to_the_summary(workspace):
    built, _ = _publish(workspace, full_dataset())
    readme = (workspace / "README.md").read_text()
    block = readme.split(report.README_START)[1].split(report.README_END)[0]
    s = built["tables"]["burst"]
    dec = s[(s["metric"] == "decode_tok_s") & (s["prompt_target"] == 512)]
    for v in dec["value"]:
        assert f"{v:.1f}" in block


def test_gate_refuses_dirty_build(workspace):
    recs = full_dataset()
    recs[0]["repo_commit"] = "a" * 40 + "-dirty"
    with pytest.raises(report.PublishError, match="dirty"):
        _publish(workspace, recs)


def test_gate_refuses_other_config(workspace):
    recs = full_dataset()
    recs[0]["config_sha256"] = "0" * 64
    with pytest.raises(report.PublishError, match="different"):
        _publish(workspace, recs)


def test_gate_refuses_failed_selfcheck(workspace):
    with pytest.raises(report.PublishError, match="self-check"):
        _publish(workspace, full_dataset(selfcheck_drift=1.10))


def test_gate_refuses_missing_selfcheck(workspace):
    recs = [r for r in full_dataset() if not (r.get("suite") == "selfcheck")]
    with pytest.raises(report.PublishError, match="no passing self-check"):
        _publish(workspace, recs)


def test_readme_without_markers_is_refused():
    with pytest.raises(report.PublishError):
        report.replace_readme_block("# no markers", "x")


def test_empty_results_leave_the_block_empty():
    block = report.readme_block(pd.DataFrame(), pd.DataFrame(), pd.DataFrame(), None, pd.DataFrame(), "f")
    assert block == report.README_START + "\n" + report.README_END


def test_headline_rule_is_largest_effect_with_tie_break():
    f = [report.Finding(0.2, "b", "x"), report.Finding(0.5, "z", "x"), report.Finding(0.5, "a", "x")]
    assert report.pick_headline(f).sentence == "a"
    assert report.pick_headline([]) is None


def test_no_headline_when_nothing_beats_the_naive_expectation():
    summary = pd.DataFrame([
        {"env_id": "e", "device_kind": "mac", "device_model": "M", "model_key": "m", "bits": b,
         "prompt_target": 512, "metric": "peak_mlx_bytes", "value": v, "ci_lo": v, "ci_hi": v}
        for b, v in ((4, 1.0e9), (8, 1.6e9))])
    ratios = pd.DataFrame([{"env_id": "e", "device_kind": "mac", "device_model": "M", "model_key": "m",
                            "prompt_target": 512, "metric": "decode_tok_s", "ratio_4_over_8": 1.6,
                            "ci_lo": 1.5, "ci_hi": 1.7, "n_pairs": 4, "verdict": "1.60x"}])
    assert report.candidate_findings(summary, ratios, pd.DataFrame(), pd.DataFrame()) == []


# ------------------------------------------------- review of milestone 4

def _ratio_row(ratio, lo, hi, n=4, model="m"):
    return {"env_id": "e", "device_kind": "mac", "device_model": "Mac17,1", "model_key": model,
            "prompt_target": 512, "metric": "decode_tok_s", "ratio_4_over_8": ratio, "ci_lo": lo, "ci_hi": hi,
            "n_pairs": n, "verdict": "x"}


def _mem_rows(model="m", m4=1.0e9, m8=1.9e9):
    return [{"env_id": "e", "device_kind": "mac", "device_model": "Mac17,1", "model_key": model, "bits": b,
             "prompt_target": 512, "metric": "peak_mlx_bytes", "value": v, "ci_lo": v, "ci_hi": v}
            for b, v in ((4, m4), (8, m8))]


def test_review_m4_decode_without_difference_is_not_called_faster():
    f = report.candidate_findings(pd.DataFrame(_mem_rows()), pd.DataFrame([_ratio_row(1.03, 0.99, 1.07, n=8)]),
                                  pd.DataFrame(), pd.DataFrame())
    assert len(f) == 1
    assert "no faster" in f[0].sentence and "1.03x as fast" not in f[0].sentence


def test_review_m4_tiny_accuracies_cannot_win_the_headline():
    sustained = pd.DataFrame([{"env_id": "e", "device_kind": "iphone", "device_model": "iPhone18,1",
                               "model_key": "m", "bits": 4, "last_over_first": 0.7, "ci_lo": 0.66,
                               "ci_hi": 0.74, "reps": 3}])
    qcmp = pd.DataFrame([{"device_model": "d", "model_key": "m", "n_tasks": 300, "acc_4bit": 0.01,
                          "acc_4bit_lo": 0.003, "acc_4bit_hi": 0.029, "acc_8bit": 0.03, "acc_8bit_lo": 0.016,
                          "acc_8bit_hi": 0.056, "only_4bit_correct": 0, "only_8bit_correct": 6,
                          "mcnemar_p": 0.031, "verdict": "8-bit better"}])
    best = report.pick_headline(report.candidate_findings(pd.DataFrame(), pd.DataFrame(), sustained, qcmp))
    assert best is not None and "10 minutes" in best.sentence


def test_review_m4_headline_interval_is_widened_for_the_number_of_candidates():
    # Excludes the memory ratio at 95 %, but not once widened for 30 candidates.
    rows = [_ratio_row(1.70, 1.62, 1.79, n=4, model=f"m{i}") for i in range(30)]
    mem = sum((_mem_rows(model=f"m{i}", m8=1.6e9) for i in range(30)), [])
    assert report.candidate_findings(pd.DataFrame(mem), pd.DataFrame(rows), pd.DataFrame(), pd.DataFrame()) == []


def test_review_m4_library_check_does_not_scale_eos_stops():
    runs = pd.DataFrame(
        [{"env_id": "e", "device_model": "d", "model_key": "m", "bits": 4, "suite": "library_check",
          "phase": "measured", "status": "ok", "lib_decode_tok_s": 50.0, "lib_gen_tokens": 100,
          "prompt_target": 512, "decode_tok_s": 50.0}]
        + [{"env_id": "e", "device_model": "d", "model_key": "m", "bits": 4, "suite": "burst", "phase": "measured",
            "status": "ok", "prompt_target": 512, "decode_tok_s": 50.0, "lib_decode_tok_s": None,
            "lib_gen_tokens": None}])
    row = report.library_check(runs, 256).iloc[0]
    assert row["relative_difference"] == pytest.approx(0.0)


def test_review_m4_gates_catch_missing_commit_low_power_and_library_mismatch(workspace):
    recs = full_dataset()
    recs[0]["repo_commit"] = None
    with pytest.raises(Exception):
        _publish(workspace, recs)  # schema refuses a null commit before the gate even runs
    recs = full_dataset()
    recs[0]["low_power_mode"] = True
    with pytest.raises(report.PublishError, match="Low Power"):
        _publish(workspace, recs)
    recs = full_dataset()
    for r in recs:
        if r["kind"] == "run" and r["suite"] == "library_check" and r["env_id"] == "mac-1":
            r["lib_decode_tok_s"] *= 1.2
            r["decode_tok_s"] = r["lib_decode_tok_s"]
    with pytest.raises(report.PublishError, match="differ"):
        _publish(workspace, recs)


def test_review_m4_killed_variant_is_marked_in_the_readme_table(workspace):
    _publish(workspace, full_dataset())
    readme = (workspace / "README.md").read_text()
    assert "app killed at least once" in readme
    assert "Process peak at 2048 tokens" in readme


def test_review_m4_block_spread_is_reported(workspace):
    built, _ = _publish(workspace, full_dataset())
    assert built["tables"]["burst"]["block_sd_pct"].notna().any()
