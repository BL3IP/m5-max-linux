"""Tests for bootpolicy.py with made-up files: python3 -m pytest tools/test_bootpolicy.py"""
import hashlib

import pytest

import bootpolicy as bp

NONCE, FIRMWARE, RECOVERY = b"n" * 48, b"f" * 48, b"r" * 48


def der(tag: bytes, body: bytes) -> bytes:
    size = len(body)
    length = bytes([size]) if size < 128 else b"\x82" + size.to_bytes(2, "big")
    return tag + length + body


def text(value: str) -> bytes:
    return der(b"\x16", value.encode())


def entry(name: str, value: bytes) -> bytes:
    """A property the way Apple writes it: a private long tag around (name, value)."""
    return der(b"\xff\x84\xea\xb1\x08", der(b"\x30", text(name) + value))


def group(name: str, **values: bytes) -> bytes:
    return entry(name, der(b"\x31", b"".join(entry(k, der(b"\x04", v)) for k, v in values.items())))


def img4(kind: str, payload: bytes, **manp: bytes) -> bytes:
    image = der(b"\x30", text("IM4P") + text(kind) + text("1.0") + der(b"\x04", payload))
    body = group("MANP", **manp) + group(kind, DGST=hashlib.sha384(image).digest())
    manifest = der(b"\x30", text("IM4M") + der(b"\x02", b"\0") + der(b"\x31", entry("MANB", der(b"\x31", body))))
    return der(b"\x30", text("IMG4") + image + der(b"\xa0", manifest))


def mac() -> dict:
    stage1 = img4("fuos", b"aura" * 100)
    coih = hashlib.sha384(bp.split_img4(stage1)[1]).digest()
    policy = img4("lpol", b"\0", coih=coih, nsih=FIRMWARE, lpnh=NONCE, rpnh=RECOVERY)
    record = {"lp-coih": coih, "lp-nsih": FIRMWARE, "boot-manifest-hash": FIRMWARE, "lp-lpnh": NONCE, "lp-rpnh": RECOVERY}
    return {"stage1": stage1, "policy": policy, "record": record, "enclave": NONCE}


def failed(**changes) -> list[str]:
    return [name for name, good in bp.check(**{**mac(), **changes}) if not good]


def test_accepts_a_matching_set():
    assert failed() == []


def test_refuses_a_changed_stage1_image():
    changed = mac()["stage1"].replace(b"aura", b"evil", 1)
    assert failed(stage1=changed) == ["the Stage 1 image is the one in its manifest"]


def test_refuses_another_signed_stage1():
    assert failed(stage1=img4("fuos", b"another")) == ["the LocalPolicy names this manifest", "iBoot started this Stage 1"]


def test_refuses_an_old_policy():
    assert failed(enclave=b"o" * 48) == ["replay protection: LocalPolicy and Secure Enclave agree"]


@pytest.mark.parametrize("name", ["lp-coih", "lp-nsih", "boot-manifest-hash", "lp-lpnh", "lp-rpnh"])
def test_refuses_a_missing_or_different_record(name):
    record = mac()["record"]
    assert failed(record={k: v for k, v in record.items() if k != name})
    assert failed(record={**record, name: b"x" * 48})


def test_a_missing_value_never_counts_as_equal():
    assert "replay protection: LocalPolicy and iBoot agree" in failed(
        policy=img4("lpol", b"\0"), record={}, enclave=b"")


def test_damaged_files_raise():
    stage1 = mac()["stage1"]
    with pytest.raises((ValueError, IndexError, StopIteration)):
        bp.split_img4(stage1[: len(stage1) // 2])
