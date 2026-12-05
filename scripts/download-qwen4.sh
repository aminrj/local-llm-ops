#!/usr/bin/env bash
set -euo pipefail

# Qwen4-35B-A3B. Must match MODEL_DIR in run-qwen4-35b-a3b.sh.
#
# UD-IQ4_XS is Unsloth's pick for a 24 GB card: 19.1 GiB of transformer plus a
# 10.7 GiB "engram" n-gram table that the server reads from SSD on demand, so
# only the first part counts against VRAM. ~30 GiB on disk. MTP is embedded.
DEST="${DEST:-$HOME/models/Qwen4-35B-A3B}"

if ! command -v hf &>/dev/null; then
  echo "ERROR: hf not found. Install with: pip install -U huggingface_hub" >&2
  exit 1
fi

# The Xet transfer backend stalled mid-download on this box (two partial files
# stopped growing for 10+ minutes); plain HTTP ran at ~9 MB/s. hf resumes
# partial files, so rerunning is safe.
export HF_HUB_DISABLE_XET="${HF_HUB_DISABLE_XET:-1}"

hf download unsloth/Qwen4-35B-A3B-GGUF \
  --local-dir "$DEST" \
  --include "UD-IQ4_XS/*" \
  --include "mmproj-F16.gguf"   # 0.8 GiB; only the assistant profile loads it (vision)

echo ""
echo "Done. Contents of $DEST/UD-IQ4_XS:"
ls -la "$DEST/UD-IQ4_XS"
