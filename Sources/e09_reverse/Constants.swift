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

import CoreBluetooth

// MARK: - Eyevue BLE Protocol Constants

// Service and Characteristic UUIDs
public let UUID_SERVICE = CBUUID(string: "0000aa12-0000-1000-8000-00805F9B34FB")
public let UUID_CMD_WRITE = CBUUID(string: "0000aa13-0000-1000-8000-00805F9B34FB")
public let UUID_CMD_NOTIFY = CBUUID(string: "0000aa14-0000-1000-8000-00805F9B34FB")
public let UUID_PHOTO_NOTIFY = CBUUID(string: "0000aa15-0000-1000-8000-00805F9B34FB")
public let UUID_2902 = CBUUID(string: "00002902-0000-1000-8000-00805f9b34fb")

// Command codes
public let CMD_GET_BATTERY: UInt8 = 0x17
public let CMD_GET_CAPACITY: UInt8 = 0x16
public let CMD_VOICE_COMMAND: UInt8 = 0x06
public let CMD_RECORD_AUDIO: UInt8 = 0x34
public let CMD_TAKE_PHOTO: UInt8 = 0x22

/// Asks for the number of stored thumbnails (param 0x00); the answer arrives as 0x42, which the glasses
/// also push by themselves whenever a new photo/video/audio file is saved.
public let CMD_APP_PULL_THUMBNAIL_COUNT: UInt8 = 0x40
public let CMD_APP_RECEIVE_THUMBNAIL_COUNT: UInt8 = 0x42
public let CMD_GET_DEVICE_INFO: UInt8 = 0x55
public let CMD_CUSTOMER_PID_VID: UInt8 = 0x64
public let CMD_GET_SUPPORT_FUNCTION: UInt8 = 0x95
public let CMD_GET_VOICE_ASSISTANT_STATUS: UInt8 = 0x71
public let CMD_APP_RECEIVE_VOICE_DATA: UInt8 = 0x46

// Experimental-probe-only command codes
public let CMD_APP_START_VOICE_RECOGNITION: UInt8 = 0x57
public let CMD_APP_STOP_VOICE_RECOGNITION: UInt8 = 0x56
public let CMD_DEVICE_PHOTO_RECOGNITION: UInt8 = 0x0A

// Wake word and voice stream constants
public let CMD_WAKE_WORD_START: UInt8 = 0x97
public let CMD_VOICE_STREAM_END: UInt8 = 0x99

// File-transfer protocol (photo capture) command codes
public let CMD_PHOTO_START: UInt8 = 0x97
public let CMD_PHOTO_TRANS: UInt8 = 0x98
public let CMD_PHOTO_END: UInt8 = 0x99

// Command Parameters
public let PARAM_BATTERY_CAPACITY: UInt8 = 0x00
public let PARAM_VOICE_COMMAND_ON: UInt8 = 0x31
public let PARAM_VOICE_COMMAND_OFF: UInt8 = 0x30
public let PARAM_RECORD_AUDIO_START: UInt8 = 0x01
public let PARAM_RECORD_AUDIO_END: UInt8 = 0x00
public let PARAM_TAKE_PHOTO_HIGH_QUALITY: UInt8 = 0x31
public let PARAM_TAKE_PHOTO_THUMBNAIL: UInt8 = 0x30
public let PARAM_VOICE_RECOGNITION_CANCEL: UInt8 = 0x00
public let PARAM_AI_VOICE_CANCEL: UInt8 = 0x01
public let PARAM_GET_WIFI_AP: UInt8 = 0x30
public let PARAM_GET_WIFI_P2P: UInt8 = 0x31

// Start of Frame (SOF) markers
public let SOF_APP_BLE: [UInt8] = [0xAB, 0x55]
public let SOF_BLE_APP: [UInt8] = [0xAC, 0x55]

// Additional command codes for extended validation coverage (see VALIDATION_PLAN.md)
public let CMD_SET_VOICE_ASSISTANT_STATUS: UInt8 = 0x72
public let CMD_APP_CANCEL_VOICE_RECOGNITION: UInt8 = 0x49
public let CMD_APP_CANCEL_AI_VOICE: UInt8 = 0x51
public let CMD_OPEN_WIFI: UInt8 = 0x39
public let CMD_APP_RECEIVE_WIFI_INFO: UInt8 = 0x25
public let CMD_ACTION_SYNC: UInt8 = 0x45

/// Clock synchronisation (spec §12.3): payload = [year-2000, month, day, hour, minute, second] in the
/// phone's LOCAL time. The glasses' clock names the media files, and the official app sends this command on
/// every connection, so a driver should do the same. (On the one unit tested the clock was already correct;
/// an earlier "40 minutes behind" note was a mistaken reading and has been withdrawn.)
public let CMD_TIME: UInt8 = 0x59

// Live preview (RTSP-over-WiFi, see REVERSE_ENGINEERING doc §9.6) — reuses the same
// APP_RECEIVE_WIFI_INFO handshake as OPEN_WIFI above; GET_SUPPORT_LIVE (Command.java's 102/0x66)
// is dead code in the real app (never actually sent) — live-support is really bit 0 of the
// existing GET_SUPPORT_FUNCTION bitmask (see validateSupportFunction's "live" flag).
public let CMD_APP_LIVE: UInt8 = 0x67
public let PARAM_LIVE_TYPE_AP: UInt8 = 0x30
public let PARAM_LIVE_TYPE_P2P: UInt8 = 0x31

// WiFi session cleanup (sent by the real app when leaving a WiFi-import/live screen). Per
// iec.java:stopP2pWifiConnect() in the decompiled app, value2 alongside WIFI_FILE_DOWNLOAD_FINISH
// is what actually tells the glasses whether to DELETE the just-imported media from their own
// storage: CLEAR_THUMBNAIL (0) clears/deletes (sent only when every listed file downloaded
// successfully), NOT_CLEAR (1) leaves it untouched (sent when nothing downloaded). A partial
// success instead sends FINISH_NUN (49) as value1 with the actual downloaded count as value2.
public let CMD_FILE_DOWNLOAD_FINISH: UInt8 = 0x44
public let PARAM_WIFI_FILE_DOWNLOAD_FINISH: UInt8 = 0x30
public let PARAM_WIFI_FILE_DOWNLOAD_FINISH_NUN: UInt8 = 0x31
public let PARAM_WIFI_FILE_DOWNLOAD_NOT_CLEAR: UInt8 = 0x01
public let PARAM_WIFI_FILE_DOWNLOAD_CLEAR_THUMBNAIL: UInt8 = 0x00

// Gesture-action mapping (see REVERSE_ENGINEERING doc §14.4) — these 6 commandIds serve BOTH as
// glasses->app notifications (reporting the currently-assigned action for a gesture, pushed after
// APP_GET_DEVICE_STATUS or after a write) and as app->glasses commands (assigning a NEW action to
// that gesture) — confirmed via real call sites in EyevueDeviceGestureActivity.java.
public let CMD_GESTURE_SWIPE_FRONT: UInt8 = 0x07
public let CMD_GESTURE_SWIPE_BACK: UInt8 = 0x08
public let CMD_GESTURE_CLICK: UInt8 = 0x09
public let CMD_GESTURE_DOUBLE_CLICK: UInt8 = 0x10
public let CMD_GESTURE_TRIPLE_CLICK: UInt8 = 0x11
public let CMD_GESTURE_RECOVER: UInt8 = 0x43
public let CMD_APP_GET_DEVICE_STATUS: UInt8 = 0x48
public let PARAM_GET_DEVICE_STATUS: UInt8 = 0x00

// Action codes assignable to a gesture — the same 5-value vocabulary (0x30-0x34) also used by
// AI_SET_VOLUME/SWITCH_MUSIC elsewhere in the protocol.
public let PARAM_ACTION_VOLUME_SMALL: UInt8 = 0x30
public let PARAM_ACTION_VOLUME_BIG: UInt8 = 0x31
public let PARAM_ACTION_PAUSE_PLAY_ANSWER_HANGUP: UInt8 = 0x32
public let PARAM_ACTION_MUSIC_PREV: UInt8 = 0x33
public let PARAM_ACTION_MUSIC_NEXT: UInt8 = 0x34

// Scan duration
public let scanDuration: TimeInterval = 20