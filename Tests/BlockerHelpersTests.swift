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

import XCTest
@testable import e09_reverse

/// Hardware-free tests for the pure helpers of the blocker probes. The gesture matrix and the
/// photo numbers below are copied from the first real-hardware run (E09-5DD9, 2026-11-29), so a
/// regression in the analysis shows up here without needing glasses.
final class BlockerHelpersTests: XCTestCase {

    // MARK: Gesture analysis (real field run)

    /// Matrix recorded on 2026-11-29 (gestures_2026-11-29T15-49-58Z.json).
    private let fieldMatrix: [String: [String: Int]] = [
        "control": [:],
        "swipeForward": ["ACTION_SYNC{isPlayMusic}": 1, "ACTION_SYNC{isVolumeUp, isPlayMusic}": 4, "SOUND_VOLUME_PUSH": 4],
        "swipeBackward": ["ACTION_SYNC{isVolumeDown, isPlayMusic}": 3, "SOUND_VOLUME_PUSH": 3],
        "click": ["ACTION_SYNC{isPlayMusic}": 3],
        "doubleClick": ["ACTION_SYNC{isPlayMusic}": 1],
        "tripleClick": [:],
        "longPress": [:],
        "nod": ["BATTERY_PUSH": 1],
        "shake": ["BATTERY_PUSH": 1],
        "wearToggle": ["ACTION_SYNC{isVolumeUp, isPlayMusic}": 1, "BATTERY_PUSH": 1, "SOUND_VOLUME_PUSH": 1],
    ]
    private let fieldAssignments = [
        "click": "playPause", "tripleClick": "previousTrack", "swipeBackward": "volumeUp",
        "doubleClick": "nextTrack", "swipeForward": "volumeDown",
    ]

    func testFieldRunHeadGesturesAreWeakNotObservable() {
        let result = analyzeGestureMatrix(fieldMatrix, assignments: fieldAssignments)
        XCTAssertEqual(result.weak, ["nod", "shake"], "a lone BATTERY_PUSH must not count as a head-gesture signal")
        XCTAssertNil(result.observable["nod"])
        XCTAssertNil(result.observable["shake"])
    }

    func testFieldRunInvisibleAndCollidingGestures() {
        let result = analyzeGestureMatrix(fieldMatrix, assignments: fieldAssignments)
        XCTAssertEqual(result.invisible, ["longPress", "tripleClick"])
        XCTAssertEqual(result.collisions, [["click", "doubleClick"]])
        XCTAssertEqual(result.observable.keys.sorted(), ["click", "doubleClick", "swipeBackward", "swipeForward", "wearToggle"])
        // swipeForward, swipeBackward, click (= doubleClick) and wearToggle.
        XCTAssertEqual(result.distinctSignatureCount, 4)
    }

    func testFieldRunSwipeDirectionIsMirroredVersusAssignment() {
        let result = analyzeGestureMatrix(fieldMatrix, assignments: fieldAssignments)
        XCTAssertEqual(result.directionMismatches.count, 2, "both swipes reported the opposite volume flag")
        XCTAssertTrue(result.directionMismatches[0].contains("swipeBackward"))
        XCTAssertTrue(result.directionMismatches[1].contains("swipeForward"))
    }

    func testConsistentDirectionProducesNoMismatch() {
        let matrix: [String: [String: Int]] = [
            "control": [:],
            "swipeForward": ["ACTION_SYNC{isVolumeDown, isPlayMusic}": 3],
            "swipeBackward": ["ACTION_SYNC{isVolumeUp, isPlayMusic}": 3],
        ]
        let result = analyzeGestureMatrix(matrix, assignments: ["swipeForward": "volumeDown", "swipeBackward": "volumeUp"])
        XCTAssertTrue(result.directionMismatches.isEmpty)
    }

    func testSignaturesSeenInControlWindowAreSubtracted() {
        let matrix: [String: [String: Int]] = [
            "control": ["BATTERY_PUSH": 1, "ACTION_SYNC{isPlayMusic}": 1],
            "click": ["ACTION_SYNC{isPlayMusic}": 3],      // only noise -> invisible
            "swipeForward": ["ACTION_SYNC{isPlayMusic}": 1, "SOUND_VOLUME_PUSH": 2],
        ]
        let result = analyzeGestureMatrix(matrix, assignments: [:])
        XCTAssertEqual(result.invisible, ["click"])
        XCTAssertEqual(result.observable["swipeForward"], ["SOUND_VOLUME_PUSH"])
    }


    // MARK: Photo chunk repair (firmware re-sends a 500-byte chunk)

    /// Splits `bytes` into 500-byte chunks with cumulative declared offsets, like PHOTO_TRANS does.
    private func chunked(_ bytes: [UInt8], size: Int = 500) -> [(offset: Int, data: [UInt8])] {
        var result: [(offset: Int, data: [UInt8])] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(offset + size, bytes.count)
            result.append((offset, Array(bytes[offset..<end])))
            offset = end
        }
        return result
    }

    /// Pseudo-random but deterministic bytes, so no two 500-byte blocks are accidentally equal.
    /// With `jpeg: true` the data starts with the SOI marker and ends with EOI, like a real capture.
    private func sampleImage(count: Int, jpeg: Bool = true) -> [UInt8] {
        var state: UInt32 = 12345
        var bytes = (0..<count).map { _ in state = state &* 1664525 &+ 1013904223; return UInt8(truncatingIfNeeded: state >> 16) }
        if jpeg, count >= 4 { bytes[0] = 0xFF; bytes[1] = 0xD8; bytes[count - 2] = 0xFF; bytes[count - 1] = 0xD9 }
        return bytes
    }

    func testResentChunkIsRemovedAndTheAnnouncedSizeRestored() throws {
        let original = sampleImage(count: 11404)                 // the size of the real anomalous capture
        var chunks = chunked(original)
        // The glasses re-send chunk 7 and keep counting offsets: the shifted stream.
        var shifted: [(offset: Int, data: [UInt8])] = []
        var offset = 0
        for (index, chunk) in chunks.enumerated() {
            shifted.append((offset, chunk.data)); offset += chunk.data.count
            if index == 7 { shifted.append((offset, chunk.data)); offset += chunk.data.count }
        }
        chunks = shifted
        XCTAssertEqual(offset, 11404 + 500)

        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: chunks, announcedSize: 11404))
        XCTAssertEqual(repaired.removedChunks, 1)
        XCTAssertEqual(Array(repaired.data), original, "the image must be byte-identical to the original")
    }

    func testNoExcessMeansNoChangeEvenWithIdenticalNeighbours() {
        // A flat image area legitimately produces identical consecutive chunks: leave it alone.
        var bytes = sampleImage(count: 1000)
        bytes.append(contentsOf: Array(repeating: 0x55, count: 1000))   // two identical 500-byte chunks
        XCTAssertNil(rebuildPhotoDroppingDuplicateChunks(chunks: chunked(bytes), announcedSize: bytes.count))
    }

    func testRepairWorksWhateverTheDeclaredOffsetsAre() throws {
        // The first version required contiguous declared offsets and did nothing on real captures.
        // Offsets are now ignored: only arrival order, the announced size and the JPEG structure count.
        let original = sampleImage(count: 3000)
        var chunks = chunked(original)
        chunks.insert(chunks[0], at: 1)                                   // the FIRST chunk sent twice (real case)
        for index in chunks.indices { chunks[index].offset = index * 7 }  // arbitrary, non-contiguous offsets
        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: chunks, announcedSize: 3000))
        XCTAssertEqual(Array(repaired.data), original)
    }

    func testRepairRefusesWhenTheResultIsNotAValidJpeg() {
        // Same size arithmetic, but the rebuilt bytes are not a terminated JPEG: do not claim a repair.
        var chunks = chunked(sampleImage(count: 3000, jpeg: false))
        chunks.insert(chunks[2], at: 3)
        XCTAssertNil(rebuildPhotoDroppingDuplicateChunks(chunks: chunks, announcedSize: 3000))
    }

    func testRepairRefusesWhenNoCandidateMatchesTheExcess() {
        // Extra bytes that are not a duplicated chunk: do not guess.
        var bytes = sampleImage(count: 2000)
        bytes.append(contentsOf: sampleImage(count: 123))
        XCTAssertNil(rebuildPhotoDroppingDuplicateChunks(chunks: chunked(bytes), announcedSize: 2000))
    }

    func testShortLastChunkDuplicateIsAlsoRepaired() throws {
        let original = sampleImage(count: 1230)                           // chunks 500, 500, 230
        var shifted: [(offset: Int, data: [UInt8])] = []
        var offset = 0
        for chunk in chunked(original) {
            shifted.append((offset, chunk.data)); offset += chunk.data.count
        }
        shifted.append((offset, shifted.last!.data))                      // last (230 B) chunk sent twice
        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: shifted, announcedSize: 1230))
        XCTAssertEqual(Array(repaired.data), original)
    }

    func testResentWindowOfSeveralSmallChunksIsRemoved() throws {
        // If the real chunks are smaller than 500 bytes, the firmware re-sends a WINDOW of several
        // chunks (here two 250-byte chunks). A "chunk equal to its predecessor" search cannot see it.
        let original = sampleImage(count: 6000)
        let chunks = chunked(original, size: 250)
        var resent: [(offset: Int, data: [UInt8])] = []
        for (index, chunk) in chunks.enumerated() {
            resent.append(chunk)
            if index == 9 { resent.append(chunks[8]); resent.append(chunks[9]) }   // window 8-9 sent twice
        }
        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: resent, announcedSize: 6000))
        XCTAssertEqual(Array(repaired.data), original)
        XCTAssertEqual(repaired.removedChunks, 2)
    }

    func testDuplicateThatDoesNotStartOnAChunkBoundaryIsRemoved() throws {
        let original = sampleImage(count: 5000)
        var stream = original
        stream.insert(contentsOf: original[1234..<1734], at: 1734)             // 500 bytes repeated, mid-chunk
        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: chunked(stream, size: 496), announcedSize: 5000))
        XCTAssertEqual(Array(repaired.data), original)
    }

    func testRepairRefusesWhenSeveralDifferentRepairsWouldPass() {
        // A flat region also repeats in blocks of 500: removing one of its blocks is a different,
        // equally "valid" repair from removing the true duplicate, so the function must not guess.
        var original = sampleImage(count: 500)
        original.append(contentsOf: Array(repeating: 0x7F, count: 1500))       // flat region
        original.append(contentsOf: sampleImage(count: 1500, jpeg: false).dropLast(2) + [0xFF, 0xD9])
        var stream = original
        let tail = Array(original[2500..<3000])
        stream.insert(contentsOf: tail, at: 3000)                              // genuine resend of the tail block
        XCTAssertNil(rebuildPhotoDroppingDuplicateChunks(chunks: chunked(stream), announcedSize: original.count))
    }

    func testRepairIsFastOnARealisticSizedImage() throws {
        let original = sampleImage(count: 30000)
        var stream = original
        stream.insert(contentsOf: original[14000..<14500], at: 14500)
        let start = Date()
        let repaired = try XCTUnwrap(rebuildPhotoDroppingDuplicateChunks(chunks: chunked(stream), announcedSize: 30000))
        XCTAssertEqual(Array(repaired.data), original)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "runs on the Bluetooth delegate queue: it must stay quick")
    }

    func testDominantSwipeDirectionIgnoresAStrayReturnEvent() {
        // Field run 2: swipe forward = 3 x isVolumeUp + 1 x isVolumeDown (return motion), assigned volumeDown.
        let matrix: [String: [String: Int]] = [
            "control": ["BATTERY_PUSH": 2],
            "swipeForward": ["ACTION_SYNC{isVolumeDown}": 1, "ACTION_SYNC{isVolumeUp}": 3, "SOUND_VOLUME_PUSH": 4],
            "swipeBackward": ["ACTION_SYNC{isVolumeDown}": 4, "SOUND_VOLUME_PUSH": 4],
            "click": ["ACTION_SYNC{isPlayMusic}": 4],
            "doubleClick": [:], "tripleClick": [:],
            "longPress": ["BATTERY_PUSH": 1], "nod": ["BATTERY_PUSH": 1], "shake": [:], "wearToggle": [:],
        ]
        let result = analyzeGestureMatrix(matrix, assignments: fieldAssignments)
        XCTAssertEqual(result.directionMismatches.count, 2, "both swipes contradict the assignment")
        // BATTERY_PUSH is periodic noise (seen in the control window), so these are invisible, not weak.
        XCTAssertEqual(result.invisible, ["doubleClick", "longPress", "nod", "shake", "tripleClick", "wearToggle"])
        XCTAssertEqual(result.observable.keys.sorted(), ["click", "swipeBackward", "swipeForward"])
        XCTAssertEqual(result.distinctSignatureCount, 3)
    }

    // MARK: JPEG integrity

    func testJpegTerminatedAcceptsZeroPaddingLikeTheGlassesSample() {
        // The real sample ends "... FF D9 00 00 00" (3 padding bytes).
        let jpeg = Data([0xFF, 0xD8, 0x11, 0x22, 0x33, 0xFF, 0xD9, 0x00, 0x00, 0x00])
        XCTAssertTrue(jpegIsTerminated(jpeg))
    }

    func testJpegTerminatedRejectsTruncatedAndNonJpeg() {
        XCTAssertFalse(jpegIsTerminated(Data([0xFF, 0xD8, 0x11, 0x22, 0x33, 0x44])), "no EOI marker")
        XCTAssertFalse(jpegIsTerminated(Data([0x00, 0x01, 0xFF, 0xD9])), "no SOI marker")
        XCTAssertFalse(jpegIsTerminated(Data()))
    }

    // MARK: macOS volume parsing

    func testParseVolumeSettings() {
        let normal = parseVolumeSettings("output volume:53, input volume:75, alert volume:100, output muted:false\n")
        XCTAssertEqual(normal.volume, 53)
        XCTAssertEqual(normal.muted, false)

        let muted = parseVolumeSettings("output volume:0, input volume:75, alert volume:100, output muted:true")
        XCTAssertEqual(muted.volume, 0)
        XCTAssertEqual(muted.muted, true)

        // External/HDMI outputs without a software volume report "missing value": no check applies.
        let missing = parseVolumeSettings("output volume:missing value, input volume:75, alert volume:100, output muted:missing value")
        XCTAssertNil(missing.volume)
        XCTAssertEqual(missing.muted, false, "anything but 'true' is treated as not muted")
    }

    // MARK: Console outcome text

    func testInconclusiveIsNotPrintedAsFailed() {
        XCTAssertTrue(BleProbe.outcomeText(passed: false, blocker: .inconclusive).contains("INCONCLUSIVE"))
        XCTAssertFalse(BleProbe.outcomeText(passed: false, blocker: .inconclusive).contains("FAILED"))
        XCTAssertTrue(BleProbe.outcomeText(passed: false, blocker: .fail).contains("FAILED"))
        XCTAssertTrue(BleProbe.outcomeText(passed: true, blocker: .warn).contains("warnings"))
        XCTAssertEqual(BleProbe.outcomeText(passed: true, blocker: nil), "✅ SUCCESS")
        XCTAssertEqual(BleProbe.outcomeText(passed: false, blocker: nil), "❌ FAILED")
    }

    func testReportFinishRecordsTheOverallStatus() {
        BlockerReport.lastOverall = nil
        let report = BlockerReport(probe: "unit_test_probe", risk: "R0")
        report.verdict(.inconclusive, "could not measure")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("blocker_test_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let previous = FileManager.default.currentDirectoryPath
        FileManager.default.changeCurrentDirectoryPath(directory.path)   // keep the JSON out of the repo
        defer {
            FileManager.default.changeCurrentDirectoryPath(previous)
            try? FileManager.default.removeItem(at: directory)
        }
        XCTAssertFalse(report.finish(), "INCONCLUSIVE counts as not passed for the Bool result")
        XCTAssertEqual(BlockerReport.lastOverall, .inconclusive)
    }
}
