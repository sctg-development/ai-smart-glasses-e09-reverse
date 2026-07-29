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

    /// Retrieves the exact two pieces of information the real Eyevue app sends to its cloud OTA
    /// check-for-update endpoint (`GET .../app/ota/getNewOtaPackage?deviceVersion=...&code=...`,
    /// see `../firmware_downloader`'s README for the full endpoint writeup): the on-device BT
    /// firmware version (`GET_DEVICE_INFO`, 0x55) and the project+customer code
    /// (`CUSTOMER_PID_VID`, 0x64, `getCustomer()` in the decompiled app). Prints both, plus a
    /// ready-to-copy `firmware_downloader` command line using exactly what the real app would
    /// send as `deviceVersion`/`code`.
    ///
    /// ⚠️ Naming trap: the cloud API's `deviceVersion` query parameter is the BT version (bytes
    /// 0-2 of the `GET_DEVICE_INFO` payload), NOT the single-byte `deviceVersion` field also
    /// present later in that same response (byte 6, decoded separately by `validateDeviceInfo`) —
    /// those are two unrelated things that happen to share a name.
    func validateOtaCheckInfo() -> Bool {
        guard let peripheral = connectingPeripheral, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else {
            print("[validateOtaCheckInfo] Device or characteristic not available")
            return false
        }

        print("[validateOtaCheckInfo] Retrieving BT firmware version (GET_DEVICE_INFO, 0x55)...")
        drainStaleResponseSignal()
        expectedResponseCommandId = CMD_GET_DEVICE_INFO
        let deviceInfoFrame = buildBleFrame(commandId: CMD_GET_DEVICE_INFO, payload: [0x00])
        print("[validateOtaCheckInfo] Frame sent: " +
              deviceInfoFrame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        peripheral.writeValue(deviceInfoFrame, for: characteristic, type: .withResponse)

        let deviceInfoWait = responseSemaphore.wait(timeout: .now() + .seconds(5))
        expectedResponseCommandId = nil
        guard deviceInfoWait != .timedOut, let deviceInfoResponse = lastResponse else {
            print("[validateOtaCheckInfo] Timeout waiting for GET_DEVICE_INFO response")
            return false
        }
        lastResponse = nil

        guard let parsedDeviceInfo = parseBleFrame(data: deviceInfoResponse),
              parsedDeviceInfo.commandId == CMD_GET_DEVICE_INFO else {
            print("[validateOtaCheckInfo] Unexpected or unparseable GET_DEVICE_INFO response")
            return false
        }
        guard parsedDeviceInfo.payload.count >= 3 else {
            print("[validateOtaCheckInfo] GET_DEVICE_INFO payload too short (need >= 3 bytes, " +
                  "got \(parsedDeviceInfo.payload.count))")
            return false
        }
        let btVersionBytes = parsedDeviceInfo.payload
        let btVersion = "\(btVersionBytes[0]).\(btVersionBytes[1]).\(btVersionBytes[2])"
        print("[validateOtaCheckInfo] ✅ BT version (cloud API's \"deviceVersion\"): \(btVersion)")

        Thread.sleep(forTimeInterval: 0.5)

        print("[validateOtaCheckInfo] Retrieving project+customer code (CUSTOMER_PID_VID, 0x64)...")
        drainStaleResponseSignal()
        expectedResponseCommandId = CMD_CUSTOMER_PID_VID
        // Matches getCustomer()'s raw frame in the decompiled app exactly: no payload at all
        // (SOF, length=2, commandId=0x64, crc=0x64) — not a zero-parameter payload like most
        // other queries in this protocol.
        let customerFrame = buildBleFrame(commandId: CMD_CUSTOMER_PID_VID, payload: [])
        print("[validateOtaCheckInfo] Frame sent: " +
              customerFrame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        peripheral.writeValue(customerFrame, for: characteristic, type: .withResponse)

        let customerWait = responseSemaphore.wait(timeout: .now() + .seconds(5))
        expectedResponseCommandId = nil
        guard customerWait != .timedOut, let customerResponse = lastResponse else {
            print("[validateOtaCheckInfo] Timeout waiting for CUSTOMER_PID_VID response")
            return false
        }
        lastResponse = nil

        guard let parsedCustomer = parseBleFrame(data: customerResponse),
              parsedCustomer.commandId == CMD_CUSTOMER_PID_VID else {
            print("[validateOtaCheckInfo] Unexpected or unparseable CUSTOMER_PID_VID response")
            return false
        }
        guard parsedCustomer.payload.count >= 8 else {
            print("[validateOtaCheckInfo] CUSTOMER_PID_VID payload too short to decode " +
                  "(need >= 8 bytes, got \(parsedCustomer.payload.count))")
            return false
        }

        let project = decodeNullStrippedUtf8(Array(parsedCustomer.payload[0..<4]))
        let customer = decodeNullStrippedUtf8(Array(parsedCustomer.payload[4..<8]))
        let code = project + customer
        print("[validateOtaCheckInfo] ✅ project=\"\(project)\" customer=\"\(customer)\" -> code=\"\(code)\"")

        print("""

        [validateOtaCheckInfo] Ready-to-use firmware_downloader command:
          ./firmware_downloader --device-version \(btVersion) --code \(code) --check-only
        """)

        return true
    }

    /// Strips 0x00 padding bytes, then decodes as UTF-8 — matches
    /// `CustomerCmdBean.filterNullBytes()` in the decompiled app.
    private func decodeNullStrippedUtf8(_ bytes: [UInt8]) -> String {
        let stripped = bytes.filter { $0 != 0 }
        return String(bytes: stripped, encoding: .utf8) ?? "(undecodable: \(bytes))"
    }
}
