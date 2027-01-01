#!/usr/bin/env bash
# Starts MiniCPM-o 5.5 as a full-duplex Live on one DGX Spark.
#
#   bash start_minicpm.sh ENVIRONMENT MODEL_FOLDER [more vllm-omni options]
#
# ENVIRONMENT is the one that prepare_minicpm_env.sh made ready. Ctrl+C stops it.
#
# vLLM's ready-made packages are built with CUDA 13.2, and leave some GPU code
# (Marlin for NVFP4, FlashAttention 2) to be finished on a Spark by its driver.
# DGX OS ships driver 580, which stops at CUDA 13.0 and refuses: "the provided
# PTX was compiled with an unsupported toolchain". NVIDIA's cuda-compat package
# holds a newer CUDA library for this case. It is unpacked into a folder beside
# this script and used by this server only: the driver, the system and other
# programs stay as they are. To undo it, delete the folder cuda-compat-13.2.
set -euo pipefail

usage="usage: bash start_minicpm.sh ENVIRONMENT MODEL_FOLDER"
env="$(cd "${1:?$usage}" && pwd)"
model="$(cd "${2:?$usage}" && pwd)"
shift 2
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
py="$env/bin/python"
port="${PORT:-8099}"
[ -x "$env/bin/vllm-omni" ] || { echo "No vllm-omni in $env: run prepare_minicpm_env.sh first"; exit 1; }
if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then echo "Port $port is already in use: is a server running?"; exit 1; fi

cuda() { # what the CUDA library in use supports: 13000 is CUDA 13.0
  "$py" -c "
import ctypes
v = ctypes.c_int()
ctypes.CDLL('libcuda.so.1').cuDriverGetVersion(ctypes.byref(v))
print(v.value)" 2>/dev/null || echo 0
}

have="$(cuda)"
echo "CUDA supported by the driver: $((have / 1000)).$((have % 1000 / 10))"
if [ "$have" -lt 13020 ]; then
  compat="$here/cuda-compat-13.2"
  find_lib() { find "$compat" /usr/local/cuda-13.2/compat -name libcuda.so.1 2>/dev/null | head -1 || true; }
  lib="$(find_lib)"
  if [ -z "$lib" ]; then
    echo "Getting NVIDIA's cuda-compat-13-2 (unpacked here, not installed)"
    tmp="$(mktemp -d)"
    (cd "$tmp" && apt-get download cuda-compat-13-2) || {
      echo "It could not be downloaded. Run 'sudo apt-get update' and try again"
      exit 1
    }
    mkdir -p "$compat"
    dpkg-deb -x "$tmp"/cuda-compat-13-2_*.deb "$compat"
    lib="$(find_lib)"
  fi
  [ -n "$lib" ] || { echo "No libcuda.so.1 in $compat"; exit 1; }
  export LD_LIBRARY_PATH="$(dirname "$lib")${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  now="$(cuda)"
  echo "CUDA supported with cuda-compat: $((now / 1000)).$((now % 1000 / 10))"
  [ "$now" -ge 13020 ] || { echo "cuda-compat did not take effect"; exit 1; }
fi

echo "Trying the two steps that need it..."
(cd /tmp && "$py" -W ignore - <<'PY') || exit 1
import sys

import torch


def step(name, run):
    try:
        run()
        torch.cuda.synchronize()
        print(f"  ok    {name}")
    except Exception as exc:
        first = str(exc).splitlines()[0] if str(exc) else type(exc).__name__
        if "CUDA" in str(exc):
            print(f"  FAIL  {name}: {first}")
            sys.exit(1)
        print(f"  ?     {name}: this test itself failed ({type(exc).__name__}: {first}); going on")


def gpu():
    x = torch.ones(64, 64, device="cuda")
    assert float((x @ x).sum()) == 64**3


def marlin():
    from vllm import _custom_ops as ops

    packed = torch.zeros(512 // 8, 512, dtype=torch.int32, device="cuda")
    ops.gptq_marlin_repack(b_q_weight=packed, size_k=512, size_n=512, num_bits=4)


def flash_attention():
    from vllm.vllm_flash_attn import flash_attn_varlen_func

    q = torch.ones(8, 2, 64, dtype=torch.bfloat16, device="cuda")
    ends = torch.tensor([0, 8], dtype=torch.int32, device="cuda")
    flash_attn_varlen_func(q, q, q, 8, ends, 8, cu_seqlens_k=ends, fa_version=2)


step("the GPU", gpu)
step("Marlin (NVFP4)", marlin)
step("FlashAttention 2 (pictures)", flash_attention)
PY

echo "Starting the server on 127.0.0.1:$port"
exec "$env/bin/vllm-omni" serve "$model" --omni --trust-remote-code \
  --served-model-name openbmb/MiniCPM-o-5_5 --host 127.0.0.1 --port "$port" \
  --stage-init-timeout 1800 --init-timeout 1800 \
  --deploy-config "$here/minicpm_o5_5_one_spark.yaml" "$@"
