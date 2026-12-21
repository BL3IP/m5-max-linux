#!/usr/bin/env python3
"""Compare vane-llm ANE output with HF Transformers FP32 on the same prompt token IDs.

usage: vane_llm_hf_compare.py CHECKPOINT_DIR ACC_DIR
ACC_DIR holds pN-gen.json (vane-llm --json greedy run) and pN-step0.f32 (--dump-logits, max-tokens 1).
"""
import glob
import json
import sys
from pathlib import Path

import numpy as np
import torch
from transformers import AutoModelForCausalLM


def greedy(model, prompt, steps, eos):
    ids = torch.tensor([prompt])
    out, past = [], None
    with torch.no_grad():
        for _ in range(steps):
            r = model(input_ids=ids, past_key_values=past, use_cache=True)
            past = r.past_key_values
            tok = int(r.logits[0, -1].argmax())
            out.append(tok)
            if tok in eos:
                break
            ids = torch.tensor([[tok]])
    return out


def main() -> None:
    ckpt, acc = Path(sys.argv[1]), Path(sys.argv[2])
    torch.manual_seed(0)
    model = AutoModelForCausalLM.from_pretrained(ckpt, torch_dtype=torch.float32).eval()
    eos = {151645, 151643}
    report = []
    for gen_path in sorted(glob.glob(str(acc / "p*-gen.json"))):
        name = Path(gen_path).name.split("-")[0]
        g = json.loads(Path(gen_path).read_text())
        prompt, ane = g["prompt_tokens"], g["generated_tokens"]
        with torch.no_grad():
            ref_logits = model(input_ids=torch.tensor([prompt])).logits[0, -1].numpy().astype(np.float64)
        ane_logits = np.fromfile(acc / f"{name}-step0.f32", dtype="<f4").astype(np.float64)
        assert ane_logits.shape == ref_logits.shape, (ane_logits.shape, ref_logits.shape)
        cos = float(ane_logits @ ref_logits / (np.linalg.norm(ane_logits) * np.linalg.norm(ref_logits)))
        top_ref = [int(i) for i in np.argsort(-ref_logits)[:5]]
        top_ane = [int(i) for i in np.argsort(-ane_logits)[:5]]
        ref = greedy(model, prompt, len(ane), eos)
        prefix = next((i for i, (a, b) in enumerate(zip(ane, ref)) if a != b), min(len(ane), len(ref)))
        row = {
            "prompt": name, "prompt_tokens": len(prompt), "ane_tokens": len(ane), "fp32_tokens": len(ref),
            "step0_cos": round(cos, 6), "top1_match": bool(top_ref[0] == top_ane[0]),
            "top5_overlap": len(set(top_ref) & set(top_ane)), "top5_same_order": bool(top_ref == top_ane),
            "identical_prefix": prefix, "sequences_identical": ane == ref,
        }
        report.append(row)
        print(json.dumps(row))
    (acc / "hf-compare.json").write_text(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
