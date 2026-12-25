/* =============================================================================
   06_risk_score.sql   (GENERATED from python/risk_score.py; do not edit by hand.
                        Edit the .py file, then run scripts/build_risk_score_sql.py)

   Runs the Snowpark Empirical Bayes hotspot model inside Snowflake as a Python
   stored procedure, then writes ROAD_SAFETY.ANALYTICS.HOTSPOT_PRIORITY.
   Run with "Run All". The CALL at the end returns the top 25 locations.
============================================================================= */

USE ROLE SYSADMIN;
USE WAREHOUSE ROAD_SAFETY_WH;
USE SCHEMA ROAD_SAFETY.ANALYTICS;

CREATE OR REPLACE PROCEDURE SCORE_HOTSPOTS()
    RETURNS TABLE()
    LANGUAGE PYTHON
    RUNTIME_VERSION = '3.11'
    PACKAGES = ('snowflake-snowpark-python', 'pandas', 'pyarrow')
    HANDLER = 'main'
    COMMENT = 'Empirical Bayes hotspot ranking. Source: python/risk_score.py'
    EXECUTE AS CALLER
AS
$$
"""
risk_score.py: rank NYC locations for road safety intervention (Snowpark).

The problem with ranking places by raw crash counts
---------------------------------------------------
A spot with 3 injury crashes last year might be dangerous, or it might just
have been unlucky. Ranking by raw counts chases noise: the "worst" places one
year tend to look better the next even if nothing changes (regression to the
mean). Road safety engineers handle this with the Empirical Bayes (EB) method
from the Highway Safety Manual: each location's count is shrunk toward the
average of similar locations, by an amount that depends on how noisy the
counts are.

What this script does
---------------------
1. Snowpark (runs inside Snowflake): aggregate the last 36 complete months of
   crashes into ~0.1 km2 H3 hexagons (resolution 9).
2. pandas: fit a Poisson-gamma EB model per borough, using the method of
   moments, for (a) injury crashes and (b) pedestrians + cyclists injured.
3. Combine into a 0-100 priority score:
       50%  EB pedestrian + cyclist injuries (the most vulnerable users)
       35%  EB injury crashes
       15%  trend (last 12 months vs the 12 before)
   and assign tiers: Tier 1 = top 1% of cells, Tier 2 = next 4%, Tier 3 = next 15%.
4. Write ROAD_SAFETY.ANALYTICS.HOTSPOT_PRIORITY for the dashboard.

How to run
----------
A) In Snowflake (no installs): run sql/06_risk_score.sql in a SQL worksheet.
   It wraps this code in a Python stored procedure, SCORE_HOTSPOTS(), and calls it.
   After editing this file, run `python scripts/build_risk_score_sql.py` to refresh
   that SQL file (a unit test fails if the two drift apart).

B) Locally:
   pip install -r requirements.txt
   set up a connection in ~/.snowflake/connections.toml, then
   python python/risk_score.py
"""

from __future__ import annotations

import math
import os
from datetime import date, datetime, timezone

import pandas as pd

DATABASE = "ROAD_SAFETY"
SCHEMA = "ANALYTICS"
SOURCE_TABLE = f"{DATABASE}.{SCHEMA}.FCT_CRASHES"
TARGET_TABLE = f"{DATABASE}.{SCHEMA}.HOTSPOT_PRIORITY"
SCRATCH_TABLE = "HOTSPOT_PRIORITY_SCRATCH"

WINDOW_MONTHS = 36
WEIGHTS = {"vru": 0.50, "injury": 0.35, "trend": 0.15}
TIERS = [  # (cumulative share of cells, label)
    (0.01, "Tier 1 - act now"),
    (0.05, "Tier 2 - investigate"),
    (0.20, "Tier 3 - monitor"),
]


# ---------------------------------------------------------------------------
# Pure pandas logic (unit-tested in tests/test_risk_score.py)
# ---------------------------------------------------------------------------

def add_months(d: date, months: int) -> date:
    """First-of-month arithmetic: add_months(date(2026, 3, 1), -12) -> date(2025, 3, 1)."""
    total = d.year * 12 + (d.month - 1) + months
    return date(total // 12, total % 12 + 1, 1)


def empirical_bayes(counts: pd.Series, groups: pd.Series) -> pd.Series:
    """
    Empirical Bayes estimate of each site's long-run count, per group.

    Model: count_i ~ Poisson(lambda_i), lambda_i ~ Gamma(shape=a, rate=b),
    fitted by the method of moments within each group:
        prior mean  m = mean(count)
        prior var   v = var(count) - m     (spread beyond Poisson noise)
        a = m^2 / v,  b = m / v
    Posterior mean: (count_i + a) / (1 + b)
    = a weighted average of the site's own count and the group mean, where
    the weight on the group mean is larger when counts are noisier.
    """
    counts = counts.astype(float)
    result = pd.Series(index=counts.index, dtype=float)
    for _, idx in counts.groupby(groups.values).groups.items():
        x = counts.loc[idx]
        m = x.mean()
        v = (x.var(ddof=1) if len(x) > 1 else 0.0) - m
        if m <= 0 or v <= 0:
            # No variation beyond chance: the best estimate for every site is the mean.
            result.loc[idx] = m
        else:
            a, b = m * m / v, m / v
            result.loc[idx] = (x + a) / (1 + b)
    return result


def assign_tier(rank: int, n_cells: int) -> str:
    for share, label in TIERS:
        if rank <= max(1, math.ceil(share * n_cells)):
            return label
    return "Not prioritized"


def score_cells(cells: pd.DataFrame) -> pd.DataFrame:
    """Add EB estimates, trend, priority score, rank and tier to a cell-level frame."""
    df = cells.copy()
    for col in ["CRASHES", "INJURY_CRASHES", "VRU_INJURED", "KILLED", "FATAL_CRASHES",
                "INJURY_CRASHES_RECENT_12M", "INJURY_CRASHES_PRIOR_12M"]:
        df[col] = pd.to_numeric(df[col]).fillna(0).astype(float)
    group = df["BOROUGH"].fillna("UNKNOWN")

    df["EB_INJURY_CRASHES"] = empirical_bayes(df["INJURY_CRASHES"], group)
    df["EB_VRU_INJURED"] = empirical_bayes(df["VRU_INJURED"], group)

    # "Potential for safety improvement": expected count above a typical cell in the same borough.
    df["EXCESS_INJURY_CRASHES"] = df["EB_INJURY_CRASHES"] - df.groupby(group)["INJURY_CRASHES"].transform("mean")
    df["EXCESS_VRU_INJURED"] = df["EB_VRU_INJURED"] - df.groupby(group)["VRU_INJURED"].transform("mean")

    # >1 means more injury crashes in the last 12 months than the 12 before (+1 smoothing).
    df["TREND_RATIO"] = (df["INJURY_CRASHES_RECENT_12M"] + 1) / (df["INJURY_CRASHES_PRIOR_12M"] + 1)

    def pct(s: pd.Series) -> pd.Series:
        return s.rank(pct=True, method="average")

    df["PRIORITY_SCORE"] = 100 * (
        WEIGHTS["vru"] * pct(df["EB_VRU_INJURED"])
        + WEIGHTS["injury"] * pct(df["EB_INJURY_CRASHES"])
        + WEIGHTS["trend"] * pct(df["TREND_RATIO"])
    )
    df["PRIORITY_RANK"] = df["PRIORITY_SCORE"].rank(ascending=False, method="first").astype(int)
    df["PRIORITY_TIER"] = [assign_tier(r, len(df)) for r in df["PRIORITY_RANK"]]

    for col in ["EB_INJURY_CRASHES", "EB_VRU_INJURED", "EXCESS_INJURY_CRASHES",
                "EXCESS_VRU_INJURED", "TREND_RATIO", "PRIORITY_SCORE"]:
        df[col] = df[col].round(3)
    return df.sort_values("PRIORITY_RANK").reset_index(drop=True)


# ---------------------------------------------------------------------------
# Snowpark I/O
# ---------------------------------------------------------------------------

def load_cells(session):
    """Aggregate crashes to H3 cells inside Snowflake; return (pandas frame, window_start, window_end)."""
    from snowflake.snowpark import functions as F

    crashes = session.table(SOURCE_TABLE)
    max_date = crashes.agg(F.max("CRASH_DATE")).collect()[0][0]

    window_end = date(max_date.year, max_date.month, 1)   # exclude the partial latest month
    window_start = add_months(window_end, -WINDOW_MONTHS)
    recent_start = add_months(window_end, -12)
    prior_start = add_months(window_end, -24)

    crash_date = F.col("CRASH_DATE")
    injury = F.col("IS_INJURY_CRASH")
    in_window = crashes.filter(
        F.col("H3_CELL_R9").is_not_null()
        & (crash_date >= F.lit(window_start))
        & (crash_date < F.lit(window_end))
    )

    cells = in_window.group_by("H3_CELL_R9").agg(
        F.count(F.col("COLLISION_ID")).alias("CRASHES"),
        F.sum(F.iff(injury, 1, 0)).alias("INJURY_CRASHES"),
        F.sum(F.col("VULNERABLE_INJURED")).alias("VRU_INJURED"),
        F.sum(F.col("PERSONS_KILLED")).alias("KILLED"),
        F.sum(F.iff(F.col("IS_FATAL_CRASH"), 1, 0)).alias("FATAL_CRASHES"),
        F.sum(F.iff(injury & (crash_date >= F.lit(recent_start)), 1, 0)).alias("INJURY_CRASHES_RECENT_12M"),
        F.sum(F.iff(injury & (crash_date >= F.lit(prior_start)) & (crash_date < F.lit(recent_start)), 1, 0))
            .alias("INJURY_CRASHES_PRIOR_12M"),
        F.call_function("MODE", F.col("BOROUGH")).alias("BOROUGH"),
        F.call_function("MODE", F.col("LOCATION_NAME")).alias("TOP_LOCATION"),
    )

    centroid = F.call_function("H3_CELL_TO_POINT", F.col("H3_CELL_R9"))
    cells = (
        cells.with_column("CELL_LAT", F.call_function("ST_Y", centroid))
             .with_column("CELL_LON", F.call_function("ST_X", centroid))
    )
    return cells.to_pandas(), window_start, window_end


def main(session):
    """Snowsight Python worksheet entry point."""
    from snowflake.snowpark import functions as F

    cells, window_start, window_end = load_cells(session)
    scored = score_cells(cells)

    session.write_pandas(
        scored, SCRATCH_TABLE, database=DATABASE, schema=SCHEMA,
        auto_create_table=True, overwrite=True, table_type="transient",
    )
    scored_at = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")
    session.sql(f"""
        CREATE OR REPLACE TABLE {TARGET_TABLE}
        COMMENT = 'H3 res-9 cells ranked for safety intervention (Empirical Bayes). Built by python/risk_score.py'
        AS
        SELECT
            "PRIORITY_RANK"::INT                AS PRIORITY_RANK,
            "PRIORITY_TIER"::VARCHAR            AS PRIORITY_TIER,
            "PRIORITY_SCORE"::FLOAT             AS PRIORITY_SCORE,
            "H3_CELL_R9"::VARCHAR               AS H3_CELL_R9,
            "BOROUGH"::VARCHAR                  AS BOROUGH,
            "TOP_LOCATION"::VARCHAR             AS TOP_LOCATION,
            "CELL_LAT"::FLOAT                   AS CELL_LAT,
            "CELL_LON"::FLOAT                   AS CELL_LON,
            "CRASHES"::INT                      AS CRASHES,
            "INJURY_CRASHES"::INT               AS INJURY_CRASHES,
            "VRU_INJURED"::INT                  AS VRU_INJURED,
            "KILLED"::INT                       AS KILLED,
            "FATAL_CRASHES"::INT                AS FATAL_CRASHES,
            "INJURY_CRASHES_RECENT_12M"::INT    AS INJURY_CRASHES_RECENT_12M,
            "INJURY_CRASHES_PRIOR_12M"::INT     AS INJURY_CRASHES_PRIOR_12M,
            "EB_INJURY_CRASHES"::FLOAT          AS EB_INJURY_CRASHES,
            "EB_VRU_INJURED"::FLOAT             AS EB_VRU_INJURED,
            "EXCESS_INJURY_CRASHES"::FLOAT      AS EXCESS_INJURY_CRASHES,
            "EXCESS_VRU_INJURED"::FLOAT         AS EXCESS_VRU_INJURED,
            "TREND_RATIO"::FLOAT                AS TREND_RATIO,
            '{window_start.isoformat()}'::DATE  AS WINDOW_START,
            '{window_end.isoformat()}'::DATE    AS WINDOW_END,
            '{scored_at}'::TIMESTAMP_NTZ        AS SCORED_AT_UTC
        FROM {DATABASE}.{SCHEMA}.{SCRATCH_TABLE}
        ORDER BY PRIORITY_RANK
    """).collect()
    session.sql(f"DROP TABLE IF EXISTS {DATABASE}.{SCHEMA}.{SCRATCH_TABLE}").collect()

    return session.table(TARGET_TABLE).sort(F.col("PRIORITY_RANK")).limit(25)
$$;

CALL SCORE_HOTSPOTS();
