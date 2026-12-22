#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

runtime_dir=Vendor/coreai
runtime_sha=047c2a567c282f03c1e846f1f8631b64a926eb6fb0cfcb4db577747bfc551774
dispatch_sha=433229b5ed7d5f9718af7a977be6b015f8eae6668af9212549374a8ede182b38
valid() {
    [ -f "$2" ] && printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c --status
}
if valid "$runtime_sha" "$runtime_dir/liblitert-lm.dylib" &&
   valid "$dispatch_sha" "$runtime_dir/libLiteRtDispatch_AppleCoreAI.dylib" && [ -f "$runtime_dir/LICENSE" ]; then
    exit 0
fi
command -v uv >/dev/null || { echo "Install uv to fetch the Core AI runtime." >&2; exit 1; }
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
uv venv --python 3.12 "$scratch/venv"
uv pip install --python "$scratch/venv/bin/python" --no-deps \
    litert-lm-api-nightly==0.22.0.dev20261220 ai-edge-litert-sdk-apple-coreai-nightly==2.6.0.dev20261221
packages="$scratch/venv/lib/python3.12/site-packages"
runtime="$packages/litert_lm/liblitert-lm.dylib"
dispatch="$packages/ai_edge_litert_sdk_apple_coreai/vendors/apple_coreai/dispatch/libLiteRtDispatch_AppleCoreAI.dylib"
printf '%s  %s\n' "$runtime_sha" "$runtime" "$dispatch_sha" "$dispatch" | shasum -a 256 -c
mkdir -p "$runtime_dir"
cp "$runtime" "$dispatch" "$runtime_dir/"
curl -fsSL --retry 2 -o "$runtime_dir/LICENSE" \
    https://raw.githubusercontent.com/google-ai-edge/LiteRT-LM/0.22.0-nightly.20261220/LICENSE
