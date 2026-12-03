"""Turn raw harness JSONL into flat CSV tables.

Input:  results/raw/<device>/*.jsonl  (written by the Swift harness)
        results/raw/<device>/powermetrics-*.plist + .arrivals (Mac only)
Output: results/csv/{runs,blocks,loads,sessions,sustained,quality,env}.csv

Every output row carries the env columns of the process that produced it,
and run rows also carry their block's model id, Hugging Face revision and
pair group, so a single CSV row is enough to know where a number came from.
"""

from __future__ import annotations

import json
from pathlib import Path

import numpy as np
import pandas as pd

from . import energy
from .schema import KEYS, REQUIRED, SchemaError, validate

TABLES = {
    "run": "runs",
    "block": "blocks",
    "load": "loads",
    "session": "sessions",
    "sustained": "sustained",
    "quality": "quality",
    "env": "env",
}

ENV_COLUMNS = [c for c in REQUIRED["env"] if c not in ("schema", "origin", "kind")]
BLOCK_COLUMNS_FOR_RUNS = ["model_id", "revision", "pair_group", "ordinal", "thermal_at_start"]
MIN_IDLE_S = 5.0


def read_jsonl(paths: list[Path], *, allow_synthetic: bool = False) -> dict[str, list[dict]]:
    out: dict[str, list[dict]] = {k: [] for k in TABLES}
    seen: dict[tuple, str] = {}
    env_by_id: dict[str, dict] = {}
    for path in sorted(paths):
        with path.open() as fh:
            for lineno, line in enumerate(fh, 1):
                line = line.strip()
                if not line:
                    continue
                where = f"{path}:{lineno}"
                try:
                    rec = json.loads(line)
                    validate(rec, allow_synthetic=allow_synthetic)
                except (json.JSONDecodeError, SchemaError) as exc:
                    raise SchemaError(f"{where}: {exc}") from exc
                kind = rec["kind"]
                if kind == "env":
                    prev = env_by_id.get(rec["env_id"])
                    if prev is not None:
                        if prev != rec:
                            raise SchemaError(f"{where}: env_id {rec['env_id']} redefined differently")
                        continue  # each process repeats its env header; identical copies are fine
                    env_by_id[rec["env_id"]] = dict(rec)
                key = (kind,) + tuple(rec[k] for k in KEYS[kind])
                if key in seen:
                    raise SchemaError(
                        f"{where}: duplicate {kind} {key[1:]} (first seen at {seen[key]}); "
                        "a copied results file would double count runs"
                    )
                seen[key] = where
                rec["source_dir"] = str(path.parent)
                out[kind].append(rec)
    return out


def build_tables(raw_dir: Path, *, allow_synthetic: bool = False) -> dict[str, pd.DataFrame]:
    paths = list(raw_dir.rglob("*.jsonl"))
    if not paths:
        raise FileNotFoundError(f"no .jsonl files under {raw_dir}")
    recs = read_jsonl(paths, allow_synthetic=allow_synthetic)
    env = pd.DataFrame(recs["env"])
    if env.empty:
        raise SchemaError("no env records: cannot attribute any number to a device")
    env = env[ENV_COLUMNS]

    tables: dict[str, pd.DataFrame] = {"env": env}
    for kind, name in TABLES.items():
        if kind == "env":
            continue
        df = pd.DataFrame(recs[kind], columns=list(REQUIRED[kind]) + ["source_dir"])
        if df.empty:
            tables[name] = df.drop(columns=["schema", "origin", "kind", "source_dir"])
            continue
        orphans = set(df["env_id"]) - set(env["env_id"])
        if orphans:
            raise SchemaError(f"{name}: rows reference unknown env_id {sorted(orphans)}")
        df = df.drop(columns=["source_dir"]).assign(source_dir=df["source_dir"])
        clash = (set(df.columns) & set(env.columns)) - {"env_id"}
        if clash:
            raise SchemaError(f"{name}: columns {sorted(clash)} would collide with env columns")
        tables[name] = df.drop(columns=["schema", "origin", "kind"]).merge(env, on="env_id", how="left")

    tables["runs"] = _attach_block_columns(tables["runs"], tables["blocks"])
    tables["runs"] = _attach_energy(tables["runs"], tables["blocks"])
    for name, df in tables.items():
        if "source_dir" in df:
            tables[name] = df.assign(source_dir=[str(Path(p).relative_to(raw_dir)) for p in df["source_dir"]])
    return tables


def _attach_block_columns(runs: pd.DataFrame, blocks: pd.DataFrame) -> pd.DataFrame:
    if runs.empty:
        return runs.assign(**{c: pd.Series(dtype=object) for c in BLOCK_COLUMNS_FOR_RUNS})
    cols = ["env_id", "block_id"] + BLOCK_COLUMNS_FOR_RUNS
    b = blocks[cols] if not blocks.empty else pd.DataFrame(columns=cols)
    merged = runs.merge(b, on=["env_id", "block_id"], how="left")
    missing = merged["model_id"].isna()
    if missing.any():
        ids = sorted(set(merged.loc[missing, "block_id"]))[:5]
        raise SchemaError(f"runs reference blocks with no block record: {ids}")
    return merged


def _attach_energy(runs: pd.DataFrame, blocks: pd.DataFrame) -> pd.DataFrame:
    """Decode energy per run (Mac only). ``energy_status`` says why a value is missing.

    Power captures are matched to runs from the same directory only, so a
    capture can never be applied to another device's runs. A broken capture
    makes those runs "capture_error"; it does not stop the ingest.
    """
    runs = runs.copy()
    runs["energy_decode_j_net"] = np.nan
    runs["energy_j_per_token"] = np.nan
    runs["energy_status"] = "n/a"
    if runs.empty:
        return runs

    captures: dict[str, list | str] = {}
    for d in sorted(set(runs["source_dir"])):
        try:
            captures[d] = energy.load_captures(Path(d))
        except (energy.CaptureError, FileNotFoundError, ValueError) as exc:
            captures[d] = f"capture_error: {exc}"
            print(f"warning: power capture in {d} unusable, energy left empty: {exc}")

    first_run_start = runs.groupby(["env_id", "block_id"])["t_start"].min().to_dict()
    idle = {}
    for b in blocks.itertuples():
        start = first_run_start.get((b.env_id, b.block_id))
        ok = (b.idle_end - b.idle_start >= MIN_IDLE_S) and (start is None or b.idle_end <= start)
        idle[(b.env_id, b.block_id)] = (b.idle_start, b.idle_end) if ok else None

    for idx, r in runs.iterrows():
        if r["status"] != "ok" or r["device_kind"] != "mac" or r["suite"] == "library_check":
            continue
        segs = captures.get(r["source_dir"])
        if isinstance(segs, str):
            runs.at[idx, "energy_status"] = "capture_error"
            continue
        if not segs:
            runs.at[idx, "energy_status"] = "no_capture"
            continue
        window = idle.get((r["env_id"], r["block_id"]))
        if window is None:
            runs.at[idx, "energy_status"] = "bad_idle_window"
            continue
        # Decode window only. Prefill energy is never published: at 100 ms
        # sampling a short prefill is one sample or none (DECISIONES, 9).
        gross = energy.energy_between(segs, r["t_first_token"], r["t_end"])
        idle_w = energy.mean_power_between(segs, *window)
        if gross is None or idle_w is None:
            runs.at[idx, "energy_status"] = "not_covered"
            continue
        net = gross - idle_w * (r["t_end"] - r["t_first_token"])
        if net <= 0:
            runs.at[idx, "energy_status"] = "nonpositive_net"
            continue
        runs.at[idx, "energy_decode_j_net"] = net
        runs.at[idx, "energy_j_per_token"] = net / (r["gen_tokens"] - 1)
        runs.at[idx, "energy_status"] = "ok"
    return runs


def write_tables(tables: dict[str, pd.DataFrame], out_dir: Path) -> list[Path]:
    out_dir.mkdir(parents=True, exist_ok=True)
    written = []
    for name, df in tables.items():
        path = out_dir / f"{name}.csv"
        df.to_csv(path, index=False)
        written.append(path)
    return written
