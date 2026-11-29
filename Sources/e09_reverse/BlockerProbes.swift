/*
 * MIT License
 *
 * Copyright (c) 2026 Ronan Le Meillat - SCTG Development
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

// BlockerProbes.swift
//
// Purpose
// -------
// A set of OPT-IN probes that turn the open questions of the MentraOS integration analysis
// (ai-smart-glasses-e09/README-MentraOS-integration.md: the unverified items of §6) into MEASUREMENTS.
// Each probe targets one risk, records raw numbers, applies an explicit PASS/WARN/FAIL threshold
// and writes a JSON report under ./blocker_reports/ so results can be compared across units,
// firmware versions and host machines.
//
// Why a separate file / opt-in
// ----------------------------
// These probes are long (mic soak: minutes to hours), interactive (gestures, A2DP) or change the
// host's Wi-Fi association. A plain `--validate` therefore skips them; run `--blockers` or
// `--test probeBlocker...`.
//
// Safety
// ------
// Nothing here ever sends the destructive "CLEAR" variant of FILE_DOWNLOAD_FINISH (0x44): the
// Wi-Fi probes always send NOT_CLEAR so the glasses keep their media. No OTA command is sent.
//
// Limits of this tool (read before trusting a verdict)
// ----------------------------------------------------
// It runs on macOS. iOS behaviour (the "Join network?" prompt, background Wi-Fi joins, classic
// audio pairing UX) CANNOT be measured here; the Wi-Fi/A2DP probes measure the glasses' side and
// the macOS side only. Treat iOS as a separate, still-open measurement.

import CoreBluetooth
import CoreWLAN
import Foundation

// MARK: - Small shared utilities

/// Lock-protected mutable box. The CoreBluetooth callbacks (taps) run on `bleQueue` while the
/// probes run on a Swift-concurrency thread, so any state shared between them goes through here.
final class Locked<T> {
    private var value: T
    private let lock = NSLock()
    init(_ initial: T) { value = initial }

    /// Runs `body` with exclusive access to the wrapped value.
    @discardableResult
    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// One notification captured by a tap, with its arrival time in system-uptime seconds.
struct TapEvent {
    let t: TimeInterval
    let uuid: CBUUID
    let bytes: [UInt8]
}

/// Decodes a command-channel frame (glasses -> app, SOF 0xAC 0x55) WITHOUT printing anything.
/// `parseBleFrame` logs on every malformed frame, which would flood the console during a
/// 40-packets/second audio stream, so the probes use this quiet variant instead.
/// - Returns: the command id and payload, or nil if the bytes are not a well-formed frame.
func decodeCommandFrame(_ bytes: [UInt8]) -> (cmd: UInt8, payload: [UInt8])? {
    guard bytes.count >= 6, bytes[0] == 0xAC, bytes[1] == 0x55 else { return nil }
    return (bytes[4], Array(bytes[5..<(bytes.count - 1)]))
}

func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}

/// Reads a numeric environment variable, falling back to `fallback` when unset or unparsable.
func envDouble(_ name: String, _ fallback: Double) -> Double {
    ProcessInfo.processInfo.environment[name].flatMap(Double.init) ?? fallback
}

/// JSON-safe wrapper: JSONSerialization rejects Optionals and non-finite doubles.
func jsonValue(_ value: Any?) -> Any {
    guard let value = value else { return NSNull() }
    if let d = value as? Double, !d.isFinite { return NSNull() }
    return value
}

/// Descriptive statistics used in every report (seconds or any other unit — the caller decides).
enum Stats {
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let index = min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))
        return sorted[index]
    }

    static func summary(_ values: [Double]) -> [String: Any] {
        guard !values.isEmpty else { return ["count": 0] }
        return [
            "count": values.count,
            "min": jsonValue(values.min()),
            "median": jsonValue(percentile(values, 0.5)),
            "p95": jsonValue(percentile(values, 0.95)),
            "max": jsonValue(values.max()),
        ]
    }
}

/// Outcome of a probe's criterion. `fail` means "blocker confirmed", `inconclusive` means the
/// measurement itself could not be taken (so it must NOT be read as a pass).
enum BlockerStatus: Int {
    case pass = 0, warn = 1, inconclusive = 2, fail = 3
    var label: String {
        switch self {
        case .pass: return "PASS"
        case .warn: return "WARN"
        case .inconclusive: return "INCONCLUSIVE"
        case .fail: return "FAIL"
        }
    }
}

/// Accumulates metrics, notes and verdicts for one probe and persists them as JSON.
final class BlockerReport {
    let probe: String
    let risk: String
    private var data: [String: Any] = [:]
    private var notes: [String] = []
    private var verdicts: [(status: BlockerStatus, detail: String)] = []

    /// Overall status of the most recently finished report. The test runner only receives a Bool
    /// per probe (PASS/WARN = true), which would print INCONCLUSIVE as "FAILED"; it reads this to
    /// show the real outcome. Reset it to nil before running a probe.
    static var lastOverall: BlockerStatus?

    init(probe: String, risk: String) {
        self.probe = probe
        self.risk = risk
    }

    func set(_ key: String, _ value: Any?) { data[key] = jsonValue(value) }

    func note(_ text: String) {
        notes.append(text)
        print("[\(probe)] \(text)")
    }

    func verdict(_ status: BlockerStatus, _ detail: String) {
        verdicts.append((status, detail))
        print("[\(probe)] \(status.label): \(detail)")
    }

    /// True once any verdict was recorded. Probes use `!hasVerdicts` to add their final PASS: testing
    /// `overall == .inconclusive` instead (as the first versions did) also fired when an explicit
    /// INCONCLUSIVE verdict existed, printing a misleading "PASS" next to it.
    var hasVerdicts: Bool { !verdicts.isEmpty }

    /// The worst verdict wins; a probe with no verdict at all is inconclusive.
    var overall: BlockerStatus {
        verdicts.map { $0.status }.max(by: { $0.rawValue < $1.rawValue }) ?? .inconclusive
    }

    /// Prints the summary, writes `blocker_reports/<probe>_<timestamp>.json` and returns whether the
    /// probe should count as a success in the test runner (PASS or WARN).
    @discardableResult
    func finish() -> Bool {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var payload = data
        payload["probe"] = probe
        payload["risk"] = risk
        payload["timestamp"] = stamp
        payload["unitLabel"] = jsonValue(ProcessInfo.processInfo.environment["E09_UNIT_LABEL"])
        payload["overall"] = overall.label
        payload["notes"] = notes
        payload["verdicts"] = verdicts.map { ["status": $0.status.label, "detail": $0.detail] }

        let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("blocker_reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(probe)_\(stamp.replacingOccurrences(of: ":", with: "-")).json")
        if let json = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: file)
            print("[\(probe)] report written to \(file.path)")
        } else {
            print("[\(probe)] ⚠️ could not serialize the report to JSON")
        }
        print("[\(probe)] ===== \(risk) overall: \(overall.label) =====")
        BlockerReport.lastOverall = overall
        return overall == .pass || overall == .warn
    }
}

/// A photo rebuilt without the chunks the glasses sent twice.
struct RepairedPhoto {
    var data: Data
    /// Number of duplicate chunks dropped.
    var removedChunks: Int
}

/// Removes the block of bytes that the glasses re-sent, using the size announced in PHOTO_START as
/// arbiter.
///
/// Field finding (Nov 2026, E09): in about a quarter of BLE captures (8 of 32 compared) the
/// received total is exactly `announced + 500`, and the image holds a duplicated 500-byte block
/// (sometimes the very first one, the JPEG header). The firmware re-sent data and kept counting.
///
/// The repair deliberately knows nothing about chunk boundaries or declared offsets, because both
/// guesses were wrong before: a first version looked for a chunk identical to the previous one and
/// then required contiguous offsets, and did nothing on real captures (the real chunk size is
/// unknown; if chunks are smaller than 500 bytes the firmware re-sent a WINDOW of several chunks).
/// It works on the concatenated payloads in arrival order: the excess is `received - announced`,
/// and the duplicate is a block of exactly that length that is immediately repeated. Dropping one
/// copy must give the announced size (by construction) AND pass `validate` (by default a properly
/// terminated JPEG).
///
/// It returns nil (leave the data as received) when there is no excess; when no immediately repeated
/// block of that length exists; when several different repairs would pass validation (for example a
/// flat image region that also repeats: guessing could remove genuine data); or when the repaired
/// data fails validation.
///
/// - Parameters:
///   - chunks: PHOTO_TRANS chunks in arrival order (declared offset, payload). Only the payloads and
///     their order are used.
///   - announcedSize: total JPEG size from PHOTO_START.
///   - validate: final sanity check on the rebuilt bytes.
func rebuildPhotoDroppingDuplicateChunks(
    chunks: [(offset: Int, data: [UInt8])], announcedSize: Int,
    validate: (Data) -> Bool = jpegIsTerminated
) -> RepairedPhoto? {
    let stream = chunks.flatMap { $0.data }
    let excess = stream.count - announcedSize
    guard excess > 0, excess * 2 <= stream.count else { return nil }

    var repairs = Set<Data>()
    var position = 0
    while position + 2 * excess <= stream.count {
        // elementsEqual stops at the first difference, so the scan is cheap on real image data.
        if stream[position..<position + excess].elementsEqual(stream[position + excess..<position + 2 * excess]) {
            var rebuilt = Data(capacity: announcedSize)
            rebuilt.append(contentsOf: stream[0..<position])
            rebuilt.append(contentsOf: stream[(position + excess)...])      // drop the first copy
            if rebuilt.count == announcedSize, validate(rebuilt) { repairs.insert(rebuilt) }
        }
        position += 1
    }
    // Several positions can give the SAME bytes (a run of identical data): that is not ambiguity.
    guard repairs.count == 1, let repaired = repairs.first else { return nil }
    let typicalChunk = max(1, chunks.first?.data.count ?? excess)
    return RepairedPhoto(data: repaired, removedChunks: max(1, excess / typicalChunk))
}

/// Result of `analyzeGestureMatrix`.
struct GestureAnalysis {
    /// Signatures seen while the operator did nothing (subtracted from every gesture).
    var noise: Set<String>
    /// Gestures that produced no signature at all, sorted.
    var invisible: [String]
    /// Gestures whose only signal is a lone BATTERY_PUSH (not counted as observable), sorted.
    var weak: [String]
    /// Gesture -> its strong signature set.
    var observable: [String: Set<String>]
    /// Groups of gestures with identical signatures (a driver cannot tell them apart).
    var collisions: [[String]]
    /// Swipe directions whose reported volume flag contradicts the configured assignment.
    var directionMismatches: [String]
    /// Number of distinct strong signatures.
    var distinctSignatureCount: Int
}

/// Classifies a gesture -> (signature -> count) matrix, where the "control" row is a window with
/// no gesture. Pure and deterministic so it can be unit-tested with recorded field data.
///
/// - Parameters:
///   - matrix: row per gesture id ("control", "click", "swipeForward", …).
///   - assignments: configured action per gesture ("swipeForward": "volumeDown", …).
func analyzeGestureMatrix(_ matrix: [String: [String: Int]], assignments: [String: String]) -> GestureAnalysis {
    let noise = Set((matrix["control"] ?? [:]).keys)
    // A lone BATTERY_PUSH is weak evidence: in the Nov 2026 field run nod and shake each produced
    // exactly one BATTERY_PUSH and nothing else, which is also what an idle link can emit.
    let weakTypes: Set<String> = ["BATTERY_PUSH"]
    var invisible: [String] = [], weak: [String] = [], observable: [String: Set<String>] = [:]
    for (step, counts) in matrix where step != "control" {
        let signal = Set(counts.keys).subtracting(noise)
        let strong = signal.subtracting(weakTypes)
        if signal.isEmpty { invisible.append(step) }
        else if strong.isEmpty { weak.append(step) }
        else { observable[step] = strong }
    }
    // Direction sanity check: swipes are assigned to volume up/down, so the ACTION_SYNC flag should
    // match. A mismatch means the operator's "forward" is the glasses' "backward", or the readback
    // labels are swapped (PARAM_ACTION_VOLUME_SMALL/BIG may not mean down/up).
    var mismatches: [String] = []
    for step in ["swipeForward", "swipeBackward"] {
        guard let assigned = assignments[step], let seen = matrix[step] else { continue }
        // Compare by event count, not presence: a swipe's return motion can emit one stray event of
        // the opposite direction (field run 2: swipe forward gave isVolumeUp ×3 and isVolumeDown ×1).
        let ups = seen.filter { $0.key.contains("isVolumeUp") }.values.reduce(0, +)
        let downs = seen.filter { $0.key.contains("isVolumeDown") }.values.reduce(0, +)
        if (assigned == "volumeDown" && ups > downs) || (assigned == "volumeUp" && downs > ups) {
            mismatches.append("\(step): assigned \(assigned) but the glasses mostly reported \(ups > downs ? "isVolumeUp" : "isVolumeDown") (\(ups) up, \(downs) down)")
        }
    }
    let grouped = Dictionary(grouping: observable.keys, by: { observable[$0]!.sorted().joined(separator: "|") })
    let collisions = grouped.values.filter { $0.count > 1 }.map { $0.sorted() }.sorted { $0.joined() < $1.joined() }
    return GestureAnalysis(
        noise: noise, invisible: invisible.sorted(), weak: weak.sorted(), observable: observable,
        collisions: collisions, directionMismatches: mismatches.sorted(),
        distinctSignatureCount: Set(observable.values.map { $0.sorted().joined(separator: "|") }).count)
}

/// Parses the output of `osascript -e 'get volume settings'`, e.g.
/// `output volume:53, input volume:75, alert volume:100, output muted:false`.
/// Returns nils for fields that are absent or "missing value" (then no check is applied).
func parseVolumeSettings(_ text: String) -> (volume: Int?, muted: Bool?) {
    var volume: Int?, muted: Bool?
    for part in text.split(separator: ",") {
        let pair = part.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard pair.count == 2 else { continue }
        if pair[0] == "output volume" { volume = Int(pair[1]) }
        if pair[0] == "output muted" { muted = (pair[1] == "true") }
    }
    return (volume, muted)
}

/// True when `data` starts with the JPEG SOI marker (FF D8) and, ignoring trailing zero padding
/// (the glasses append a few 0x00 bytes), ends with the EOI marker (FF D9). Catches truncated or
/// over-long BLE reassemblies without an image library.
func jpegIsTerminated(_ data: Data) -> Bool {
    guard data.count >= 4, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xD8 else { return false }
    var end = data.endIndex
    while end > data.startIndex, data[end - 1] == 0x00 { end -= 1 }
    return end - data.startIndex >= 2 && data[end - 2] == 0xFF && data[end - 1] == 0xD9
}

/// Reads the dimensions of a JPEG from its SOFn marker (needed to confirm the 320x180 BLE preview
/// versus the 3200x2400 Wi-Fi original without an image library).
func jpegDimensions(_ data: Data) -> (width: Int, height: Int)? {
    let b = [UInt8](data)
    guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return nil }
    var i = 2
    while i + 9 < b.count {
        guard b[i] == 0xFF else { i += 1; continue }
        let marker = b[i + 1]
        if marker == 0xFF { i += 1; continue }
        if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { i += 2; continue }
        let length = (Int(b[i + 2]) << 8) | Int(b[i + 3])
        // SOF0..SOF15 except DHT (C4), JPG (C8) and DAC (CC) carry the frame size.
        if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
            let height = (Int(b[i + 5]) << 8) | Int(b[i + 6])
            let width = (Int(b[i + 7]) << 8) | Int(b[i + 8])
            return (width, height)
        }
        i += 2 + length
    }
    return nil
}

// MARK: - Registration

extension BleProbe {

    /// Opt-in probes; the risk ids (R1...) in their names are listed in README-MentraOS-integration.md §7.
    static let blockerTests: [(swiftName: String, displayName: String, description: String)] = [
        ("probeBlockerIdentity", "Blocker R1: identity fingerprint",
         "Capture advertisement data, GATT layout, PID/VID, battery cross-check; propose a fail-closed scan matcher"),
        ("probeBlockerMicSoak", "Blocker R2: mic stream soak",
         "Hold the BLE Opus stream (E09_SOAK_SECONDS, default 300; use 3600 for the real test); measure rate, gaps, stalls, decode errors, battery"),
        ("probeBlockerPhotoBle", "Blocker R3a: BLE photo latency",
         "N captures (E09_PHOTO_ITERATIONS, default 5) with ack/start/end timestamps, throughput and JPEG size"),
        ("probeBlockerPhotoWifi", "Blocker R3b: Wi-Fi photo pipeline",
         "Open AP -> join -> HTTP ready -> capture while AP is up -> new file appears -> download -> Wi-Fi/internet recovery (never deletes media)"),
        ("probeBlockerGestures", "Blocker R6: gesture observability",
         "Guided one-gesture-at-a-time windows (+ nod/shake/wear) producing a gesture -> BLE signature matrix"),
        ("probeBlockerA2dpCoexistence", "Blocker R8: A2DP vs BLE transfers",
         "Photo transfer and mic stream while audio plays to the glasses over classic A2DP (cf. MentraOS issue #1233)"),
        ("probeBlockerRtsp", "Blocker R12: RTSP time-to-first-frame",
         "Time to first frame, fps and BLE responsiveness while the RTSP preview runs (needs ffmpeg)"),
    ]

    // MARK: Command helpers

    /// Writes one command frame on the command-write characteristic.
    /// - Returns: false if the characteristic is missing or not writable.
    @discardableResult
    func sendFrame(_ cmd: UInt8, _ payload: [UInt8]? = nil) -> Bool {
        guard let peripheral = connectingPeripheral, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else { return false }
        peripheral.writeValue(buildBleFrame(commandId: cmd, payload: payload), for: characteristic, type: .withResponse)
        return true
    }

    /// Sends `cmd` and waits for the first notification whose command id is `expect` (default: the
    /// same id, as for the many same-id request/response pairs in this protocol).
    ///
    /// Implemented with a tap rather than `responseSemaphore` so it can run while a probe is also
    /// recording a continuous stream (e.g. a battery query in the middle of the mic soak) without
    /// stealing that probe's notifications.
    /// - Returns: payload and latency in seconds, or nil on timeout / write failure.
    func queryCommand(_ cmd: UInt8, payload: [UInt8]? = nil, expect: UInt8? = nil,
                      timeout: TimeInterval = 5) -> (payload: [UInt8], latency: TimeInterval)? {
        drainStaleResponseSignal()
        let wanted = expect ?? cmd
        let semaphore = DispatchSemaphore(value: 0)
        let result = Locked<(payload: [UInt8], t: TimeInterval)?>(nil)
        let token = addTap { characteristic, value, t in
            guard characteristic.uuid == UUID_CMD_NOTIFY,
                  let frame = decodeCommandFrame([UInt8](value)), frame.cmd == wanted else { return }
            let isFirst = result.with { current -> Bool in
                if current != nil { return false }
                current = (frame.payload, t)
                return true
            }
            if isFirst { semaphore.signal() }
        }
        defer { removeTap(token) }

        let sentAt = ProcessInfo.processInfo.systemUptime
        guard sendFrame(cmd, payload) else { return nil }
        guard semaphore.wait(timeout: .now() + timeout) == .success,
              let captured = result.with({ $0 }) else { return nil }
        return (captured.payload, captured.t - sentAt)
    }

    /// Decodes a GET_BATTERY (0x17) response: BCD-by-nibble percentage + charging flag.
    func decodeBattery(_ payload: [UInt8]) -> (percent: Int, charging: Bool)? {
        guard payload.count >= 2 else { return nil }
        let percent = Int(payload[0] & 0x0F) * 10 + Int(payload[1] & 0x0F)
        return (percent, payload.count >= 3 && payload[2] == 1)
    }

    /// Interactive yes/no question. Returns nil when the answer is neither.
    func askYesNo(_ question: String) -> Bool? {
        print("\(question) [y/n]: ", terminator: "")
        switch readLine()?.trimmingCharacters(in: .whitespaces).lowercased() {
        case "y", "yes": return true
        case "n", "no": return false
        default: return nil
        }
    }

    // MARK: Timed BLE photo capture

    /// Timestamps (system uptime, seconds) of one BLE photo capture.
    struct PhotoTiming {
        var wrote: TimeInterval = 0
        var ack: TimeInterval?
        var start: TimeInterval?
        var end: TimeInterval?
        var thumbnailCountPush: TimeInterval?
        var chunks = 0
        var bytes = 0
        var announcedBytes: Int?
        var complete = false
        var width: Int?
        var height: Int?
        var jpeg: Data?
        /// Chunks the glasses re-sent that were removed to restore the announced size.
        var duplicateChunksRemoved = 0
        /// One line per received chunk: index, declared offset, payload length, first 4 payload bytes.
        /// Written to a file when an anomaly remains, so a pattern the repair did not expect can be seen.
        var chunkTrace = ""
    }

    /// Takes one high-quality photo and times each phase of the BLE preview transfer.
    ///
    /// Reuses the same arming protocol as `validateTakePhoto` (flags are set BEFORE the write so a
    /// fast PHOTO_START cannot be missed) and lets the legacy reassembly code in
    /// `didUpdateValueFor` build the JPEG, while a tap provides the timestamps.
    func captureBlePhotoTimed(timeout: TimeInterval = 20) -> PhotoTiming {
        var timing = PhotoTiming()
        guard connectingPeripheral != nil, cmdWriteCharacteristic != nil else { return timing }

        while photoSemaphore.wait(timeout: .now()) == .success {}   // drop a stale PHOTO_END signal
        photoBuffer = Data()
        expectedPhotoSize = nil
        photoChunks = []
        photoDuplicateChunksRemoved = 0
        photoTransferComplete = false
        isCapturingPhoto = true

        let marks = Locked<PhotoTiming>(PhotoTiming())
        let token = addTap { [unowned self] characteristic, value, t in
            if characteristic.uuid == UUID_CMD_NOTIFY, let frame = decodeCommandFrame([UInt8](value)) {
                if frame.cmd == CMD_TAKE_PHOTO { marks.with { if $0.ack == nil { $0.ack = t } } }
                if frame.cmd == 0x42 { marks.with { if $0.thumbnailCountPush == nil { $0.thumbnailCountPush = t } } }
            } else if characteristic.uuid == UUID_PHOTO_NOTIFY, let (cmd, _) = self.parseFileFrame(data: value) {
                marks.with {
                    switch cmd {
                    case CMD_PHOTO_START: if $0.start == nil { $0.start = t }
                    case CMD_PHOTO_TRANS: $0.chunks += 1
                    case CMD_PHOTO_END: $0.end = t
                    default: break
                    }
                }
            }
        }

        let wroteAt = ProcessInfo.processInfo.systemUptime
        sendFrame(CMD_TAKE_PHOTO, [PARAM_TAKE_PHOTO_HIGH_QUALITY])
        _ = photoSemaphore.wait(timeout: .now() + timeout)
        isCapturingPhoto = false
        removeTap(token)

        timing = marks.with { $0 }
        timing.wrote = wroteAt
        timing.bytes = photoBuffer.count
        timing.announcedBytes = expectedPhotoSize
        timing.complete = photoTransferComplete
        timing.duplicateChunksRemoved = photoDuplicateChunksRemoved
        timing.chunkTrace = photoChunks.enumerated().map { index, chunk in
            "\(index) offset=\(chunk.offset) length=\(chunk.data.count) head=\(chunk.data.prefix(4).map { String(format: "%02x", $0) }.joined())"
        }.joined(separator: "\n")
        if timing.complete, let dims = jpegDimensions(photoBuffer) {
            timing.width = dims.width
            timing.height = dims.height
            timing.jpeg = photoBuffer
        }
        drainStaleResponseSignal()
        return timing
    }

    // MARK: curl wrapper with timing

    struct CurlResult {
        let ok: Bool
        let httpCode: Int
        let seconds: Double
        let bytes: Int
        let bytesPerSecond: Double
        let body: Data?
    }

    /// Fetches `url` with curl and returns HTTP status, total time and transfer speed.
    /// `-f` is deliberately NOT used so a 4xx/5xx still yields a status code to report.
    func curlTimed(_ url: String, outputPath: String? = nil, timeout: TimeInterval = 20) -> CurlResult {
        let target = outputPath ?? NSTemporaryDirectory() + "e09_blocker_\(UUID().uuidString).tmp"
        defer { if outputPath == nil { try? FileManager.default.removeItem(atPath: target) } }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-s", "--max-time", String(Int(timeout)), "-o", target,
                             "-w", "%{http_code} %{time_total} %{size_download} %{speed_download}", url]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch {
            return CurlResult(ok: false, httpCode: 0, seconds: 0, bytes: 0, bytesPerSecond: 0, body: nil)
        }
        process.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let parts = text.split(separator: " ")
        let code = parts.count > 0 ? Int(parts[0]) ?? 0 : 0
        let seconds = parts.count > 1 ? Double(parts[1]) ?? 0 : 0
        let bytes = parts.count > 2 ? Int(parts[2]) ?? 0 : 0
        let speed = parts.count > 3 ? Double(parts[3]) ?? 0 : 0
        let body = FileManager.default.contents(atPath: target)
        return CurlResult(ok: process.terminationStatus == 0 && (200..<300).contains(code),
                          httpCode: code, seconds: seconds, bytes: bytes, bytesPerSecond: speed, body: body)
    }

    // MARK: Glasses Wi-Fi AP helpers (shared by the Wi-Fi and RTSP probes)

    static let glassesBaseURL = "http://192.168.169.1/"

    /// What happened after one `TAKE_PHOTO` of a given style.
    struct PhotoStyleShot {
        /// Wall-clock time at which the command was sent (to compare with the file names, which are
        /// the glasses' own clock).
        var triggeredAt = Date()
        var ackSeconds: Double?
        /// Seconds until the glasses pushed the thumbnail count (a new file was saved), if they did.
        var countPushSeconds: Double?
        var countPushPayloadHex: String?
        /// Notifications seen on the photo characteristic (AA15), i.e. a BLE preview transfer.
        var previewFrames = 0
    }

    /// Sends `TAKE_PHOTO` with `style` (`0x30` thumbnail/stored, `0x31` high-quality/AI) and records the
    /// ack, the thumbnail-count push and whether a BLE preview follows.
    ///
    /// Why two styles matter (from the decompiled app): the home-screen button and the voice command
    /// "take_photo" use `TAKE_PHOTO_THUMBNAIL` (0x30), the AI photo recognition uses
    /// `TAKE_PHOTO_HIGH_QUALITY` (0x31). The BLE preview path this tool measured since the start is 0x31
    /// and does NOT appear to save a gallery file; the physical button's short press looks like 0x30
    /// (ack + `isTakePhoto` + count push).
    func takePhotoStyle(_ style: UInt8, waitForCountPush: TimeInterval = 10) -> PhotoStyleShot {
        let marks = Locked<(ack: TimeInterval?, push: TimeInterval?, hex: String?, frames: Int)>((nil, nil, nil, 0))
        let token = addTap { characteristic, value, t in
            if characteristic.uuid == UUID_CMD_NOTIFY, let frame = decodeCommandFrame([UInt8](value)) {
                if frame.cmd == CMD_TAKE_PHOTO { marks.with { if $0.ack == nil { $0.ack = t } } }
                if frame.cmd == CMD_APP_RECEIVE_THUMBNAIL_COUNT {
                    marks.with {
                        if $0.push == nil {
                            $0.push = t
                            $0.hex = frame.payload.map { String(format: "%02x", $0) }.joined()
                        }
                    }
                }
            } else if characteristic.uuid == UUID_PHOTO_NOTIFY {
                marks.with { $0.frames += 1 }
            }
        }
        var shot = PhotoStyleShot()
        let wrote = ProcessInfo.processInfo.systemUptime
        shot.triggeredAt = Date()
        sendFrame(CMD_TAKE_PHOTO, [style])
        while ProcessInfo.processInfo.systemUptime - wrote < waitForCountPush {
            if marks.with({ $0.push }) != nil { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        Thread.sleep(forTimeInterval: 0.5)          // let trailing frames arrive
        removeTap(token)
        let seen = marks.with { $0 }
        shot.ackSeconds = seen.ack.map { $0 - wrote }
        shot.countPushSeconds = seen.push.map { $0 - wrote }
        shot.countPushPayloadHex = seen.hex
        shot.previewFrames = seen.frames
        return shot
    }

    /// Thumbnail count as the glasses report it (raw payload hex; the format is not decoded yet).
    func thumbnailCountHex() -> String? {
        queryCommand(CMD_APP_PULL_THUMBNAIL_COUNT, payload: [0x00], expect: CMD_APP_RECEIVE_THUMBNAIL_COUNT, timeout: 3)?
            .payload.map { String(format: "%02x", $0) }.joined()
    }

    /// Date encoded in a glasses file name such as `EVENT/20261129181037739.jpg`
    /// (yyyyMMddHHmmss + milliseconds, in the glasses' local clock, read here in this Mac's time zone).
    func glassesFileDate(_ name: String) -> Date? {
        let base = (name as NSString).lastPathComponent
        let digits = base.prefix(14)
        guard digits.count == 14, digits.allSatisfy({ $0.isNumber }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.date(from: String(digits))
    }

    /// Opens the glasses' access point (OPEN_WIFI or APP_LIVE) and joins it with CoreWLAN.
    /// Records the three delays a product would care about: command -> SSID, join duration, and
    /// total time until the AP is joined.
    /// - Returns: the SSID and the uptime at which the open command was issued, or nil on failure.
    func openAndJoinGlassesAp(report: BlockerReport, openCommand: UInt8, openParam: UInt8,
                              prefix: String) -> (ssid: String, openedAt: TimeInterval, joinSeconds: Double)? {
        let openedAt = ProcessInfo.processInfo.systemUptime
        guard let reply = queryCommand(openCommand, payload: [openParam], expect: CMD_APP_RECEIVE_WIFI_INFO, timeout: 10) else {
            report.verdict(.inconclusive, "\(prefix): no APP_RECEIVE_WIFI_INFO (SSID) within 10 s of the open command")
            return nil
        }
        var raw = reply.payload
        while raw.last == 0 { raw.removeLast() }
        let ssid = String(bytes: raw, encoding: .utf8) ?? ""
        report.set("\(prefix)_commandToSsidSeconds", reply.latency)
        report.set("\(prefix)_ssid", ssid)
        report.note("\(prefix): AP SSID \"\(ssid)\" announced after \(String(format: "%.2f", reply.latency)) s")

        let joinStart = ProcessInfo.processInfo.systemUptime
        let join = WifiAutoJoiner.join(ssid: ssid, password: "12345678")
        let joinSeconds = ProcessInfo.processInfo.systemUptime - joinStart
        report.set("\(prefix)_joinSeconds", joinSeconds)
        report.set("\(prefix)_joinSuccess", join.success)
        report.set("\(prefix)_joinMessage", join.message)
        guard join.success else {
            report.verdict(.inconclusive, "\(prefix): could not join the AP (\(join.message)). " +
                           "Run through the .app bundle (Scripts/make-app-bundle.sh) so Location Services can be granted.")
            return nil
        }
        report.note("\(prefix): joined in \(String(format: "%.1f", joinSeconds)) s")
        return (ssid, openedAt, joinSeconds)
    }

    /// Leaves the glasses' AP and measures how long the Mac needs to get its previous network and
    /// internet back. This is the macOS analogue of "the phone loses its internet while it talks to
    /// the glasses" (it does NOT model the iOS join prompt, which cannot be measured here).
    func measureWifiRecovery(report: BlockerReport, previousSSID: String?, prefix: String) {
        let interface = CWWiFiClient.shared().interface()
        interface?.disassociate()
        let start = ProcessInfo.processInfo.systemUptime
        var ssidBack: Double?
        var internetBack: Double?
        while ProcessInfo.processInfo.systemUptime - start < 90 {
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if ssidBack == nil, let previous = previousSSID, interface?.ssid() == previous { ssidBack = elapsed }
            if internetBack == nil,
               curlTimed("http://captive.apple.com/hotspot-detect.html", timeout: 3).ok { internetBack = elapsed }
            if internetBack != nil && (ssidBack != nil || previousSSID == nil) { break }
            Thread.sleep(forTimeInterval: 1)
        }
        report.set("\(prefix)_previousSsidRestoredSeconds", ssidBack)
        report.set("\(prefix)_internetRestoredSeconds", internetBack)
        report.note("\(prefix): previous Wi-Fi restored after \(ssidBack.map { String(format: "%.0f s", $0) } ?? "never (90 s)"), " +
                    "internet after \(internetBack.map { String(format: "%.0f s", $0) } ?? "never (90 s)")")
    }

    // MARK: - R1: identity fingerprint

    /// R1 — "how do we reliably recognise these glasses at scan time?"
    ///
    /// The protocol spec documents neither a name prefix nor an advertised service filter, and the
    /// existing tools scan unfiltered and match by name substring. MentraOS's own policy for new
    /// hardware is to FAIL CLOSED on unknown identifiers (glasses-compatibility.md, AR99), so a
    /// concrete, stable discriminator is required before a driver can ship.
    ///
    /// Run it on several units/firmware versions with a different `E09_UNIT_LABEL` each time and
    /// diff the JSON reports: only a field that is identical across units and absent from other
    /// BLE devices is a usable matcher.
    func probeBlockerIdentity() async -> Bool {
        let report = BlockerReport(probe: "identity", risk: "R1")
        guard let peripheral = connectingPeripheral else {
            report.verdict(.inconclusive, "no connected peripheral")
            return report.finish()
        }

        // 1. What the glasses advertise (captured during the scan that led to this connection).
        var advertisesAA12 = false
        var hasAdvertisedName = false
        var hasManufacturerData = false
        if let adv = matchedAdvertisement {
            let services = (adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []
            let manufacturer = (adv[CBAdvertisementDataManufacturerDataKey] as? Data).map { hexString([UInt8]($0)) } ?? ""
            let serviceData = (adv[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?
                .map { "\($0.key.uuidString)=\(hexString([UInt8]($0.value)))" } ?? []
            let localName = adv[CBAdvertisementDataLocalNameKey] as? String
            advertisesAA12 = services.contains { $0.lowercased().contains("aa12") }
            hasAdvertisedName = !(localName ?? peripheral.name ?? "").isEmpty
            hasManufacturerData = !manufacturer.isEmpty
            report.set("advertisement", [
                "localName": jsonValue(localName),
                "peripheralName": jsonValue(peripheral.name),
                "advertisedServices": services,
                "manufacturerDataHex": manufacturer,
                "serviceData": serviceData,
                "txPower": jsonValue((adv[CBAdvertisementDataTxPowerLevelKey] as? NSNumber)?.intValue),
                "isConnectable": jsonValue((adv[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue),
                "rssi": jsonValue(matchedRssi),
            ] as [String: Any])
        } else {
            report.note("no advertisement data was captured (connection did not come from this scan)")
        }

        // 2. GATT layout actually exposed after connection.
        func propertyNames(_ p: CBCharacteristicProperties) -> [String] {
            var names: [String] = []
            if p.contains(.read) { names.append("read") }
            if p.contains(.write) { names.append("write") }
            if p.contains(.writeWithoutResponse) { names.append("writeWithoutResponse") }
            if p.contains(.notify) { names.append("notify") }
            if p.contains(.indicate) { names.append("indicate") }
            return names
        }
        var gatt: [[String: Any]] = []
        for service in peripheral.services ?? [] {
            gatt.append(["service": service.uuid.uuidString,
                         "characteristics": (service.characteristics ?? []).map {
                             ["uuid": $0.uuid.uuidString, "properties": propertyNames($0.properties)] as [String: Any]
                         }])
        }
        report.set("gatt", gatt)
        let hasAA12Service = (peripheral.services ?? []).contains { $0.uuid == UUID_SERVICE }
        report.set("hasAA12Service", hasAA12Service)

        // 3. Protocol-level identity: PID/VID, firmware versions, capability bitmask.
        if let pidVid = queryCommand(CMD_CUSTOMER_PID_VID) {
            func text(_ slice: ArraySlice<UInt8>) -> String {
                String(bytes: slice.filter { $0 != 0 }, encoding: .utf8) ?? ""
            }
            let p = pidVid.payload
            report.set("pidVidRawHex", hexString(p))
            if p.count >= 8 {
                report.set("project", text(p[0..<4]))
                report.set("customer", text(p[4..<8]))
            }
        } else {
            report.note("CUSTOMER_PID_VID (0x64) got no answer")
        }
        if let info = queryCommand(CMD_GET_DEVICE_INFO), info.payload.count >= 7 {
            let b = info.payload
            report.set("btVersion", "\(b[0]).\(b[1]).\(b[2])")
            report.set("ispVersion", "\(b[3]).\(b[4]).\(b[5])")
            report.set("deviceVersion", Int(b[6]))
        }
        if let caps = queryCommand(CMD_GET_SUPPORT_FUNCTION), caps.payload.count >= 4 {
            let mask = caps.payload.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            report.set("capabilityMask", String(format: "0x%08X", mask))
        }

        // 4. Battery cross-check: the standard Battery Service (0x180F) should agree with the
        // proprietary command; a mismatch would mean one of the two decoders is wrong.
        var standardBattery: Int?
        if let characteristic = (peripheral.services ?? []).first(where: { $0.uuid == CBUUID(string: "180F") })?
            .characteristics?.first(where: { $0.uuid == CBUUID(string: "2A19") }) {
            let semaphore = DispatchSemaphore(value: 0)
            let captured = Locked<Int?>(nil)
            let token = addTap { c, value, _ in
                guard c.uuid == characteristic.uuid, let first = value.first else { return }
                captured.with { $0 = Int(first) }
                semaphore.signal()
            }
            peripheral.readValue(for: characteristic)
            _ = semaphore.wait(timeout: .now() + 3)
            removeTap(token)
            standardBattery = captured.with { $0 }
        }
        let proprietaryBattery = queryCommand(CMD_GET_BATTERY, payload: [PARAM_BATTERY_CAPACITY])
            .flatMap { decodeBattery($0.payload)?.percent }
        report.set("batteryStandardService", standardBattery)
        report.set("batteryProprietary", proprietaryBattery)
        if let a = standardBattery, let b = proprietaryBattery, abs(a - b) > 5 {
            report.verdict(.warn, "battery mismatch: standard service \(a) % vs proprietary command \(b) %")
        }

        // 5. Verdict: which discriminator could a fail-closed matcher use?
        if advertisesAA12 {
            report.verdict(.pass, "service AA12 is advertised: a scan can filter on the service UUID (still verify on ≥3 units)")
        } else if hasAdvertisedName || hasManufacturerData {
            report.verdict(.warn, "AA12 is NOT advertised; only name/manufacturer data identify the device. " +
                           "A fail-closed matcher would need name prefix + a post-connect check of service AA12 and PID/VID. " +
                           "Compare reports from other units/firmware before choosing the prefix.")
        } else {
            report.verdict(.fail, "no usable advertised discriminator (no service UUID, name or manufacturer data)")
        }
        if !hasAA12Service {
            report.verdict(.fail, "connected device does not expose service AA12 — wrong device?")
        }
        report.note("single-unit evidence only: repeat with E09_UNIT_LABEL=<id> on other units and diff the reports")
        return report.finish()
    }

    // MARK: - R2: microphone stream soak

    private struct SoakData {
        var times: [TimeInterval] = []
        var payloadBytes = 0
        var decodeFailures = 0
        var markers: [String: Int] = [:]
        var lastPacket: TimeInterval?
    }

    /// R2 — "does the BLE Opus microphone stream survive for a realistic session?"
    ///
    /// MentraOS expects `setMicEnabled(true)` to deliver continuous audio until it is turned off,
    /// while the spec's longest observation is a 30 s safety timeout. This probe starts the stream
    /// with APP_START_VOICE_RECOGNITION (0x57), keeps it for `E09_SOAK_SECONDS` (default 300 s;
    /// use 3600 for the decisive run) and records: packets/s per second, inter-packet gaps, stalls
    /// (no packet for >5 s, with one automatic restart attempt each), Opus decode failures, firmware
    /// markers (0x97/0x99/ACTION_SYNC), link drops, and battery (start, every 10 min, end) with the
    /// latency of those commands WHILE the stream is running.
    ///
    /// Tip: disable the firmware wake word first (validateSetVoiceAssistantStatus toggles it) to
    /// check whether "Hi Luma" events interfere with the app-controlled stream.
    func probeBlockerMicSoak() async -> Bool {
        let report = BlockerReport(probe: "mic_soak", risk: "R2")
        guard let peripheral = connectingPeripheral else {
            report.verdict(.inconclusive, "no connected peripheral")
            return report.finish()
        }
        let duration = max(30, envDouble("E09_SOAK_SECONDS", 300))
        report.set("requestedSeconds", duration)
        if duration < 1800 {
            report.note("duration \(Int(duration)) s is a smoke test; set E09_SOAK_SECONDS=3600 for the decisive run")
        }

        let decoder = try? OpusDecoder(sampleRate: 16000, channelCount: 1)
        let state = Locked<SoakData>(SoakData())
        let token = addTap { characteristic, value, t in
            guard characteristic.uuid == UUID_CMD_NOTIFY, let frame = decodeCommandFrame([UInt8](value)) else { return }
            switch frame.cmd {
            case CMD_APP_RECEIVE_VOICE_DATA:
                var failed = false
                if let decoder = decoder {
                    do { _ = try decoder.decode(packet: frame.payload) } catch { failed = true }
                }
                state.with {
                    $0.times.append(t)
                    $0.payloadBytes += frame.payload.count
                    if failed { $0.decodeFailures += 1 }
                    $0.lastPacket = t
                }
            case CMD_WAKE_WORD_START: state.with { $0.markers["0x97 wake-word/photo-start", default: 0] += 1 }
            case CMD_VOICE_STREAM_END: state.with { $0.markers["0x99 voice-end/photo-end", default: 0] += 1 }
            case CMD_ACTION_SYNC: state.with { $0.markers["0x45 ACTION_SYNC", default: 0] += 1 }
            default: state.with { $0.markers[String(format: "0x%02X other", frame.cmd), default: 0] += 1 }
            }
        }
        defer { removeTap(token) }

        func batteryReading(_ label: String) -> [String: Any] {
            guard let reply = queryCommand(CMD_GET_BATTERY, payload: [PARAM_BATTERY_CAPACITY], timeout: 5),
                  let battery = decodeBattery(reply.payload) else {
                return ["label": label, "answered": false]
            }
            return ["label": label, "answered": true, "percent": battery.percent,
                    "charging": battery.charging, "latencySeconds": reply.latency]
        }

        var batteryReadings: [[String: Any]] = [batteryReading("before-stream")]
        let startedAt = ProcessInfo.processInfo.systemUptime
        sendFrame(CMD_APP_START_VOICE_RECOGNITION, [0x00])
        report.note("stream started; holding for \(Int(duration)) s (Ctrl-C aborts without a report)")

        var stalls: [Double] = []
        var restarts = 0
        var inStall = false
        var linkLost = false
        var nextBattery = startedAt + 600
        var nextStatus = startedAt + 60

        while ProcessInfo.processInfo.systemUptime - startedAt < duration {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let now = ProcessInfo.processInfo.systemUptime
            if peripheral.state != .connected { linkLost = true; break }

            let last = state.with { $0.lastPacket } ?? startedAt
            if now - last > 5 {
                if !inStall {
                    inStall = true
                    stalls.append(now - startedAt)
                    report.note("STALL at t=\(Int(now - startedAt)) s: no audio packet for 5 s — restarting the stream")
                    sendFrame(CMD_APP_START_VOICE_RECOGNITION, [0x00])
                    restarts += 1
                }
            } else {
                inStall = false
            }
            if now >= nextBattery {
                batteryReadings.append(batteryReading("t+\(Int(now - startedAt))s"))
                nextBattery += 600
            }
            if now >= nextStatus {
                let count = state.with { $0.times.count }
                print("[mic_soak] t=\(Int(now - startedAt)) s packets=\(count) stalls=\(stalls.count)")
                nextStatus += 60
            }
        }

        sendFrame(CMD_APP_STOP_VOICE_RECOGNITION, [0x00])
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let ranFor = ProcessInfo.processInfo.systemUptime - startedAt
        if !linkLost { batteryReadings.append(batteryReading("after-stream")) }

        // --- analysis ---
        let snapshot = state.with { $0 }
        let times = snapshot.times.sorted()
        var gaps: [Double] = []
        for i in 1..<max(1, times.count) { gaps.append(times[i] - times[i - 1]) }
        var perSecond = [Int](repeating: 0, count: Int(ranFor) + 2)
        for t in times {
            let bucket = Int(t - startedAt)
            if bucket >= 0 && bucket < perSecond.count { perSecond[bucket] += 1 }
        }
        // Steady state: ignore the first and last 2 s (ramp-up / stop).
        let steady = perSecond.count > 6 ? Array(perSecond[2..<(perSecond.count - 3)]).map(Double.init) : perSecond.map(Double.init)

        report.set("ranSeconds", ranFor)
        report.set("packets", times.count)
        report.set("payloadBytes", snapshot.payloadBytes)
        report.set("packetsPerSecond", Stats.summary(steady))
        report.set("gapSeconds", Stats.summary(gaps))
        report.set("gapsOver250ms", gaps.filter { $0 > 0.25 }.count)
        report.set("gapsOver1s", gaps.filter { $0 > 1 }.count)
        report.set("stallsAtSeconds", stalls)
        report.set("restartAttempts", restarts)
        report.set("decodeFailures", snapshot.decodeFailures)
        report.set("firmwareMarkers", snapshot.markers)
        report.set("linkLost", linkLost)
        report.set("disconnectCount", disconnectUptimes.filter { $0 >= startedAt }.count)
        report.set("batteryReadings", batteryReadings)

        if let first = batteryReadings.first?["percent"] as? Int,
           let lastReading = batteryReadings.last(where: { ($0["answered"] as? Bool) == true }),
           let end = lastReading["percent"] as? Int, ranFor > 0 {
            let dropPerHour = Double(first - end) / ranFor * 3600
            report.set("batteryDropPercent", first - end)
            report.set("batteryDropPerHourExtrapolated", dropPerHour)
            if ranFor < 1200 { report.note("battery resolution is 1 %: extrapolation is meaningless under ~20 min") }
        }
        let unansweredDuringStream = batteryReadings.filter { ($0["answered"] as? Bool) == false }.count
        report.set("batteryQueriesUnanswered", unansweredDuringStream)

        if linkLost {
            report.verdict(.fail, "BLE link dropped during the stream (t≈\(Int(ranFor)) s)")
        } else if times.isEmpty {
            report.verdict(.fail, "0x57 did not start any audio stream")
        } else {
            if !stalls.isEmpty {
                report.verdict(restarts > 0 && (times.last ?? 0) - startedAt > (stalls.last ?? 0) + 5 ? .warn : .fail,
                               "firmware ended/stalled the stream \(stalls.count)× (first at t=\(Int(stalls[0])) s); " +
                               "MentraOS expects a continuous mic, so the driver would need auto-restart")
            }
            let medianPps = Stats.percentile(steady, 0.5) ?? 0
            // Measured on real hardware (Nov 2026): 49–51 packets/s, ~40 bytes each, i.e. one Opus
            // 20 ms frame per packet. The band is centred on 50; the older spec value (~40) was off.
            if !(40...60).contains(medianPps) {
                report.verdict(.warn, "steady rate \(medianPps) packets/s is outside the 40–60 band (50 expected: one 20 ms Opus frame per packet)")
            }
            if snapshot.decodeFailures > 0 {
                let ratio = Double(snapshot.decodeFailures) / Double(times.count)
                report.verdict(ratio > 0.01 ? .fail : .warn, "\(snapshot.decodeFailures) Opus decode failure(s) (\(String(format: "%.2f", ratio * 100)) %)")
            }
            if (gaps.max() ?? 0) > 1 {
                report.verdict(.warn, "longest inter-packet gap \(String(format: "%.2f", gaps.max() ?? 0)) s")
            }
            if unansweredDuringStream > 0 {
                report.verdict(.warn, "\(unansweredDuringStream) battery query(ies) unanswered while streaming: command channel may starve during audio")
            }
            if ranFor < duration - 5 {
                report.verdict(.warn, "probe ended early after \(Int(ranFor)) s of \(Int(duration)) s")
            }
            if !report.hasVerdicts {
                report.verdict(.pass, "stream held \(Int(ranFor)) s, \(times.count) packets, no stall or decode error")
            }
        }
        return report.finish()
    }

    // MARK: - R3a: BLE photo latency

    /// R3a — latency, throughput and resolution of the BLE photo path (the fast path for a
    /// MentraOS `uploadPhoto`). The spec reports 320×180 previews; this quantifies how long they
    /// take and confirms whether that resolution is usable for a vision model.
    func probeBlockerPhotoBle() async -> Bool {
        let report = BlockerReport(probe: "photo_ble", risk: "R3a")
        let iterations = max(1, Int(envDouble("E09_PHOTO_ITERATIONS", 5)))
        report.set("iterations", iterations)

        var ackLatency: [Double] = [], startLatency: [Double] = [], transfer: [Double] = [], total: [Double] = []
        var throughput: [Double] = []
        var sizes: [String] = []
        var failures = 0
        var savedFirst = false
        // Transfers whose byte count differs from the size announced in PHOTO_START, or whose JPEG
        // is not properly terminated. Field run (Nov 2026): 2 of 5 captures received exactly 500
        // bytes MORE than announced, which suggests a duplicated chunk or a header that
        // under-reports; the saved copy lets you check whether the image still decodes.
        var anomalies: [String] = []
        var duplicateChunkCaptures = 0

        for i in 1...iterations {
            let timing = captureBlePhotoTimed()
            guard timing.complete, let end = timing.end, let start = timing.start else {
                failures += 1
                report.note("capture \(i)/\(iterations): FAILED (got \(timing.bytes) of \(timing.announcedBytes.map(String.init) ?? "?") bytes)")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            if let ack = timing.ack { ackLatency.append(ack - timing.wrote) }
            startLatency.append(start - timing.wrote)
            transfer.append(end - start)
            total.append(end - timing.wrote)
            if end > start { throughput.append(Double(timing.bytes) / 1024 / (end - start)) }
            if let w = timing.width, let h = timing.height { sizes.append("\(w)x\(h)") }
            report.note(String(format: "capture %d/%d: ok, %d bytes, %.2f s total (transfer %.2f s)",
                               i, iterations, timing.bytes, end - timing.wrote, end - start))
            if timing.duplicateChunksRemoved > 0 {
                duplicateChunkCaptures += 1
                report.note("capture \(i): the glasses re-sent \(timing.duplicateChunksRemoved) chunk(s); removed, image restored to the announced size")
                // Keep the repaired image so the repair can be checked by eye, not only by its size.
                if let jpeg = timing.jpeg {
                    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("blocker_reports")
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? jpeg.write(to: dir.appendingPathComponent("photo_ble_repaired_\(i).jpg"))
                }
            }
            let sizeDelta = timing.bytes - (timing.announcedBytes ?? timing.bytes)
            let wellFormed = timing.jpeg.map(jpegIsTerminated) ?? false
            if sizeDelta != 0 || !wellFormed {
                anomalies.append("capture \(i): announced \(timing.announcedBytes.map(String.init) ?? "?") B, received \(timing.bytes) B (Δ \(sizeDelta)), JPEG \(wellFormed ? "terminated" : "NOT terminated")")
                if let jpeg = timing.jpeg {
                    let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("blocker_reports")
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? jpeg.write(to: dir.appendingPathComponent("photo_ble_anomaly_\(i).jpg"))
                    try? timing.chunkTrace.write(to: dir.appendingPathComponent("photo_ble_anomaly_\(i)_chunks.txt"), atomically: true, encoding: .utf8)
                }
            }
            if !savedFirst, let jpeg = timing.jpeg {
                savedFirst = true
                let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("blocker_reports")
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let file = dir.appendingPathComponent("photo_ble_sample.jpg")
                try? jpeg.write(to: file)
                report.set("samplePhoto", file.path)
            }
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }

        report.set("failures", failures)
        report.set("ackLatencySeconds", Stats.summary(ackLatency))
        report.set("firstChunkLatencySeconds", Stats.summary(startLatency))
        report.set("transferSeconds", Stats.summary(transfer))
        report.set("totalSeconds", Stats.summary(total))
        report.set("throughputKBps", Stats.summary(throughput))
        report.set("resolutions", Array(Set(sizes)))
        report.set("sizeOrIntegrityAnomalies", anomalies)
        report.set("capturesWithResentChunk", duplicateChunkCaptures)

        if failures == iterations {
            report.verdict(.fail, "all \(iterations) BLE photo transfers failed")
        } else {
            if failures > 0 { report.verdict(.warn, "\(failures)/\(iterations) transfers failed or were truncated") }
            if duplicateChunkCaptures > 0 {
                report.verdict(.warn, "\(duplicateChunkCaptures)/\(iterations) captures contained a chunk re-sent by the glasses (shifting the rest by 500 bytes); repaired here by removing the duplicate, but a client MUST do the same or the image is corrupt")
            }
            if !anomalies.isEmpty {
                report.verdict(.warn, "\(anomalies.count)/\(iterations) transfers had a size mismatch or unterminated JPEG: \(anomalies.joined(separator: "; ")) — the client must validate the JPEG, not trust the announced size")
            }
            if let p95 = Stats.percentile(total, 0.95), p95 > 5 {
                report.verdict(.warn, "p95 shutter→preview time \(String(format: "%.1f", p95)) s exceeds 5 s")
            }
            let tiny = sizes.contains { s in
                let parts = s.split(separator: "x").compactMap { Int($0) }
                return parts.count == 2 && parts[0] * parts[1] < 640 * 480
            }
            if tiny {
                report.verdict(.warn, "BLE preview is below 640×480 (\(Set(sizes).joined(separator: ", "))): thumbnail-only, too small for reliable vision-LLM answers")
            }
            if !report.hasVerdicts { report.verdict(.pass, "BLE photo path works within budget") }
        }
        return report.finish()
    }

    // MARK: - R3b: Wi-Fi photo pipeline

    /// R3b — the full-resolution photo path through the glasses' own access point.
    ///
    /// Measures every step that would sit between "user asks a question" and "image available":
    /// open→SSID, join, HTTP readiness, whether a capture can be triggered WHILE the AP is up,
    /// how long until the new file shows up in the list (also settles how a client identifies "the"
    /// photo: by diffing the list), download throughput over three repeats, and how long the host
    /// needs to get its previous Wi-Fi and internet back afterwards.
    ///
    /// Never deletes anything: it always ends with FILE_DOWNLOAD_FINISH(NOT_CLEAR).
    /// Related MentraOS evidence: gallery sync over the Mentra Live hotspot is its most
    /// incident-prone feature (issue #2142); do not assume this path is cheap on iOS.
    func probeBlockerPhotoWifi() async -> Bool {
        let report = BlockerReport(probe: "photo_wifi", risk: "R3b")
        let previousSSID = CWWiFiClient.shared().interface()?.ssid()
        report.set("previousSsid", previousSSID)

        // Take the photo BEFORE opening the AP. The camera cannot be triggered while the AP is up
        // (measured: no TAKE_PHOTO ack), so this is the only order a product can use. This creates one
        // stored photo on the glasses.
        //
        // Which TAKE_PHOTO style? The earlier versions used 0x31 (the AI/preview style) and then
        // downloaded "the newest file", which turned out to be the last photo taken with the physical
        // BUTTON, not the BLE shot: the 0x31 preview is apparently not saved as a gallery file. The
        // decompiled app uses 0x30 for its own "take photo", so this probe now takes BOTH, reads the
        // thumbnail count around each, and identifies the stored photo by the count and by its
        // timestamp. The clock is not a problem: the official app sets it on every connect (the same
        // 0x59 frame as below) and the file names match the shutter times to the second.
        // Send the clock like the official app does on every connect (HomeFragment: setTime(now),
        // spec §12.3), so the file names — the glasses' clock — can be compared with the shot time.
        // E09_SYNC_CLOCK=0 skips it.
        if ProcessInfo.processInfo.environment["E09_SYNC_CLOCK"] != "0" {
            let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
            let payload: [UInt8] = [UInt8((now.year ?? 2000) - 2000), UInt8(now.month ?? 1), UInt8(now.day ?? 1),
                                    UInt8(now.hour ?? 0), UInt8(now.minute ?? 0), UInt8(now.second ?? 0)]
            let ack = queryCommand(CMD_TIME, payload: payload, expect: CMD_TIME, timeout: 3)
            report.set("clockSyncSent", true)
            report.set("clockSyncAckSeconds", ack?.latency)
            report.note("clock sync (TIME 0x59) sent; glasses \(ack == nil ? "did not acknowledge it" : "acknowledged it in \(String(format: "%.0f ms", (ack?.latency ?? 0) * 1000))")")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let countBefore = thumbnailCountHex()
        let aiShot = captureBlePhotoTimed()                       // 0x31: BLE preview (AI style)
        let countAfterAi = thumbnailCountHex()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let storedShot = takePhotoStyle(PARAM_TAKE_PHOTO_THUMBNAIL) // 0x30: the style the app/button use
        let countAfterStored = thumbnailCountHex()
        let bleShotDate = storedShot.triggeredAt
        report.set("thumbnailCountHex", ["before": countBefore, "afterStyle0x31": countAfterAi, "afterStyle0x30": countAfterStored])
        report.set("style0x31PreviewOk", aiShot.complete)
        report.set("style0x30AckSeconds", storedShot.ackSeconds)
        report.set("style0x30CountPushSeconds", storedShot.countPushSeconds)
        report.set("style0x30CountPushPayloadHex", storedShot.countPushPayloadHex)
        report.set("style0x30PreviewFrames", storedShot.previewFrames)
        report.note("0x31 (AI/preview) shot: \(aiShot.complete ? "preview \(aiShot.bytes) bytes" : "no preview"); thumbnail count \(countBefore ?? "?") → \(countAfterAi ?? "?")")
        report.note("0x30 (stored) shot: ack \(storedShot.ackSeconds.map { String(format: "%.2f s", $0) } ?? "none"), count push \(storedShot.countPushSeconds.map { String(format: "%.2f s", $0) } ?? "none"), BLE preview frames \(storedShot.previewFrames); thumbnail count → \(countAfterStored ?? "?")")
        if storedShot.ackSeconds == nil {
            report.verdict(.warn, "TAKE_PHOTO 0x30 got no ack: the stored-photo style could not be tested")
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)   // let the glasses finish writing the file

        guard let opened = openAndJoinGlassesAp(report: report, openCommand: CMD_OPEN_WIFI,
                                                openParam: PARAM_GET_WIFI_AP, prefix: "ap") else {
            sendFrame(CMD_FILE_DOWNLOAD_FINISH, [PARAM_WIFI_FILE_DOWNLOAD_FINISH, PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR])
            return report.finish()
        }
        let listURL = BleProbe.glassesBaseURL + "app/getfilelist"

        // C. HTTP readiness after the join completes.
        let joinedAt = ProcessInfo.processInfo.systemUptime
        var baseline: [WifiMediaFileItem] = []
        var httpReadyAfterJoin: Double?
        while ProcessInfo.processInfo.systemUptime - joinedAt < 30 {
            let result = curlTimed(listURL, timeout: 4)
            if result.ok, let body = result.body, let text = String(data: body, encoding: .utf8) {
                baseline = WifiMediaFileListParser.parse(text)
                httpReadyAfterJoin = ProcessInfo.processInfo.systemUptime - joinedAt
                report.set("firstListSeconds", result.seconds)
                break
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        report.set("httpReadyAfterJoinSeconds", httpReadyAfterJoin)
        report.set("httpReadyAfterOpenSeconds", httpReadyAfterJoin.map { _ in ProcessInfo.processInfo.systemUptime - opened.openedAt })
        report.set("baselineFileCount", baseline.count)

        var target: WifiMediaFileItem?
        if httpReadyAfterJoin == nil {
            report.verdict(.fail, "AP joined but http://192.168.169.1/app/getfilelist never answered within 30 s")
        } else {
            // E. Trigger a capture while the AP is active and watch for the new file.
            let known = Set(baseline.map { $0.name })
            let shotAt = ProcessInfo.processInfo.systemUptime
            let ack = queryCommand(CMD_TAKE_PHOTO, payload: [PARAM_TAKE_PHOTO_HIGH_QUALITY], timeout: 8)
            report.set("captureWhileApActive_ackSeconds", ack?.latency)
            var appeared: Double?
            while ProcessInfo.processInfo.systemUptime - shotAt < 25 {
                let result = curlTimed(listURL, timeout: 4)
                if result.ok, let body = result.body, let text = String(data: body, encoding: .utf8) {
                    let fresh = WifiMediaFileListParser.parse(text).filter { !known.contains($0.name) }
                    if let newest = fresh.last {
                        target = newest
                        appeared = ProcessInfo.processInfo.systemUptime - shotAt
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            report.set("shutterToFileListedSeconds", appeared)
            if ack == nil {
                report.verdict(.warn, "TAKE_PHOTO got no ack while the AP is up: the sequence must be capture → open AP → list → download")
            } else if appeared == nil {
                report.verdict(.warn, "photo acknowledged but no new file listed within 25 s while the AP is up")
            } else if let t = appeared, t > 10 {
                report.verdict(.warn, "new file took \(String(format: "%.1f", t)) s to appear in the list")
            }
            // Newest JPEG by name: names are creation timestamps, and the list order is not guaranteed.
            if target == nil {
                target = baseline.filter { $0.name.lowercased().hasSuffix(".jpg") }.sorted { $0.name < $1.name }.last
            }
        }

        // Photo identification: is the newest file the one just shot over BLE? File names are the
        // glasses' own clock; comparing with the Mac's clock at the shot shows whether that clock is
        // usable for identification (a constant offset still identifies the file if it is stable).
        if let file = target, storedShot.ackSeconds != nil, let fileDate = glassesFileDate(file.name) {
            // The file is created at the shutter, i.e. within a couple of seconds after the trigger.
            let delta = fileDate.timeIntervalSince(bleShotDate)
            report.set("newestFileName", file.name)
            report.set("newestFileMinusStoredShotSeconds", delta)
            report.note(String(format: "newest file %@ is stamped %+.1f s from the 0x30 shot trigger (glasses clock vs this Mac)", file.name, delta))
            if delta >= -5 && delta <= 20 {
                report.note("the newest file was created right after the 0x30 shot: it is the photo just taken")
            } else {
                report.verdict(.warn, "the newest file is stamped \(Int(delta)) s from the 0x30 shot: it is probably NOT the photo just taken (an older photo, e.g. one taken with the button), so the download below is not the shot")
            }
        }

        // F. Download throughput (three repeats of the same file).
        if let file = target {
            let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("blocker_reports")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var seconds: [Double] = [], speeds: [Double] = []
            var dims: (width: Int, height: Int)?
            for round in 1...3 {
                let destination = dir.appendingPathComponent("photo_wifi_sample.jpg").path
                let result = curlTimed(BleProbe.glassesBaseURL + file.name, outputPath: destination, timeout: 60)
                if result.ok {
                    seconds.append(result.seconds)
                    speeds.append(result.bytesPerSecond / 1024)
                    if round == 1, let data = FileManager.default.contents(atPath: destination) { dims = jpegDimensions(data) }
                    report.note(String(format: "download %d/3: %d bytes in %.2f s (%.0f KB/s)", round, result.bytes, result.seconds, result.bytesPerSecond / 1024))
                } else {
                    report.note("download \(round)/3 failed (HTTP \(result.httpCode))")
                }
            }
            report.set("downloadedFile", file.name)
            report.set("downloadSeconds", Stats.summary(seconds))
            report.set("downloadKBps", Stats.summary(speeds))
            if let d = dims { report.set("downloadedResolution", "\(d.width)x\(d.height)") }
            if seconds.isEmpty {
                report.verdict(.fail, "no download succeeded")
            } else if let median = Stats.percentile(speeds, 0.5), median < 100 {
                report.verdict(.warn, "median download speed \(Int(median)) KB/s is low for a multi-MB original")
            }
            let coldEndToEnd = ProcessInfo.processInfo.systemUptime - opened.openedAt
            report.set("openToDownloadedSeconds", coldEndToEnd)
            if coldEndToEnd > 20 {
                report.verdict(.warn, "cold path open→join→list→download took \(Int(coldEndToEnd)) s: too slow for interactive 'what am I looking at?' use")
            }
        } else {
            report.verdict(.inconclusive, "no JPEG available to download (empty glasses storage and capture failed)")
        }

        // G/H. Close the session without deleting anything, then measure host recovery.
        sendFrame(CMD_FILE_DOWNLOAD_FINISH, [PARAM_WIFI_FILE_DOWNLOAD_FINISH, PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR])
        measureWifiRecovery(report: report, previousSSID: previousSSID, prefix: "recovery")
        if opened.joinSeconds > 15 {
            report.verdict(.warn, "joining the AP took \(Int(opened.joinSeconds)) s")
        }
        if !report.hasVerdicts { report.verdict(.pass, "Wi-Fi photo pipeline completed within budget") }
        report.note("iOS prompt/background behaviour is NOT measured here — validate separately on a phone")
        return report.finish()
    }

    // MARK: - R6: gesture observability

    /// Human-readable name of an ACTION_SYNC-style signature for one notification, or nil when the
    /// notification is noise for this probe (audio frames, all-zero sync).
    private func signature(of event: TapEvent) -> String? {
        if event.uuid == UUID_PHOTO_NOTIFY { return "FILE_FRAME" }
        guard let frame = decodeCommandFrame(event.bytes) else { return nil }
        switch frame.cmd {
        case CMD_APP_RECEIVE_VOICE_DATA: return nil
        case CMD_ACTION_SYNC:
            let flags = decodeActionSyncFlags(frame.payload)
            return flags == "(no flags set)" ? nil : "ACTION_SYNC{\(flags)}"
        case 0x69: return "SOUND_VOLUME_PUSH"
        case CMD_TAKE_PHOTO: return "TAKE_PHOTO_ACK"
        case 0x42: return "THUMBNAIL_COUNT_PUSH"
        case 0x53: return "BATTERY_PUSH"
        case CMD_RECORD_AUDIO: return "RECORD_AUDIO_EVENT"
        case 0x23: return "RECORD_VIDEO_EVENT"
        case 0x24: return "STOP_RECORD_EVENT"
        case CMD_GESTURE_SWIPE_FRONT, CMD_GESTURE_SWIPE_BACK, CMD_GESTURE_CLICK,
             CMD_GESTURE_DOUBLE_CLICK, CMD_GESTURE_TRIPLE_CLICK, CMD_GESTURE_RECOVER:
            return String(format: "GESTURE_CONFIG_0x%02X (unexpected live event)", frame.cmd)
        default: return String(format: "CMD_0x%02X", frame.cmd)
        }
    }

    /// R6 — "what can a client actually observe for each physical gesture?"
    ///
    /// The spec shows gesture-configuration commands never notify, but their EFFECTS surface as
    /// ACTION_SYNC/volume/photo notifications — captured only in a multi-gesture window, so the
    /// photo trigger was never pinned to one gesture. This probe runs ONE gesture per window, with a
    /// control window first, and prints a gesture → signature matrix. It also flags gestures that
    /// are invisible, and gestures whose signatures collide (indistinguishable to a driver).
    /// Head gestures (nod/shake) and wear detection are included because their ACTION_SYNC flags
    /// exist in the protocol but have never been exercised on hardware.
    func probeBlockerGestures() async -> Bool {
        let report = BlockerReport(probe: "gestures", risk: "R6")
        guard connectingPeripheral != nil else {
            report.verdict(.inconclusive, "no connected peripheral")
            return report.finish()
        }
        let windowSeconds = envDouble("E09_GESTURE_WINDOW", 10)
        // The control window is longer than the gesture windows: periodic pushes (battery, volume
        // sync) that a short window can miss must be seen here to be subtracted as noise.
        let controlSeconds = max(windowSeconds, envDouble("E09_GESTURE_CONTROL", 30))

        // Current assignments matter: they decide which action each gesture triggers.
        let recorder = Locked<[TapEvent]>([])
        let configToken = addTap { c, value, t in
            guard c.uuid == UUID_CMD_NOTIFY else { return }
            recorder.with { $0.append(TapEvent(t: t, uuid: c.uuid, bytes: [UInt8](value))) }
        }
        sendFrame(CMD_APP_GET_DEVICE_STATUS, [PARAM_GET_DEVICE_STATUS])
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        removeTap(configToken)
        let gestureNames: [UInt8: String] = [
            CMD_GESTURE_SWIPE_FRONT: "swipeForward", CMD_GESTURE_SWIPE_BACK: "swipeBackward",
            CMD_GESTURE_CLICK: "click", CMD_GESTURE_DOUBLE_CLICK: "doubleClick", CMD_GESTURE_TRIPLE_CLICK: "tripleClick",
        ]
        let actionNames: [UInt8: String] = [
            PARAM_ACTION_VOLUME_SMALL: "volumeDown", PARAM_ACTION_VOLUME_BIG: "volumeUp",
            PARAM_ACTION_PAUSE_PLAY_ANSWER_HANGUP: "playPause", PARAM_ACTION_MUSIC_PREV: "previousTrack",
            PARAM_ACTION_MUSIC_NEXT: "nextTrack",
        ]
        var assignments: [String: String] = [:]
        for event in recorder.with({ $0 }) {
            if let frame = decodeCommandFrame(event.bytes), let name = gestureNames[frame.cmd], let code = frame.payload.first {
                assignments[name] = actionNames[code] ?? String(format: "0x%02X", code)
            }
        }
        report.set("gestureAssignments", assignments)
        report.note("current assignments: \(assignments)")

        let steps: [(id: String, prompt: String)] = [
            ("control", "DO NOTHING for \(Int(controlSeconds)) s (control window, measures spurious and periodic events)"),
            ("swipeForward", "SWIPE FORWARD on the touch surface, 3 times, ~2 s apart"),
            ("swipeBackward", "SWIPE BACKWARD, 3 times, ~2 s apart"),
            ("click", "SINGLE TAP, 3 times, ~2 s apart"),
            ("doubleClick", "DOUBLE TAP, 3 times, ~3 s apart"),
            ("tripleClick", "TRIPLE TAP, 3 times, ~3 s apart"),
            ("longPress", "LONG PRESS (about 2 s) once, then once more"),
            ("nod", "NOD your head 3 times while wearing the glasses"),
            ("shake", "SHAKE your head 3 times while wearing the glasses"),
            ("wearToggle", "TAKE the glasses OFF, wait 2 s, PUT them back ON"),
            // The physical button on the right arm (distinct from the touch surface). Per the owner:
            // one press = photo (shutter sound), double press = start/stop VIDEO recording, triple
            // press = start/stop AUDIO recording. These create media on the glasses (this tool never
            // deletes it); type 's' to skip them. Long press is deliberately NOT tested: it powers
            // the glasses on and may power them off.
            ("buttonShort", "BUTTON on the right arm: press ONCE (takes a photo, plays a shutter sound; creates a photo)"),
            ("buttonDouble", "BUTTON: DOUBLE press (starts a VIDEO recording), then press ONCE to stop it (creates a video)"),
            ("buttonTriple", "BUTTON: TRIPLE press (starts an AUDIO recording), then press ONCE to stop it (creates a recording)"),
        ]
        var matrix: [String: [String: Int]] = [:]
        var timeline: [String: [[String: Any]]] = [:]
        for step in steps {
            print("\n[gestures] NEXT: \(step.prompt)")
            // Button recordings need time for "start ... stop", so they get at least 15 s.
            let stepSeconds = step.id == "control" ? controlSeconds
                : step.id.hasPrefix("button") ? max(windowSeconds, 15) : windowSeconds
            print("[gestures] Press Enter, then perform it within \(Int(stepSeconds)) s (type 's' + Enter to skip)...")
            if readLine()?.lowercased() == "s" { report.note("\(step.id): skipped"); continue }

            let window = Locked<[TapEvent]>([])
            let token = addTap { c, value, t in
                window.with { $0.append(TapEvent(t: t, uuid: c.uuid, bytes: [UInt8](value))) }
            }
            let windowStart = ProcessInfo.processInfo.systemUptime
            print("[gestures] >>> GO")
            try? await Task.sleep(nanoseconds: UInt64(stepSeconds * 1_000_000_000))
            removeTap(token)

            var counts: [String: Int] = [:]
            var events: [[String: Any]] = []
            for event in window.with({ $0 }) {
                if let sig = signature(of: event) {
                    counts[sig, default: 0] += 1
                    // Timestamps tell a start press from a stop press (e.g. video: start ... stop).
                    events.append(["t": (event.t - windowStart * 1.0), "signature": sig])
                }
            }
            timeline[step.id] = events
            matrix[step.id] = counts
            print("[gestures] \(step.id) → \(counts.isEmpty ? "(nothing observable)" : counts.map { "\($0.key)×\($0.value)" }.sorted().joined(separator: ", "))")
        }
        report.set("matrix", matrix)
        report.set("timelineSeconds", timeline)

        // Analysis (pure function, unit-tested against a real field run): signatures seen in the
        // control window are noise, a lone BATTERY_PUSH is weak evidence, and swipe directions are
        // cross-checked against the configured assignments.
        let analysis = analyzeGestureMatrix(matrix, assignments: assignments)
        let noise = analysis.noise
        let invisible = analysis.invisible
        let weak = analysis.weak
        let observable = analysis.observable
        let collisions = analysis.collisions
        report.set("directionMismatches", analysis.directionMismatches)
        if !analysis.directionMismatches.isEmpty {
            report.note("swipe direction does not match the configured assignment: \(analysis.directionMismatches.joined(separator: "; "))")
        }
        report.set("weakEvidenceGestures", weak)
        if !weak.isEmpty { report.note("weak evidence only (single BATTERY_PUSH, possibly unrelated): \(weak)") }

        report.set("noiseSignatures", Array(noise))
        report.set("invisibleGestures", invisible)
        report.set("distinguishableGestures", observable.keys.sorted())
        report.set("signatureCollisions", collisions)
        let head = observable.keys.contains("nod") || observable.keys.contains("shake")
        report.set("headGesturesObservable", head)
        report.set("wearObservable", observable.keys.contains("wearToggle"))

        let distinct = analysis.distinctSignatureCount
        if distinct >= 3 {
            report.verdict(.pass, "\(distinct) gestures produce distinct BLE signatures")
        } else if distinct >= 1 {
            report.verdict(.warn, "only \(distinct) distinct signature(s): the driver can expose very few input events")
        } else {
            report.verdict(.fail, "no gesture produced any observable BLE signal")
        }
        if !collisions.isEmpty { report.verdict(.warn, "indistinguishable gestures (same signature): \(collisions)") }
        if !invisible.isEmpty { report.note("invisible to BLE: \(invisible.sorted())") }
        return report.finish()
    }

    // MARK: - R8: A2DP vs BLE coexistence

    /// Writes a mono 16-bit 44.1 kHz sine tone to a temp WAV file (used to play audible audio to
    /// the glasses without bundling an asset).
    private func makeToneWav(seconds: Double, frequency: Double = 440) -> URL {
        let rate = 44100
        let count = Int(Double(rate) * seconds)
        var pcm = Data(capacity: count * 2)
        for n in 0..<count {
            let sample = Int16(8000 * sin(2 * Double.pi * frequency * Double(n) / Double(rate)))
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var wav = Data("RIFF".utf8)
        wav.append(le32(UInt32(36 + pcm.count)))
        wav.append(Data("WAVEfmt ".utf8))
        wav.append(le32(16)); wav.append(le16(1)); wav.append(le16(1))
        wav.append(le32(UInt32(rate))); wav.append(le32(UInt32(rate * 2))); wav.append(le16(2)); wav.append(le16(16))
        wav.append(Data("data".utf8)); wav.append(le32(UInt32(pcm.count))); wav.append(pcm)
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("e09_tone_\(Int(seconds)).wav")
        try? wav.write(to: url)
        return url
    }

    /// Mac output volume (0–100) and mute state, from `osascript -e 'get volume settings'`.
    /// Returns nils when the command or its output cannot be parsed (then no check is applied).
    private func macOutputLevel() -> (volume: Int?, muted: Bool?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "get volume settings"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return (nil, nil) }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        return parseVolumeSettings(text)
    }

    /// Looks up the Mac's audio outputs and reports whether the glasses are present and default.
    /// `E09_AUDIO_NAME` overrides the name to look for: the classic-Bluetooth name often differs
    /// from the BLE name the tool matched on.
    private func glassesAudioRoute(named name: String) -> (present: Bool, isDefault: Bool, outputs: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler")
        process.arguments = ["-json", "SPAudioDataType"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return (false, false, []) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let groups = root["SPAudioDataType"] as? [[String: Any]] else { return (false, false, []) }
        var outputs: [String] = []
        var present = false, isDefault = false
        for group in groups {
            for item in (group["_items"] as? [[String: Any]]) ?? [] {
                let itemName = item["_name"] as? String ?? ""
                let transport = (item["coreaudio_device_transport"] as? String ?? "").lowercased()
                let isOutput = item["coreaudio_device_output"] != nil
                if isOutput && transport.contains("bluetooth") { outputs.append(itemName) }
                if itemName.lowercased().contains(name.lowercased()) {
                    present = true
                    if (item["coreaudio_default_audio_output_device"] as? String) == "spk_yes" { isDefault = true }
                }
            }
        }
        return (present, isDefault, outputs)
    }

    /// R8 — "does playing audio to the glasses over classic A2DP break BLE transfers (or the
    /// reverse)?"
    ///
    /// MentraOS hit exactly this on Mentra Live (issue #1233: a BLE photo transfer during A2DP
    /// playback silenced the audio until a reboot; the workaround was forcing HFP) and spent several
    /// PRs on classic-audio connection handling (#3916, #4775). The E09 uses the same two-radio
    /// design, so the same failure class must be ruled out before relying on the phone→glasses
    /// speaker path.
    ///
    /// Preconditions: the glasses are paired as a classic audio device and selected as the Mac's
    /// default output (System Settings → Sound). The probe checks and warns, then asks you to
    /// confirm what you HEAR, because audio continuity cannot be measured from BLE.
    func probeBlockerA2dpCoexistence() async -> Bool {
        let report = BlockerReport(probe: "a2dp_coexistence", risk: "R8")
        let audioName = ProcessInfo.processInfo.environment["E09_AUDIO_NAME"] ?? targetName
        let route = glassesAudioRoute(named: audioName)
        report.set("audioNameSearched", audioName)
        report.set("glassesAudioOutputPresent", route.present)
        report.set("glassesIsDefaultOutput", route.isDefault)
        report.set("bluetoothOutputsSeen", route.outputs)

        // Pre-flight 1: the Mac output must be audible. A muted Mac makes every later "I heard
        // nothing" answer meaningless (this is what invalidated the first field run).
        let level = macOutputLevel()
        report.set("macOutputVolume", level.volume)
        report.set("macOutputMuted", level.muted)
        if level.muted == true || (level.volume ?? 100) < 10 {
            report.verdict(.inconclusive, "Mac output is muted or below 10 % (volume \(level.volume.map(String.init) ?? "?"), muted \(level.muted.map(String.init) ?? "?")): raise it and rerun; nothing was measured")
            return report.finish()
        }
        report.set("glassesRoutedAutomatically", route.present && route.isDefault)

        if !(route.present && route.isDefault) {
            print("""

            [a2dp_coexistence] ⚠️ The glasses are not detected as the Mac's DEFAULT audio output \
            (searched name "\(audioName)"; Bluetooth outputs seen: \(route.outputs)).
            Pair them as an audio device and select them in System Settings → Sound → Output, or set \
            E09_AUDIO_NAME to their classic-Bluetooth name. Press Enter to continue anyway (only if you \
            are sure audio reaches the glasses), or type q to abort.
            """)
            if readLine()?.lowercased() == "q" {
                report.verdict(.inconclusive, "aborted: glasses not routed as audio output")
                return report.finish()
            }
            // The operator normally selects the output while this prompt waits, so look again and
            // record the state the measurement actually ran with (field run 2: the first reading
            // said "not default" but the tone was then heard on the glasses).
            let after = glassesAudioRoute(named: audioName)
            report.set("glassesIsDefaultOutputAfterPrompt", after.isDefault)
        }

        // Pre-flight 2: a tone BEFORE any BLE activity. If the operator cannot hear it on the glasses
        // here, a later silence says nothing about coexistence, so the probe stops as inconclusive.
        print("\n[a2dp_coexistence] Phase 0: a 3 s tone will play BEFORE any BLE activity. It must come out of the GLASSES.")
        let preTone = Process()
        preTone.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        preTone.arguments = [makeToneWav(seconds: 3, frequency: 660).path]
        try? preTone.run()
        preTone.waitUntilExit()
        let preToneAudible = askYesNo("Did you hear that tone on the glasses (not on the Mac speakers)?")
        report.set("preBleToneAudible", jsonValue(preToneAudible))
        guard preToneAudible == true else {
            report.verdict(.inconclusive, "audio does not reach the glasses even before any BLE activity (route, volume or pairing): fix that and rerun; this is NOT evidence about A2DP/BLE coexistence")
            return report.finish()
        }

        let tone = makeToneWav(seconds: 120)
        var player: Process?
        func startTone() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            p.arguments = [tone.path]
            try? p.run()
            player = p
        }
        func stopTone() { player?.terminate(); player = nil }
        defer { stopTone() }

        func runPhotos(_ label: String, count: Int) -> (ok: Int, totals: [Double], kbps: [Double]) {
            var totals: [Double] = [], speeds: [Double] = [], ok = 0
            for _ in 0..<count {
                let timing = captureBlePhotoTimed()
                if timing.complete, let end = timing.end, let start = timing.start {
                    ok += 1
                    totals.append(end - timing.wrote)
                    if end > start { speeds.append(Double(timing.bytes) / 1024 / (end - start)) }
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
            report.note("\(label): \(ok)/\(count) transfers ok, median \(Stats.percentile(totals, 0.5).map { String(format: "%.2f s", $0) } ?? "n/a")")
            return (ok, totals, speeds)
        }

        // Phase A: baseline, no audio.
        let baseline = runPhotos("A baseline (silence)", count: 3)
        report.set("baseline", ["ok": baseline.ok, "totalSeconds": Stats.summary(baseline.totals), "throughputKBps": Stats.summary(baseline.kbps)])

        // Phase B: photos while the tone plays.
        print("\n[a2dp_coexistence] Phase B: a 440 Hz tone will play to the glasses while photos are transferred. LISTEN for cuts/stutter.")
        startTone()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let during = runPhotos("B photos during A2DP playback", count: 3)
        let glitchesPhotos = askYesNo("Did the tone cut out, stutter or stop during the photo transfers?")
        report.set("duringPlayback", ["ok": during.ok, "totalSeconds": Stats.summary(during.totals), "throughputKBps": Stats.summary(during.kbps),
                                      "operatorHeardGlitch": jsonValue(glitchesPhotos)])

        // Phase C: mic stream while the tone plays.
        print("\n[a2dp_coexistence] Phase C: BLE microphone stream for 20 s while the tone keeps playing.")
        let packets = Locked<Int>(0)
        let token = addTap { c, value, _ in
            if c.uuid == UUID_CMD_NOTIFY, let f = decodeCommandFrame([UInt8](value)), f.cmd == CMD_APP_RECEIVE_VOICE_DATA {
                packets.with { $0 += 1 }
            }
        }
        sendFrame(CMD_APP_START_VOICE_RECOGNITION, [0x00])
        try? await Task.sleep(nanoseconds: 20_000_000_000)
        sendFrame(CMD_APP_STOP_VOICE_RECOGNITION, [0x00])
        removeTap(token)
        let micRate = Double(packets.with { $0 }) / 20
        let glitchesMic = askYesNo("Did the tone glitch while the microphone stream was active?")
        report.set("micDuringPlayback", ["packetsPerSecond": micRate, "operatorHeardGlitch": jsonValue(glitchesMic)])
        report.note("mic stream rate during playback: \(String(format: "%.1f", micRate)) packets/s")

        // Phase D: recovery (the #1233 failure never recovered without a reboot).
        stopTone()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        print("\n[a2dp_coexistence] Phase D: playing a short tone to check that audio still works.")
        let recoveryTone = makeToneWav(seconds: 3, frequency: 880)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        p.arguments = [recoveryTone.path]
        try? p.run()
        p.waitUntilExit()
        let recovered = askYesNo("Did you hear that short tone on the glasses?")
        report.set("audioRecovered", jsonValue(recovered))

        // Verdicts.
        if recovered == false {
            report.verdict(.fail, "audio did not recover after BLE activity — same failure class as MentraOS #1233")
        }
        if baseline.ok < 3 {
            report.verdict(.warn, "\(3 - baseline.ok)/3 baseline photo transfer(s) failed in silence, before any audio: a BLE photo reliability issue that is NOT attributable to A2DP")
        }
        if glitchesPhotos == true || glitchesMic == true {
            report.verdict(.warn, "audible glitches while BLE transfers/mic run alongside A2DP")
        }
        if during.ok < baseline.ok {
            report.verdict(.warn, "BLE photo success dropped from \(baseline.ok)/3 to \(during.ok)/3 under A2DP load")
        }
        if let a = Stats.percentile(baseline.kbps, 0.5), let b = Stats.percentile(during.kbps, 0.5), b < a * 0.5 {
            report.verdict(.warn, "photo throughput under A2DP fell below half of baseline (\(Int(b)) vs \(Int(a)) KB/s)")
        }
        if !(40...60).contains(micRate) {
            report.verdict(.warn, "mic rate \(String(format: "%.1f", micRate)) packets/s during playback is outside 40–60 (50 expected)")
        }
        if recovered == nil || glitchesPhotos == nil || glitchesMic == nil {
            report.verdict(.inconclusive, "an operator answer was missing (answer y or n)")
        }
        if !report.hasVerdicts { report.verdict(.pass, "no audible glitch, audio recovered, BLE throughput intact") }
        report.note("HFP/call-profile interplay and iOS routing are NOT covered by this macOS probe")
        return report.finish()
    }

    // MARK: - R12: RTSP

    /// R12 — RTSP preview quality as a stand-in for MentraOS "stream".
    ///
    /// MentraOS has no RTSP concept (a search of its issues/PRs finds none): its streaming is
    /// RTMP/WHIP/WHEP pushed or relayed from the glasses. Bridging the E09 would mean the phone
    /// pulls RTSP from the glasses' AP and republishes it, so the figures that matter are the time to
    /// first frame (cold start of the AP + stream), the sustained frame rate, dropped frames, and
    /// whether the BLE command channel stays responsive while video flows.
    /// Requires `ffmpeg` on PATH (`brew install ffmpeg`).
    func probeBlockerRtsp() async -> Bool {
        let report = BlockerReport(probe: "rtsp", risk: "R12")
        guard isToolOnPath("ffmpeg") else {
            report.verdict(.inconclusive, "SKIPPED: ffmpeg not found on PATH (brew install ffmpeg)")
            return report.finish()
        }
        let previousSSID = CWWiFiClient.shared().interface()?.ssid()
        guard let opened = openAndJoinGlassesAp(report: report, openCommand: CMD_APP_LIVE,
                                                openParam: PARAM_LIVE_TYPE_AP, prefix: "live") else {
            sendFrame(CMD_FILE_DOWNLOAD_FINISH, [PARAM_WIFI_FILE_DOWNLOAD_FINISH, PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR])
            return report.finish()
        }
        let url = "rtsp://192.168.169.1/h264"

        /// Runs ffmpeg with a watchdog; returns exit status, elapsed seconds and stderr text.
        func runFfmpeg(_ arguments: [String], timeout: TimeInterval, during: (() -> Void)? = nil) -> (status: Int32, seconds: Double, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["ffmpeg", "-hide_banner", "-nostdin"] + arguments
            let errPipe = Pipe()
            process.standardError = errPipe
            process.standardOutput = Pipe()
            let started = ProcessInfo.processInfo.systemUptime
            guard (try? process.run()) != nil else { return (-1, 0, "") }
            let finished = DispatchSemaphore(value: 0)
            DispatchQueue.global().async { process.waitUntilExit(); finished.signal() }
            during?()
            if finished.wait(timeout: .now() + timeout) == .timedOut { process.terminate() }
            let text = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (process.terminationStatus, ProcessInfo.processInfo.systemUptime - started, text)
        }

        // Time to first frame, three attempts (the first is the cold one).
        var firstFrame: [Double] = []
        for attempt in 1...3 {
            let run = runFfmpeg(["-loglevel", "error", "-rtsp_transport", "tcp", "-i", url, "-frames:v", "1", "-f", "null", "-"], timeout: 25)
            if run.status == 0 { firstFrame.append(run.seconds) }
            report.note("time to first frame #\(attempt): \(run.status == 0 ? String(format: "%.2f s", run.seconds) : "FAILED")")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        report.set("timeToFirstFrameSeconds", Stats.summary(firstFrame))
        report.set("coldTimeToFirstFrameSinceOpenSeconds", firstFrame.first.map { _ in ProcessInfo.processInfo.systemUptime - opened.openedAt })

        // Sustained 15 s read, with BLE queries running concurrently.
        var bleLatencies: [Double] = []
        var bleTimeouts = 0
        let sustained = runFfmpeg(["-rtsp_transport", "tcp", "-i", url, "-t", "15", "-f", "null", "-"], timeout: 30, during: { [self] in
            Thread.sleep(forTimeInterval: 3)
            for _ in 0..<3 {
                if let reply = queryCommand(CMD_GET_BATTERY, payload: [PARAM_BATTERY_CAPACITY], timeout: 4) {
                    bleLatencies.append(reply.latency)
                } else { bleTimeouts += 1 }
                Thread.sleep(forTimeInterval: 2)
            }
        })
        var frames: Int?, fps: Double?, dropped: Int?
        if let line = sustained.stderr.components(separatedBy: CharacterSet(charactersIn: "\r\n")).last(where: { $0.contains("frame=") }) {
            func number(_ pattern: String) -> Double? {
                guard let range = line.range(of: pattern, options: .regularExpression) else { return nil }
                return Double(line[range].filter { "0123456789.".contains($0) })
            }
            frames = number("frame=\\s*\\d+").map(Int.init)
            fps = number("fps=\\s*[\\d.]+")
            dropped = number("drop=\\s*\\d+").map(Int.init)
        }
        report.set("sustainedFrames", frames)
        report.set("sustainedFps", fps)
        report.set("sustainedDroppedFrames", dropped)
        report.set("bleBatteryLatencyDuringVideoSeconds", Stats.summary(bleLatencies))
        report.set("bleQueriesTimedOutDuringVideo", bleTimeouts)

        sendFrame(CMD_FILE_DOWNLOAD_FINISH, [PARAM_WIFI_FILE_DOWNLOAD_FINISH, PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR])
        measureWifiRecovery(report: report, previousSSID: previousSSID, prefix: "recovery")

        if firstFrame.isEmpty {
            report.verdict(.fail, "no RTSP frame could be read")
        } else {
            let median = Stats.percentile(firstFrame, 0.5) ?? 0
            if median > 8 { report.verdict(.fail, "median time to first frame \(String(format: "%.1f", median)) s (> 8 s)") }
            else if median > 3 { report.verdict(.warn, "median time to first frame \(String(format: "%.1f", median)) s (> 3 s)") }
            if let fps = fps {
                if fps < 10 { report.verdict(.fail, "sustained \(fps) fps (< 10)") }
                else if fps < 15 { report.verdict(.warn, "sustained \(fps) fps (< 15)") }
            } else {
                report.verdict(.warn, "could not parse the sustained frame rate from ffmpeg")
            }
            if let dropped = dropped, dropped > 0 { report.verdict(.warn, "\(dropped) dropped frame(s) in 15 s") }
            if bleTimeouts > 0 { report.verdict(.warn, "\(bleTimeouts) BLE query(ies) timed out while video was streaming") }
            if !report.hasVerdicts { report.verdict(.pass, "RTSP preview starts and sustains an adequate frame rate") }
        }
        report.note("glass-to-glass latency needs a camera pointed at a clock; it is not measured here")
        return report.finish()
    }
}
