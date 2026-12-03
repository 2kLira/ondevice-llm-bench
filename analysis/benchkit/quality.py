"""Quality check for 4 vs 8 bit (docs/DECISIONES.md, section 7).

300 tasks, generated from a fixed seed, each checkable by a script with no
judgement involved. Half in English, half in Spanish. Four kinds:

  json      extract fields from an inspection note into JSON with fixed keys
  arith     small integer arithmetic, answer with the number only
  reverse   repeat a list of codes in reverse order
  count     count occurrences of a word in a short text

The tasks file is generated once and committed (quality/tasks.jsonl); a test
checks that regenerating it gives the same bytes, so nobody can quietly swap
tasks after seeing results.
"""

from __future__ import annotations

import json
import random
import re
from pathlib import Path

import pandas as pd

from . import stats

SEED = 20261201
N_TASKS = 300
KINDS = ("json", "arith", "reverse", "count")

_COMPONENTS = {
    "en": ["valve", "pump", "fence", "gate sign", "tank cover", "outlet pipe", "padlock", "storage shelf"],
    "es": ["válvula", "bomba", "cerca", "letrero", "tapa del tanque", "tubería de salida", "candado", "estante"],
}
_PROBLEMS = {
    "en": ["dripping", "making noise", "leaning", "faded", "cracked", "loose", "broken", "unlabeled"],
    "es": ["goteando", "con ruido", "inclinada", "desgastado", "agrietada", "floja", "roto", "sin etiqueta"],
}
_ACTIONS = {
    "en": ["caretaker informed", "temporary fix applied", "photo taken", "replacement requested"],
    "es": ["se avisó al encargado", "se hizo un arreglo temporal", "se tomó foto", "se pidió reemplazo"],
}
_SITES = ["Site A12", "Site B07", "Site C33", "Site D41", "Site E05", "Site F18"]
_WORDS = {
    "en": ["water", "valve", "pump", "tank", "sign", "road"],
    "es": ["agua", "válvula", "bomba", "tanque", "letrero", "camino"],
}


def _json_task(rng: random.Random, lang: str) -> dict:
    site = rng.choice(_SITES)
    i = rng.randrange(len(_COMPONENTS[lang]))
    comp = _COMPONENTS[lang][i]
    prob = _PROBLEMS[lang][rng.randrange(len(_PROBLEMS[lang]))]
    act = _ACTIONS[lang][rng.randrange(len(_ACTIONS[lang]))]
    if lang == "en":
        note = f"{site}: {comp} {prob}, {act}."
        prompt = (
            f'Inspection note: "{note}"\n'
            'Return only a JSON object with exactly these keys: "site", "component", "action". '
            "Copy the values from the note. No other text."
        )
    else:
        note = f"{site}: {comp} {prob}, {act}."
        prompt = (
            f'Nota de inspección: "{note}"\n'
            'Devuelve solo un objeto JSON con exactamente estas llaves: "site", "component", "action". '
            "Copia los valores de la nota. Nada más."
        )
    return {"prompt": prompt, "answer": {"site": site, "component": comp, "action": act}, "max_tokens": 96}


def _arith_task(rng: random.Random, lang: str) -> dict:
    a, b, c = rng.randint(11, 99), rng.randint(2, 19), rng.randint(1, 99)
    op = rng.choice(["+", "-"])
    value = a * b + c if op == "+" else a * b - c
    if lang == "en":
        prompt = f"Compute {a} * {b} {op} {c}. Answer with the number only."
    else:
        prompt = f"Calcula {a} * {b} {op} {c}. Responde solo con el número."
    return {"prompt": prompt, "answer": value, "max_tokens": 24}


def _reverse_task(rng: random.Random, lang: str) -> dict:
    n = rng.randint(4, 7)
    codes = [f"{rng.choice('ABCDEFGHJKLMNPQRSTUVWXYZ')}{rng.randint(1, 9)}" for _ in range(n)]
    if lang == "en":
        prompt = f"Repeat this list in reverse order, separated by commas, nothing else: {', '.join(codes)}"
    else:
        prompt = f"Repite esta lista en orden inverso, separada por comas, nada más: {', '.join(codes)}"
    return {"prompt": prompt, "answer": list(reversed(codes)), "max_tokens": 48}


def _count_task(rng: random.Random, lang: str) -> dict:
    target = rng.choice(_WORDS[lang])
    others = [w for w in _WORDS[lang] if w != target]
    k = rng.randint(1, 5)
    words = [target] * k + [rng.choice(others) for _ in range(rng.randint(4, 9))]
    rng.shuffle(words)
    text = " ".join(words)
    if lang == "en":
        prompt = f'How many times does the word "{target}" appear in this text? Answer with the number only.\nText: {text}'
    else:
        prompt = f'¿Cuántas veces aparece la palabra "{target}" en este texto? Responde solo con el número.\nTexto: {text}'
    return {"prompt": prompt, "answer": k, "max_tokens": 24}


_MAKERS = {"json": _json_task, "arith": _arith_task, "reverse": _reverse_task, "count": _count_task}


def generate_tasks(seed: int = SEED, n: int = N_TASKS) -> list[dict]:
    rng = random.Random(seed)
    tasks = []
    for i in range(n):
        kind = KINDS[i % len(KINDS)]
        lang = "en" if (i // len(KINDS)) % 2 == 0 else "es"
        t = _MAKERS[kind](rng, lang)
        tasks.append({"task_id": f"q{i:03d}-{kind}-{lang}", "kind": kind, "lang": lang, **t})
    return tasks


def tasks_jsonl(tasks: list[dict]) -> str:
    return "".join(json.dumps(t, ensure_ascii=False, sort_keys=True) + "\n" for t in tasks)


def load_tasks(path: Path) -> dict[str, dict]:
    return {t["task_id"]: t for t in (json.loads(l) for l in path.read_text().splitlines() if l.strip())}


# ------------------------------------------------------------------ scoring

_THINK = re.compile(r"<think>.*?</think>", re.S)


def _clean(output: str) -> str:
    return _THINK.sub("", output).strip()


def _first_int(text: str) -> int | None:
    m = re.search(r"-?\d+", text.replace(",", ""))
    return int(m.group()) if m else None


def _norm(s: str) -> str:
    return re.sub(r"\s+", " ", str(s)).strip().strip(".").lower()


def score_one(task: dict, output: str) -> bool:
    out = _clean(output)
    kind, ans = task["kind"], task["answer"]
    if kind in ("arith", "count"):
        return _first_int(out) == ans
    if kind == "reverse":
        items = [x.strip().strip(".") for x in re.split(r"[,\n]", out) if x.strip()]
        return items == ans
    if kind == "json":
        m = re.search(r"\{.*\}", out, re.S)
        if not m:
            return False
        try:
            obj = json.loads(m.group())
        except json.JSONDecodeError:
            return False
        if not isinstance(obj, dict) or set(obj) != set(ans):
            return False
        return all(_norm(obj[k]) == _norm(v) for k, v in ans.items())
    raise ValueError(f"unknown task kind {kind}")


def score(quality: pd.DataFrame, tasks: dict[str, dict]) -> pd.DataFrame:
    """One row per (device, model, bits, task) with a boolean ``correct``."""
    unknown = set(quality["task_id"]) - set(tasks)
    if unknown:
        raise ValueError(f"outputs for tasks not in the tasks file: {sorted(unknown)[:5]}")
    q = quality.copy()
    q["kind"] = q["task_id"].map(lambda t: tasks[t]["kind"])
    q["lang"] = q["task_id"].map(lambda t: tasks[t]["lang"])
    q["correct"] = [
        bool(s == "ok" and score_one(tasks[t], o)) for t, o, s in zip(q["task_id"], q["output"], q["status"])
    ]
    return q


def compare_bits(scored: pd.DataFrame) -> pd.DataFrame:
    """Accuracy per variant with Wilson intervals, and 4 vs 8 bit McNemar."""
    rows = []
    for (device, model), g in scored.groupby(["device_model", "model_key"]):
        pivot = g.pivot_table(index="task_id", columns="bits", values="correct", aggfunc="first")
        if 4 not in pivot or 8 not in pivot:
            continue
        both = pivot.dropna()
        n = len(both)
        k4, k8 = int(both[4].sum()), int(both[8].sum())
        only4 = int((both[4] & ~both[8].astype(bool)).sum())
        only8 = int((both[8] & ~both[4].astype(bool)).sum())
        lo4, hi4 = stats.wilson(k4, n)
        lo8, hi8 = stats.wilson(k8, n)
        p = stats.mcnemar_exact(only4, only8)
        rows.append(
            {
                "device_model": device,
                "model_key": model,
                "n_tasks": n,
                "acc_4bit": k4 / n,
                "acc_4bit_lo": lo4,
                "acc_4bit_hi": hi4,
                "acc_8bit": k8 / n,
                "acc_8bit_lo": lo8,
                "acc_8bit_hi": hi8,
                "only_4bit_correct": only4,
                "only_8bit_correct": only8,
                "mcnemar_p": p,
                "verdict": "no detectable difference" if p >= 0.05 else ("8-bit better" if only8 > only4 else "4-bit better"),
            }
        )
    return pd.DataFrame(rows)
