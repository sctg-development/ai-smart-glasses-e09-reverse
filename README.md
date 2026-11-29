# e09_reverse — BLE Research & Demo Tool for Eyevue-style Smart Glasses

A standalone macOS command-line tool for exploring, validating, and demonstrating the Bluetooth
Low Energy (BLE) protocol used by a family of camera-equipped smart glasses (marketed under names
such as "Eyevue E09" and similar OEM variants) that pair with a companion phone app and offer a
voice-activated "Hi Luma"-style AI assistant.

I did not find any information about theses glasses.
I found a http only website from the manufacturer http://www.taiyang-keji.com/ProDetail.aspx?ProId=161 without any information.

<img width="1972" height="1358" alt="image" src="https://github.com/user-attachments/assets/2fc053ad-b850-460b-bb2c-4c98da30d749" />

## Motivation

Devices like these ship with a voice assistant wired to whatever cloud AI backend the
manufacturer happened to pick, with essentially no visibility for the end user into which
provider actually processes their voice, photos, or conversations, how long that data is kept, or
under what terms. That's an opaque, take-it-or-leave-it black box you can't inspect, audit, or
swap out — and it's the main reason this project exists: to show that the same hardware
capabilities (wake word, live microphone streaming, photo capture, spoken replies) can just as
well be driven by an AI backend **you** choose, with **your own** API key, and full visibility
into every request being made on your behalf. The `validateHiLumaDemo` test demonstrates exactly
through a small provider layer (Cohere, Gemini, OpenRouter and Mistral are wired in, with
automatic key and provider failover) — nothing about this project is tied to any particular AI
vendor.

The tool was built by capturing and probing real BLE traffic against physical hardware — no
firmware or companion-app internals are included in this repository. It serves two purposes:

1. **Protocol validation** — a suite of BLE tests that exercise documented and undocumented
   commands against real glasses, to characterize exactly how the hardware behaves.
2. **Capability demonstration** — a small end-to-end voice-assistant demo (wake word → speech
   recognition → intent routing → photo/vision/time → spoken reply) built on top of the same BLE
   layer, showing what these commands can be used for beyond the original companion app.

> ⚠️ **Disclaimer**: This is an independent research project, not affiliated with, endorsed by, or
> supported by the glasses' manufacturer. It is provided for interoperability research, protocol
> documentation, and educational purposes. Use it only with hardware you own, and at your own
> risk — some commands (notably anything OTA/firmware-related) are intentionally NOT exercised by
> this tool because they carry a real risk of bricking the device.

   We welcome contributions from anyone who has access to additional technical information about these glasses. If you have proprietary documentation, firmware binaries, reverse engineering notes, or insights into undocumented BLE commands, please consider sharing them (within legal and ethical boundaries). Submit detailed findings via GitHub issues with clear descriptions, screenshots, or anonymized excerpts. Code contributions that extend protocol coverage or improve the validation suite are especially valuable. Note that all contributions remain confidential and will be used solely to improve protocol understanding and documentation.

---

## Table of Contents

- [Motivation](#motivation)
- [Requirements](#requirements)
- [Installation](#installation)
- [Command-Line Usage](#command-line-usage)
- [Architecture](#architecture)
- [BLE Protocol Overview](#ble-protocol-overview)
- [Test Reference](#test-reference)
- [The "Hi Luma" AI Demo](#the-hi-luma-ai-demo)
- [Environment Variables](#environment-variables)
- [Output Files](#output-files)
- [Known Hardware Behavior](#known-hardware-behavior)
- [Troubleshooting](#troubleshooting)
- [License](#license)

---

## Requirements

- **macOS 14+** (CoreBluetooth's modern async delegate APIs and the bundled Silero-VAD CoreML
  model both target this baseline)
- **Swift 5.9+** / Xcode command-line tools
- Bluetooth enabled, with Terminal (or your IDE) granted Bluetooth permission in
  *System Settings → Privacy & Security → Bluetooth*
- The glasses, powered on and advertising (their BLE name must contain the target substring,
  `E09` by default)
- Optional: API keys for at least one provider per AI capability, only needed for speech-to-text,
  text generation, vision and text-to-speech (STT/chat/vision/TTS) — every purely BLE test works
  without them. See [AI providers and API keys](#ai-providers-and-api-keys) for what each provider
  covers and how to configure several keys per provider.

### Dependencies

Resolved automatically by Swift Package Manager (see `Package.swift`):

- [`onnxruntime-swift-package-manager`](https://github.com/microsoft/onnxruntime-swift-package-manager) —
  ONNX Runtime backend for the bundled Silero Voice Activity Detection (VAD) model
- [`swift-opus`](https://github.com/alta/swift-opus) — Opus codec bindings, used to decode
  captured microphone audio for VAD analysis

Two small VAD model files are bundled as package resources
(`Sources/e09_reverse/Resources/silero-vad.mlmodelc` and `silero_vad.onnx`) — the tool tries a
CoreML backend first (faster on Apple Silicon) and falls back to ONNX Runtime automatically if
CoreML inference isn't available on the host Mac.

---

## Installation

```bash
git clone https://github.com/sctg-development/ai-smart-glasses-e09-reverse.git
cd e09_reverse

# One-time: fetch the vendored ONNX Runtime binary archives (~71 MB, SHA256-verified, not in git).
# The upstream SwiftPM repository was removed from GitHub — see Vendor/README.md.
Scripts/fetch-ort-binaries.sh

# Debug build (fast to iterate)
swift build

# Release build (recommended for actual use — faster audio/VAD processing)
swift build -c release
./.build/release/e09_reverse --help
```

Or run directly through SwiftPM without a separate build step:

```bash
swift run e09_reverse --help
```

### Wi-Fi tests: building the `.app` bundle

`probeOpenWifiMediaImport`, `probeStartLivePreview`, and `probeWifiMediaListDownloadAndClear` join
the glasses' temporary Wi-Fi access point automatically via CoreWLAN (`WifiAutoJoiner.swift`).
macOS gates all Wi-Fi scan/association APIs behind Location Services authorization (since 10.15) —
and critically, **a bare executable has no bundle identity for TCC to prompt against or remember a
grant for**, so running `.build/debug/e09_reverse` (or `swift run`) directly means those three
tests can never get authorized, no matter what you enable in System Settings.

**Easiest: download the ready-made bundle.** Each release ships `BleProbe-universal.app.zip`, a
universal (Apple Silicon + Intel) `.app`, signed with a Developer ID certificate and **notarized and
stapled** by Apple's notary service, so Gatekeeper accepts it even when it carries the quarantine
flag of a browser download (checked with `spctl`: "Notarized Developer ID"). Unzip it and run
`./BleProbe.app/Contents/MacOS/BleProbe --blockers` from a terminal (not via `open`). The bare
executables (`e09_reverse-arm64.zip`, `e09_reverse-x86_64.zip`) are signed and notarized too, but a
bare executable cannot carry a stapled ticket, so macOS checks it online on first run; they also
cannot use Location Services (see below). Notarization is attempted on every release; while it is
set to non-blocking in `release.yml`, a rejected submission only produces a warning and the signed
archive is still published.

Or build it yourself — wrap the build in a minimal `.app` bundle:

```bash
Scripts/make-app-bundle.sh          # debug build (default)
Scripts/make-app-bundle.sh release  # or a release build
UNIVERSAL=1 Scripts/make-app-bundle.sh release  # arm64 + x86_64 (what the release workflow builds)

# Run the binary DIRECTLY from inside the bundle — NOT via `open`, which would detach
# stdin/stdout and break every interactive test:
./BleProbe.app/Contents/MacOS/BleProbe --validate
```

The first Wi-Fi-dependent test run will trigger a real Location Services permission dialog (look
for it — it won't appear if you're still running the bare binary). Accept it, then re-run. You can
verify it took effect in System Settings > Privacy & Security > Location Services — "BleProbe"
should now be listed there. Every other test (BLE-only) works exactly the same whether you run the
bare binary or the bundled one; the bundle is only needed for the three Wi-Fi tests above.

If you ever need to reset the granted permission (e.g. to re-test the prompt itself) — note that
`tccutil reset Location <bundle-id>` fails outright ("Failed to reset...") if there's no row for
that exact service, whereas `All` resets everything for the bundle ID and tolerates that:

```bash
tccutil reset All com.sctg-development.ble-probe
```

If Location Services lists "BleProbe" but the toggle bounces back to OFF the instant you turn it
on: quit any running `BleProbe` process, run the `tccutil reset All` command above, then retry
**without rebuilding in between** (`Scripts/make-app-bundle.sh` re-signs on every run, and a new
signature invalidates whatever grant you were testing).

---

## Command-Line Usage

```
Usage: e09_reverse [OPTIONS] [TARGET_NAME]

Options:
  --help, -h           Display the help message
  --list, -l           List all available tests with their Swift names and descriptions
  --validate, -v       Run all validation tests, in order
  --test TEST_NAMES    Run specific tests only (comma-separated Swift test names)
  --blockers           Run the opt-in MentraOS-integration blocker probes (long/interactive)
  --verbose            Display truncated frame data (20 bytes max per notification)
  --debug              Display full frame data for every notification

Output modes:
  (no flag)            Light mode: prints a "." for each BLE notification received
  --verbose            Normal mode: truncated hex dump per notification
  --debug              Debug mode: full hex dump per notification

Examples:
  e09_reverse                                          # Diagnostic scan, light output
  e09_reverse --list                                   # List all tests
  e09_reverse --validate                                # Run the full test suite
  e09_reverse --test validateBattery,validateDeviceInfo # Run just these two tests
  e09_reverse MyGlasses --verbose                       # Custom BLE name substring

Target name defaults to "E09" if not specified — the tool connects to the first
advertising peripheral whose name CONTAINS this substring.
```

Running with no `--test`/`--validate` flag performs a plain diagnostic scan+connect+inspect pass
(useful for discovering GATT services/characteristics on hardware you haven't profiled yet)
without running any test logic.

### Running a single test interactively

Most audio-related tests print detailed on-screen instructions and wait for you to press Enter
before they start listening — read the printed instructions each time, since the exact expected
sequence (say the wake word, wait for a beep, then speak) matters for a clean result.

```bash
swift run e09_reverse --test validatePassiveWakeWordListen
```

---

## Architecture

```
Sources/e09_reverse/
├── main.swift                  Entry point: parses CLI args, starts BleProbe, runs the RunLoop
├── Models.swift                CLI argument parsing, OutputMode, TestDefinition
├── Constants.swift             BLE UUIDs, command/parameter byte constants
├── BleProbe.swift              Core CoreBluetooth central: scanning, framing, test registry,
│                                notification routing, the adaptive audio-capture state machine
├── HiLumaDemo.swift            The end-to-end voice-assistant demo (wake word → STT → tool
│                                routing → photo/vision/time → TTS)
├── AIProviders.swift           Multi-provider AI layer: key pools with failover, STT/TTS/chat/vision routing
├── MistralAI.swift             Minimal Mistral AI client (used as one of the providers)
│                                with tool-calling support
├── OpusDecoder.swift            Opus → PCM decoding (feeds the VAD)
├── OggOpusMuxerDemuxer.swift    Builds/parses valid Ogg-Opus container files from raw BLE
│                                Opus packets (RFC 3533 / RFC 7845 compliant)
├── SileroVAD.swift               Voice Activity Detection protocol + shared logic
├── CoreMLSileroVAD.swift         Silero-VAD backend using CoreML (preferred on Apple Silicon)
├── ONNXSileroVAD.swift           Silero-VAD backend using ONNX Runtime (fallback)
└── Resources/                    Bundled Silero-VAD model files (.mlmodelc + .onnx)

Tests/            XCTest unit tests for the VAD, MistralAI and multi-provider modules
```

**Design principles used throughout:**

- CoreBluetooth's central-manager delegate runs on its **own dedicated queue**, never the main
  queue — test code blocks synchronously while waiting for responses (via `DispatchSemaphore` or
  `Task.sleep`), and doing that on the same queue CoreBluetooth delivers notifications on would
  starve every pending notification until the whole test suite finished.
- Every BLE write that expects a reply is guarded by draining any stale, previously-unconsumed
  notification signal first — otherwise a late/unawaited response from one test can be
  misattributed to the next one.
- Audio is captured and reassembled as **individual Opus packets** (packet boundaries preserved),
  not concatenated into one blob — both the Ogg container writer and the VAD decoder need each
  packet's own boundary to work correctly.

---

## BLE Protocol Overview

This section documents the protocol surface this tool actually talks to. It was derived by
capturing and probing real BLE traffic — not from any vendor documentation — and is necessarily
incomplete outside what's exercised by the tests below.

### GATT Services & Characteristics

| UUID | Role |
|------|------|
| `0000aa12-0000-1000-8000-00805F9B34FB` | Primary custom service |
| `0000aa13-…` (`AA13`) | Command **write** characteristic (app → glasses) |
| `0000aa14-…` (`AA14`) | Command **notify** characteristic (glasses → app), also carries the live microphone audio stream |
| `0000aa15-…` (`AA15`) | Photo-transfer **notify** characteristic (glasses → app), a separate framing used only for JPEG chunk transfer |
| `180F` / `2A19` | Standard Bluetooth SIG **Battery Service** — also exposed alongside the custom service |
| `AE00` / `AE01` (write-without-response) / `AE02` (notify) | A third, undocumented service — believed to belong to the Bluetooth chipset vendor's own OTA/firmware-update SDK. Its exact contents are **not** exercised by this tool; treat it as out of scope. |

### Frame formats

Two distinct framings are used depending on the characteristic:

**Command channel** (`AA13`/`AA14`) — a short, fixed-header frame:

```
[SOF: 2 bytes] [length: 1 byte] [commandId: 1 byte] [payload: N bytes] [checksum: 1 byte]
```

- App → glasses SOF: `0xAB 0x55`
- Glasses → app SOF: `0xAC 0x55`
- Checksum is a simple sum of all preceding bytes modulo 256 (not a polynomial CRC)

**Photo-transfer channel** (`AA15`) — a different, longer framing used only while a photo capture
is in progress:

```
[SOF: 0x52 0x58] … payload (format depends on sub-command) … [footer: 0x58 0x52]
```

Distinguished from the command-channel framing by its own start-of-frame/footer bytes.

### Command/notification IDs used by this tool

A handful of numeric command IDs are deliberately reused for more than one purpose depending on
context (channel and direction) — this is a real property of the protocol, not a bug in this
tool's constants:

| Value | Hex | Meaning on the **command channel** | Meaning on the **photo-transfer channel** |
|-------|-----|--------------------------------------|--------------------------------------------|
| 151 | `0x97` | Wake-word / voice-stream **start** notification | `PHOTO_START` (announces total JPEG size) |
| 152 | `0x98` | — | `PHOTO_TRANS` (one JPEG chunk, prefixed by a 4-byte cumulative offset) |
| 153 | `0x99` | Voice-stream **end** notification | `PHOTO_END` |

Other command IDs referenced by the test suite:

| Hex | Dec | Name | Direction | Purpose |
|-----|-----|------|-----------|---------|
| `0x06` | 6 | `VOICE_COMMAND` | app → glasses | Toggle manual voice-command mode on/off |
| `0x0A` | 10 | `DEVICE_PHOTO_RECOGNITION` | (see notes) | Triggers a wake-word-style notification + a live microphone audio stream |
| `0x16` | 22 | `GET_CAPACITY` | app → glasses | Query storage capacity |
| `0x17` | 23 | `GET_BATTERY` | app → glasses | Query battery level |
| `0x22` | 34 | `TAKE_PHOTO` | app → glasses | Capture a photo (thumbnail or high-quality) |
| `0x25` | 37 | `APP_RECEIVE_WIFI_INFO` | glasses → app | Wi-Fi SSID reply to `OPEN_WIFI` |
| `0x34` | 52 | `RECORD_AUDIO` | app → glasses | Start/stop a **local** voice-memo recording (glasses' own storage — not a BLE stream, see notes below) |
| `0x39` | 57 | `OPEN_WIFI` | app → glasses | Ask the glasses to open a Wi-Fi access point for bulk media import |
| `0x45` | 69 | `ACTION_SYNC` | glasses → app | Spontaneous device-state push (photo/video/audio in progress, gesture, worn/removed, music playback, import state — one boolean flag per bit) |
| `0x46` | 70 | `APP_RECEIVE_VOICE_DATA` | glasses → app | One Opus packet of live microphone audio |
| `0x49` | 73 | `APP_CANCEL_VOICE_RECOGNITION` | app → glasses | Cancel an in-progress voice recognition session |
| `0x51` | 81 | `APP_CANCEL_AI_VOICE` | app → glasses | Cancel the AI's spoken reply |
| `0x55` | 85 | `GET_DEVICE_INFO` | app → glasses | Query BT/ISP/device firmware versions |
| `0x56` | 86 | `APP_STOP_VOICE_RECOGNITION` | app → glasses | Explicitly stop an app-initiated voice-recognition stream |
| `0x57` | 87 | `APP_START_VOICE_RECOGNITION` | app → glasses | Explicitly start a voice-recognition stream (app-controlled: never ends on its own) |
| `0x71` | 113 | `GET_VOICE_ASSISTANT_STATUS` | app → glasses | Query the wake-word/offline-speech assistant status bits |
| `0x72` | 114 | `SET_VOICE_ASSISTANT_STATUS` | app → glasses | Toggle the wake-word/offline-speech assistant status bits |
| `0x95` | 149 | `GET_SUPPORT_FUNCTION` | app → glasses | Query the 32-bit hardware capability bitmask |

### Frame CRC/checksum

Command-channel frames use a trivial checksum: sum every byte from the SOF through the payload,
modulo 256. The photo-transfer channel uses a different, longer scheme (an 8-bit running checksum
plus a 16-bit value across the whole chunk) — see `parseFileFrame`/`buildBleFrame` in
`BleProbe.swift` for the exact byte-level implementation this tool relies on.

---

## Test Reference

Run `e09_reverse --list` at any time for the authoritative, up-to-date list straight from the
source. The table below groups the built-in tests by category and explains what each one
demonstrates.

Tests prefixed `validate*` have a known-good expected outcome (pass/fail is meaningful). Tests
prefixed `probe*` are exploratory — they exercise commands whose real-world behavior wasn't
obvious in advance, so they always "succeed" in the sense of completing the probe; the interesting
part is what gets printed/logged, not a strict pass/fail.

### General device info

| Test | What it demonstrates |
|------|----------------------|
| `validateBattery` | Reads the battery level via `GET_BATTERY`. Demonstrates the basic request/response pattern on the command channel. |
| `validateStorageCapacity` | Reads the glasses' reported internal storage capacity via `GET_CAPACITY`. |
| `validateDeviceInfo` | Reads BT/ISP/device firmware version strings via `GET_DEVICE_INFO`. |
| `validateSupportFunction` | Reads and decodes the 32-bit hardware capability bitmask via `GET_SUPPORT_FUNCTION` — bits reported include AI wake-word support, offline/local voice recognition, quick-volume, wear detection, image stabilization, screen orientation, and an independent factory-reset button, among others. Useful for quickly telling apart hardware/firmware variants. |
| `validateOtaCheckInfo` | Reads the BT firmware version (`GET_DEVICE_INFO`) and the project+customer code (`CUSTOMER_PID_VID`, 0x64) — the exact two values the real app sends as `deviceVersion`/`code` to its cloud OTA check-for-update API — and prints a ready-to-copy `../firmware_downloader` command line. |

### Photo capture

| Test | What it demonstrates |
|------|----------------------|
| `validateTakePhoto` | Triggers `TAKE_PHOTO` (high-quality mode), then waits for and reassembles the complete JPEG transferred separately over the photo-transfer channel (`PHOTO_START`/`PHOTO_TRANS`/`PHOTO_END`), saving it to disk. Demonstrates that the physical shutter/capture completes noticeably before the BLE transfer of the resulting image finishes — a naive implementation that only waits for the initial acknowledgement will silently truncate the photo. |
| `validateTakePhotoSizeConsistency` | Takes 3 photos back-to-back and checks whether the difference between the size `PHOTO_START` announces and the number of bytes actually received is **constant** across captures — a regression test for a systematic under-reporting behavior observed on this hardware (the announced size consistently omits the last chunk). |

### Voice command & assistant status

| Test | What it demonstrates |
|------|----------------------|
| `validateVoiceCommand` | Sends `VOICE_COMMAND` (manual voice-command activation toggle). This command does not produce a direct BLE acknowledgement by design. |
| `validateVoiceAssistantStatus` | Reads the wake-word/offline-speech assistant status byte via `GET_VOICE_ASSISTANT_STATUS`. |
| `validateSetVoiceAssistantStatus` | Writes a modified status byte via `SET_VOICE_ASSISTANT_STATUS`, reads it back to confirm the change stuck, then restores the original value and confirms the restoration too. Since this is a **persistent** device setting (not a session flag), the test always leaves the device exactly as it found it. |

### Audio capture & microphone streaming

| Test | What it demonstrates |
|------|----------------------|
| `validateAudioRecording` | Starts/stops a **local** voice-memo recording via `RECORD_AUDIO`. This is a local-storage toggle, not a BLE audio stream — expect no live microphone packets from this test alone. If an STT provider key is set, any audio that *is* captured is automatically transcribed. |
| `probeStartVoiceRecognition` | Sends `APP_START_VOICE_RECOGNITION` and listens for a fixed window before explicitly sending `APP_STOP_VOICE_RECOGNITION`. Demonstrates that this stream is fully app-controlled: it does not end on its own, so a paired stop command is required. |
| `probeDevicePhotoRecognition` | Sends `DEVICE_PHOTO_RECOGNITION` and listens adaptively (stopping on whichever comes first: a genuine end-of-stream marker, VAD-detected silence, or a safety-net timeout). Demonstrates that this command — nominally a glasses→app notification — reliably triggers the same wake-word-style notification **and** live microphone stream a real spoken wake word would, when written by the app instead. |
| `validatePassiveWakeWordListen` | Sends **nothing** over BLE. Arms the same adaptive listening logic and waits for you to physically say the wake word out loud. This isolates whether the synthetic trigger above bypasses any part of the real, acoustically-triggered state machine — spoiler: it doesn't, they behave identically. Once the on-board Voice Activity Detector confirms a sustained silence after real speech, this test proactively sends `APP_STOP_VOICE_RECOGNITION` to test whether an explicit stop command can end a stream that started from a genuine spoken wake word. If an STT provider key is set, the captured utterance is transcribed automatically. |
| `probeCancelVoiceRecognitionDuringStream` | Triggers a stream via `DEVICE_PHOTO_RECOGNITION`, waits a few seconds, then sends `APP_CANCEL_VOICE_RECOGNITION` mid-stream and reports whether audio packets stop arriving afterward. |
| `probeCancelAiVoiceDuringStream` | Same idea, but with `APP_CANCEL_AI_VOICE` — nominally meant to cancel the assistant's spoken reply rather than the user's own speech capture, so it may have no observable effect on the incoming microphone stream. |
| `validateActionSyncPassiveListen` | Sends nothing; passively listens for spontaneous `ACTION_SYNC` pushes for a fixed window while you perform a sequence of suggested physical actions (tap, nod, shake, volume buttons, wear/remove), decoding and printing which state-flags each action produced. |

### Wi-Fi bulk media import & live preview

Both tests below trigger the glasses to open a temporary Wi-Fi access point (SSID delivered over
BLE, password always the hardcoded `12345678`), then automatically **join it for you** via
`WifiAutoJoiner` (a thin wrapper around macOS's own `networksetup` command-line tool — the same
one System Settings' Wi-Fi pane uses). This means neither test requires manually opening System
Settings — if auto-join fails for any reason (e.g. "Require an administrator password to access
system-wide preferences" is enabled in Security settings, see `networksetup -help`), each test
prints the reason and falls back to manual join instructions instead of failing outright.

| Test | What it demonstrates |
|------|----------------------|
| `probeOpenWifiMediaImport` | Sends `OPEN_WIFI`, decodes the SSID from `APP_RECEIVE_WIFI_INFO`, joins the network automatically, then fetches `http://192.168.169.1/app/getfilelist` and prints the response — a full round-trip, not just the BLE handshake. This is a **separate** mechanism from the live BLE audio/photo transfer above — it's how the glasses expose their full-resolution photo/video/audio-memo storage for bulk import, rather than the lower-resolution live preview available over BLE. |
| `probeStartLivePreview` | Sends `APP_LIVE` (AP mode), decodes the SSID the same way, joins automatically, then — if `ffprobe` is installed (`brew install ffmpeg`) — probes `rtsp://192.168.169.1/h264` and prints the detected codec/resolution, confirming the glasses run their own small RTSP server once the Wi-Fi session is up. No further BLE exchange is involved once the network is joined. See REVERSE_ENGINEERING doc §9.6. |
| `probeWifiMediaListDownloadAndClear` | ⚠️ **Destructive.** Joins automatically like the tests above, fetches and parses `http://192.168.169.1/app/getfilelist` (JSON on this hardware, with a fallback XML `<File>` parser for the format found in the decompiled app), lists every file, then — **only after you type `YES` to confirm** — downloads every file to a local `wifi_media_<timestamp>/` directory. If, and only if, every single download succeeds, it sends the exact BLE signal (`fileDownloadFinish`, commandId `0x44`) the real app sends after a fully successful import, which tells the glasses to **delete that media from their own storage**. A partial or failed download instead sends the same non-destructive signal the real app sends in that case — nothing is ever deleted unless everything was safely saved first. |
| `probeWifiP2PMode` | Untested transport variant (REVERSE_ENGINEERING doc §9.7): sends `OPEN_WIFI` requesting **P2P** mode instead of AP, then attempts to join via CoreWLAN. Source analysis found the real Android app never actually uses a password for P2P — it pairs via Wi-Fi Direct peer discovery + WPS Push-Button, which negotiates the group's real WPA2 key automatically without exposing it. Since macOS has no WPS-PBC client support, this probe's join attempt reuses the AP mode's "12345678" as an unconfirmed guess — a join failure here may just confirm that guess is wrong, not a bug. On successful join, checks the P2P RTSP live-preview endpoint (`rtsp://192.168.49.207/xxx.mov`) and best-effort tries the AP-mode file-list path on the P2P host (unconfirmed whether it even exists there). |

### Gesture-to-action mapping

REVERSE_ENGINEERING doc §14.4 found that 6 commandIds the main command table classifies as
notification-only (`GESTURE_SWIPE_FRONT`/`BACK`, `GESTURE_CLICK`/`DOUBLE_CLICK`/`TRIPLE_CLICK`,
`GESTURE_RECOVER`) are actually bidirectional — the real app both reads back and writes the action
(one of 5 values: volume up/down, pause/play/answer/hangup, previous/next track) assigned to each
physical gesture, via a settings screen (`EyevueDeviceGestureActivity`).

| Test | What it demonstrates |
|------|----------------------|
| `validateGestureConfigReadback` | Sends `APP_GET_DEVICE_STATUS` (0x48) and collects whichever of the 5 gesture commandIds the glasses push back, decoding and printing the currently-assigned action for each. Non-mutating. |
| `validateGestureSetAndRestore` | Toggle + restore round-trip on the double-click gesture, mirroring `validateSetVoiceAssistantStatus`'s pattern: reads the current assignment, writes a different one, confirms via read-back, then restores the original and confirms that too. Since this is a **persistent** device setting, the test always leaves the device exactly as it found it. |
| `validateGesturePassivePhysicalListen` | Sends **nothing** over BLE. Arms the same gesture-capture logic and asks you to physically perform each gesture (swipe forward/backward, single/double/triple tap) on the glasses' touch surface, to determine empirically whether a genuine physical gesture also produces a live notification — as opposed to these commandIds only ever appearing as a config read-back/write-confirm, which is all the other two tests above can observe. |

### MentraOS-integration blocker probes (opt-in)

Seven probes that turn the open questions of
[`README-MentraOS-integration.md`](https://github.com/sctg-development/ai-smart-glasses-e09/blob/main/README-MentraOS-integration.md)
(the verified facts of §4 and the list of unverified items of §6) into **measurements**; the ids R1–R12 in their names come from the probe table of its §7. They are long-running and/or interactive, so a
plain `--validate` skips them. Run them all, in a sensible order, with:

```bash
swift run e09_reverse --blockers                      # or run the .app bundle (needed for Wi-Fi probes)
swift run e09_reverse --test probeBlockerMicSoak      # a single probe
E09_SOAK_SECONDS=3600 E09_UNIT_LABEL=unit-A swift run e09_reverse --test probeBlockerMicSoak
```

Unlike the exploratory `probe*` tests above, these apply explicit PASS / WARN / FAIL criteria and
write a JSON report to `./blocker_reports/<probe>_<timestamp>.json`. The runner prints four
distinct outcomes: ✅ SUCCESS (PASS), ✅ SUCCESS with warnings (WARN), ⚠️ INCONCLUSIVE (the
measurement could not be taken — never read it as a pass, and it is not a failure either) and
❌ FAILED (blocker confirmed). Read the printed verdict lines, not just the icon.

| Test | Risk | What it measures | FAIL means |
|------|------|------------------|------------|
| `probeBlockerIdentity` | R1 | Advertisement data, GATT layout, `0x64` PID/VID, firmware versions, capability mask, standard-vs-proprietary battery cross-check; proposes a fail-closed scan matcher | No usable discriminator at scan time |
| `probeBlockerMicSoak` | R2 | Holds the BLE Opus stream (`0x57`) for `E09_SOAK_SECONDS`: packets/s per second, gaps, stalls (with one auto-restart), Opus decode failures, link drops, battery start/10 min/end and the latency of battery queries *during* the stream | Link drop, no stream, or firmware stalls the stream without recovery |
| `probeBlockerPhotoBle` | R3a | `E09_PHOTO_ITERATIONS` captures: ack / first-chunk / end timestamps, throughput, JPEG dimensions, failures, announced-vs-received size and JPEG termination; a chunk re-sent by the glasses (≈ a quarter of captures) is detected and removed, and counted as `capturesWithResentChunk` (the repaired image is saved as `photo_ble_repaired_<n>.jpg` so it can be checked by eye; other anomalies are saved as `photo_ble_anomaly_<n>.jpg`); saves `photo_ble_sample.jpg` | All transfers fail |
| `probeBlockerPhotoWifi` | R3b | Sends the clock (`TIME`, as the official app does on connect), then takes **two photos before opening the AP** (the camera cannot be triggered while it is up): `TAKE_PHOTO` `0x31` (the AI/preview style) and `0x30` (the style the app's button and voice command use), reading the thumbnail count (`0x40` → `0x42`) around each; then open AP → SSID → join → HTTP ready → file list → checks that the newest file is stamped within seconds of the `0x30` trigger (otherwise the download is *not* the shot) → 3 timed downloads → Wi-Fi/internet recovery. Creates photos on the glasses. **Never deletes media** (always `NOT_CLEAR`); no need to erase the storage first |
| `probeBlockerGestures` | R6 | Guided, one gesture per window (+ a longer control window, nod, shake, wear toggle, and the physical button on the right arm: single, double and triple press, which create a photo, a video and an audio recording on the glasses — skippable, never deleted); prints a gesture → BLE-signature matrix, invisible gestures, signature collisions, gestures with only weak evidence (a lone `BATTERY_PUSH`) and swipe directions that contradict the configured assignment; per-event timestamps are saved in the JSON (`timelineSeconds`) | No gesture is observable |
| `probeBlockerA2dpCoexistence` | R8 | Pre-flight (Mac volume audible, a tone heard on the glasses *before* any BLE activity), then BLE photo transfers and the mic stream while a tone plays over classic A2DP; asks you to confirm what you hear, then checks audio recovery (the MentraOS #1233 failure never recovered without a reboot) | Audio that worked before the BLE activity does not recover |
| `probeBlockerRtsp` | R12 | Time to first frame (3 runs), sustained fps and dropped frames over 15 s, BLE responsiveness while video flows (needs `ffmpeg`) | No frame readable, TTFF > 8 s or < 10 fps |

Limits you must keep in mind when reading a result:

- **macOS only.** The iOS "Join network?" prompt, background Wi-Fi joins and classic-audio pairing
  UX cannot be measured here. Those risks remain open until tested on a phone.
- **One unit, one firmware, one Mac** per report. Set `E09_UNIT_LABEL` and compare reports.
- The Wi-Fi probes need the `.app` bundle (Location Services) — see
  [Wi-Fi tests: building the `.app` bundle](#wi-fi-tests-building-the-app-bundle).
- `probeBlockerA2dpCoexistence` needs the glasses paired as a classic audio device **and** selected
  as the Mac's default output (System Settings → Sound → Output; set `E09_AUDIO_NAME` if the
  classic name differs from the BLE name — on the tested unit both are `E09-5DD9`), with the Mac
  volume up and unmuted. It stops as INCONCLUSIVE, instead of reporting a false FAIL, if the Mac is
  muted or if you do not hear the pre-flight tone on the glasses.
- The bare release binary (`e09_reverse`) cannot join the glasses' Wi-Fi: CoreWLAN needs Location
  Services, which macOS only grants to an `.app` bundle. `probeBlockerPhotoWifi` is then
  INCONCLUSIVE (as seen on the first field run).
- `probeBlockerRtsp` needs `ffmpeg` (`brew install ffmpeg`), otherwise it is INCONCLUSIVE.

### "Hi Luma" AI demo (requires AI provider keys)

| Test | What it demonstrates |
|------|----------------------|
| `validateHiLumaDemo` | The full pipeline described in [The "Hi Luma" AI Demo](#the-hi-luma-ai-demo) below: real wake-word detection → speech-to-text → intent routing (time / photo / scene description / general question) → text-to-speech reply. |

---

## The "Hi Luma" AI Demo

`validateHiLumaDemo` reproduces, using generic cloud AI providers (see
[AI providers and API keys](#ai-providers-and-api-keys)) instead of any vendor-specific cloud
backend, the kind of voice-assistant experience these glasses are designed
for:

| You say | What happens |
|---------|---------------|
| "Hi Luma, what time is it?" | The assistant answers with the current time |
| "Hi Luma, what am I looking at?" | The glasses take a photo; a vision-capable model describes the scene and objects in it |
| "Hi Luma, take a photo" | The glasses take a photo — no description, just a confirmation |
| "Hi Luma, how do you say 'house' in English?" | The assistant answers directly (a general-knowledge/translation question — no device action needed) |

### Pipeline

1. **Wake word** — the test arms the same real, acoustically-triggered listening logic as
   `validatePassiveWakeWordListen` (nothing is sent over BLE to fake the trigger).
2. **Voice Activity Detection** — captured Opus packets are decoded to PCM and fed to a bundled
   Silero-VAD model (CoreML, falling back to ONNX Runtime) in real time, so the tool knows the
   moment you stop talking instead of guessing from a fixed timeout.
3. **Speech-to-text** — the captured utterance is sent to the first working speech-to-text provider.
4. **Intent routing** — the transcript is sent to a chat model with three
   callable tools (`get_current_time`, `take_photo_only`, `describe_what_i_see`); the model
   decides whether to call one of them or answer directly.
5. **Action** — `take_photo_only`/`describe_what_i_see` trigger a real `TAKE_PHOTO` capture over
   BLE; `describe_what_i_see` additionally sends the resulting JPEG to a vision-capable model
   along with your original question.
6. **Text-to-speech** — the final reply is synthesized and played back through the current
   default macOS audio output device.

If the glasses are paired to your Mac as a **standard Bluetooth audio device** (a separate,
ordinary Bluetooth pairing — not the BLE/GATT connection this tool otherwise manages) and
selected as that output, step 6 plays through the glasses' own speaker automatically; there is no
special code for this — it's just how macOS routes audio to whatever output device is currently
selected.

Set `E09_LANGUAGE` (e.g. `en`, `es`, `de`, `it`; defaults to `fr`; `MISTRAL_LANGUAGE` still works)
to get a localized reply.

---

## Environment Variables

| Variable | Required for | Default |
|----------|---------------|---------|
| `COHERE_API_KEYS` / `GEMINI_API_KEYS` / `OPENROUTER_API_KEYS` / `MISTRAL_API_KEYS` | Comma-separated key lists, one per provider — see [AI providers and API keys](#ai-providers-and-api-keys) | none — STT/demo features are skipped if no provider has a key |
| `COHERE_API_KEY` / `GEMINI_API_KEY` / `OPENROUTER_API_KEY` / `MISTRAL_API_KEY` | Single-key variants, **ignored when the plural variable above is non-empty** | none |
| `E09_LANGUAGE` (or `MISTRAL_LANGUAGE`) | Reply language and STT language hint | `fr` |
| `E09_STT_PROVIDERS`, `E09_TTS_PROVIDERS`, `E09_CHAT_PROVIDERS`, `E09_VISION_PROVIDERS` | Force the provider order for one capability, e.g. `cohere,gemini` | automatic (see below) |
| `E09_MODEL_<PROVIDER>_<CAPABILITY>` | Override a model, e.g. `E09_MODEL_COHERE_CHAT=command-a-03-2025` | built-in defaults |
| `E09_AI_MAX_KEY_ATTEMPTS` | Max keys tried per provider per call before moving on | `5` |

Blocker probes (see [MentraOS-integration blocker probes](#mentraos-integration-blocker-probes-opt-in)):

| Variable | Used by | Default |
|----------|---------|---------|
| `E09_SOAK_SECONDS` | `probeBlockerMicSoak` (use `3600` for the decisive run; under 30 min it is only a smoke test) | `300` (minimum `30`) |
| `E09_PHOTO_ITERATIONS` | `probeBlockerPhotoBle` | `5` |
| `E09_GESTURE_WINDOW` | `probeBlockerGestures` — seconds per listening window | `10` |
| `E09_GESTURE_CONTROL` | `probeBlockerGestures` — length of the "do nothing" control window (never shorter than `E09_GESTURE_WINDOW`) | `30` |
| `E09_AUDIO_NAME` | `probeBlockerA2dpCoexistence` — name of the glasses as a Mac audio output | the BLE target name |
| `E09_SYNC_CLOCK` | `probeBlockerPhotoWifi` — set to `0` to skip sending the clock-sync frame (`TIME`, `0x59`) to the glasses before the photo | on |
| `E09_UNIT_LABEL` | all blocker probes — free-text label stored in each JSON report, to compare units/firmware | none |

```bash
export COHERE_API_KEYS="key1,key2"      # STT + chat + vision
export OPENROUTER_API_KEYS="key1,key2"  # free TTS
export GEMINI_API_KEYS="key1,key2"      # TTS/STT/chat/vision fallback
export E09_LANGUAGE="en"                # optional
swift run e09_reverse --test validateHiLumaDemo
```

### AI providers and API keys

Each capability is served by the first provider, in the order below, that has at least one key
configured and answers successfully:

| Capability | Order (default) | Default models |
|------------|-----------------|----------------|
| Speech-to-text | Cohere → Gemini → Mistral | `cohere-transcribe-03-2026`, `gemini-3.5-transcribe`, `voxtral-mini-latest` |
| Text-to-speech | OpenRouter → Gemini → Mistral | `fish-audio/s2.1-pro-free:free`, `gemini-3.8-flash-tts`, `voxtral-mini-tts-latest` |
| Chat + tool calling | Cohere → Gemini → OpenRouter → Mistral | `command-a-03-2025`, `gemini-flash-lite-latest`, `openrouter/free`, `mistral-small-latest` |
| Vision | Cohere → Gemini → OpenRouter → Mistral | `command-a-vision-07-2025`, `gemini-flash-lite-latest`, `google/gemma-4-31b-it:free`, `ministral-14b-latest` |

Mistral is last because its free tier no longer serves inference (every call answers HTTP 402
`You need a subscription to access this API`); it is used as soon as it is the only provider with
keys, e.g. with a funded account. OpenRouter has no free STT, and Cohere has no TTS.

**Key lists.** `<PROVIDER>_API_KEYS` holds comma-separated keys. When it is non-empty,
`<PROVIDER>_API_KEY` is ignored. At start-up the keys are shuffled, the first one is used, and when
a call fails the next key is tried; a key that worked stays first for later calls. If no key of a
provider works, the next provider is tried; if none works, the call fails with one error listing
every provider's failure. Keys are never printed or logged — only their count.

Provider quotas and free-tier terms change often: check each provider's current terms (including
whether free-tier data may be used for training) before relying on a free key.

---

## Output Files

Generated in the current working directory unless noted otherwise:

- **Audio**: `<label>_<ISO8601-timestamp>.ogg` — RFC 3533/7845-compliant Ogg Opus files, one per
  capture, decodable by any standard player (`ffplay`, `afplay`, VLC, …)
- **Photos**: `photo_<ISO8601-timestamp>.jpg`
- **Blocker reports**: `blocker_reports/<probe>_<ISO8601-timestamp>.json` (plus
  `photo_ble_sample.jpg` / `photo_wifi_sample.jpg`) — one JSON per probe run with raw metrics,
  notes and verdicts. Extra files appear when something needs inspecting:
  `photo_ble_repaired_<n>.jpg` (a capture whose re-sent block was removed),
  `photo_ble_anomaly_<n>.jpg` and `photo_chunk_trace_<time>.txt` (a size mismatch that could not be
  repaired, with every chunk's offset and length)
- **Hi Luma demo TTS replies**: written to a temporary file and deleted automatically after
  playback (kept only if playback itself fails, for troubleshooting)

---

## Known Hardware Behavior

A few non-obvious things this tool's test suite surfaced, worth knowing if you're building on top
of this protocol yourself:

- **The live BLE microphone stream does not self-terminate.** Neither a fixed timeout nor
  on-device silence detection reliably ends it — audio packets keep flowing at a steady rate even
  through several seconds of the speaker going quiet. Ending a stream cleanly requires either an
  explicit stop command (which only reliably works for app-initiated streams) or a client-side
  Voice Activity Detector, as implemented here.
- **BLE-transferred photos are a low-resolution preview**, not the full-resolution image the
  on-device camera actually captured. Full-resolution photos, video, and local voice memos are
  only retrievable via the separate Wi-Fi bulk-import mechanism (`OPEN_WIFI`).
- **The `PHOTO_START` announced size under-reports the true JPEG size** by a small, apparently
  constant amount (see `validateTakePhotoSizeConsistency`) — don't use it for strict buffer
  preallocation without leaving headroom.
- **Several commands that look like dead/unused protocol surface from the outside turn out to be
  fully functional** when exercised directly (`APP_START_VOICE_RECOGNITION`,
  `DEVICE_PHOTO_RECOGNITION`) — a reminder that a command's absence from a companion app's normal
  usage doesn't mean the firmware doesn't support it.
- **The assistant audio reply is not intended to play through the glasses via this BLE protocol**
  at all — there is no command anywhere in this surface to push playable audio to the glasses.
  Voice replies are meant to be played on the paired phone (or, in this demo, this Mac) instead —
  unless the glasses are also separately paired as a standard Bluetooth **audio** device, in which
  case ordinary Bluetooth (not BLE) carries the audio, entirely outside this protocol.

---

## Troubleshooting

**Device not found during scan**
- Confirm the glasses are powered on and not already connected to another device (most BLE
  peripherals only accept one central connection at a time)
- Check the advertised name actually contains your target substring — run with no test flags to
  see every nearby peripheral's advertised name and services
- Move closer; BLE range with a phone-grade radio is modest

**Bluetooth permission errors**
- *System Settings → Privacy & Security → Bluetooth* — make sure your terminal/IDE is allowed

**A `probe*`/`validate*` audio test reports no packets at all**
- Make sure you actually spoke within the listening window, and that any required BLE
  acknowledgement was received first (check the printed frame logs)
- `validateAudioRecording` is expected to receive no live packets — see
  [Known Hardware Behavior](#known-hardware-behavior)

**AI calls fail ("every provider failed for …")**
- Run with the keys exported in the same shell; the first lines of `validateHiLumaDemo` print the
  provider order and the number of keys per provider (never the keys themselves).
- HTTP 402 from Mistral: the account has no API budget (the free tier no longer serves inference).
  Use another provider, or fund the Mistral account.
- HTTP 429 / 503 from a free tier: temporary quota or capacity limit; more keys in the same
  `*_API_KEYS` list spread the load, and the failover moves on automatically.
- OpenRouter TTS answers 404 `No endpoints found`: the model id must keep its `:free` suffix
  (`fish-audio/s2.1-pro-free:free`).
- Mistral `/audio/speech` 422: see the history in `MistralAI.swift`'s inline comments.

---

## License

MIT License — see [LICENSE](LICENSE).
