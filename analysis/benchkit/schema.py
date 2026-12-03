"""Record schema shared by the Swift harness and the Python analysis.

The harness writes one JSON object per line (JSONL). Every object has a
``kind``. This module is the single place that says which fields each kind
must carry and which invariants they must satisfy, so a harness bug that
records an inconsistent number fails loudly here instead of producing a
silently wrong chart.

``schema/fields.json`` is generated from REQUIRED (``python -m benchkit
contract``) and the Swift tests check the harness against it.

About ``origin``: it protects against accidents (test fixtures leaking into
results), not against forgery. Anyone can type "harness" into a file. The
protection against forged numbers is that every row names the commit, config
hash and device it came from, so it can be re-run and compared.
"""

from __future__ import annotations

import math

SCHEMA_VERSION = 1
HARNESS_ORIGIN = "harness"

COMMON = ("schema", "origin", "kind", "env_id")

REQUIRED: dict[str, tuple[str, ...]] = {
    "env": COMMON
    + (
        "device_kind",
        "device_model",
        "os_version",
        "ram_bytes",
        "low_power_mode",
        "repo_commit",
        "mlx_swift_version",
        "mlx_swift_lm_version",
        "order_seed",
        "config_sha256",
        "harness_version",
    ),
    "block": COMMON
    + (
        "suite",
        "block_id",
        "model_key",
        "model_id",
        "revision",
        "bits",
        "ordinal",
        "pair_group",
        "cooldown_wait_s",
        "thermal_at_start",
        "idle_start",
        "idle_end",
    ),
    "load": COMMON
    + (
        "block_id",
        "model_key",
        "bits",
        "status",
        "load_s",
        "footprint_after_bytes",
        "os_available_after_bytes",
        "error",
    ),
    "run": COMMON
    + (
        "suite",
        "block_id",
        "phase",
        "seq",
        "model_key",
        "bits",
        "prompt_target",
        "prompt_tokens",
        "gen_tokens",
        "t_start",
        "t_tokenized",
        "t_first_token",
        "t_end",
        "ttft_s",
        "prefill_s",
        "decode_s",
        "prefill_tok_s",
        "decode_tok_s",
        "peak_mlx_bytes",
        "footprint_start_bytes",
        "footprint_peak_bytes",
        "os_available_start_bytes",
        "thermal_start",
        "thermal_end",
        "output_hash64",
        "lib_decode_tok_s",
        "lib_prefill_tok_s",
        "lib_gen_tokens",
        "status",
        "error",
    ),
    "session": COMMON
    + (
        "session_id",
        "model_key",
        "bits",
        "rep",
        "duty_on_s",
        "duty_off_s",
        "duration_s",
        "battery_start",
        "battery_end",
        "thermal_start",
        "thermal_end",
        "status",
        "error",
    ),
    "sustained": COMMON
    + (
        "session_id",
        "model_key",
        "bits",
        "window_index",
        "t_offset_s",
        "gen_tokens",
        "gen_s",
        "tok_s",
        "thermal",
        "footprint_bytes",
    ),
    "quality": COMMON
    + (
        "task_id",
        "model_key",
        "bits",
        "output",
        "gen_tokens",
        "status",
    ),
}

# Natural keys: two records with the same key are the same measurement.
# A duplicate means a copied file, so ingest refuses instead of double counting.
KEYS: dict[str, tuple[str, ...]] = {
    "env": ("env_id",),
    "block": ("env_id", "block_id"),
    # A block can have an "ok" load and later a "killed" record if the process
    # was killed during its runs, so status is part of the key.
    "load": ("env_id", "block_id", "status"),
    "run": ("env_id", "block_id", "seq"),
    "session": ("env_id", "session_id"),
    "sustained": ("env_id", "session_id", "window_index"),
    "quality": ("env_id", "model_key", "bits", "task_id"),
}

THERMAL_NAMES = {0: "nominal", 1: "fair", 2: "serious", 3: "critical"}
STATUSES = {"ok", "error", "killed"}
REL_TOL = 1e-6


class SchemaError(ValueError):
    pass


def _is_int(v) -> bool:
    return isinstance(v, int) and not isinstance(v, bool)


def _is_num(v) -> bool:
    return (isinstance(v, (int, float)) and not isinstance(v, bool)) and math.isfinite(v)


def _close(a: float, b: float) -> bool:
    return abs(a - b) <= REL_TOL * max(1.0, abs(a), abs(b))


def validate(record: dict, *, allow_synthetic: bool = False) -> None:
    """Raise SchemaError if ``record`` is not publishable."""
    kind = record.get("kind")
    if kind not in REQUIRED:
        raise SchemaError(f"unknown kind {kind!r}")
    if not _is_int(record.get("schema")) or record["schema"] != SCHEMA_VERSION:
        raise SchemaError(f"schema {record.get('schema')!r} != {SCHEMA_VERSION}")
    origin = record.get("origin")
    if origin != HARNESS_ORIGIN and not (allow_synthetic and origin == "synthetic-test"):
        raise SchemaError(f"origin {origin!r} is not the harness; refusing to ingest")
    missing = [f for f in REQUIRED[kind] if f not in record]
    if missing:
        raise SchemaError(f"{kind} record missing fields: {', '.join(missing)}")
    extra = set(record) - set(REQUIRED[kind])
    if extra:
        raise SchemaError(f"{kind} record has unexpected fields: {', '.join(sorted(extra))}")
    if "bits" in record and (not _is_int(record["bits"]) or record["bits"] not in (4, 8)):
        raise SchemaError(f"bits must be the integer 4 or 8, got {record['bits']!r}")
    if "status" in record and record["status"] not in STATUSES:
        raise SchemaError(f"status must be one of {sorted(STATUSES)}, got {record['status']!r}")
    {"run": _validate_run, "block": _validate_block, "sustained": _validate_sustained}.get(
        kind, lambda r: None
    )(record)


def _need_num(r: dict, *names: str, nonneg: bool = True) -> None:
    for n in names:
        v = r[n]
        if not _is_num(v):
            raise SchemaError(f"{n} must be a finite number, got {v!r}")
        if nonneg and v < 0:
            raise SchemaError(f"{n} must be >= 0, got {v!r}")


def _validate_block(r: dict) -> None:
    _need_num(r, "idle_start", "idle_end", "cooldown_wait_s")
    if not r["idle_end"] > r["idle_start"]:
        raise SchemaError("idle_end must be after idle_start")


def _validate_sustained(r: dict) -> None:
    _need_num(r, "t_offset_s", "gen_s")
    if not _is_int(r["gen_tokens"]) or r["gen_tokens"] < 0:
        raise SchemaError("gen_tokens must be a non-negative integer")
    if r["gen_s"] > 0 and not _close(r["tok_s"], r["gen_tokens"] / r["gen_s"]):
        raise SchemaError("tok_s != gen_tokens / gen_s")


def _validate_run(r: dict) -> None:
    if r["phase"] not in ("warmup", "measured"):
        raise SchemaError(f"bad phase {r['phase']!r}")
    if r["suite"] not in ("burst", "selfcheck", "library_check"):
        raise SchemaError(f"bad suite {r['suite']!r}")
    if r["status"] != "ok":
        return
    for n in ("prompt_tokens", "gen_tokens", "prompt_target", "seq", "peak_mlx_bytes"):
        if not _is_int(r[n]) or r[n] < 0:
            raise SchemaError(f"{n} must be a non-negative integer, got {r[n]!r}")
    if r["gen_tokens"] < 2:
        raise SchemaError("gen_tokens must be >= 2 for a decode rate")
    _need_num(r, "t_start", "t_tokenized", "t_first_token", "t_end",
              "ttft_s", "prefill_s", "decode_s", "prefill_tok_s", "decode_tok_s")
    if not (r["t_start"] <= r["t_tokenized"] <= r["t_first_token"] < r["t_end"]):
        raise SchemaError("timestamps out of order")
    # Every derived number must be recomputable from the raw timestamps.
    if not _close(r["ttft_s"], r["t_first_token"] - r["t_start"]):
        raise SchemaError("ttft_s != t_first_token - t_start")
    if not _close(r["prefill_s"], r["t_first_token"] - r["t_tokenized"]):
        raise SchemaError("prefill_s != t_first_token - t_tokenized")
    if not _close(r["decode_s"], r["t_end"] - r["t_first_token"]):
        raise SchemaError("decode_s != t_end - t_first_token")
    if r["prefill_s"] > 0 and not _close(r["prefill_tok_s"], r["prompt_tokens"] / r["prefill_s"]):
        raise SchemaError("prefill_tok_s != prompt_tokens / prefill_s")
    # Measured library_check runs go through the library's generate() and
    # carry its own rate; every other run is timed by the harness.
    if r["suite"] == "library_check" and r["phase"] == "measured" and r["lib_decode_tok_s"] is None:
        raise SchemaError("measured library_check run without lib_decode_tok_s")
    if r["lib_decode_tok_s"] is not None:
        _need_num(r, "lib_decode_tok_s")
        if not _close(r["decode_tok_s"], r["lib_decode_tok_s"]):
            raise SchemaError("decode_tok_s must equal lib_decode_tok_s when the library rate is present")
    elif not _close(r["decode_tok_s"], (r["gen_tokens"] - 1) / r["decode_s"]):
        raise SchemaError("decode_tok_s != (gen_tokens - 1) / decode_s")
