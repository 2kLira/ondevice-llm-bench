"""The simulation in the README must be reproducible byte for byte."""

from pathlib import Path

from benchkit import simulate

REPO = Path(__file__).resolve().parents[2]


def test_committed_simulation_matches_a_fresh_run(tmp_path):
    simulate.run(tmp_path)
    assert (tmp_path / "coverage.csv").read_text() == (REPO / "results" / "simulation" / "coverage.csv").read_text()


def test_block_level_interval_keeps_its_promise():
    import pandas as pd

    cov = pd.read_csv(REPO / "results" / "simulation" / "coverage.csv")
    assert cov["block_level_coverage"].between(0.93, 0.97).all()
