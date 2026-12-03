"""The Swift harness and the Python schema must agree on every field name.

schema/fields.json is the bridge: Python generates it, Swift tests read it
(Packages/BenchCore/Tests/BenchCoreTests: RecordContractTests).
"""

import json
from pathlib import Path

from benchkit.__main__ import contract_json

REPO = Path(__file__).resolve().parents[2]


def test_fields_json_is_up_to_date():
    on_disk = (REPO / "schema" / "fields.json").read_text()
    assert on_disk == contract_json(), "run: cd analysis && python -m benchkit contract (from repo root)"


def test_swift_records_mention_every_field():
    """Cheap static check that each field name appears in Records.swift."""
    swift = (REPO / "Packages/BenchCore/Sources/BenchCore/Records.swift").read_text()
    kinds = json.loads(contract_json())["kinds"]
    for kind, fields in kinds.items():
        for f in fields:
            if f in ("schema", "origin", "kind", "env_id"):
                continue
            assert f'"{f}"' in swift, f"{kind}.{f} is never written by Records.swift"
