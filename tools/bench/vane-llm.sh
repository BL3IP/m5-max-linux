#!/bin/bash
# Qwen2.5-0.5B-Instruct on the Neural Engine with vane (https://github.com/aurora-silicon/vane).
#
# Build host (x86 is fine), in a vane checkout with `vane` built (lake build):
#   python3 scripts/export_llm_decoder.py --model Qwen/Qwen2.5-0.5B-Instruct --out qwen25-05b-m12 \
#     --target h17 --ctx-len 512 --prefill-len 32 --layers-per-chunk 1 --attn-quant int8 \
#     --ffn-gate-up-quant int4 --ffn-down-quant int4 --int4-clip mse \
#     --int8-layers 0,2-3,5,9,12-17,19-23 --lm-head-quant int4 --lm-head-chunk-size 32768 \
#     --mask-value -10000 --jobs 8
#   CGO_ENABLED=0 GOARCH=arm64 go build -o bin/vane-llm ./cmd/vane-llm
#   CGO_ENABLED=0 GOARCH=arm64 go build -o bin/vane-runner ./cmd/vane-runner
#   python3 vane_llm_ref.py .lake/build/bin/vane qwen25-05b-m12 ref decode/chunk_00 ... lm_head/chunk_04
# Copy bin/, the bundle and ref/ to one directory on the Mac, then run there:
#   vane-llm.sh verify DIR BUNDLE   every ref/ chain on the ANE vs sim-hwx at 0 ULP, copy and in-place
#   vane-llm.sh bench  DIR BUNDLE   3 prompts x 3 greedy 128-token generations (JSON in DIR/bench)
#   vane-llm.sh logits DIR BUNDLE   step-0 float32 logits for those prompts, for vane_llm_hf_compare.py
set -u
cmd=$1; dir=$2; bundle=$3
cd "$dir" || exit 1
since=$(date '+%Y-%m-%d %H:%M:%S')
prompts=(
  "Explain in three sentences why the sky is blue."
  "Write a Python function is_prime(n) with a short docstring."
  "List the first ten planets and dwarf planets of the Solar System in order from the Sun, one per line, with one fact about each."
)
stream=(); [ "${STREAM_DECODE:-0}" = 1 ] && stream=(--stream-decode)

verify() {
  mkdir -p verify
  for chain in $(cd ref && find . -name in0.bin | sed 's|^\./||; s|/in0.bin$||' | sort); do
    args=()
    for f in $(ls ref/$chain/in*.bin | sort -V); do args+=(--input "$f"); done
    for f in $(ls ref/$chain/exp*.bin | sort -V); do args+=(--expected "$f"); done
    for mode in copy inplace; do
      extra=(); [ $mode = inplace ] && extra=(--in-place)
      tag=${chain//\//_}-$mode
      ./bin/vane-runner run-chain --chain "$bundle/$chain/chain.json" "${args[@]}" --max-ulp 0 \
        --warmup 2 --runs 20 "${extra[@]}" --json-out verify/$tag.json > verify/$tag.log 2>&1
      echo "$chain $mode rc=$?"
    done
  done
}

bench() {
  mkdir -p bench
  for p in 0 1 2; do
    for r in 1 2 3; do
      ./bin/vane-llm --model-dir "$bundle" "${stream[@]}" --prompt "${prompts[$p]}" --max-tokens 128 \
        --json > bench/p$p-r$r.json 2> bench/p$p-r$r.err
      echo "p$p r$r rc=$?"
    done
  done
}

logits() {
  mkdir -p acc
  for p in 0 1 2; do
    ids=$(python3 -c "import json,sys; print(','.join(map(str, json.load(open(sys.argv[1]))['prompt_tokens'])))" bench/p$p-r1.json)
    ./bin/vane-llm --model-dir "$bundle" "${stream[@]}" --prompt-tokens "$ids" --chatml=false \
      --max-tokens 1 --dump-logits acc/p$p-step0.f32 --json > acc/p$p-step0.json 2> acc/p$p-step0.err
    cp bench/p$p-r1.json acc/p$p-gen.json
    echo "p$p rc=$?"
  done
}

case $cmd in
  verify|bench|logits) $cmd ;;
  *) echo "usage: $0 verify|bench|logits DIR BUNDLE"; exit 2 ;;
esac
echo "== kernel warnings since start:"
sudo journalctl -k -p warning --since "$since" --no-pager -q
