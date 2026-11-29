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
