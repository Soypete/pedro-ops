#!/bin/bash
# llama-server launcher — reads /etc/llama-server.env and starts llama-server in
# ROUTER mode. Called by the llama-server systemd service.
#
# Router mode is selected by the ABSENCE of -m/--model: this process loads no model and
# does not touch the GPU. Models are declared in $MODELS_PRESET, and each is spawned as
# its own child llama-server process on demand, inheriting this process's environment.
# Per-model tuning therefore lives in the preset INI, not here.
#
# Source of truth: this file is deployed to /opt/llama.cpp/run-server.sh by
# deploy-presets.sh (and installed by setup-llama-cpp.sh). Edit it here, then deploy.
set -euo pipefail

ENV_FILE="/etc/llama-server.env"
# shellcheck source=/etc/llama-server.env
source "$ENV_FILE"

export HF_HOME="${HF_HOME:-/opt/models/cache}"
# Explicit: LLAMA_CACHE outranks HF_HOME for llama.cpp's own -hf pulls
# (common/hf-cache.cpp). Stating it means the download path never depends on the
# export ordering above.
export LLAMA_CACHE="${LLAMA_CACHE:-/opt/models/cache/llama.cpp}"
export HUGGING_FACE_HUB_TOKEN="${HF_TOKEN:-}"

# Turn CUDA graphs off for every model child (children inherit this environment).
# PARTIAL workaround, not a fix. llama-server segfaults inside libcuda.so (driver 580.178.04,
# offsets 0x2fa8cf/0x2fa8d4): the cause of the silent qwen3.8-27b exits seen since 2026-10-13,
# and not fixed by rebuilding llama.cpp. Measured 2026-12-07 on build 13075, qwen4-35b-a3b:
# graphs on crashed 4 of 4 long runs within 2-37 requests; graphs off finished 240 requests,
# then crashed once in 100 on the live server. Costs ~7% tok/s. Root cause still unknown.
# Other Blackwell (sm_120) users report graph-related GPU hangs with the same workaround:
# https://github.com/ggml-org/llama.cpp/issues/27330 (open; different symptom).
# llama.cpp only checks that the variable is set, so "0" also disables graphs: to re-test
# after a driver upgrade, remove this line.
export GGML_CUDA_DISABLE_GRAPHS=1

MODELS_PRESET="${MODELS_PRESET:-/etc/llama-server-models.ini}"
if [[ ! -f "$MODELS_PRESET" ]]; then
  echo "ERROR: models preset not found: $MODELS_PRESET" >&2
  echo "       Deploy it with: ./deploy-presets.sh --env <env-file>" >&2
  exit 1
fi

EXTRA_ARGS=()

# Autoload a model when a request names one that is not resident.
# With MODELS_MAX=1 this is what makes model switching work at all.
if [[ "${MODELS_AUTOLOAD:-1}" == "1" ]]; then
  EXTRA_ARGS+=(--models-autoload)
else
  EXTRA_ARGS+=(--no-models-autoload)
fi

# NOTE: no -m/--model here — that is what selects router mode.
#
# Do NOT add per-model tuning flags below. CLI args outrank preset sections and would be
# applied to EVERY model: --spec-type in particular would crash the non-MTP model.
# Add such flags to the model's section in $MODELS_PRESET instead.
#
# LLAMA_BIN (from $ENV_FILE) selects which build runs; unset means the live build below.
# It lets a new llama.cpp build sit beside the working one (see docs/llama-cpp-build.md,
# "Rebuilding while serving") and be reverted by deleting one line. Router children are
# spawned from this same binary, so the whole stack moves together.
exec "${LLAMA_BIN:-/opt/llama.cpp/build/bin/llama-server}" \
    --host 0.0.0.0 \
    --port "${PORT:-8000}" \
    --models-preset "$MODELS_PRESET" \
    --models-max "${MODELS_MAX:-1}" \
    "${EXTRA_ARGS[@]}"
