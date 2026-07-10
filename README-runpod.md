# ACE-Step 1.5 on RunPod

ACE-Step 1.5 XL (4B DiT) + 4B LM — the largest and highest quality music generation model — running on RunPod with persistent storage.

## Architecture

- Container runs ACE-Step (Gradio web UI) on port 7860, REST API on port 8001
- Models baked into persistent `/workspace` volume (survive pod termination)
- First run downloads ~27GB of models (~10-20 min), every restart after is instant
- bindfs mounts (FUSE) with symlink fallback for output persistence

### What's on the volume

```
/workspace/ace/
├── checkpoints/          # All model weights (~27GB for XL sft + 4B LM)
│   ├── acestep-v15-xl-sft/    # XL DiT (4B, ~9GB bf16)
│   ├── acestep-5Hz-lm-4B/     # LM (4B, ~8GB bf16)
│   ├── acestep-v15-turbo/     # Default DiT (included with main model)
│   ├── acestep-5Hz-lm-1.7B/   # Default LM (included with main model)
│   ├── vae/                   # VAE (~0.33GB)
│   └── Qwen3-Embedding-0.6B/  # Text encoder (~1.2GB)
├── gradio_outputs/       # Generated audio (batch_<timestamp>/)
├── lora_output/          # LoRA training adapters
├── lokr_output/          # LoKR training adapters
├── hf_cache/             # HuggingFace hub staging cache
└── acestep_cache/        # torchinductor compile cache + API temp
```

## RunPod Template Setup

### 1. Create a Network Volume

- Go to RunPod Console > **Volumes**
- Create a new **Network Volume**: 100GB
- Note the **Datacenter** — your pod must launch in the same one

### 2. Create a Pod Template

| Setting | Value |
|---------|-------|
| **Container Image** | `ghcr.io/cjkihl/ace-runpod:latest` |
| **Expose HTTP Port** | `7860` |
| **Container Disk** | 40 GB |
| **Volume Mount** | `/workspace` |
| **Volume** | Your new 100GB network volume |

### 3. Start a Pod

| Setting | Value |
|---------|-------|
| **GPU** | RTX 5090 32GB (or any GPU with 24GB+ VRAM) |
| **Template** | The template from step 2 |
| **Network Volume** | The volume from step 1 |

### 4. Access

**Gradio UI:**
```
https://<pod-id>-7860.proxy.runpod.net
```

**REST API docs:**
```
https://<pod-id>-8001.proxy.runpod.net/docs
```

> **First run:** Check the pod logs — models download to the volume (~27GB, 10-20 min). Every restart after this is instant.

## First-Run Model Download

On the first pod start, `start.sh` automatically downloads models to the persistent volume:

```
Main model (VAE + text encoder + turbo DiT + 1.7B LM)  ~10GB
XL sft DiT (4B)                                          ~9GB
4B LM                                                     ~8GB
Total                                                    ~27GB
```

These persist on the volume. Restarting or rebuilding the pod does not re-download them.

## Switching Models

Models can be switched at runtime via the Gradio UI dropdown. Pre-downloaded models on the volume load instantly. To pre-download additional models:

```bash
# Shell into the pod
docker exec -it <pod-id> bash

# Download a different DiT variant
uv run --no-sync acestep-download --model acestep-v15-xl-base
uv run --no-sync acestep-download --model acestep-v15-xl-turbo

# Download a different LM
uv run --no-sync acestep-download --model acestep-5Hz-lm-1.7B
uv run --no-sync acestep-download --model acestep-5Hz-lm-0.6B
```

## Switching to API Mode

Set the `ACESTEP_MODE` environment variable to `api` in the pod configuration to expose the REST API server on port 8001 instead of the Gradio UI.

## GPU Recommendations

| GPU | VRAM | Tier | Notes |
|-----|------|------|-------|
| RTX 5090 | 32GB | unlimited | Recommended — fast Blackwell inference, no offload |
| RTX 4090 | 24GB | tier6b | Fits XL + 4B LM without offload |
| A100 | 80GB | unlimited | Most VRAM, batch 8, 10-min songs |
| A6000 | 48GB | unlimited | Good value, fits all models |
| RTX 3090 | 24GB | tier6b | Fits XL + 4B LM, tightest at 24GB |

## LoRA Training

Training works through the Gradio UI. Trained adapters are stored on the volume at `/workspace/lora_output/`.

- 8 songs, ~1 hour on RTX 3090 (12GB VRAM minimum for training)
- XL DiT fine-tuning is supported
- Preprocessed tensors go to `/workspace/checkpoints` (preprocessing step)

## Build Locally

```bash
./build.sh
```

Or push to trigger a GitHub Action build:

```bash
git push origin main
```

## Pinning ACE-Step Version

Edit the `ACE_STEP_REF` build arg in `Dockerfile.runpod` to pin a specific tag:

```dockerfile
ARG ACE_STEP_REF=v0.1.8
```

Or override at build time:

```bash
docker build -f Dockerfile.runpod --build-arg ACE_STEP_REF=v0.1.8 -t ace-runpod .
```
