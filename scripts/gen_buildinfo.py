#!/usr/bin/env python3
"""Write results/buildinfo.json: what the harness binary was built from.

Every record the harness writes carries this: repository commit (with
"-dirty" if there were uncommitted changes) and the exact mlx-swift and
mlx-swift-lm versions from Package.resolved.

Usage: scripts/gen_buildinfo.py [--out results/buildinfo.json]
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
HARNESS_VERSION = "0.1.0"  # keep equal to BenchCoreInfo.harnessVersion


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=REPO, check=True, capture_output=True, text=True).stdout.strip()


def resolved_versions(path: Path) -> dict[str, str]:
    if not path.exists():
        sys.exit(
            f"{path} not found. Run `swift package resolve` once and commit Package.resolved, "
            "so every machine builds against the same dependency commits."
        )
    data = json.loads(path.read_text())
    pins = data.get("pins") or data.get("object", {}).get("pins", [])
    out = {}
    for pin in pins:
        ident = pin.get("identity") or pin.get("package", "").lower()
        state = pin.get("state", {})
        out[ident] = f"{state.get('version') or 'unversioned'}@{(state.get('revision') or '')[:12]}"
    return out


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, default=REPO / "results" / "buildinfo.json")
    args = ap.parse_args()

    commit = git("rev-parse", "HEAD")
    # Results are written under results/, so changes there do not make the
    # harness "dirty"; anything else uncommitted does.
    dirty = bool(git("status", "--porcelain", "--", ".", ":(exclude)results"))
    versions = resolved_versions(REPO / "Package.resolved")
    for needed in ("mlx-swift", "mlx-swift-lm"):
        if needed not in versions:
            sys.exit(f"{needed} missing from Package.resolved")
    info = {
        "repo_commit": commit,
        "repo_dirty": dirty,
        "mlx_swift_version": versions["mlx-swift"],
        "mlx_swift_lm_version": versions["mlx-swift-lm"],
        "harness_version": HARNESS_VERSION,
    }
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(info, indent=2) + "\n")
    print(json.dumps(info))
    if dirty:
        print("warning: uncommitted changes; rows will say -dirty and the report will refuse to publish them",
              file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
