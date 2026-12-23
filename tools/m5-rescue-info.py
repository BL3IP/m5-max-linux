#!/usr/bin/python3
"""m5-rescue-info: save what identifies this Mac to Apple's signing server, before it is needed.

  sudo ./m5-rescue-info.py save [FILE]    default: /var/lib/m5-rescue/<date>.json, readable by root only
  sudo ./m5-rescue-info.py check FILE     which values are still the same

After a broken boot policy or a failed firmware update, the Mac has to be repaired from another
computer (DFU, `idevicerestore`), and personalised files are signed for its ECID and for nonces.
The file has: ECID, chip, board and security domain, the nonce of the last start and the ApNonce
made from it, the enclave's nonce digest and the signed LocalPolicy, and the hashes of what started.

The values identify your Mac. Keep a copy away from the Mac, and never publish it. This program
prints only names and lengths. It reads, and changes nothing.
"""
import ctypes
import fcntl
import hashlib
import importlib.util
import json
import os
import struct
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
FOLDER = "/var/lib/m5-rescue"
CHANGES = {"saved", "boot_nonce", "ap_nonce"}       # new at every start


def device_tree():
    spec = importlib.util.spec_from_file_location("auditor", f"{HERE}/adt/m5-adt-auditor.py")
    auditor = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(auditor)
    with open("/sys/firmware/apple/adt", "rb") as f:
        return {n.path: n.props for n in auditor.walk(auditor.parse_adt(f.read()))}


def number(raw):
    return f"{int.from_bytes(raw, 'little'):#x}"


class Xfer(ctypes.Structure):
    _fields_ = [("request", ctypes.c_uint64), ("reply", ctypes.c_uint64), ("request_size", ctypes.c_uint32),
                ("reply_size", ctypes.c_uint32), ("kind", ctypes.c_uint32), ("size", ctypes.c_uint32)]


def enclave(operation, size=7 * 16384):
    """Two read-only questions of /dev/sep-pnon: 0x0e nonce digest, 0x36 the LocalPolicy of this start."""
    request = ctypes.create_string_buffer(struct.pack("<4sI24s", b"hcPB", operation, b""), 32)
    reply = ctypes.create_string_buffer(size)
    xfer = Xfer(ctypes.addressof(request), ctypes.addressof(reply), 32, size, 0, 0)
    with open("/dev/sep-pnon", "rb", buffering=0) as f:
        fcntl.ioctl(f, 0xC0205001, xfer)
    raw = reply.raw[:min(xfer.size, size)]
    if xfer.kind or raw[:4] != b"hrPB" or struct.unpack_from("<I", raw, 4)[0]:
        raise OSError(f"the enclave did not answer question {operation:#x}")
    return raw[32:]


def collect():
    tree = device_tree()
    chosen, manifest, hashes = (tree.get(p, {}) for p in ("/chosen", "/chosen/manifest-properties", "/chosen/secure-boot-hashes"))
    nonce = chosen["boot-nonce"]
    policy = enclave(0x36)
    size = struct.unpack_from("<H", policy, 0x4000)[0]
    info = {
        "saved": time.strftime("%F %T"),
        "ecid": number(chosen["unique-chip-id"]), "chip_id": number(chosen["chip-id"]), "board_id": number(chosen["board-id"]),
        "chip_epoch": number(chosen["chip-epoch"]), "security_domain": number(manifest["SDOM"]),
        "boot_nonce": number(nonce),
        "ap_nonce": hashlib.sha384(nonce).digest()[:32].hex(),      # as Apple's tools derive BNCH
        "sep_nonce_digest": enclave(0x0E).hex(),
        "local_policy_im4m": policy[:size].hex(),
        "boot_manifest_hash": chosen["boot-manifest-hash"].hex(),
        "local_policy_hash": hashes["lpol"].hex(), "sep_firmware_manifest_hash": hashes["sepi"].hex(),
        "recovery_manifest_hash": hashes["sfr-manifest-hash"].hex(),
        "apfs_preboot_uuid": chosen["apfs-preboot-uuid"].rstrip(b"\0").decode(),
        "firmware": tree[""].get("firmware-version", chosen.get("firmware-version", b"")).rstrip(b"\0").decode(),
    }
    # two sources have to agree, or the file would be worthless when it is needed
    if number(manifest["ECID"]) != info["ecid"]:
        raise SystemExit("the ECIDs of the chip and of the boot manifest differ")
    ecid = int(info["ecid"], 16)
    if ecid.to_bytes((ecid.bit_length() + 7) // 8, "big") not in policy[:size]:
        raise SystemExit("the LocalPolicy was not signed for this ECID")
    return info


def main(argv):
    if os.geteuid() or argv[1:2] not in (["save"], ["check"]) or len(argv) > 3 or argv[1:] == ["check"]:
        print(__doc__, file=sys.stderr)
        return 2
    now = collect()
    if argv[1] == "check":
        with open(argv[2], encoding="utf-8") as f:
            old = json.load(f)
        other = [k for k in now if k not in CHANGES and old.get(k) != now[k]]
        print("different: " + ", ".join(other) if other else "everything that should stay the same is the same")
        return 1 if other else 0
    path = argv[2] if len(argv) > 2 else f"{FOLDER}/{time.strftime('%Y%m%d-%H%M%S')}.json"
    os.makedirs(os.path.dirname(os.path.abspath(path)), mode=0o700, exist_ok=True)
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as f:
        json.dump(now, f, indent=1)
    print(f"{path}: " + ", ".join(f"{k} ({len(v)} characters)" for k, v in now.items()))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
