"""Unit tests for the pure-pandas parts of python/risk_score.py.  Run: pytest -q"""

import sys
from datetime import date
from pathlib import Path

import numpy as np
import pandas as pd
import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from risk_score import add_months, assign_tier, empirical_bayes, score_cells  # noqa: E402


def test_add_months_crosses_years():
    assert add_months(date(2026, 3, 1), -12) == date(2025, 3, 1)
    assert add_months(date(2026, 1, 1), -1) == date(2025, 12, 1)
    assert add_months(date(2026, 11, 1), -36) == date(2023, 11, 1)


def test_eb_shrinks_toward_group_mean():
    counts = pd.Series([0, 1, 2, 3, 20, 0, 1, 1, 2, 30], dtype=float)
    groups = pd.Series(["A"] * 10)
    eb = empirical_bayes(counts, groups)
    mean = counts.mean()
    # every estimate lies between the observed count and the group mean
    for obs, est in zip(counts, eb):
        assert min(obs, mean) - 1e-9 <= est <= max(obs, mean) + 1e-9
    # ranking is preserved within a group
    assert list(eb.rank()) == list(counts.rank())


def test_eb_no_overdispersion_returns_mean():
    counts = pd.Series([2, 2, 2, 2], dtype=float)
    eb = empirical_bayes(counts, pd.Series(["A"] * 4))
    assert np.allclose(eb, 2.0)


def test_eb_is_fitted_per_group():
    counts = pd.Series([0, 1, 0, 9, 10, 30, 12, 8], dtype=float)
    groups = pd.Series(["Q", "Q", "Q", "Q", "M", "M", "M", "M"])
    eb = empirical_bayes(counts, groups)
    # a count of 9 in the quiet group is shrunk down, a count of 8 in the busy group is pulled up
    assert eb[3] < 9
    assert eb[7] > 8


def test_assign_tier_boundaries():
    assert assign_tier(1, 1000) == "Tier 1 - act now"
    assert assign_tier(10, 1000) == "Tier 1 - act now"
    assert assign_tier(11, 1000) == "Tier 2 - investigate"
    assert assign_tier(50, 1000) == "Tier 2 - investigate"
    assert assign_tier(200, 1000) == "Tier 3 - monitor"
    assert assign_tier(201, 1000) == "Not prioritized"
    assert assign_tier(1, 3) == "Tier 1 - act now"


def test_score_cells_end_to_end():
    rng = np.random.default_rng(7)
    n = 500
    true_rate = rng.gamma(shape=0.8, scale=3.0, size=n)
    cells = pd.DataFrame({
        "H3_CELL_R9": [f"cell{i}" for i in range(n)],
        "BOROUGH": rng.choice(["BRONX", "QUEENS", None], size=n),
        "TOP_LOCATION": "Somewhere",
        "CELL_LAT": 40.7,
        "CELL_LON": -73.9,
        "CRASHES": rng.poisson(true_rate * 4),
        "INJURY_CRASHES": rng.poisson(true_rate),
        "VRU_INJURED": rng.poisson(true_rate * 0.4),
        "KILLED": rng.poisson(0.01, size=n),
        "FATAL_CRASHES": 0,
        "INJURY_CRASHES_RECENT_12M": rng.poisson(true_rate / 3),
        "INJURY_CRASHES_PRIOR_12M": rng.poisson(true_rate / 3),
    })
    out = score_cells(cells)
    assert len(out) == n
    assert out["PRIORITY_RANK"].tolist() == list(range(1, n + 1))
    assert out["PRIORITY_SCORE"].between(0, 100).all()
    assert out["PRIORITY_SCORE"].is_monotonic_decreasing
    assert (out["PRIORITY_TIER"] == "Tier 1 - act now").sum() == 5
    assert (out["PRIORITY_TIER"] == "Tier 2 - investigate").sum() == 20
    # EB should track the true underlying rate better than raw counts do
    truth = pd.Series(true_rate, index=cells["H3_CELL_R9"])
    o = out.set_index("H3_CELL_R9")
    err_raw = ((o["INJURY_CRASHES"] - truth[o.index]) ** 2).mean()
    err_eb = ((o["EB_INJURY_CRASHES"] - truth[o.index]) ** 2).mean()
    assert err_eb < err_raw


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-q"]))
