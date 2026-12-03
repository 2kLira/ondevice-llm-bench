from pathlib import Path

import pandas as pd
import pytest

from benchkit import quality

REPO = Path(__file__).resolve().parents[2]


def test_committed_tasks_match_the_seeded_generator():
    on_disk = (REPO / "quality" / "tasks.jsonl").read_text()
    assert on_disk == quality.tasks_jsonl(quality.generate_tasks()), "tasks were edited by hand or the generator changed"


def test_task_mix_is_balanced():
    tasks = quality.generate_tasks()
    assert len(tasks) == 300
    assert len({t["task_id"] for t in tasks}) == 300
    for kind in quality.KINDS:
        for lang in ("en", "es"):
            assert 37 <= sum(t["kind"] == kind and t["lang"] == lang for t in tasks) <= 38


def _task(kind, answer):
    return {"kind": kind, "answer": answer}


@pytest.mark.parametrize(
    "kind,answer,output,ok",
    [
        ("arith", 866, "866", True),
        ("arith", 866, "The answer is 866.", True),
        ("arith", 866, "<think>maybe 900</think>866", True),
        ("arith", 866, "865", False),
        ("arith", -5, "-5", True),
        ("count", 3, "3", True),
        ("count", 3, "three", False),
        ("reverse", ["B2", "A1"], "B2, A1", True),
        ("reverse", ["B2", "A1"], "B2,A1.", True),
        ("reverse", ["B2", "A1"], "A1, B2", False),
        ("json", {"site": "Site A12", "component": "valve", "action": "photo taken"},
         '{"site": "Site A12", "component": "valve", "action": "photo taken"}', True),
        ("json", {"site": "Site A12", "component": "valve", "action": "photo taken"},
         '```json\n{"site": "site a12", "component": "Valve", "action": "Photo taken."}\n```', True),
        ("json", {"site": "Site A12", "component": "valve", "action": "photo taken"},
         '{"site": "Site A12", "component": "valve"}', False),
        ("json", {"site": "Site A12", "component": "valve", "action": "photo taken"},
         '{"site": "Site A12", "component": "valve", "action": "photo taken", "extra": 1}', False),
        ("json", {"site": "Site A12", "component": "valve", "action": "photo taken"}, "not json", False),
    ],
)
def test_scorer(kind, answer, output, ok):
    assert quality.score_one(_task(kind, answer), output) is ok


def test_error_status_is_never_correct():
    tasks = {"t1": {"kind": "arith", "lang": "en", "answer": 1}}
    q = pd.DataFrame([{"task_id": "t1", "output": "1", "status": "error"}])
    assert not quality.score(q, tasks)["correct"].iloc[0]


def test_unknown_task_is_refused():
    with pytest.raises(ValueError):
        quality.score(pd.DataFrame([{"task_id": "zzz", "output": "", "status": "ok"}]), {})


def test_compare_bits_uses_discordant_pairs():
    tasks = {f"t{i}": {"kind": "arith", "lang": "en", "answer": 1} for i in range(40)}
    rows = []
    for i in range(40):
        for bits in (4, 8):
            # 8-bit right on all, 4-bit wrong on 12 tasks
            right = bits == 8 or i >= 12
            rows.append({"device_model": "d", "model_key": "m", "bits": bits, "task_id": f"t{i}",
                         "output": "1" if right else "0", "status": "ok"})
    cmp = quality.compare_bits(quality.score(pd.DataFrame(rows), tasks))
    row = cmp.iloc[0]
    assert (row.only_4bit_correct, row.only_8bit_correct) == (0, 12)
    assert row.mcnemar_p < 0.001
    assert row.verdict == "8-bit better"
