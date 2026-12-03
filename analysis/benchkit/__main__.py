"""Command line entry point: ``python -m benchkit <command>``.

Run from the repository root (scripts/run_mac.sh and `make report` do this for you).
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

import json

from . import ingest, plots, report, simulate
from .schema import REQUIRED, SCHEMA_VERSION


def contract_json() -> str:
    data = {"schema_version": SCHEMA_VERSION, "kinds": {k: list(v) for k, v in REQUIRED.items()}}
    return json.dumps(data, indent=2) + "\n"


def analysis_is_clean(repo: Path) -> list[str]:
    """The code that turns data into numbers must be committed too."""
    import subprocess

    try:
        out = subprocess.run(["git", "-C", str(repo), "status", "--porcelain", "--", "analysis", "config",
                              "quality", "prompts"], capture_output=True, text=True)
    except FileNotFoundError:
        return []
    if out.returncode != 0:
        return []  # not a git checkout
    changed = [l[3:] for l in out.stdout.splitlines() if l.strip()]
    return [f"uncommitted change in {c}" for c in changed]


def publish(results: Path, repo: Path) -> None:
    """Regenerate every derived file. Raises report.PublishError if a gate fails."""
    dirty = analysis_is_clean(repo)
    if dirty:
        raise report.PublishError("refusing to publish: commit the analysis first:\n  " + "\n  ".join(dirty))
    built = report.build(results, repo)
    report.write_summary_md(results / "SUMMARY.md", built)
    figures = plots.render_all(results / "summary", results / "csv", results / "figures")
    t = built["tables"]
    block = report.readme_block(t["burst"], t["ratios_4_vs_8"], t["memory"], built["headline"], built["env"],
                                "results/figures", t["failures"])
    readme = repo / "README.md"
    readme.write_text(report.replace_readme_block(readme.read_text(), block))
    print(f"wrote {results / 'SUMMARY.md'}, {len(figures)} figures, README results block")
    if built["headline"]:
        print(f"headline: {built['headline'].sentence}")


def check(directory: Path, *, allow_synthetic: bool = False) -> int:
    """Validate a raw results directory. Exit status 1 if anything failed.

    Failures are kept as data in published results; this command is for a
    smoke test, where any failure means the pipeline is not ready.
    """
    tables = ingest.build_tables(directory, allow_synthetic=allow_synthetic)
    problems = []
    for name, col in (("runs", "status"), ("loads", "status"), ("sessions", "status")):
        df = tables[name]
        if not df.empty:
            for _, r in df[df[col] != "ok"].iterrows():
                problems.append(f"{name}: {r.get('block_id', r.get('session_id'))}: {r[col]}: {r.get('error')}")
    runs = tables["runs"]
    if not runs.empty and (runs["energy_status"] == "capture_error").any():
        problems.append("power capture unusable (see warning above)")
    if not tables["blocks"].empty and not runs.empty:
        empty_blocks = set(tables["blocks"]["block_id"]) - set(runs["block_id"])
        problems += [f"block {b} has no runs" for b in sorted(empty_blocks)]
    n_ok = int((runs["status"] == "ok").sum()) if not runs.empty else 0
    print(f"{directory}: {len(runs)} runs ({n_ok} ok), {len(tables['blocks'])} blocks, "
          f"{len(tables['sustained'])} sustained windows, {len(tables['quality'])} quality outputs")
    for line in problems[:30]:
        print(f"  FAIL {line}")
    print("OK" if not problems else f"{len(problems)} problem(s)")
    return 0 if not problems else 1


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="benchkit")
    parser.add_argument("--results", type=Path, default=Path("results"), help="results directory")
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("ingest", help="raw JSONL -> results/csv/*.csv")
    sub.add_parser("contract", help="regenerate schema/fields.json from benchkit.schema")
    sub.add_parser("report", help="results/csv -> summary tables, SUMMARY.md, charts, README block")
    sub.add_parser("all", help="ingest + report")
    sub.add_parser("simulate", help="coverage simulation -> results/simulation, chart, README block")
    chk = sub.add_parser("check", help="validate one raw results directory without writing anything")
    chk.add_argument("dir", type=Path)
    args = parser.parse_args(argv)

    if args.cmd == "contract":
        path = Path("schema/fields.json")
        path.write_text(contract_json())
        print(f"wrote {path}")
        return 0
    if args.cmd == "simulate":
        cov = simulate.run(args.results / "simulation")
        figs = [plots.coverage(cov, args.results / "figures", th) for th in plots.THEMES]
        readme = Path("README.md")
        readme.write_text(report.replace_block(readme.read_text(), report.simulation_block(cov, "results/figures"),
                                               report.SIM_START, report.SIM_END))
        print(cov.to_string(index=False))
        print(f"wrote {args.results / 'simulation' / 'coverage.csv'}, {len(figs)} figures, README simulation block")
        return 0
    if args.cmd == "check":
        return check(args.dir)
    if args.cmd in ("ingest", "all"):
        tables = ingest.build_tables(args.results / "raw")
        for path in ingest.write_tables(tables, args.results / "csv"):
            print(f"wrote {path}")
        if args.cmd == "ingest":
            return 0
    if args.cmd in ("report", "all"):
        publish(args.results, Path("."))
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
