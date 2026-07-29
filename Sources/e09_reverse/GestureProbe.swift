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

import Foundation

/// Gesture-to-action mapping probes (REVERSE_ENGINEERING doc §14.4) — the 6 commandIds
/// GESTURE_SWIPE_FRONT/BACK (0x07/0x08), GESTURE_CLICK/DOUBLE_CLICK/TRIPLE_CLICK (0x09/0x10/0x11),
/// and GESTURE_RECOVER (0x43) were found, via real call sites in the decompiled
/// `EyevueDeviceGestureActivity.java`, to be genuinely bidirectional: glasses->app (reporting the
/// currently-assigned action for a gesture) AND app->glasses (assigning a NEW action) — not the
/// notification-only "NTF" the main command table's Type column implies. The assignable action is
/// one of 5 values (0x30-0x34) shared with AI_SET_VOLUME/SWITCH_MUSIC elsewhere in the protocol.
extension BleProbe {

    private func actionName(for code: UInt8) -> String {
        switch code {
        case PARAM_ACTION_VOLUME_SMALL: return "volume down"
        case PARAM_ACTION_VOLUME_BIG: return "volume up"
        case PARAM_ACTION_PAUSE_PLAY_ANSWER_HANGUP: return "pause/play/answer/hangup"
        case PARAM_ACTION_MUSIC_PREV: return "previous track"
        case PARAM_ACTION_MUSIC_NEXT: return "next track"
        default: return "unknown(0x\(String(format: "%02X", code)))"
        }
    }

    private func gestureName(for commandId: UInt8) -> String {
        switch commandId {
        case CMD_GESTURE_SWIPE_FRONT: return "swipe front"
        case CMD_GESTURE_SWIPE_BACK: return "swipe back"
        case CMD_GESTURE_CLICK: return "single click"
        case CMD_GESTURE_DOUBLE_CLICK: return "double click"
        case CMD_GESTURE_TRIPLE_CLICK: return "triple click"
        case CMD_GESTURE_RECOVER: return "recover/reset"
        default: return "unknown commandId 0x\(String(format: "%02X", commandId))"
        }
    }

    /// Shared: reads back a gesture's currently-assigned action by arming the passive capture,
    /// sending APP_GET_DEVICE_STATUS (which, per `EyevueDeviceGestureActivity.initView()`,
    /// triggers the glasses to push all 5 current assignments), and picking out the one matching
    /// `gestureCommandId`. Uses the LAST matching frame seen, in case more than one arrives.
    private func readGestureAssignment(gestureCommandId: UInt8, timeout: TimeInterval = 3.0) -> UInt8? {
        guard connectingPeripheral != nil, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else { return nil }

        gestureFramesSeen = []
        isCapturingGestures = true
        let frame = buildBleFrame(commandId: CMD_APP_GET_DEVICE_STATUS, payload: [PARAM_GET_DEVICE_STATUS])
        connectingPeripheral?.writeValue(frame, for: characteristic, type: .withResponse)
        Thread.sleep(forTimeInterval: timeout)
        isCapturingGestures = false

        return gestureFramesSeen.last(where: { $0.commandId == gestureCommandId })?.payload.first
    }

    /// Shared: writes a new action assignment for `gestureCommandId`, then waits briefly to let
    /// any confirming notification (or side effects) settle before the caller re-reads. Fire-and-
    /// forget by design — several CMD-type commands in this protocol never ack, so the caller is
    /// expected to verify via a subsequent `readGestureAssignment` rather than trusting this call.
    private func writeGestureAssignment(gestureCommandId: UInt8, action: UInt8, settleTime: TimeInterval = 1.5) {
        guard connectingPeripheral != nil, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else { return }

        let frame = buildBleFrame(commandId: gestureCommandId, payload: [action])
        print("[gesture] Frame sent: " + frame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        connectingPeripheral?.writeValue(frame, for: characteristic, type: .withResponse)
        Thread.sleep(forTimeInterval: settleTime)
    }

    /// Reads and reports the currently-assigned action for all 5 configurable gestures by sending
    /// a single APP_GET_DEVICE_STATUS and collecting whichever of the 5 gesture commandIds the
    /// glasses push back in response. Non-mutating.
    func validateGestureConfigReadback() -> Bool {
        print("[validateGestureConfigReadback] Requesting device status (triggers gesture-assignment read-back)...")

        guard connectingPeripheral != nil, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else {
            print("[validateGestureConfigReadback] Device or characteristic not available")
            return false
        }

        gestureFramesSeen = []
        isCapturingGestures = true
        let frame = buildBleFrame(commandId: CMD_APP_GET_DEVICE_STATUS, payload: [PARAM_GET_DEVICE_STATUS])
        print("[validateGestureConfigReadback] Frame sent: " +
              frame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        connectingPeripheral?.writeValue(frame, for: characteristic, type: .withResponse)

        Thread.sleep(forTimeInterval: 3.0)
        isCapturingGestures = false

        guard !gestureFramesSeen.isEmpty else {
            print("[validateGestureConfigReadback] No gesture-assignment notifications arrived within 3s")
            return false
        }

        print("[validateGestureConfigReadback] Received \(gestureFramesSeen.count) gesture notification(s):")
        for (commandId, payload) in gestureFramesSeen {
            let action = payload.first.map { actionName(for: $0) } ?? "no payload"
            print("  \(gestureName(for: commandId)): \(action)")
        }
        return true
    }

    /// Toggle + restore round-trip on the double-click gesture's assigned action — mirrors
    /// `validateSetVoiceAssistantStatus`'s pattern: this is a PERSISTENT device setting, not a
    /// session flag, so the test always leaves the device exactly as it found it. Picks whichever
    /// of the 5 action values isn't already assigned, writes it, confirms via read-back, then
    /// restores the original value and confirms the restoration too.
    /// - Returns: true only if both the change AND the restore were confirmed by a subsequent
    ///   APP_GET_DEVICE_STATUS read-back.
    func validateGestureSetAndRestore() -> Bool {
        print("[validateGestureSetAndRestore] Reading current double-click assignment...")

        guard connectingPeripheral != nil, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else {
            print("[validateGestureSetAndRestore] Device or characteristic not available")
            return false
        }

        guard let originalAction = readGestureAssignment(gestureCommandId: CMD_GESTURE_DOUBLE_CLICK) else {
            print("[validateGestureSetAndRestore] Could not read the current double-click assignment — aborting")
            return false
        }
        print("[validateGestureSetAndRestore] Current double-click action: \(actionName(for: originalAction))")

        let allActions: [UInt8] = [
            PARAM_ACTION_VOLUME_SMALL, PARAM_ACTION_VOLUME_BIG, PARAM_ACTION_PAUSE_PLAY_ANSWER_HANGUP,
            PARAM_ACTION_MUSIC_PREV, PARAM_ACTION_MUSIC_NEXT,
        ]
        let newAction = allActions.first(where: { $0 != originalAction }) ?? PARAM_ACTION_VOLUME_SMALL
        print("[validateGestureSetAndRestore] Setting double-click to \(actionName(for: newAction))...")
        writeGestureAssignment(gestureCommandId: CMD_GESTURE_DOUBLE_CLICK, action: newAction)

        let readBackAction = readGestureAssignment(gestureCommandId: CMD_GESTURE_DOUBLE_CLICK)
        let setConfirmed = readBackAction == newAction
        print("[validateGestureSetAndRestore] After write: " +
              (readBackAction.map { actionName(for: $0) } ?? "no read-back") +
              " (\(setConfirmed ? "✅ matches" : "❌ does not match"))")

        // Always attempt to restore, even if the change above didn't confirm.
        writeGestureAssignment(gestureCommandId: CMD_GESTURE_DOUBLE_CLICK, action: originalAction)
        let restoredAction = readGestureAssignment(gestureCommandId: CMD_GESTURE_DOUBLE_CLICK)
        let restoreConfirmed = restoredAction == originalAction
        print("[validateGestureSetAndRestore] Restore attempt: " +
              (restoredAction.map { actionName(for: $0) } ?? "unknown") +
              " (\(restoreConfirmed ? "✅ restored" : "❌ NOT confirmed restored — check device manually"))")

        return setConfirmed && restoreConfirmed
    }

    /// PASSIVE TEST — sends nothing over BLE. Arms the same gesture-capture logic and waits for
    /// you to physically perform each gesture on the glasses' touch surface, to determine
    /// empirically whether a genuine physical gesture also produces a live BLE notification (as
    /// opposed to these commandIds only ever appearing as a config read-back/write-confirm after
    /// APP_GET_DEVICE_STATUS or a write — an open question per REVERSE_ENGINEERING doc §14.4).
    func validateGesturePassivePhysicalListen(listenDuration: TimeInterval = 20.0) async -> Bool {
        print("""

        [validateGesturePassivePhysicalListen] This test sends NOTHING over BLE. It listens for \
        \(Int(listenDuration))s to determine whether physically performing a gesture on the \
        glasses' touch surface produces a live BLE notification.

        WHAT TO DO BEFORE YOU PRESS ENTER: during the listening window, try each of these in turn \
        on the glasses' touch surface, with a pause between each:
          1. Swipe forward
          2. Swipe backward
          3. Single tap/click
          4. Double tap/click
          5. Triple tap/click
        Not all of these may actually produce a notification — that is itself useful information.
        """)
        print("[validateGesturePassivePhysicalListen] Press enter when ready to start listening...")
        _ = readLine()

        gestureFramesSeen = []
        isCapturingGestures = true
        try? await Task.sleep(nanoseconds: UInt64(listenDuration * 1_000_000_000))
        isCapturingGestures = false

        guard !gestureFramesSeen.isEmpty else {
            print("[validateGesturePassivePhysicalListen] No gesture notifications arrived during the window")
            return true
        }

        print("[validateGesturePassivePhysicalListen] Received \(gestureFramesSeen.count) notification(s):")
        for (index, entry) in gestureFramesSeen.enumerated() {
            let action = entry.payload.first.map { actionName(for: $0) } ?? "no payload"
            print("  #\(index + 1): \(gestureName(for: entry.commandId)) -> \(action)")
        }
        return true
    }
}
