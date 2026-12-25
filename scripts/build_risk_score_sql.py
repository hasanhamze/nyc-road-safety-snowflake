#!/usr/bin/env python3
"""Regenerate sql/06_risk_score.sql from python/risk_score.py.

The SQL file wraps the Python code in a Snowflake stored procedure, so the
model runs from an ordinary SQL worksheet (and could be scheduled with a Task).
Run this after any change to python/risk_score.py.
"""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PY_FILE = ROOT / "python" / "risk_score.py"
SQL_FILE = ROOT / "sql" / "06_risk_score.sql"

HEADER = """/* =============================================================================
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

FOOTER = """$$;

CALL SCORE_HOTSPOTS();
"""


def procedure_body() -> str:
    code = PY_FILE.read_text(encoding="utf-8")
    code = code[: code.index('if __name__ == "__main__":')].rstrip() + "\n"
    if "$$" in code:
        raise SystemExit("risk_score.py contains '$$', which would end the SQL procedure body.")
    return code


def build() -> str:
    return HEADER + procedure_body() + FOOTER


if __name__ == "__main__":
    SQL_FILE.write_text(build(), encoding="utf-8")
    print(f"Wrote {SQL_FILE.relative_to(ROOT)}")
