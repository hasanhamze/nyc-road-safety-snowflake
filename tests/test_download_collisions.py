"""Tests for scripts/download_collisions.py using small in-memory CSVs.  Run: pytest -q"""

import csv
import gzip
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import download_collisions as dc  # noqa: E402

API_HEADER = [
    "crash_date", "crash_time", "borough", "zip_code", "latitude", "longitude", "location",
    "on_street_name", "off_street_name", "cross_street_name",
    "number_of_persons_injured", "number_of_persons_killed",
    "number_of_pedestrians_injured", "number_of_pedestrians_killed",
    "number_of_cyclist_injured", "number_of_cyclist_killed",
    "number_of_motorist_injured", "number_of_motorist_killed",
    "contributing_factor_vehicle_1", "contributing_factor_vehicle_2", "contributing_factor_vehicle_3",
    "contributing_factor_vehicle_4", "contributing_factor_vehicle_5",
    "collision_id", "vehicle_type_code1", "vehicle_type_code2",
    "vehicle_type_code_3", "vehicle_type_code_4", "vehicle_type_code_5",
]
BULK_HEADER = [h.upper().replace("_", " ") for h in API_HEADER]
BULK_HEADER[BULK_HEADER.index("VEHICLE TYPE CODE1")] = "VEHICLE TYPE CODE 1"
BULK_HEADER[BULK_HEADER.index("VEHICLE TYPE CODE2")] = "VEHICLE TYPE CODE 2"


def _row(date_value, time_value, cid):
    values = {h: "" for h in API_HEADER}
    values.update({
        "crash_date": date_value, "crash_time": time_value, "borough": "QUEENS",
        "latitude": "40.7", "longitude": "-73.8", "on_street_name": "MAIN ST",
        "number_of_persons_injured": "1", "number_of_persons_killed": "0",
        "contributing_factor_vehicle_1": "Unsafe Speed", "collision_id": cid,
        "vehicle_type_code1": "Sedan", "vehicle_type_code2": "Bike",
    })
    return [values[h] for h in API_HEADER]


def test_header_mapping_handles_api_and_bulk_names():
    for header in (API_HEADER, BULK_HEADER):
        mapping = dc.map_header(header)
        assert sorted(mapping.values()) == sorted(dc.OUTPUT_COLUMNS)


def test_normalizers():
    assert dc.normalize_date("2026-05-19T00:00:00.000") == "2026-05-19"
    assert dc.normalize_date("05/19/2026") == "2026-05-19"
    assert dc.normalize_date("garbage") == "garbage"
    assert dc.normalize_time("2:39") == "02:39"
    assert dc.normalize_time("16:30") == "16:30"
    assert dc.normalize_time("25:00") == "25:00"


def test_end_to_end_from_bulk_export(tmp_path):
    src = tmp_path / "export.csv"
    with open(src, "w", newline="") as fh:
        w = csv.writer(fh)
        w.writerow(BULK_HEADER)
        w.writerow(_row("05/19/2026", "2:39", "1"))
        w.writerow(_row("12/31/2018", "10:00", "2"))      # before start date: dropped
        w.writerow(_row("not a date", "10:00", "3"))      # kept for DQ tests to catch
    out = tmp_path / "collisions.csv.gz"
    assert dc.main(["--input", str(src), "--output", str(out), "--start-date", "2019-01-01"]) == 0
    with gzip.open(out, "rt", newline="") as fh:
        rows = list(csv.reader(fh))
    assert rows[0] == dc.OUTPUT_COLUMNS
    assert len(rows) == 3
    first = dict(zip(rows[0], rows[1]))
    assert first["crash_date"] == "2026-05-19"
    assert first["crash_time"] == "02:39"
    assert first["vehicle_type_code_1"] == "Sedan"
    assert first["vehicle_type_code_2"] == "Bike"
    assert all(len(r) == 28 for r in rows)
