"""Synthetic records for tests ONLY.

Every record here has origin "synthetic-test". The ingest step refuses that
origin unless ``allow_synthetic=True``, which only the test suite passes, so
nothing produced here can reach results/ or the README.
"""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np

ORIGIN = "synthetic-test"


def env(env_id="env-test", device_kind="mac", device_model="TestMac1,1"):
    return {
        "schema": 1,
        "origin": ORIGIN,
        "kind": "env",
        "env_id": env_id,
        "device_kind": device_kind,
        "device_model": device_model,
        "os_version": "test",
        "ram_bytes": 1,
        "low_power_mode": False,
        "repo_commit": "0" * 40,
        "mlx_swift_version": "test",
        "mlx_swift_lm_version": "test",
        "order_seed": 1,
        "config_sha256": "0" * 64,
        "harness_version": "test",
    }


def block(block_id, model_key, bits, pair_group, ordinal, env_id="env-test", idle=(0.0, 10.0), suite="burst"):
    return {
        "schema": 1,
        "origin": ORIGIN,
        "kind": "block",
        "env_id": env_id,
        "suite": suite,
        "block_id": block_id,
        "model_key": model_key,
        "model_id": f"test/{model_key}-{bits}bit",
        "revision": "test",
        "bits": bits,
        "ordinal": ordinal,
        "pair_group": pair_group,
        "cooldown_wait_s": 0.0,
        "thermal_at_start": 0,
        "idle_start": idle[0],
        "idle_end": idle[1],
    }


def run(block_id, model_key, bits, seq, *, decode_tok_s, ttft_s=0.2, prompt_target=512, gen_tokens=256,
        t_start=100.0, env_id="env-test", phase="measured", suite="burst", status="ok"):
    decode_s = (gen_tokens - 1) / decode_tok_s
    prefill_s = ttft_s * 0.9
    t_first = t_start + ttft_s
    return {
        "schema": 1,
        "origin": ORIGIN,
        "kind": "run",
        "env_id": env_id,
        "suite": suite,
        "block_id": block_id,
        "phase": phase,
        "seq": seq,
        "model_key": model_key,
        "bits": bits,
        "prompt_target": prompt_target,
        "prompt_tokens": prompt_target,
        "gen_tokens": gen_tokens,
        "t_start": t_start,
        "t_tokenized": t_start + (ttft_s - prefill_s),
        "t_first_token": t_first,
        "t_end": t_first + decode_s,
        "ttft_s": t_first - t_start,
        "prefill_s": t_first - (t_start + (ttft_s - prefill_s)),
        "decode_s": (t_first + decode_s) - t_first,
        "prefill_tok_s": prompt_target / (t_first - (t_start + (ttft_s - prefill_s))),
        "decode_tok_s": (gen_tokens - 1) / ((t_first + decode_s) - t_first),
        "peak_mlx_bytes": 1_000_000_000 * bits // 4,
        "footprint_start_bytes": 100_000_000,
        "footprint_peak_bytes": 1_200_000_000 * bits // 4,
        "os_available_start_bytes": None,
        "thermal_start": 0,
        "thermal_end": 0,
        "output_hash64": "abc",
        "lib_decode_tok_s": None,
        "lib_prefill_tok_s": None,
        "lib_gen_tokens": None,
        "status": status,
        "error": None,
    }


def burst_dataset(rng_seed=0, speeds=None, n_per_block=5, n_pairs=4, block_noise=0.0, run_noise=0.02):
    """ABBA-style pairs for each model (order within a pair alternates)."""
    rng = np.random.default_rng(rng_seed)
    speeds = speeds or {("m1", 4): 60.0, ("m1", 8): 40.0}
    recs = [env()]
    seq = 0
    ordinal = 0
    t = 1000.0
    models = sorted({m for m, _ in speeds})
    for m in models:
        for pair in range(n_pairs):
            order = (4, 8) if pair % 2 == 0 else (8, 4)
            for bits in order:
                bid = f"{m}-{bits}-p{pair}"
                recs.append(block(bid, m, bits, pair_group=f"{m}-p{pair}", ordinal=ordinal, idle=(t, t + 10)))
                ordinal += 1
                t += 10
                block_factor = 1 + rng.normal(0, block_noise)
                for _ in range(n_per_block):
                    v = speeds[(m, bits)] * block_factor * (1 + rng.normal(0, run_noise))
                    r = run(bid, m, bits, seq, decode_tok_s=v, t_start=t)
                    recs.append(r)
                    t = r["t_end"] + 0.5
                    seq += 1
    return recs


def write_jsonl(path: Path, records) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as fh:
        for r in records:
            fh.write(json.dumps(r) + "\n")
    return path
