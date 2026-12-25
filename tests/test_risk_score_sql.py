"""sql/06_risk_score.sql must contain exactly the code in python/risk_score.py."""
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build_risk_score_sql as b  # noqa: E402


def test_sql_procedure_is_in_sync_with_python():
    assert (ROOT / "sql" / "06_risk_score.sql").read_text(encoding="utf-8") == b.build(), (
        "Run: python scripts/build_risk_score_sql.py"
    )


def test_procedure_body_compiles():
    compile(b.procedure_body(), "risk_score_procedure", "exec")
