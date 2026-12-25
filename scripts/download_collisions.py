#!/usr/bin/env python3
"""
Download NYC "Motor Vehicle Collisions - Crashes" (NYC Open Data, dataset
h9gi-nx95) and write one gzipped CSV ready to load into Snowflake.

Why a local script? Snowflake trial accounts can't call external URLs, so the
data is downloaded on your machine and uploaded to a Snowflake stage.

The script:
  * pages through the Socrata API (or reads a CSV you exported yourself),
  * keeps only the 28 columns the project uses, in a fixed order,
  * normalizes crash_date to YYYY-MM-DD and crash_time to HH:MM,
  * leaves every other value untouched (cleaning happens in Snowflake).

Usage:
    python scripts/download_collisions.py                      # 2019-01-01 to today
    python scripts/download_collisions.py --start-date 2021-01-01
    python scripts/download_collisions.py --input ~/Downloads/Motor_Vehicle_Collisions_-_Crashes.csv

Optional: set NYC_APP_TOKEN (free from data.cityofnewyork.us) to avoid throttling.
Standard library only. If you get CERTIFICATE_VERIFY_FAILED (common on Windows,
or behind antivirus / corporate networks), run `python -m pip install truststore`
and try again: the script then uses your operating system's certificate store.
"""

from __future__ import annotations

import argparse
import csv
import gzip
import os
import re
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import date, datetime
from pathlib import Path
from typing import Iterable, Iterator

try:
    # Use the operating system's certificate store (Windows/macOS) when available.
    # Fixes CERTIFICATE_VERIFY_FAILED on machines where antivirus or a corporate
    # network inspects HTTPS traffic. Verification stays on.
    import truststore

    truststore.inject_into_ssl()
except ImportError:
    truststore = None

API_URL = "https://data.cityofnewyork.us/resource/h9gi-nx95.csv"
PAGE_SIZE = 50_000

# Order must match RAW.COLLISIONS in sql/01_load_raw.sql.
OUTPUT_COLUMNS = [
    "collision_id",
    "crash_date",
    "crash_time",
    "borough",
    "zip_code",
    "latitude",
    "longitude",
    "on_street_name",
    "cross_street_name",
    "off_street_name",
    "number_of_persons_injured",
    "number_of_persons_killed",
    "number_of_pedestrians_injured",
    "number_of_pedestrians_killed",
    "number_of_cyclist_injured",
    "number_of_cyclist_killed",
    "number_of_motorist_injured",
    "number_of_motorist_killed",
    "contributing_factor_vehicle_1",
    "contributing_factor_vehicle_2",
    "contributing_factor_vehicle_3",
    "contributing_factor_vehicle_4",
    "contributing_factor_vehicle_5",
    "vehicle_type_code_1",
    "vehicle_type_code_2",
    "vehicle_type_code_3",
    "vehicle_type_code_4",
    "vehicle_type_code_5",
]


def header_key(name: str) -> str:
    """Normalize a column name so API names ('vehicle_type_code1'), bulk-export
    names ('VEHICLE TYPE CODE 1') and our names ('vehicle_type_code_1') match."""
    return re.sub(r"[^a-z0-9]", "", name.lower())


KEY_TO_OUTPUT = {header_key(c): c for c in OUTPUT_COLUMNS}


def map_header(fieldnames: Iterable[str]) -> dict[str, str]:
    """Return {source column -> output column}; fail if anything required is missing."""
    mapping = {}
    for src in fieldnames:
        out = KEY_TO_OUTPUT.get(header_key(src))
        if out:
            mapping[src] = out
    missing = set(OUTPUT_COLUMNS) - set(mapping.values())
    if missing:
        raise SystemExit(
            "Source data is missing expected columns: "
            + ", ".join(sorted(missing))
            + f"\nColumns found: {list(fieldnames)}"
        )
    return mapping


def normalize_date(value: str) -> str:
    """'2026-05-19T00:00:00.000' or '05/19/2026' -> '2026-05-19'. Unknown formats pass through."""
    value = (value or "").strip()
    if not value:
        return ""
    for fmt in ("%Y-%m-%dT%H:%M:%S.%f", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d", "%m/%d/%Y"):
        try:
            return datetime.strptime(value, fmt).date().isoformat()
        except ValueError:
            continue
    return value  # Snowflake's TRY_TO_DATE will NULL it and the DQ tests will count it


def normalize_time(value: str) -> str:
    """'2:39' -> '02:39'. Unknown formats pass through."""
    value = (value or "").strip()
    m = re.fullmatch(r"(\d{1,2}):(\d{2})(?::\d{2})?", value)
    if m and int(m.group(1)) < 24 and int(m.group(2)) < 60:
        return f"{int(m.group(1)):02d}:{m.group(2)}"
    return value


def transform(rows: Iterable[dict], mapping: dict[str, str], start: date, end: date | None) -> Iterator[list[str]]:
    """Yield output rows in OUTPUT_COLUMNS order, filtered to [start, end)."""
    for row in rows:
        out = {mapping[k]: (v if v is not None else "") for k, v in row.items() if k in mapping}
        out["crash_date"] = normalize_date(out["crash_date"])
        out["crash_time"] = normalize_time(out["crash_time"])
        try:
            d = date.fromisoformat(out["crash_date"])
            if d < start or (end and d >= end):
                continue
        except ValueError:
            pass  # keep unparseable dates so data quality tests can catch them
        yield [out[c] for c in OUTPUT_COLUMNS]


def fetch_page(where: str, offset: int, token: str | None, retries: int = 5) -> list[dict]:
    params = {
        "$where": where,
        "$order": "collision_id",
        "$limit": str(PAGE_SIZE),
        "$offset": str(offset),
    }
    url = f"{API_URL}?{urllib.parse.urlencode(params)}"
    headers = {"Accept": "text/csv"}
    if token:
        headers["X-App-Token"] = token
    for attempt in range(1, retries + 1):
        try:
            req = urllib.request.Request(url, headers=headers)
            with urllib.request.urlopen(req, timeout=120) as resp:
                text = resp.read().decode("utf-8")
            return list(csv.DictReader(text.splitlines()))
        except (urllib.error.URLError, TimeoutError) as exc:
            if isinstance(getattr(exc, "reason", None), ssl.SSLCertVerificationError):
                hint = (
                    "run:  python -m pip install truststore   and then run this script again."
                    if truststore is None
                    else "your network is blocking the connection; export the CSV in your browser and use --input."
                )
                raise SystemExit(f"\nHTTPS certificate check failed ({exc.reason}).\nFix: {hint}")
            if attempt == retries:
                raise
            wait = 2 ** attempt
            print(f"  request failed ({exc}); retrying in {wait}s", file=sys.stderr)
            time.sleep(wait)
    return []


def rows_from_api(start: date, end: date | None) -> Iterator[dict]:
    token = os.environ.get("NYC_APP_TOKEN")
    where = f"crash_date >= '{start.isoformat()}T00:00:00'"
    if end:
        where += f" AND crash_date < '{end.isoformat()}T00:00:00'"
    offset = 0
    while True:
        page = fetch_page(where, offset, token)
        if not page:
            return
        yield from page
        offset += len(page)
        print(f"  downloaded {offset:,} rows", file=sys.stderr)
        if len(page) < PAGE_SIZE:
            return


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--start-date", default="2019-01-01", help="first crash date to keep (default 2019-01-01)")
    p.add_argument("--end-date", default=None, help="keep crashes before this date (default: no limit)")
    p.add_argument("--input", type=Path, help="use a CSV you exported from NYC Open Data instead of the API")
    p.add_argument("--output", type=Path, default=Path("data/collisions.csv.gz"))
    args = p.parse_args(argv)

    start = date.fromisoformat(args.start_date)
    end = date.fromisoformat(args.end_date) if args.end_date else None
    args.output.parent.mkdir(parents=True, exist_ok=True)

    if args.input:
        print(f"Reading {args.input}", file=sys.stderr)
        src_file = open(args.input, newline="", encoding="utf-8-sig")
        reader = csv.DictReader(src_file)
        source_rows: Iterable[dict] = reader
        fieldnames = reader.fieldnames or []
    else:
        print(f"Downloading crashes from {start} via the NYC Open Data API", file=sys.stderr)
        src_file = None
        api_rows = rows_from_api(start, end)
        first = next(api_rows, None)
        if first is None:
            raise SystemExit("The API returned no rows for that date range.")
        fieldnames = list(first.keys())
        source_rows = _chain_first(first, api_rows)

    mapping = map_header(fieldnames)
    written = 0
    with gzip.open(args.output, "wt", newline="", encoding="utf-8") as fh:
        writer = csv.writer(fh, quoting=csv.QUOTE_MINIMAL)
        writer.writerow(OUTPUT_COLUMNS)
        for out_row in transform(source_rows, mapping, start, end):
            writer.writerow(out_row)
            written += 1

    if src_file:
        src_file.close()
    size_mb = args.output.stat().st_size / 1_000_000
    print(f"Wrote {written:,} crashes to {args.output} ({size_mb:.1f} MB)", file=sys.stderr)
    return 0


def _chain_first(first: dict, rest: Iterator[dict]) -> Iterator[dict]:
    yield first
    yield from rest


if __name__ == "__main__":
    sys.exit(main())
