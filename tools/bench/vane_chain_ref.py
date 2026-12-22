#!/usr/bin/env python3
"""Expected outputs for vane chains of any shape, from `vane sim-hwx`, stage by stage.

usage: vane_chain_ref.py VANE_BIN HWX_DIR INPUT_DIR OUT_DIR [JOBS]
HWX_DIR/<chain>/chain.json with the chain's inputs in INPUT_DIR/<chain>/in_<i>.bin
gives OUT_DIR/<chain>/exp<j>.bin in the order of the chain's outputs. The ANE has to
match them byte for byte (vane-runner run-chain --max-ulp 0).
"""
import json
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path


def simulate(vane: str, cdir: Path, idir: Path, odir: Path) -> str:
    chain = json.loads((cdir / "chain.json").read_text())
    inputs = [(idir / f"in_{i}.bin").read_bytes() for i in range(len(chain["inputs"]))]
    for data, spec in zip(inputs, chain["inputs"]):
        assert len(data) == spec["bytes"], f"{cdir.name}: {spec['name']} is {len(data)} B, not {spec['bytes']}"
    consts = (cdir / chain["constants"]).read_bytes() if chain.get("constants") else b""
    outputs: dict[tuple[str, int], bytes] = {}

    def surface(src: dict) -> bytes:
        kind = src["from"]
        if kind == "input":
            return inputs[src["index"]]
        if kind == "const":
            return consts[src["offset"]:src["offset"] + src["bytes"]]
        if kind == "stage":
            return outputs[src["stage"], src["output"]]
        if kind == "packed":
            buf = bytearray(max(s["dst_offset"] + s["bytes"] for s in src["slots"]))
            for s in src["slots"]:
                buf[s["dst_offset"]:s["dst_offset"] + s["bytes"]] = surface(s)[:s["bytes"]]
            return bytes(buf)
        raise SystemExit(f"{cdir.name}: unknown stage input {src}")

    for stage in chain["stages"]:
        manifest = json.loads((cdir / stage["manifest"]).read_text())
        with tempfile.TemporaryDirectory() as tmp:
            args = [vane, "sim-hwx", "--hwx", str(cdir / stage["hwx"])]
            for k, src in enumerate(stage["inputs"]):
                path = Path(tmp) / f"{k}.bin"
                path.write_bytes(surface(src))
                args += ["--input", str(path)]
            out = Path(tmp) / "out.bin"
            subprocess.run([*args, "--out", str(out)], check=True, stdout=subprocess.DEVNULL)
            raw = out.read_bytes()
        for j, o in enumerate(manifest["outputs"]):
            outputs[stage["name"], j] = raw[o["offset"]:o["offset"] + o["bytes"]]
    odir.mkdir(parents=True, exist_ok=True)
    total = 0
    for j, o in enumerate(chain["outputs"]):
        data = outputs[o["stage"], o["output"]]
        (odir / f"exp{j}.bin").write_bytes(data)
        total += len(data)
    return f"{cdir.name}\t{len(chain['stages'])} stages\t{len(chain['outputs'])} outputs\t{total} B"


def main() -> None:
    vane, hwx, inp, out = sys.argv[1], *map(Path, sys.argv[2:5])
    jobs = int(sys.argv[5]) if len(sys.argv) > 5 else 8
    chains = sorted(p.parent for p in hwx.glob("*/chain.json"))
    with ThreadPoolExecutor(jobs) as pool:
        for line in pool.map(lambda c: simulate(vane, c, inp / c.name, out / c.name), chains):
            print(line, flush=True)


if __name__ == "__main__":
    main()
