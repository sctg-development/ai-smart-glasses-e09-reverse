# Vendored dependency: ONNX Runtime Swift Package

`onnxruntime-swift-package-manager/` is a local copy of Microsoft's SwiftPM wrapper for ONNX Runtime
(MIT licence, see its `LICENSE`). It is used only by `ONNXSileroVAD.swift`, the fallback VAD behind
the CoreML model.

## Why it is vendored

`https://github.com/microsoft/onnxruntime-swift-package-manager` returns "Repository not found"
(observed 2026-11-28; third-party mirror descriptions say it was removed around 2026-11-17, which was
not independently verified), so `swift build` could no longer resolve the package. The binary archives
it references are hosted at `download.onnxruntime.ai`, which currently presents a certificate for
`*.azureedge.net` only (TLS name mismatch), and the same files return 404 on the azureedge name.

## Provenance and integrity

- **Sources:** commit `b7fb7f7dea8a2469e6335d95a61b8f36d0dc83b2` (tag `1.24.2`). Seven independent
  GitHub mirrors report the same SHA for that tag; a git SHA identifies the exact content. Cloned from
  `jaeho0718/onnxruntime-swift-package-manager` and checked out at that commit; `.git` removed.
- **Binary archives** (`ort-binaries/`, git-ignored, fetched by `Scripts/fetch-ort-binaries.sh`):

  | File | SHA256 (pinned by the unmodified `Package.swift`) |
  |---|---|
  | `pod-archive-onnxruntime-c-1.24.2.zip` | `f7100a992d2a8135168c8afd831e6a58b465349101982aa58b3e11d36e600b54` |
  | `pod-archive-onnxruntime-extensions-c-0.13.0.zip` | `346522d1171d4c99cb0908fa8e4e9330a4a6aad39cd83ce36eb654437b33e6b5` |

  Both were downloaded from two different mirrors (`selim6167-lab`, `watchwrist`); the hashes match
  the pins exactly, so the archives are byte-identical to the ones Microsoft published.
- **Only modification** to the vendored sources: in `onnxruntime-swift-package-manager/Package.swift`
  the two `binaryTarget(url:checksum:)` declarations became `binaryTarget(path:)` pointing at
  `../ort-binaries/*.zip` (search for "LOCAL VENDORING PATCH").

## Setup on a fresh clone

```bash
Scripts/fetch-ort-binaries.sh   # downloads and verifies the two archives
swift build
```

If Microsoft restores the upstream repository, delete `Vendor/` and restore the URL dependency in
`Package.swift`.
