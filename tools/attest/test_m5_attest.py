import base64
import copy
import importlib.machinery
import importlib.util
import json
from pathlib import Path

import pytest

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


PARTS = {name: base64.b64encode(b"x").decode() for name in ("oska_dak_b64", "booted_local_policy_b64", "measured_boot_log_b64")}


def test_takes_a_complete_answer():
    assert attest.understand(0, json.dumps({"sep_csr": PARTS}))["sep_csr"] == PARTS


@pytest.mark.parametrize("output", ["", "{}", "[]", "null", '{"sep_csr": null}', json.dumps({"sep_csr": {**PARTS, "oska_dak_b64": "?"}}),
                                    *(json.dumps({"sep_csr": {k: v for k, v in PARTS.items() if k != left_out}}) for left_out in PARTS)])
def test_an_answer_without_a_part_is_not_silence(output):
    with pytest.raises(attest.Incomplete):
        attest.understand(0, output)


@pytest.mark.parametrize("status", [1, 127, 255])
def test_a_failed_question_is_no_answer(status):
    with pytest.raises(attest.NoAnswer):
        attest.understand(status, "")
