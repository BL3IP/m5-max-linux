import copy
import importlib.machinery
import importlib.util
from pathlib import Path

loader = importlib.machinery.SourceFileLoader("m5_attest", str(Path(__file__).with_name("m5-attest")))
attest = importlib.util.module_from_spec(importlib.util.spec_from_loader("m5_attest", loader))
loader.exec_module(attest)

PINS = {"key": "04", "ecid": 1, "chip": 0x6050, "policy": "aa", "files": {"u-boot": "11", "dtb": "22"}}


def changed(**values):
    return {**copy.deepcopy(PINS), **values}


def test_same_state_has_no_differences():
    assert attest.differences(PINS, changed()) == []


def test_names_a_changed_a_new_and_a_missing_boot_file():
    now = changed(files={"u-boot": "99", "initrd": "33"})
    assert attest.differences(PINS, now) == [f"boot file changed: {n}" for n in ("dtb", "initrd", "u-boot")]


def test_names_another_chip_and_policy():
    assert attest.differences(PINS, changed(ecid=2, policy="bb")) == ["it is another chip", "the boot policy changed"]
