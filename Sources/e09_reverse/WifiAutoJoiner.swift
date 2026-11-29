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

import CoreWLAN
import Foundation

/// Automates joining the glasses' temporary Wi-Fi network (opened via OPEN_WIFI/APP_LIVE, see
/// REVERSE_ENGINEERING doc §9.5/§9.6) using **CoreWLAN**, the native macOS Wi-Fi framework —
/// NOT `NEHotspotConfiguration`/`NEHotspotConfigurationManager`, which despite being the "obvious"
/// modern choice is an iOS-only API (Apple lists it as available on Mac Catalyst, NOT plain macOS —
/// using it here would mean restructuring this whole tool into a signed Mac Catalyst app bundle
/// with a network entitlement, rather than the plain `swift build` executable it is today).
///
/// CoreWLAN's `associate(to:password:)` is a live, IN-MEMORY association: unlike shelling out to
/// `networksetup -setairportnetwork` (the previous approach here), it does NOT create a persistent
/// preferred-network entry or write a Keychain item, so it doesn't trigger the repeated macOS
/// Keychain "always allow / deny" access prompts that made the `networksetup`-based version
/// actively worse than doing nothing.
///
/// Caveat: macOS gates Wi-Fi scanning/association behind Location Services authorization (since
/// 10.15). A bare command-line executable has no bundle identity of its own for TCC to track, so
/// this authorization is attributed to whatever signed app launched it — typically Terminal.app
/// (or iTerm, etc.). If scans keep coming back empty, enable System Settings > Privacy & Security >
/// Location Services for that terminal app.
enum WifiAutoJoiner {

    /// Result of a join attempt: whether it succeeded, plus a human-readable explanation either
    /// way (used both for the success confirmation and for diagnosing a failure).
    struct JoinResult {
        let success: Bool
        let message: String
    }

    /// Attempts to join `ssid` with `password` via CoreWLAN, retrying the scan+associate cycle up
    /// to `maxAttempts` times: the glasses' access point is opened by the SAME BLE frame that
    /// delivers its SSID, so on the very first attempt it may not have started broadcasting yet,
    /// or macOS's own Wi-Fi scan may simply not have picked it up on the first pass — a directed
    /// `scanForNetworks(withSSID:)` can legitimately come back empty even for a network that's
    /// broadcasting, purely due to timing. Prints per-attempt progress so a real-world join
    /// doesn't look like a silent hang.
    static func join(
        ssid: String, password: String,
        maxAttempts: Int = 15, attemptInterval: TimeInterval = 2.0 // 30s total if all attempts fail
    ) -> JoinResult {
        guard LocationAuthorizer.shared.requestAuthorizationIfNeeded() else {
            return JoinResult(success: false, message: "Location Services is not authorized for this " +
                               "process, so CoreWLAN cannot scan for Wi-Fi networks at all. If you're " +
                               "running the bare binary (.build/.../e09_reverse), this can never prompt " +
                               "or work — run it via the .app bundle instead (see Scripts/make-app-bundle.sh " +
                               "and the README), then check System Settings > Privacy & Security > " +
                               "Location Services for an entry matching that bundle.")
        }

        guard let interface = CWWiFiClient.shared().interface() else {
            return JoinResult(success: false, message: "no Wi-Fi interface available via CoreWLAN " +
                               "(CWWiFiClient.shared().interface() returned nil)")
        }

        let startedAt = Date()
        var lastError: String?

        for attempt in 1...maxAttempts {
            do {
                let networks = try interface.scanForNetworks(withSSID: ssid.data(using: .utf8))
                guard let network = networks.first(where: { $0.ssid == ssid }) else {
                    // The scan is DIRECTED (withSSID:), so it only ever returns the target network:
                    // an empty result means "not broadcasting (yet)", not "Wi-Fi scanning is broken".
                    // On the E09 the AP starts beaconing roughly 18-20 s after the open command (field
                    // run, Nov 2026), so the first ~5 attempts normally come back empty.
                    lastError = "directed scan on attempt \(attempt)/\(maxAttempts) did not find \"\(ssid)\" " +
                                 "(normal for the first ~18 s while the glasses start their AP; if it never " +
                                 "appears, check Location Services is enabled for this app)"
                    print("[WifiAutoJoiner] \(lastError!)")
                    if attempt < maxAttempts { Thread.sleep(forTimeInterval: attemptInterval) }
                    continue
                }

                try interface.associate(to: network, password: password)

                // associate(to:password:) can return before the interface has actually settled —
                // poll ssid() briefly to confirm rather than trusting the call not throwing.
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline {
                    if interface.ssid() == ssid {
                        return JoinResult(success: true, message: "joined \"\(ssid)\" via CoreWLAN " +
                                           "(attempt \(attempt)/\(maxAttempts), " +
                                           "\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s elapsed)")
                    }
                    Thread.sleep(forTimeInterval: 0.3)
                }
                lastError = "associate(to:password:) on attempt \(attempt)/\(maxAttempts) did not throw, " +
                             "but the interface's SSID is \"\(interface.ssid() ?? "nil")\" instead of " +
                             "\"\(ssid)\" 3s later"
                print("[WifiAutoJoiner] \(lastError!)")
            } catch {
                lastError = "attempt \(attempt)/\(maxAttempts) failed: \(error.localizedDescription)"
                print("[WifiAutoJoiner] \(lastError!)")
            }

            if attempt < maxAttempts {
                Thread.sleep(forTimeInterval: attemptInterval)
            }
        }

        return JoinResult(success: false, message: "gave up after \(maxAttempts) attempts over " +
                           "\(String(format: "%.1f", Date().timeIntervalSince(startedAt)))s — last error: " +
                           (lastError ?? "unknown"))
    }
}
