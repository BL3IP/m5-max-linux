#!/usr/bin/env python3
"""Build random FP16 inputs and vane sim-hwx expected outputs for single-stage vane chains.

usage: vane_llm_ref.py VANE_BIN BUNDLE_DIR OUT_DIR CHAIN_REL [CHAIN_REL...]
For each chain (e.g. decode/chunk_00) writes OUT_DIR/<chain>/in<i>.bin (chain input order)
and exp<j>.bin (chain output order), from `vane sim-hwx` on the stage's packed surfaces.
"""
import json
import subprocess
import sys
from pathlib import Path

import numpy as np

SEED = 20261221


def random_fp16(name: str, nbytes: int, rng: np.random.Generator) -> bytes:
    n = nbytes // 2
    if name in ("cos", "sin"):
        v = rng.uniform(-1.0, 1.0, n)
    elif name == "mask":
        v = np.where(rng.random(n) < 0.5, 0.0, -10000.0)
    elif name.startswith(("k_cache", "v_cache")):
        v = rng.normal(0.0, 0.5, n)
    else:
        v = rng.normal(0.0, 1.0, n)
    h = v.astype(np.float16) + np.float16(0.0)  # -0.0 + 0.0 == +0.0
    assert np.isfinite(h).all() and not np.signbit(h[h == 0]).any()
    return h.tobytes()


def build(vane: str, bundle: Path, out: Path, rel: str, rng: np.random.Generator) -> None:
    cdir = bundle / rel
    chain = json.loads((cdir / "chain.json").read_text())
    assert len(chain["stages"]) == 1, f"{rel}: expected one stage"
    stage = chain["stages"][0]
    manifest = json.loads((cdir / stage["manifest"]).read_text())
    odir = out / rel
    odir.mkdir(parents=True, exist_ok=True)

    inputs = []
    for i, spec in enumerate(chain["inputs"]):
        data = random_fp16(spec["name"], spec["bytes"], rng)
        (odir / f"in{i}.bin").write_bytes(data)
        inputs.append(data)
    consts = (cdir / chain["constants"]).read_bytes() if chain.get("constants") else b""

    surfaces = []
    for src in stage["inputs"]:
        if src["from"] == "input":
            surfaces.append(inputs[src["index"]])
        elif src["from"] == "const":
            surfaces.append(consts[src["offset"]:src["offset"] + src["bytes"]])
        elif src["from"] == "packed":
            size = max(s["dst_offset"] + s["bytes"] for s in src["slots"])
            buf = bytearray(size)
            for s in src["slots"]:
                assert s["from"] == "input", s
                buf[s["dst_offset"]:s["dst_offset"] + s["bytes"]] = inputs[s["index"]][:s["bytes"]]
            surfaces.append(bytes(buf))
        else:
            raise SystemExit(f"{rel}: unsupported stage input {src}")
    sim_in = []
    for k, data in enumerate(surfaces):
        p = odir / f"sim_in{k}.bin"
        p.write_bytes(data)
        sim_in += ["--input", str(p)]
    sim_out = odir / "sim_out.bin"
    subprocess.run([vane, "sim-hwx", "--hwx", str(cdir / stage["hwx"]), *sim_in, "--out", str(sim_out)],
                   check=True, stdout=subprocess.DEVNULL)
    raw = sim_out.read_bytes()
    for j, o in enumerate(chain["outputs"]):
        mo = manifest["outputs"][o["output"]]
        (odir / f"exp{j}.bin").write_bytes(raw[mo["offset"]:mo["offset"] + mo["bytes"]])
    for p in odir.glob("sim_in*.bin"):
        p.unlink()
    print(f"{rel}: {len(inputs)} inputs, {len(chain['outputs'])} outputs, "
          f"{sum(manifest['outputs'][o['output']]['bytes'] for o in chain['outputs'])} B expected")


def main() -> None:
    vane, bundle, out, *rels = sys.argv[1:]
    rng = np.random.default_rng(SEED)
    for rel in rels:
        build(vane, Path(bundle), Path(out), rel, rng)


if __name__ == "__main__":
    main()
