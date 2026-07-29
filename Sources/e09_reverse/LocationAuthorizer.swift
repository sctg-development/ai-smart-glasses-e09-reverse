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

import CoreLocation
import Foundation

/// Explicitly requests macOS Location Services authorization — required (since 10.15) for any
/// CoreWLAN Wi-Fi scan/association call, even a directed scan-by-SSID. Just calling a CoreWLAN
/// method does NOT reliably surface the system permission prompt by itself; an explicit
/// `CLLocationManager` request is what actually triggers it.
///
/// This ONLY works when this binary is running from inside a proper `.app` bundle whose
/// `Info.plist` declares `NSLocationUsageDescription`/`NSLocationWhenInUseUsageDescription` — see
/// `Scripts/make-app-bundle.sh`. A bare executable (e.g. `.build/debug/e09_reverse` run directly)
/// has no bundle identity for TCC to prompt against or remember a grant for; running it that way
/// will leave `authorizationStatus` stuck at `.notDetermined`/`.denied` forever, with no popup.
final class LocationAuthorizer: NSObject, CLLocationManagerDelegate {
    static let shared = LocationAuthorizer()

    private let manager = CLLocationManager()
    private var alreadyPrompted = false

    private override init() {
        super.init()
        manager.delegate = self
    }

    /// Polls (briefly, only when a request is actually pending) until the authorization status
    /// resolves, then returns whether Location Services is authorized for this process. Safe to
    /// call repeatedly — only actually requests once per run.
    ///
    /// Polls `authorizationStatus` directly rather than waiting on
    /// `locationManagerDidChangeAuthorization` alone: measured in practice, that delegate method
    /// never actually fires here — a semaphore wait keyed to it just burns its full timeout every
    /// single time regardless of how fast the status genuinely resolves, which is what made this
    /// look like a ~24-30s "popup response time" when there was never a popup to respond to at
    /// all. Whatever resolves the status on this non-sandboxed app happens independently of that
    /// delegate callback.
    func requestAuthorizationIfNeeded() -> Bool {
        let status = currentStatus()
        print("[LocationAuthorizer] Current CLAuthorizationStatus: \(describe(status))")

        if status == .authorizedAlways {
            return true
        }
        guard status == .notDetermined, !alreadyPrompted else {
            if status != .notDetermined {
                print("[LocationAuthorizer] Status is \(describe(status)), not .notDetermined — " +
                      "macOS will NOT show a prompt for this (Apple only re-prompts from " +
                      "notDetermined). If you've already tried resetting via 'tccutil reset All " +
                      "<bundle-id>' and toggling in System Settings without it sticking, this is " +
                      "the stuck state that needs to change before anything else can work.")
            }
            return false
        }
        alreadyPrompted = true

        print("[LocationAuthorizer] Requesting Location Services authorization (required by " +
              "CoreWLAN for Wi-Fi scanning, even though this is just a command-line tool)...")
        let timestampBeforeRequest = Date()
        manager.requestAlwaysAuthorization()

        let deadline = Date().addingTimeInterval(10)
        var finalStatus = currentStatus()
        while Date() < deadline, finalStatus == .notDetermined {
            Thread.sleep(forTimeInterval: 0.2)
            finalStatus = currentStatus()
        }
        let elapsed = Date().timeIntervalSince(timestampBeforeRequest)
        print("[LocationAuthorizer] CLAuthorizationStatus after request: \(describe(finalStatus)) " +
              "(took \(String(format: "%.2f", elapsed))s)")
        return finalStatus == .authorizedAlways
    }

    private func currentStatus() -> CLAuthorizationStatus {
        return manager.authorizationStatus
    }

    private func describe(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorizedAlways: return "authorizedAlways"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        // Kept for conformance/documentation purposes even though it's been observed not to
        // fire in this scenario — requestAuthorizationIfNeeded() no longer depends on it.
    }
}
