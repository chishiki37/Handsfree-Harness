#!/usr/bin/env bash
# Makes a Python environment ready to serve MiniCPM-o 5.5 with vLLM-Omni.
#
#   bash prepare_minicpm_env.sh ENVIRONMENT
#
# Run it on the Spark, on a COPY of an environment, with vLLM-Omni already
# installed in it. The .patch file must be beside this script.
#
# Why: vLLM-Omni 62d7e9d is written for vLLM 0.36.0. vLLM got MiniCPM-o 5.5
# (#76852) later, after it had moved modules that vLLM-Omni imports, so no
# vLLM version has both. This installs 0.36.0 and adds that one change to it
# (Python files only, Apache-2.0, from github.com/vllm-project/vllm).
#
# It also corrects how vLLM-Omni 62d7e9d reads MiniCPM-o's tool calls: a call
# that the model holds halfway goes on in the next second, as in SGLang-Omni;
# without this it is dropped and nothing says so.
#
# Running it again is quick and does only what is still missing.
set -euo pipefail

env="${1:?usage: bash prepare_minicpm_env.sh ENVIRONMENT}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
py="$(cd "$env" && pwd)/bin/python"
fix="$here/vllm-0.36.0-minicpm-o-5_5.patch"
[ -x "$py" ] || { echo "No Python at $py"; exit 1; }
calls="$here/vllm-omni-62d7e9d-minicpm-calls.patch"
[ -f "$calls" ] || { echo "Missing $calls"; exit 1; }
[ -f "$fix" ] || { echo "Missing $fix"; exit 1; }
command -v patch >/dev/null || { echo "The 'patch' command is missing: sudo apt install patch"; exit 1; }
env="$(cd "$env" && pwd)"
cd /tmp # so that no folder called vllm here is imported by mistake

ask() { "$py" -c "import importlib.metadata as m; print(m.version('$1'))" 2>/dev/null || echo none; }
[ "$(ask vllm-omni)" != none ] || { echo "vLLM-Omni is not installed in $env"; exit 1; }
torch="$(ask torch)"
echo "before: vllm $(ask vllm), torch $torch"

inside() { # is this folder really in the environment?
  case "$(cd "$1" && pwd -P)/" in "$(cd "$env" && pwd -P)"/*) ;; *) return 1 ;; esac
}
site="$("$py" -c "import sysconfig; print(sysconfig.get_paths()['platlib'])")"
inside "$site" || { echo "$env does not keep its own packages ($site): nothing was changed"; exit 1; }

if command -v uv >/dev/null; then tool=(uv pip); at=(--python "$py"); else tool=("$py" -m pip); at=(); fi

if [ "$(ask vllm)" != 0.36.0 ] || ! grep -qs MiniCPMO5_5 "$site/vllm/model_executor/models/registry.py"; then
  if [ "$(ask vllm)" != none ]; then
    if [ "${tool[0]}" = uv ]; then uv pip uninstall "${at[@]}" vllm; else "$py" -m pip uninstall -y vllm; fi
  fi
  # Files that an older vLLM leaves behind would hide what is missing.
  rm -rf "${site:?}/vllm"
  "${tool[@]}" install "${at[@]}" "vllm==0.36.0"
  patch -d "$site" -p1 --forward --dry-run <"$fix" >/dev/null || { echo "The change does not fit vLLM $(ask vllm)"; exit 1; }
  # Installed files can be shared with other environments (uv links them to its
  # cache). patch writes new files and leaves the shared ones as they were.
  patch -d "$site" -p1 --forward <"$fix" >/dev/null
  echo "MiniCPM-o 5.5 added to vLLM"
else
  echo "MiniCPM-o 5.5 is already there"
fi

omni="$("$py" -c "import importlib.util as u; print(list(u.find_spec('vllm_omni').submodule_search_locations)[0])")"
omni="$(cd "$omni/.." && pwd)"
if patch -d "$omni" -p1 --reverse --force --dry-run <"$calls" >/dev/null 2>&1; then
  echo "The tool-call correction is already in $omni"
elif patch -d "$omni" -p1 --forward --dry-run <"$calls" >/dev/null 2>&1; then
  patch -d "$omni" -p1 --forward <"$calls" >/dev/null
  echo "Tool-call correction added to $omni"
else
  echo "The tool-call correction does not fit the vLLM-Omni in $omni (it is for 62d7e9d)"
  exit 1
fi

# NVFP4 is fastest with FlashInfer's ready-made kernels. Without them vLLM
# still works, on slower code.
if [ "$(ask flashinfer-cubin)" = "$(ask flashinfer-python)" ] && [ "$(ask flashinfer-jit-cache)" != none ]; then
  echo "The fast NVFP4 kernels are already there"
else
  FLASHINFER_DISABLE_VERSION_CHECK=1 "$py" -m flashinfer download-kernels ||
    echo "NOTE: the fast NVFP4 kernels were not installed. It works without them, but slower"
fi

echo "after:  vllm $(ask vllm), torch $(ask torch), transformers $(ask transformers)"
[ "$(ask torch)" = "$torch" ] || echo "NOTE: PyTorch changed from $torch"
"$py" -c "import torch; print('GPU:', torch.cuda.get_device_name(0) if torch.cuda.is_available() else 'NOT SEEN BY PYTORCH')"
"$py" -W ignore -c "from vllm_omni.model_executor.models.minicpmo_5_5 import thinker; print('ready')"
