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

/// One file entry from the glasses' `app/getfilelist` response, regardless of which wire format
/// it arrived in (see `WifiMediaFileListParser` below) — field names/types otherwise match
/// `com.eyevue.common.bean.FileListParser.FileItem` in the decompiled app (REVERSE_ENGINEERING
/// doc §9.5).
struct WifiMediaFileItem {
    let name: String
    let fpath: String
    let size: Int64
    let timecode: Int64
    let time: String
    let attr: Int
}

/// Parses the `app/getfilelist` XML response the same way `FileListParser.parseXml()` does in the
/// decompiled app: a flat sequence of `<File>` elements, each with `<NAME>`, `<FPATH>`, `<SIZE>`,
/// `<TIMECODE>`, `<TIME>`, `<ATTR>` children — the wrapping root element's name doesn't matter,
/// exactly like the original parser (it matches on the "File" tag name alone, regardless of nesting).
final class WifiMediaFileListXMLParser: NSObject, XMLParserDelegate {
    private(set) var items: [WifiMediaFileItem] = []

    private var currentText = ""
    private var inFile = false
    private var name = "", fpath = "", time = ""
    private var size: Int64 = 0, timecode: Int64 = 0, attr = 0

    static func parse(_ xml: String) -> [WifiMediaFileItem] {
        guard let data = xml.data(using: .utf8) else { return [] }
        let delegate = WifiMediaFileListXMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.items
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""
        if elementName == "File" {
            inFile = true
            name = ""; fpath = ""; time = ""; size = 0; timecode = 0; attr = 0
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser, didEndElement elementName: String,
        namespaceURI: String?, qualifiedName qName: String?
    ) {
        guard inFile else { return }
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "NAME": name = text
        case "FPATH": fpath = text
        case "SIZE": size = Int64(text) ?? 0
        case "TIMECODE": timecode = Int64(text) ?? 0
        case "TIME": time = text
        case "ATTR": attr = Int(text) ?? 0
        case "File":
            items.append(WifiMediaFileItem(name: name, fpath: fpath, size: size, timecode: timecode, time: time, attr: attr))
            inFile = false
        default: break
        }
    }
}

/// Matches the REAL response observed from `app/getfilelist` on this hardware — JSON, not the
/// XML `FileListParser` format found in the decompiled app (that parser presumably serves a
/// different hardware/firmware variant; the `PhotoApBean`-style JSON alternative was already
/// anticipated in REVERSE_ENGINEERING doc §9.5's "XML or JSON" note, and JSON is what this unit
/// actually sends):
/// ```json
/// {"result":0,"info":[{"folder":"EVENT","files":[{"name":"EVENT/2026...jpg","size":350,
///  "createtimestr":"20260719184934","type":1}],"count":4},{"folder":"AAC","files":[...]}]}
/// ```
/// `name` already includes the folder prefix (e.g. "EVENT/xxx.jpg"), so it's used as-is when
/// building the download URL (`http://192.168.169.1/` + name) — matching how the file list
/// itself groups entries by folder.
private struct WifiMediaJSONResponse: Decodable {
    struct Folder: Decodable {
        struct FileEntry: Decodable {
            let name: String
            let size: Int64
            let createtimestr: String
            let type: Int
        }
        let folder: String
        let files: [FileEntry]
        let count: Int
    }
    let result: Int
    let info: [Folder]
}

/// Tries the JSON format first (confirmed on real hardware), falling back to the XML
/// `FileListParser` format from the decompiled app in case a different hardware/firmware variant
/// sends that instead.
enum WifiMediaFileListParser {
    static func parse(_ responseBody: String) -> [WifiMediaFileItem] {
        if let data = responseBody.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(WifiMediaJSONResponse.self, from: data) {
            return decoded.info.flatMap { folder in
                folder.files.map { file in
                    WifiMediaFileItem(
                        name: file.name, fpath: "", size: file.size,
                        timecode: Int64(file.createtimestr) ?? 0, time: file.createtimestr, attr: file.type
                    )
                }
            }
        }
        return WifiMediaFileListXMLParser.parse(responseBody)
    }
}

extension BleProbe {

    /// EXPLORATORY AND DESTRUCTIVE: a full media round-trip over the WiFi import channel (REVERSE_
    /// ENGINEERING doc §9.5) — opens the glasses' WiFi access point (`OPEN_WIFI`), joins it
    /// automatically (`WifiAutoJoiner`), fetches and parses the XML file list
    /// (`http://192.168.169.1/app/getfilelist`), downloads every listed file, and — ONLY if every
    /// single one downloaded successfully — sends the EXACT BLE signal the real app sends after a
    /// fully successful import (`fileDownloadFinish(WIFI_FILE_DOWNLOAD_FINISH,
    /// WIFI_FILE_DOWNLOAD_CLEAR_THUMBNAIL)`, commandId 0x44/68) to tell the glasses to delete that
    /// media from their own storage — mirroring `iec.java:stopP2pWifiConnect()` exactly, including
    /// its safety property: any download failure sends the `FINISH_NUN`/partial-count variant
    /// instead, which the real app's own logic never treats as a delete signal.
    ///
    /// THIS DELETES REAL MEDIA FROM THE GLASSES if every download succeeds — prompts for an
    /// explicit typed confirmation before touching anything irreversible, and only ever sends the
    /// delete signal after every file is already safely saved locally.
    func probeWifiMediaListDownloadAndClear() -> Bool {
        print("[probeWifiMediaListDownloadAndClear] Sending OPEN_WIFI (AP mode)...")

        guard let peripheral = connectingPeripheral, let characteristic = cmdWriteCharacteristic,
              characteristic.properties.contains(.write) else {
            print("[probeWifiMediaListDownloadAndClear] Device or characteristic not available")
            return false
        }

        drainStaleResponseSignal()
        expectedResponseCommandId = CMD_APP_RECEIVE_WIFI_INFO
        let frame = buildBleFrame(commandId: CMD_OPEN_WIFI, payload: [PARAM_GET_WIFI_AP])
        print("[probeWifiMediaListDownloadAndClear] Frame sent: " +
              frame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        peripheral.writeValue(frame, for: characteristic, type: .withResponse)

        let waitResult = responseSemaphore.wait(timeout: .now() + .seconds(10))
        expectedResponseCommandId = nil
        guard waitResult != .timedOut, let responseData = lastResponse else {
            print("[probeWifiMediaListDownloadAndClear] No APP_RECEIVE_WIFI_INFO response within 10s")
            return false
        }
        lastResponse = nil
        guard let parsedFrame = parseBleFrame(data: responseData), parsedFrame.commandId == CMD_APP_RECEIVE_WIFI_INFO else {
            print("[probeWifiMediaListDownloadAndClear] Unexpected or unparseable response")
            return false
        }

        var payloadBytes = parsedFrame.payload
        while payloadBytes.last == 0 { payloadBytes.removeLast() }
        let ssid = String(bytes: payloadBytes, encoding: .utf8) ?? "(undecodable: \(payloadBytes))"
        print("[probeWifiMediaListDownloadAndClear] ✅ Glasses opened a WiFi access point, SSID: \"\(ssid)\"")

        print("[probeWifiMediaListDownloadAndClear] Attempting to join automatically via coreWLAN...")
        let timestampForWifiJoin = Date()
        let joinResult = WifiAutoJoiner.join(ssid: ssid, password: "12345678")
        if joinResult.success {
            let elapsed = Date().timeIntervalSince(timestampForWifiJoin)
            print("[probeWifiMediaListDownloadAndClear] ✅ Auto-join succeeded: \(joinResult.message) (took \(String(format: "%.1f", elapsed))s)")
        } else {
            print("[probeWifiMediaListDownloadAndClear] ⚠️ Auto-join failed (\(joinResult.message)) — falling back to manual join")
            print("""

            [probeWifiMediaListDownloadAndClear] MANUAL STEP REQUIRED:
              1. Open System Settings > Wi-Fi on this Mac.
              2. Join "\(ssid)" using password "12345678".
              3. Come back here and press enter once connected.
            """)
            print("[probeWifiMediaListDownloadAndClear] Press enter once joined to \"\(ssid)\"...")
            _ = readLine()
        }

        let fileListURL = "http://192.168.169.1/app/getfilelist"
        print("[probeWifiMediaListDownloadAndClear] Fetching \(fileListURL)...")
        guard let responseBody = fetchURL(fileListURL), !responseBody.isEmpty else {
            print("[probeWifiMediaListDownloadAndClear] ❌ Could not fetch the file list " +
                  "(still associating? try manually: curl \(fileListURL))")
            return false
        }

        let items = WifiMediaFileListParser.parse(responseBody)
        guard !items.isEmpty else {
            print("[probeWifiMediaListDownloadAndClear] Glasses reported an empty media list " +
                  "(or the response matched neither the JSON nor the XML format this parser " +
                  "understands — raw response below):")
            print(responseBody.count > 500 ? String(responseBody.prefix(500)) + "... (truncated)" : responseBody)
            return true
        }

        print("[probeWifiMediaListDownloadAndClear] Found \(items.count) file(s) on the glasses:")
        for (index, item) in items.enumerated() {
            print("  #\(index + 1): \(item.name)  (\(item.size) bytes, \(item.time))")
        }

        print("""

        [probeWifiMediaListDownloadAndClear] ⚠️  DESTRUCTIVE ACTION WARNING: if ALL \(items.count) \
        file(s) listed above download successfully, this test will send the SAME BLE signal the \
        real app sends after a fully successful import — telling the glasses to DELETE this media \
        from their own storage. This cannot be undone on the glasses' side. Every file is saved \
        locally BEFORE any delete signal is sent, and the delete signal is only ever sent if \
        every single download actually succeeded (a partial/failed download instead sends the \
        same non-destructive signal the real app sends in that case) — but make sure you actually \
        want this media removed from the glasses before proceeding.
        """)
        print("[probeWifiMediaListDownloadAndClear] Type YES (all caps) to proceed with download + clear, anything else to abort:")
        guard readLine() == "YES" else {
            print("[probeWifiMediaListDownloadAndClear] Aborted by user — nothing downloaded, nothing deleted")
            return false
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
        let downloadDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("wifi_media_\(timestamp)")
        try? FileManager.default.createDirectory(at: downloadDir, withIntermediateDirectories: true)
        print("[probeWifiMediaListDownloadAndClear] Saving to \(downloadDir.path)/")

        var successCount = 0
        for (index, item) in items.enumerated() {
            // Matches iec.java:startDownLoad()'s AP-mode branch exactly: f00.h0 ("http://192.168.169.1/")
            // + the raw NAME field, untouched (NAME may already carry a path-like prefix).
            let url = "http://192.168.169.1/" + item.name
            let localFileName = (item.name as NSString).lastPathComponent
            let destination = downloadDir.appendingPathComponent(localFileName.isEmpty ? "file_\(index + 1)" : localFileName)
            print("[probeWifiMediaListDownloadAndClear] Downloading #\(index + 1)/\(items.count): \(url)")
            if downloadFile(from: url, to: destination) {
                successCount += 1
                print("[probeWifiMediaListDownloadAndClear] ✅ Saved to \(destination.path)")
            } else {
                print("[probeWifiMediaListDownloadAndClear] ❌ Failed to download \(item.name)")
            }
        }

        print("[probeWifiMediaListDownloadAndClear] Downloaded \(successCount)/\(items.count) file(s) successfully")

        // Mirror iec.java:stopP2pWifiConnect() exactly: only ever signal CLEAR when every single
        // file downloaded — a partial or total failure sends the non-destructive variants instead.
        if successCount == 0 {
            sendWifiFileDownloadFinish(value1: PARAM_WIFI_FILE_DOWNLOAD_FINISH, value2: PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR)
            print("[probeWifiMediaListDownloadAndClear] Sent NOT_CLEAR signal (nothing downloaded) — glasses storage left untouched")
        } else if successCount == items.count {
            sendWifiFileDownloadFinish(value1: PARAM_WIFI_FILE_DOWNLOAD_FINISH, value2: PARAM_WIFI_FILE_DOWNLOAD_CLEAR_THUMBNAIL)
            print("[probeWifiMediaListDownloadAndClear] ✅ Sent CLEAR signal — glasses should now delete this media from their own storage")
        } else {
            sendWifiFileDownloadFinish(value1: PARAM_WIFI_FILE_DOWNLOAD_FINISH_NUN, value2: UInt8(min(successCount, 255)))
            print("[probeWifiMediaListDownloadAndClear] Sent partial-count signal (\(successCount)/\(items.count)) — " +
                  "matching the real app's own partial-failure behavior, no delete requested")
        }

        return successCount == items.count
    }

    private func sendWifiFileDownloadFinish(value1: UInt8, value2: UInt8) {
        guard let peripheral = connectingPeripheral, let characteristic = cmdWriteCharacteristic else { return }
        let frame = buildBleFrame(commandId: CMD_FILE_DOWNLOAD_FINISH, payload: [value1, value2])
        print("[probeWifiMediaListDownloadAndClear] Frame sent: " +
              frame.map { String(format: "0x%02X", $0) }.joined(separator: " "))
        peripheral.writeValue(frame, for: characteristic, type: .withResponse)
    }

    /// Downloads `urlString` to `destination` via `curl`, failing (returning false) on any
    /// non-2xx HTTP status (`-f`) rather than saving an error page as if it were the file.
    private func downloadFile(from urlString: String, to destination: URL, timeout: TimeInterval = 30.0) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-s", "-f", "--max-time", String(Int(timeout)), "-o", destination.path, urlString]
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 && FileManager.default.fileExists(atPath: destination.path)
    }
}
