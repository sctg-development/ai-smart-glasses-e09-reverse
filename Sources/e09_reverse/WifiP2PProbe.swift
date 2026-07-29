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

extension BleProbe {

    /// EXPLORATORY: first real-hardware test of the WiFi Direct / P2P transport variant (REVERSE_
    /// ENGINEERING doc §9.7) — never yet exercised, since the unit used for every other WiFi test
    /// in this tool (`probeOpenWifiMediaImport`, `probeStartLivePreview`,
    /// `probeWifiMediaListDownloadAndClear`) identifies itself as the AP/"T" hardware variant
    /// (`DH-TwI-...`, IP `192.168.169.1`).
    ///
    /// Source analysis (`WifiP2pConnector.java`, §9.7) found the real Android app NEVER actually
    /// uses the password delivered over BLE for P2P — it connects via Wi-Fi Direct peer discovery
    /// (matching the announced "SSID" as a SUBSTRING of the discovered peer's device name) and WPS
    /// Push-Button negotiation (`wps.setup = 0`), which exchanges the group's real WPA2 key
    /// automatically without the app ever needing to know it. macOS's CoreWLAN has no WPS-PBC
    /// client support, so this probe's join attempt reuses the same hardcoded "12345678" from AP
    /// mode as a best-effort guess — if the P2P group's real passphrase is something else
    /// (plausible: WPS-negotiated keys are often randomly generated per group), the join is
    /// EXPECTED to fail, and that failure is itself the finding, not a bug in `WifiAutoJoiner`.
    /// - Returns: true only if the WiFi Direct group was actually joined AND the RTSP live-preview
    ///   stream was confirmed readable — a partial result (SSID obtained, join failed) is reported
    ///   in detail but still counts as a failed test, since the point of this probe is confirming
    ///   whether P2P is usable from a generic (non-Android, non-WPS) WiFi client at all.
    func probeWifiP2PMode() -> Bool {
        print("[probeWifiP2PMode] Sending OPEN_WIFI (P2P mode)...")

        guard let peripheral = connectingPeripheral, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else {
            print("[probeWifiP2PMode] Device or characteristic not available")
            return false
        }

        drainStaleResponseSignal()
        expectedResponseCommandId = CMD_APP_RECEIVE_WIFI_INFO
        let openFrame = buildBleFrame(commandId: CMD_OPEN_WIFI, payload: [PARAM_GET_WIFI_P2P])
        print("[probeWifiP2PMode] Frame sent: " +
              openFrame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        peripheral.writeValue(openFrame, for: characteristic, type: .withResponse)

        let waitResult = responseSemaphore.wait(timeout: .now() + .seconds(10))
        expectedResponseCommandId = nil
        guard waitResult != .timedOut, let responseData = lastResponse else {
            print("[probeWifiP2PMode] No APP_RECEIVE_WIFI_INFO response within 10s — this hardware " +
                  "unit may not support/expose P2P mode at all (every other WiFi test on this unit " +
                  "identifies as the AP/\"T\" variant, see REVERSE_ENGINEERING doc §9.5)")
            return false
        }
        lastResponse = nil
        guard let parsedFrame = parseBleFrame(data: responseData), parsedFrame.commandId == CMD_APP_RECEIVE_WIFI_INFO else {
            print("[probeWifiP2PMode] Unexpected or unparseable response")
            return false
        }

        var payloadBytes = parsedFrame.payload
        while payloadBytes.last == 0 { payloadBytes.removeLast() }
        let ssid = String(bytes: payloadBytes, encoding: .utf8) ?? "(undecodable: \(payloadBytes))"
        print("[probeWifiP2PMode] ✅ Glasses reported a P2P device/network identifier: \"\(ssid)\"")

        print("[probeWifiP2PMode] Attempting to join via CoreWLAN, guessing password \"12345678\" " +
              "(the real Android app never uses one here — see doc §9.7 — so this is a genuine " +
              "guess, not a confirmed credential)...")
        let joinResult = WifiAutoJoiner.join(ssid: ssid, password: "12345678")
        guard joinResult.success else {
            print("[probeWifiP2PMode] ❌ Auto-join failed (\(joinResult.message))")
            print("""

            [probeWifiP2PMode] This may simply confirm the doc §9.7 hypothesis: the real app pairs \
            via Wi-Fi Direct + WPS Push-Button, which negotiates the group's actual WPA2 key \
            automatically and never exposes it as a plain password — "12345678" (the AP-mode \
            constant) may not be the real P2P passphrase at all. Manual next step to investigate \
            further: try joining "\(ssid)" from System Settings > Wi-Fi with no password / with \
            "12345678" to see which (if either) macOS itself accepts.
            """)
            return false
        }
        print("[probeWifiP2PMode] ✅ Auto-join succeeded: \(joinResult.message)")

        // Real-hardware finding (REVERSE_ENGINEERING doc §9.7/§15.24): on the AP/"T" unit this
        // tool has access to, requesting OPEN_WIFI's P2P parameter opened the EXACT SAME network
        // as AP mode (same SSID, and the Mac was assigned an IP on the 192.168.169.0/24 subnet,
        // not 192.168.49.0/24) — so 192.168.49.207 is the theoretically-correct P2P host per the
        // decompiled app's constants, but may not be reachable on hardware that doesn't actually
        // differentiate the two modes at the radio/DHCP level. Try both hosts rather than
        // assuming which one applies to whatever unit is actually under test.
        let candidateRtspURLs = [
            "rtsp://192.168.49.207/xxx.mov",   // f00.d0 — "real" P2P host per decompiled constants
            "rtsp://192.168.169.1/h264",       // f00.e0 — AP/"T" host; seen to actually respond when the glasses don't distinguish modes
        ]
        var rtspConfirmed = false
        if isToolOnPath("ffprobe") {
            for rtspURL in candidateRtspURLs {
                print("[probeWifiP2PMode] ffprobe found — probing \(rtspURL)...")
                if let info = runFfprobeOnRtspURL(rtspURL), !info.isEmpty {
                    print("[probeWifiP2PMode] ✅ RTSP stream is readable at \(rtspURL):")
                    print(info.split(separator: "\n").map { "    \($0)" }.joined(separator: "\n"))
                    rtspConfirmed = true
                    break
                } else {
                    print("[probeWifiP2PMode] ❌ ffprobe could not read \(rtspURL) within 8s")
                }
            }
        } else {
            print("[probeWifiP2PMode] ffprobe not found on PATH (install via `brew install ffmpeg`) — " +
                  "test manually instead: " + candidateRtspURLs.map { "ffplay \($0)" }.joined(separator: "  OR  "))
        }

        // Best-effort only: the P2P file-list endpoint has never been confirmed on real hardware
        // (every getfilelist observation so far, doc §15.23, is from the AP unit) — try both
        // hosts for the same reason as the RTSP check above; failure here is informational only,
        // never treated as a probe failure.
        for host in ["192.168.49.207", "192.168.169.1"] {
            let fileListURL = "http://\(host)/app/getfilelist"
            print("[probeWifiP2PMode] Best-effort: trying \(fileListURL) (unconfirmed on P2P — informational only)...")
            if let body = fetchURL(fileListURL), !body.isEmpty {
                let preview = body.count > 300 ? String(body.prefix(300)) + "... (truncated)" : body
                print("[probeWifiP2PMode] Got a response from \(host) (interpret with caution, endpoint unconfirmed for P2P):\n\(preview)")
            } else {
                print("[probeWifiP2PMode] No response from \(fileListURL)")
            }
        }

        let cleanupFrame = buildBleFrame(
            commandId: CMD_FILE_DOWNLOAD_FINISH,
            payload: [PARAM_WIFI_FILE_DOWNLOAD_FINISH, PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR]
        )
        peripheral.writeValue(cleanupFrame, for: characteristic, type: .withResponse)

        return rtspConfirmed
    }
}
