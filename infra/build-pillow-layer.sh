#!/usr/bin/env bash
set -euo pipefail

# Builds a Pillow Lambda layer zip for Python 3.12 (x86_64 Amazon Linux compatible).
# Output: build/pillow-layer.zip (contains python/...)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="$ROOT/build/layer"
ZIP_PATH="$ROOT/build/pillow-layer.zip"
IMAGE="${IMAGE:-public.ecr.aws/lambda/python:3.12}"

rm -rf "$OUT_DIR" "$ZIP_PATH"
mkdir -p "$OUT_DIR/python"

echo "Building Pillow layer using $IMAGE ..."
docker run --rm \
  --entrypoint /bin/bash \
  -v "$OUT_DIR/python:/asset" \
  "$IMAGE" \
  -lc "python -m pip install --upgrade pip >/tmp/pip.log && python -m pip install pillow==11.2.1 -t /asset >/tmp/pip2.log && find /asset -type d -name '__pycache__' -exec rm -rf {} + 2>/dev/null || true"

mkdir -p "$ROOT/build"
( cd "$OUT_DIR" && zip -qr "$ZIP_PATH" python )

echo "Created: $ZIP_PATH"
ls -lh "$ZIP_PATH"