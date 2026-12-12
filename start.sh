#!/bin/bash
set -e

# Container log on the volume, so a failed/terminated pod can be diagnosed afterwards (RunPod S3, no pod needed).
mkdir -p /workspace/ace/logs
exec > >(tee -a "/workspace/ace/logs/${RUNPOD_POD_ID:-local}-$(date -u +%Y%m%dT%H%M%SZ).log") 2>&1

echo "==========================================="
echo "  ACE-Step 1.5 — RunPod"
cat /app/ACE_STEP_VERSION 2>/dev/null || true
echo "==========================================="
echo "GPU Info:"
nvidia-smi --query-gpu=name,memory.total --format=csv,noheader || echo "No GPU detected"
echo "==========================================="

# -------------------------------------------------------------------------
# 1. Ensure Persistent Storage Target Directories Exist
# -------------------------------------------------------------------------
echo "=== Creating persistent directories ==="
mkdir -p /workspace/ace/checkpoints \
         /workspace/ace/gradio_outputs \
         /workspace/ace/lora_output \
         /workspace/ace/lokr_output \
         /workspace/ace/hf_cache \
         /workspace/ace/acestep_cache

# -------------------------------------------------------------------------
# 2. Pre-warm models (idempotent — skips if already present)
# -------------------------------------------------------------------------
# First run: downloads ~27GB (main model + xl-sft + 4B LM), 10-20 min.
# Subsequent runs: instant (acestep-download checks and skips).
echo "=== Ensuring models are present on volume ==="

# Download main model (VAE + text encoder + turbo DiT + 1.7B LM) + xl-sft DiT.
# The main model is always needed for VAE + text encoder infrastructure.
uv run --no-sync acestep-download --model acestep-v15-xl-sft

# Download 4B LM (separate repo, skip-main since main is already there).
# Skipped when the LM is disabled (ACESTEP_INIT_LLM=false, e.g. API-mode cover runs).
if [ "${ACESTEP_INIT_LLM:-auto}" != "false" ]; then
    uv run --no-sync acestep-download --model acestep-5Hz-lm-4B --skip-main
fi

echo "=== Models ready ==="

# -------------------------------------------------------------------------
# 3. Determine Mount Strategy (bindfs vs symlink fallback)
# -------------------------------------------------------------------------
# checkpoints and hf_cache use ACE-Step-native env vars (ACESTEP_CHECKPOINTS_DIR,
# HF_HOME) which point the app directly at the volume. No mount needed.
# gradio_outputs and lora_output have no env override (hardcoded relative to
# package root), so we need bindfs/symlinks to redirect them to the volume.
#
# Gradio allowed_paths: passed via --allowed-path CLI flags at launch, so no
# source patching (like applio's sed) is needed.

if [ -c /dev/fuse ]; then
    echo "=== FUSE available, using bindfs mounts ==="

    assert_mounted() {
        local dir="$1"
        if ! mountpoint -q "$dir"; then
            echo "FATAL: bindfs mount failed for $dir. Aborting to prevent data loss."
            exit 1
        fi
    }

    do_bindfs() {
        local src="$1"
        local dst="$2"

        mkdir -p "$dst"

        if mountpoint -q "$dst"; then
            echo "  Already mounted: $dst"
            return
        fi

        echo "  Mounting $src -> $dst"
        bindfs --no-allow-other "$src" "$dst"

        assert_mounted "$dst"
    }

    do_bindfs /workspace/ace/gradio_outputs   /app/gradio_outputs
    do_bindfs /workspace/ace/lora_output      /app/lora_output
    do_bindfs /workspace/ace/lokr_output      /app/lokr_output
    do_bindfs /workspace/ace/acestep_cache    /app/.cache

    # -----------------------------------------------------------------
    # Canary test: verify writes go to the volume, not ephemeral disk
    # -----------------------------------------------------------------
    echo "=== Verifying persistence ==="
    CANARY=".volumetest_$$"
    date > "/app/gradio_outputs/$CANARY"
    if [ -f "/workspace/ace/gradio_outputs/$CANARY" ]; then
        rm -f "/app/gradio_outputs/$CANARY"
        echo "  Persistence verified: writes reach the volume."
    else
        echo "FATAL: Write test failed — files are NOT reaching the volume. Aborting."
        exit 1
    fi

else
    # -----------------------------------------------------------------
    # FALLBACK: symlinks (no FUSE available)
    # -----------------------------------------------------------------
    echo "=== WARNING: /dev/fuse not found, falling back to symlinks ==="
    echo "=== Persistence depends on symlinks working correctly       ==="

    do_symlink() {
        local src="$1"
        local dst="$2"
        if [ -d "$dst" ]; then rm -rf "$dst"; fi
        ln -sf "$src" "$dst"
        echo "  Symlinked $src -> $dst"
    }

    do_symlink /workspace/ace/gradio_outputs   /app/gradio_outputs
    do_symlink /workspace/ace/lora_output      /app/lora_output
    do_symlink /workspace/ace/lokr_output      /app/lokr_output
    do_symlink /workspace/ace/acestep_cache    /app/.cache
fi

# The API's ensure_model_downloaded() checks <project_root>/checkpoints (= /app/checkpoints), not
# ACESTEP_CHECKPOINTS_DIR, so without this it re-downloads the DiT onto the container disk at every boot.
if [ ! -L /app/checkpoints ]; then
    rm -rf /app/checkpoints
    ln -s /workspace/ace/checkpoints /app/checkpoints
fi
echo "  /app/checkpoints -> $(readlink /app/checkpoints)"

echo "=== All mounts configured ==="

# -------------------------------------------------------------------------
# 4. Launch ACE-Step
# -------------------------------------------------------------------------
echo ""
echo "=== Launching ACE-Step ==="

MODE="${ACESTEP_MODE:-gradio}"

if [ "$MODE" = "api" ]; then
    echo "Mode: REST API server"
    echo "API: http://0.0.0.0:${ACESTEP_API_PORT:-8001}"
    cd /app
    exec uv run --no-sync acestep-api \
        --host 0.0.0.0 \
        --port "${ACESTEP_API_PORT:-8001}" \
        --download-source huggingface \
        ${ACESTEP_EXTRA_ARGS:-}
else
    echo "Mode: Gradio Web UI"
    echo "UI:  http://0.0.0.0:7860"
    cd /app
    exec uv run --no-sync acestep \
        --server-name 0.0.0.0 \
        --port 7860 \
        --config_path acestep-v15-xl-sft \
        --lm_model_path acestep-5Hz-lm-4B \
        --backend vllm \
        --init_service true \
        --init_llm true \
        --language en \
        --download-source huggingface \
        --allowed-path /workspace/ace/gradio_outputs \
        --allowed-path /workspace/ace/lora_output \
        ${ACESTEP_EXTRA_ARGS:-}
fi
