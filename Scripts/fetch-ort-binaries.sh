#!/usr/bin/env bash
# Fetches the two ONNX Runtime pod archives into Vendor/ort-binaries/ and verifies their SHA256.
#
# Why this exists: the archives (~71 MB) are deliberately NOT committed to git, and their official
# host (download.onnxruntime.ai) currently serves a TLS certificate for the wrong name. The expected
# hashes below are the ones pinned by Microsoft's unmodified Package.swift (commit b7fb7f7, tag
# 1.24.2), so ANY source is acceptable as long as the hash matches; a mismatch aborts.
set -euo pipefail
cd "$(dirname "$0")/.."
DEST="Vendor/ort-binaries"
mkdir -p "$DEST"

ORT_C="pod-archive-onnxruntime-c-1.24.2.zip"
ORT_C_SHA="f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54"
ORT_EXT="pod-archive-onnxruntime-extensions-c-0.13.0.zip"
ORT_EXT_SHA="346522d1171d4c99cb0908fa8e4e9330a4a6aad39cd83ce36eb654437b33e6b5"

# Mirrors that republish the unmodified archives (third parties, not affiliated with Microsoft).
MIRRORS=(
  "https://github.com/selim6167-lab/onnxruntime-swift-package-manager/releases/download/1.24.2"
  "https://github.com/watchwrist/onnxruntime-swift-package-manager/releases/download/1.24.2-watchwrist.1"
)

fetch() { # <file> <sha256>
  local file="$1" sha="$2"
  if [[ -f "$DEST/$file" ]] && [[ "$(shasum -a 256 "$DEST/$file" | cut -d' ' -f1)" == "$sha" ]]; then
    echo "ok (already present): $file"; return
  fi
  for base in "${MIRRORS[@]}"; do
    echo "downloading $file from $base"
    if curl -fsSL --max-time 900 -o "$DEST/$file.part" "$base/$file" \
       && [[ "$(shasum -a 256 "$DEST/$file.part" | cut -d' ' -f1)" == "$sha" ]]; then
      mv "$DEST/$file.part" "$DEST/$file"; echo "ok (verified): $file"; return
    fi
    rm -f "$DEST/$file.part"; echo "failed or hash mismatch, trying next mirror" >&2
  done
  echo "ERROR: could not obtain a copy of $file matching SHA256 $sha" >&2; exit 1
}

fetch "$ORT_C" "$ORT_C_SHA"
fetch "$ORT_EXT" "$ORT_EXT_SHA"
