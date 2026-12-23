from pathlib import Path

import pytest

import hwid


@pytest.fixture
def mac(tmp_path: Path) -> Path:
    for name, path, _ in hwid.FIELDS:
        file = tmp_path / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text("MRX33LL/A\n" if name == "part number" else "SERIAL0001\0")
    return tmp_path


def test_reads_every_field_and_the_region(mac):
    rows = hwid.identity(mac)
    assert ("sales region (Regn)", "LL/A", False) in rows
    assert ("serial number (SrNm)", "SERIAL0001", True) in rows
    assert hwid.problems(rows) == []


def test_reports_different_serial_numbers(mac):
    (mac / hwid.DMI / "product_serial").write_text("OTHER00001\n")
    assert hwid.problems(hwid.identity(mac)) == ["the device tree and DMI name different serial numbers"]


def test_reports_a_missing_battery(mac):
    (mac / hwid.BATTERY / "serial_number").unlink()
    assert hwid.problems(hwid.identity(mac)) == ["battery (BATT) is missing"]


@pytest.mark.parametrize("part, want", [
    ("MRX33LL/A", "LL/A"), ("Z1AU0001ALL/A", "LL/A"), ("Z1AU0001AD/A", "D/A"), ("Mac17,7", None), (None, None)])
def test_region(part, want):
    assert hwid.region(part) == want
