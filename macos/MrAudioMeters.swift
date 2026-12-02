import Cocoa
import SwiftUI
import AVFoundation
import CoreAudio
import AudioToolbox
import Accelerate
import IOKit
import IOKit.hid
import Carbon
import ScreenCaptureKit
import CoreMedia
import Foundation

// MARK: - Diagnostic File Logger
final class AudioLogger {
    static let shared = AudioLogger()
    private let queue = DispatchQueue(label: "es.mrmo.mraudiometers.logger", qos: .utility)
    private let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f
    }()
    let path: String = {
        let dir = "\(NSHomeDirectory())/Desktop/PixelProCam"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return "\(dir)/mraudiometers_debug.log"
    }()
    private init() {
        let hdr = "=== Mr. Audio Meters v2.7 Started at \(Date()) ===\n"
        try? hdr.write(toFile: path, atomically: true, encoding: .utf8)
    }
    func log(_ cat: String, _ msg: String) {
        let line = "[\(df.string(from: Date()))] [\(cat)] \(msg)\n"
        queue.async {
            if let h = FileHandle(forWritingAtPath: self.path) {
                h.seekToEndOfFile()
                if let d = line.data(using: .utf8) { h.write(d) }
                try? h.close()
            }
        }
    }
}

// MARK: - Launch at Login Helper (~/Library/LaunchAgents)
final class LaunchAgentManager {
    static let label = "es.mrmo.MrAudioMeters"
    static var plistURL: URL {
        URL(fileURLWithPath: "\(NSHomeDirectory())/Library/LaunchAgents/\(label).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        let fm = FileManager.default
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let appPath: String = {
                if fm.fileExists(atPath: "/Applications/Mr. Audio Meters.app") {
                    return "/Applications/Mr. Audio Meters.app"
                } else if Bundle.main.bundlePath.hasSuffix(".app") {
                    return Bundle.main.bundlePath
                }
                return "\(NSHomeDirectory())/Desktop/PixelProCam/Mr. Audio Meters.app"
            }()
            let plist: [String: Any] = [
                "Label": label,
                "ProgramArguments": ["/usr/bin/open", "-a", appPath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        } else {
            try? fm.removeItem(at: plistURL)
        }
    }
}

// MARK: - System-Wide Global Hotkey Manager (⌘⇧M Mute — Works Over Full-Screen Apps!)
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var onMuteToggle: (() -> Void)?

    func registerMuteHotkey() {
        unregister()
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData -> OSStatus in
                guard let ud = userData else { return noErr }
                let mgr = Unmanaged<GlobalHotkeyManager>.fromOpaque(ud).takeUnretainedValue()
                DispatchQueue.main.async { mgr.onMuteToggle?() }
                return noErr
            },
            1, &eventType, selfPtr, &handlerRef
        )
        let hotKeyID = EventHotKeyID(signature: OSType(0x4D52414D), id: 1) // 'MRAM'
        RegisterEventHotKey(UInt32(kVK_ANSI_M), UInt32(cmdKey | shiftKey), hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let hk = hotKeyRef { UnregisterEventHotKey(hk); hotKeyRef = nil }
        if let hr = handlerRef { RemoveEventHandler(hr); handlerRef = nil }
    }
}

// MARK: - CoreAudio Input Device Discovery & Hardware Gain
struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let sampleRate: Double
    let inputChannels: Int
}

final class CoreAudioHelper {
    static func listInputDevices() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr else { return [] }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else { return [] }

        var result: [AudioInputDevice] = []
        for devId in ids {
            let channels = inputChannelCount(for: devId)
            guard channels > 0 else { continue }
            let name = stringProperty(kAudioDevicePropertyDeviceNameCFString, deviceId: devId) ?? "Audio Input"
            let uid = stringProperty(kAudioDevicePropertyDeviceUID, deviceId: devId) ?? "\(devId)"
            let sr = sampleRate(for: devId)
            result.append(AudioInputDevice(id: devId, uid: uid, name: name, sampleRate: sr, inputChannels: channels))
        }
        return result
    }

    static func defaultInputDeviceID() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devId: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devId)
        return devId
    }

    @discardableResult
    static func setDefaultInputDevice(deviceId: AudioDeviceID) -> Bool {
        var dev = deviceId
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, size, &dev) == noErr
    }

    static func defaultOutputDeviceID() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devId: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devId)
        return devId
    }

    static func isBluetoothDevice(deviceId: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    static func protectRodeFromBluetoothMicHijack() -> String? {
        let defIn = defaultInputDeviceID()
        guard defIn != 0, isBluetoothDevice(deviceId: defIn), let rodeId = findRodeNT1DeviceID() else { return nil }
        let btName = stringProperty(kAudioDevicePropertyDeviceNameCFString, deviceId: defIn) ?? "Bluetooth"
        if setDefaultInputDevice(deviceId: rodeId) {
            return btName
        }
        return nil
    }

    static func unmuteDefaultOutputIfNeeded() -> String? {
        let outId = defaultOutputDeviceID()
        guard outId != 0 else { return nil }
        var muteAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectHasProperty(outId, &muteAddr) {
            var muted: UInt32 = 0
            var sz = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(outId, &muteAddr, 0, nil, &sz, &muted) == noErr, muted == 1 {
                var settable: DarwinBoolean = false
                AudioObjectIsPropertySettable(outId, &muteAddr, &settable)
                if settable.boolValue {
                    var unmute: UInt32 = 0
                    if AudioObjectSetPropertyData(outId, &muteAddr, 0, nil, sz, &unmute) == noErr {
                        return stringProperty(kAudioDevicePropertyDeviceNameCFString, deviceId: outId) ?? "Output"
                    }
                }
            }
        }
        return nil
    }

    static func findRodeNT1DeviceID() -> AudioDeviceID? {
        let list = listInputDevices()
        return list.first(where: { $0.name.localizedCaseInsensitiveContains("NT1") })?.id
            ?? list.first(where: { $0.name.localizedCaseInsensitiveContains("RØDE") || $0.name.localizedCaseInsensitiveContains("RODE") })?.id
    }

    static func getInputGainDb(deviceId: AudioDeviceID) -> Double? {
        for elem: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(deviceId, &addr) {
                var db: Float32 = 0
                var sz = UInt32(MemoryLayout<Float32>.size)
                if AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &sz, &db) == noErr {
                    return Double(db)
                }
            }
        }
        return nil
    }

    static func getInputGainRange(deviceId: AudioDeviceID) -> (Double, Double) {
        for elem: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeRangeDecibels,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(deviceId, &addr) {
                var rng = AudioValueRange()
                var sz = UInt32(MemoryLayout<AudioValueRange>.size)
                if AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &sz, &rng) == noErr {
                    return (rng.mMinimum, rng.mMaximum)
                }
            }
        }
        return (0.0, 60.0)
    }

    @discardableResult
    static func setInputGainDb(deviceId: AudioDeviceID, db: Double) -> Bool {
        let (minDb, maxDb) = getInputGainRange(deviceId: deviceId)
        var clamped = Float32(max(minDb, min(maxDb, db)))
        for elem: UInt32 in [0, 1] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeDecibels,
                mScope: kAudioObjectPropertyScopeInput,
                mElement: elem
            )
            if AudioObjectHasProperty(deviceId, &addr) {
                var settable: DarwinBoolean = false
                AudioObjectIsPropertySettable(deviceId, &addr, &settable)
                if settable.boolValue {
                    let sz = UInt32(MemoryLayout<Float32>.size)
                    if AudioObjectSetPropertyData(deviceId, &addr, 0, nil, sz, &clamped) == noErr {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func inputChannelCount(for devId: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(devId, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(devId, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = raw.assumingMemoryBound(to: AudioBufferList.self)
        return UnsafeMutableAudioBufferListPointer(list).reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, deviceId: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceId, &addr, 0, nil, &size, &cfStr) == noErr,
              let val = cfStr?.takeRetainedValue() else { return nil }
        return val as String
    }

    private static func sampleRate(for devId: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sr: Double = 48000.0
        var size = UInt32(MemoryLayout<Double>.size)
        AudioObjectGetPropertyData(devId, &addr, 0, nil, &size, &sr)
        return sr
    }

    static func getPhysicalStreamBadge(deviceId: AudioDeviceID) -> (label: String, isFloat32: Bool) {
        var streamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(deviceId, &streamAddr, 0, nil, &dataSize) == noErr,
           dataSize >= UInt32(MemoryLayout<AudioStreamID>.size) {
            let count = Int(dataSize) / MemoryLayout<AudioStreamID>.size
            var streams = [AudioStreamID](repeating: 0, count: count)
            if AudioObjectGetPropertyData(deviceId, &streamAddr, 0, nil, &dataSize, &streams) == noErr,
               let firstStream = streams.first {
                var fmtAddr = AudioObjectPropertyAddress(
                    mSelector: kAudioStreamPropertyPhysicalFormat,
                    mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain
                )
                var asbd = AudioStreamBasicDescription()
                var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioObjectGetPropertyData(firstStream, &fmtAddr, 0, nil, &fmtSize, &asbd) == noErr {
                    let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
                    let bits = Int(asbd.mBitsPerChannel)
                    let khz = Int((asbd.mSampleRate / 1000.0).rounded())
                    if isFloat && bits == 32 {
                        return ("32-bit Float • \(khz)kHz", true)
                    } else if bits > 0 {
                        return ("\(bits)-bit • \(khz)kHz", false)
                    }
                }
            }
        }
        let khz = Int((sampleRate(for: deviceId) / 1000.0).rounded())
        return ("24-bit • \(khz)kHz", false)
    }
}

// MARK: - OBS WebSocket v5 Bridge (Controls AI RNNoise Filter, Lip-Sync Offset & Mic Mute)
final class OBSWebSocketBridge: NSObject {
    private var wsTask: URLSessionWebSocketTask?
    private lazy var session: URLSession = URLSession(configuration: .default)
    private var reconnectTimer: Timer?
    private var isIdentified = false
    private(set) var targetMicName = "RØDE NT1 5th Gen"
    private let rnnoiseFilterName = "ИИ-Шумоподавление (RNNoise)"
    private var hasRnnoiseFilter = false
    private var currentRnnoiseEnabled = false
    private var baseLipSyncOffsetMs: Int = 35 // Auto-compensated by -15ms when RNNoise (~15ms STFT lookahead) is active!

    var onConnectionChanged: ((Bool) -> Void)?
    var onRnnoiseStateChanged: ((Bool) -> Void)?

    func start() {
        connect()
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self = self, !self.isIdentified else { return }
            self.connect()
        }
    }

    func stop() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        wsTask?.cancel(with: .normalClosure, reason: nil)
        wsTask = nil
        isIdentified = false
    }

    private func connect() {
        wsTask?.cancel(with: .normalClosure, reason: nil)
        guard let url = URL(string: "ws://127.0.0.1:4455") else { return }
        let task = session.webSocketTask(with: url)
        wsTask = task
        task.resume()
        receiveNext()
    }

    private func receiveNext() {
        wsTask?.receive { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let msg):
                if case .string(let txt) = msg, let data = txt.data(using: .utf8),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    self.handleMessage(json)
                }
                self.receiveNext()
            case .failure:
                if self.isIdentified {
                    self.isIdentified = false
                    DispatchQueue.main.async { self.onConnectionChanged?(false) }
                }
            }
        }
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return }
        wsTask?.send(.string(str)) { _ in }
    }

    private func sendReq(_ type: String, data: [String: Any], id: String = UUID().uuidString) {
        guard isIdentified else { return }
        sendJSON(["op": 6, "d": ["requestType": type, "requestId": id, "requestData": data]])
    }

    private func handleMessage(_ json: [String: Any]) {
        guard let op = json["op"] as? Int else { return }
        if op == 0 {
            sendJSON(["op": 1, "d": ["rpcVersion": 1, "eventSubscriptions": 0]])
        } else if op == 2 {
            isIdentified = true
            DispatchQueue.main.async { self.onConnectionChanged?(true) }
            sendReq("GetInputList", data: [:], id: "discover_inputs")
        } else if op == 7, let d = json["d"] as? [String: Any], let reqId = d["requestId"] as? String {
            let respData = d["responseData"] as? [String: Any] ?? [:]
            if reqId == "discover_inputs", let inputs = respData["inputs"] as? [[String: Any]] {
                if let rode = inputs.first(where: { ($0["inputName"] as? String)?.localizedCaseInsensitiveContains("RØDE") == true || ($0["inputName"] as? String)?.localizedCaseInsensitiveContains("NT1") == true }),
                   let name = rode["inputName"] as? String {
                    targetMicName = name
                    sendReq("GetSourceFilterList", data: ["sourceName": targetMicName], id: "discover_filters")
                    sendReq("GetInputAudioSyncOffset", data: ["inputName": targetMicName], id: "discover_sync")
                } else if let anyAudio = inputs.first(where: { ($0["inputKind"] as? String)?.contains("coreaudio_input") == true }),
                          let name = anyAudio["inputName"] as? String {
                    targetMicName = name
                    sendReq("GetSourceFilterList", data: ["sourceName": targetMicName], id: "discover_filters")
                    sendReq("GetInputAudioSyncOffset", data: ["inputName": targetMicName], id: "discover_sync")
                } else {
                    targetMicName = "RØDE NT1 5th Gen"
                    sendReq("CreateInput", data: [
                        "sceneName": "Сцена",
                        "inputName": targetMicName,
                        "inputKind": "coreaudio_input_capture",
                        "inputSettings": ["device_id": "default"],
                        "sceneItemEnabled": true
                    ], id: "auto_create_rode_obs")
                }
            } else if reqId == "auto_create_rode_obs" {
                sendReq("GetSourceFilterList", data: ["sourceName": targetMicName], id: "discover_filters")
            } else if reqId == "discover_filters", let filters = respData["filters"] as? [[String: Any]] {
                if let rn = filters.first(where: { ($0["filterName"] as? String) == rnnoiseFilterName || ($0["filterKind"] as? String) == "noise_suppress_filter_v2" }) {
                    hasRnnoiseFilter = true
                    let en = (rn["filterEnabled"] as? Bool) ?? false
                    currentRnnoiseEnabled = en
                    DispatchQueue.main.async { self.onRnnoiseStateChanged?(en) }
                } else {
                    hasRnnoiseFilter = false
                    currentRnnoiseEnabled = false
                }
            } else if reqId == "discover_sync", let offMs = respData["inputAudioSyncOffset"] as? Int {
                if offMs > 0 {
                    baseLipSyncOffsetMs = currentRnnoiseEnabled ? (offMs + 15) : offMs
                }
            }
        }
    }

    func setRnnoiseEnabled(_ enabled: Bool) {
        guard isIdentified else { return }
        currentRnnoiseEnabled = enabled
        if !hasRnnoiseFilter && enabled {
            sendReq("CreateSourceFilter", data: [
                "sourceName": targetMicName,
                "filterName": rnnoiseFilterName,
                "filterKind": "noise_suppress_filter_v2",
                "filterSettings": ["method": "rnnoise"]
            ], id: "create_rnnoise")
            hasRnnoiseFilter = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self = self else { return }
                self.sendReq("SetSourceFilterEnabled", data: [
                    "sourceName": self.targetMicName,
                    "filterName": self.rnnoiseFilterName,
                    "filterEnabled": enabled
                ], id: "toggle_rnnoise")
            }
        } else {
            sendReq("SetSourceFilterEnabled", data: [
                "sourceName": targetMicName,
                "filterName": rnnoiseFilterName,
                "filterEnabled": enabled
            ], id: "toggle_rnnoise")
        }
        // Auto-compensate OBS Lip-Sync offset for RNNoise ~15ms STFT lookahead latency!
        let compensatedMs = enabled ? max(0, baseLipSyncOffsetMs - 15) : baseLipSyncOffsetMs
        sendReq("SetInputAudioSyncOffset", data: [
            "inputName": targetMicName,
            "inputAudioSyncOffset": compensatedMs
        ], id: "sync_rnnoise_comp")
        DispatchQueue.main.async { self.onRnnoiseStateChanged?(enabled) }
    }

    func setObsMicMuted(_ muted: Bool) {
        guard isIdentified else { return }
        sendReq("SetInputMute", data: ["inputName": targetMicName, "inputMuted": muted], id: "obs_mute")
    }
}

// MARK: - Bulletproof Hardware Microphone Capture (AVCaptureSession -> 32-bit Float PCM)
final class MicAudioCaptureTap: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var session: AVCaptureSession?
    private let sampleQueue = DispatchQueue(label: "es.mrmo.mic.capture", qos: .userInteractive)
    var onAudioSamples: ((_ left: [Float], _ right: [Float], _ sampleRate: Double, _ channels: Int) -> Void)?
    var onActiveDeviceResolved: ((_ name: String, _ uid: String) -> Void)?
    var onError: ((String) -> Void)?

    func start(preferredUID: String, preferRode: Bool) -> Bool {
        stop()
        let ds = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        let all = ds.devices
        guard !all.isEmpty else {
            AudioLogger.shared.log("MIC-ERR", "No AVCapture audio input devices found")
            onError?("No audio input devices")
            return false
        }

        let chosen: AVCaptureDevice
        if preferRode, let rode = all.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains("NT1")
            || $0.localizedName.localizedCaseInsensitiveContains("RØDE")
            || $0.localizedName.localizedCaseInsensitiveContains("RODE")
        }) {
            chosen = rode
        } else if let exact = all.first(where: { $0.uniqueID == preferredUID }) {
            chosen = exact
        } else if let rodeFallback = all.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains("NT1")
            || $0.localizedName.localizedCaseInsensitiveContains("RØDE")
            || $0.localizedName.localizedCaseInsensitiveContains("RODE")
        }) {
            chosen = rodeFallback
        } else if let sysDef = AVCaptureDevice.default(for: .audio), all.contains(where: { $0.uniqueID == sysDef.uniqueID }) {
            chosen = sysDef
        } else {
            chosen = all[0]
        }

        let sess = AVCaptureSession()
        do {
            let input = try AVCaptureDeviceInput(device: chosen)
            guard sess.canAddInput(input) else {
                AudioLogger.shared.log("MIC-ERR", "Cannot add AVCaptureDeviceInput for \(chosen.localizedName)")
                return false
            }
            sess.addInput(input)

            let output = AVCaptureAudioDataOutput()
            output.audioSettings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
            output.setSampleBufferDelegate(self, queue: sampleQueue)
            guard sess.canAddOutput(output) else {
                AudioLogger.shared.log("MIC-ERR", "Cannot add AVCaptureAudioDataOutput for \(chosen.localizedName)")
                return false
            }
            sess.addOutput(output)
            self.session = sess
            let resolvedName = chosen.localizedName
            let resolvedUID = chosen.uniqueID
            AudioLogger.shared.log("MIC", "Starting AVCaptureSession on '\(resolvedName)' (UID=\(resolvedUID))")
            DispatchQueue.main.async { [weak self] in
                self?.onActiveDeviceResolved?(resolvedName, resolvedUID)
            }
            sampleQueue.async {
                sess.startRunning()
            }
            return true
        } catch {
            AudioLogger.shared.log("MIC-ERR", "AVCaptureDeviceInput failed: \(error.localizedDescription)")
            onError?(error.localizedDescription)
            return false
        }
    }

    func stop() {
        if let s = session {
            session = nil
            sampleQueue.async {
                if s.isRunning { s.stopRunning() }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sampleBuffer.isValid,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &ablSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        )
        guard ablSize > 0 else { return }
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: ablPtr, bufferListSize: ablSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let firstBuf = bufs.first, let mData = firstBuf.mData else { return }
        guard (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 else { return }

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let ch = max(1, Int(asbd.mChannelsPerFrame))
        var left = [Float](repeating: 0, count: numFrames)
        var right = [Float](repeating: 0, count: numFrames)

        if isNonInterleaved {
            let pL = mData.assumingMemoryBound(to: Float.self)
            let pR = (bufs.count >= 2 && bufs[1].mData != nil) ? bufs[1].mData!.assumingMemoryBound(to: Float.self) : pL
            for i in 0..<numFrames { left[i] = pL[i]; right[i] = pR[i] }
        } else {
            let p = mData.assumingMemoryBound(to: Float.self)
            for i in 0..<numFrames {
                left[i] = p[i * ch]
                right[i] = ch >= 2 ? p[i * ch + 1] : p[i * ch]
            }
        }
        onAudioSamples?(left, right, asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000, ch)
    }
}

// MARK: - macOS System Audio Capture (ScreenCaptureKit — Like Original MiniMeters!)
@available(macOS 13.0, *)
final class SystemAudioTap: NSObject, SCStreamOutput {
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "es.mrmo.systemaudio.tap", qos: .userInteractive)
    var onAudioSamples: (([Float], [Float]) -> Void)?
    var onPermissionError: ((String) -> Void)?

    func start() {
        stop()
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async { self.onPermissionError?(error.localizedDescription) }
                return
            }
            guard let display = content?.displays.first else {
                DispatchQueue.main.async { self.onPermissionError?("No display found for System Audio") }
                return
            }
            let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.capturesAudio = true
            cfg.excludesCurrentProcessAudio = true
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            // Minimal video footprint (audio-only analysis)
            cfg.width = 4
            cfg.height = 4
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 2)

            let scStream = SCStream(filter: filter, configuration: cfg, delegate: nil)
            do {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.sampleQueue)
                scStream.startCapture { [weak self] err in
                    if let err = err {
                        DispatchQueue.main.async { self?.onPermissionError?(err.localizedDescription) }
                    }
                }
                self.stream = scStream
            } catch {
                DispatchQueue.main.async { self.onPermissionError?(error.localizedDescription) }
            }
        }
    }

    func stop() {
        if let s = stream {
            s.stopCapture { _ in }
            stream = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else { return }
        let asbd = asbdPtr.pointee
        let numFrames = Int(CMSampleBufferGetNumSamples(sampleBuffer))
        guard numFrames > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        var ablSize = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &ablSize, bufferListOut: nil, bufferListSize: 0,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil
        )
        guard ablSize > 0 else { return }
        let ablRaw = UnsafeMutableRawPointer.allocate(byteCount: ablSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.assumingMemoryBound(to: AudioBufferList.self)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: ablPtr, bufferListSize: ablSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        let bufs = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard let firstBuf = bufs.first, let mData = firstBuf.mData else { return }

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        guard isFloat else { return }

        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        var left = [Float](repeating: 0, count: numFrames)
        var right = [Float](repeating: 0, count: numFrames)

        if isNonInterleaved {
            let pL = mData.assumingMemoryBound(to: Float.self)
            let pR = (bufs.count >= 2 && bufs[1].mData != nil) ? bufs[1].mData!.assumingMemoryBound(to: Float.self) : pL
            for i in 0..<numFrames { left[i] = pL[i]; right[i] = pR[i] }
        } else {
            let ch = max(1, Int(asbd.mChannelsPerFrame))
            let p = mData.assumingMemoryBound(to: Float.self)
            for i in 0..<numFrames {
                left[i] = p[i * ch]
                right[i] = ch >= 2 ? p[i * ch + 1] : p[i * ch]
            }
        }
        onAudioSamples?(left, right)
    }
}

// MARK: - RØDE NT1 5th Gen Hardware DSP State & Native USB HID + CoreAudio Controller
struct RodeDSPSettings: Codable, Equatable {
    var inputGainDb: Double = 42.0       // 0...60 dB (CoreAudio HAL)
    var hpfMode: Int = 1                 // 0 = Off, 1 = 75 Hz, 2 = 150 Hz
    var gateEnabled: Bool = true
    var gateThresholdDb: Double = -38.0  // -75...-15 dB
    var gateAttackMs: Double = 25.0      // 5...100 ms
    var gateHoldMs: Double = 50.0        // 10...300 ms
    var gateReleaseMs: Double = 200.0    // 50...500 ms
    var gateHysteresisDb: Double = -9.0  // -24...0 dB
    var compEnabled: Bool = true
    var compThresholdDb: Double = -24.0  // -50...-5 dB
    var compRatio: Double = 2.0          // 1.5...4.5
    var compAttackMs: Double = 0.8       // 0.1...10.0 ms
    var compReleaseMs: Double = 25.0     // 5.0...200.0 ms
    var compGainDb: Double = 2.0         // 0.0...9.0 dB
    var exciterEnabled: Bool = true
    var exciterMixPct: Double = 58.0     // 0...100 %
    var exciterTuneHz: Double = 3500.0   // 600...5000 Hz
    var exciterHarmonics: Int = 31       // 0...100
    var bigBottomEnabled: Bool = true
    var bigBottomDrivePct: Double = 50.0 // 0...100 %
    var bigBottomTuneHz: Double = 90.0   // 60...300 Hz

    var hpfLabel: String {
        switch hpfMode {
        case 1: return "75 Hz"
        case 2: return "150 Hz"
        default: return "OFF"
        }
    }
}

final class RodeNT1HardwareBridge {
    static let vendorID: Int = 0x19F7
    static let productID: Int = 0x0054 // RØDE NT1 5th Gen

    private static let knotPositions: [Double]   = [0, 16, 32, 48, 64, 80, 96, 112, 128, 144, 160, 176, 192, 208, 224, 240, 255]
    private static let compGainKnots: [Double]   = [0.0, 0.040745, 0.076846, 0.115246, 0.156936, 0.2006, 0.249038, 0.298383, 0.351103, 0.405098, 0.461898, 0.523498, 0.593098, 0.666498, 0.742178, 0.829168, 0.913168]
    private static let compThreshKnots: [Double] = [0.0, 0.007202, 0.015533, 0.025574, 0.037689, 0.052277, 0.069885, 0.091217, 0.117249, 0.149261, 0.189178, 0.239777, 0.305359, 0.393219, 0.516632, 0.70343, 0.999908]
    private static let compAtkKnots: [Double]    = [0.105049, 0.039488, 0.026786, 0.016562, 0.010241, 0.006332, 0.003916, 0.00242, 0.001497, 0.000925, 0.00059, 0.000352, 0.000218, 0.000135, 0.0001, 0.000066, 0.000034]
    private static let compRelKnots: [Double]    = [0.000916, 0.000662, 0.00049, 0.000363, 0.000269, 0.000199, 0.000148, 0.00011, 0.000082, 0.000061, 0.000046, 0.000034, 0.000026, 0.00002, 0.000015, 0.000012, 0.000009]
    private static let aeTune1Knots: [Double]    = [0.085938, 0.09933, 0.114763, 0.132004, 0.160022, 0.198815, 0.223869, 0.24111, 0.279855, 0.323382, 0.381417, 0.434806, 0.48222, 0.533482, 0.587054, 0.658944, 0.65625]
    private static let aeTune2Knots: [Double]    = [0.28125, 0.28125, 0.28125, 0.28125, 0.289871, 0.307112, 0.3125, 0.3125, 0.329241, 0.351283, 0.391462, 0.449892, 0.531789, 0.623884, 0.722098, 0.862608, 1.0]
    private static let aeMixKnots: [Double]      = [0.0, 0.011076, 0.02316, 0.036145, 0.050174, 0.065432, 0.082154, 0.10065, 0.121344, 0.144827, 0.171973, 0.204136, 0.243604, 0.294699, 0.367273, 0.493861, 1.0]

    private var workerThread: Thread?
    private var workerRunLoop: CFRunLoop?
    private let loopReady = DispatchSemaphore(value: 0)
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var inBuf = [UInt8](repeating: 0, count: 64)

    var onHardwareHotplugChanged: ((Bool) -> Void)?

    private final class ReplyState {
        var expectedReportID: UInt8 = 0
        var expectedCmd: UInt8 = 0
        var reply: [UInt8]? = nil
    }
    private let replyState = ReplyState()

    private static let hidCallback: IOHIDReportCallback = { context, _, _, _, _, report, length in
        guard let ctx = context, length >= 3 else { return }
        let st = Unmanaged<ReplyState>.fromOpaque(ctx).takeUnretainedValue()
        let bytes = Array(UnsafeBufferPointer(start: report, count: length))
        if bytes[0] == st.expectedReportID && bytes[1] == st.expectedCmd {
            st.reply = bytes
        }
    }

    private static let matchCallback: IOHIDDeviceCallback = { context, _, _, dev in
        guard let ctx = context else { return }
        let me = Unmanaged<RodeNT1HardwareBridge>.fromOpaque(ctx).takeUnretainedValue()
        me.handleDeviceMatchedOnLoop(dev)
    }

    private static let removeCallback: IOHIDDeviceCallback = { context, _, _, dev in
        guard let ctx = context else { return }
        let me = Unmanaged<RodeNT1HardwareBridge>.fromOpaque(ctx).takeUnretainedValue()
        me.handleDeviceRemovedOnLoop(dev)
    }

    init() {
        let t = Thread { [weak self] in
            self?.runHIDLoop()
        }
        t.name = "es.mrmo.rode.hid.runloop"
        t.qualityOfService = .userInitiated
        workerThread = t
        t.start()
        _ = loopReady.wait(timeout: .now() + 1.0)
    }

    private func runHIDLoop() {
        guard let rl = CFRunLoopGetCurrent() else {
            loopReady.signal()
            return
        }
        workerRunLoop = rl
        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(mgr, [kIOHIDVendorIDKey: Self.vendorID, kIOHIDProductIDKey: Self.productID] as CFDictionary)
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(mgr, Self.matchCallback, selfPtr)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, Self.removeCallback, selfPtr)
        IOHIDManagerScheduleWithRunLoop(mgr, rl, CFRunLoopMode.defaultMode.rawValue)
        _ = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        self.manager = mgr

        if let devs = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>, let first = devs.first {
            handleDeviceMatchedOnLoop(first)
        }
        loopReady.signal()

        while !Thread.current.isCancelled {
            CFRunLoopRunInMode(.defaultMode, 0.5, true)
        }
    }

    private func handleDeviceMatchedOnLoop(_ dev: IOHIDDevice) {
        self.device = dev
        IOHIDDeviceRegisterInputReportCallback(dev, &inBuf, inBuf.count, Self.hidCallback, Unmanaged.passUnretained(replyState).toOpaque())
        AudioLogger.shared.log("HID", "RØDE NT1 5th Gen USB HID attached")
        DispatchQueue.main.async { [weak self] in
            self?.onHardwareHotplugChanged?(true)
        }
    }

    private func handleDeviceRemovedOnLoop(_ dev: IOHIDDevice) {
        if self.device === dev {
            self.device = nil
            AudioLogger.shared.log("HID", "RØDE NT1 5th Gen USB HID detached")
            DispatchQueue.main.async { [weak self] in
                self?.onHardwareHotplugChanged?(false)
            }
        }
    }

    private func performOnHIDLoop(_ block: @escaping () -> Void) {
        guard let rl = workerRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func refreshDeviceOnLoopIfNeeded() -> Bool {
        if device != nil { return true }
        guard let mgr = manager else { return false }
        if let devs = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>, let first = devs.first {
            handleDeviceMatchedOnLoop(first)
            return true
        }
        return false
    }

    private func xferOnQueue(outID: UInt8, inID: UInt8, payload: [UInt8]) -> [UInt8]? {
        guard refreshDeviceOnLoopIfNeeded(), let hid = device else { return nil }
        for attempt in 0..<2 {
            // Gentle 6ms EP0 pacing so we never collide with USB Audio Class 2.0 or RØDE Central!
            CFRunLoopRunInMode(.defaultMode, attempt == 0 ? 0.006 : 0.025, false)
            replyState.expectedReportID = inID
            replyState.expectedCmd = payload[0]
            replyState.reply = nil

            var full = [outID] + payload
            let kr = IOHIDDeviceSetReport(hid, kIOHIDReportTypeOutput, CFIndex(outID), &full, full.count)
            if kr != kIOReturnSuccess {
                self.device = nil
                if !refreshDeviceOnLoopIfNeeded() { return nil }
                continue
            }
            let deadline = Date().addingTimeInterval(0.24)
            while replyState.reply == nil && Date() < deadline {
                CFRunLoopRunInMode(.defaultMode, 0.004, true)
            }
            if let r = replyState.reply {
                return r
            }
        }
        return nil
    }

    private func getGranular(_ type: UInt8, _ param: UInt8) -> [UInt8]? {
        var req = [UInt8](repeating: 0, count: 28)
        req[0] = type; req[1] = 0x03; req[2] = param
        guard let r = xferOnQueue(outID: 4, inID: 3, payload: req), r.count >= 4, r[2] == 0x41 else { return nil }
        return Array(r.dropFirst(3))
    }

    @discardableResult
    private func setGranular(_ type: UInt8, _ param: UInt8, data: [UInt8]) -> Bool {
        var req = [UInt8](repeating: 0, count: 28)
        req[0] = type; req[1] = 0x02; req[2] = param
        for i in 0..<min(data.count, 25) { req[3 + i] = data[i] }
        guard let r = xferOnQueue(outID: 4, inID: 3, payload: req), r.count >= 3 else { return false }
        return r[2] == 0x41
    }

    private func readI32(_ b: [UInt8], _ off: Int) -> Int32 {
        guard b.count >= off + 4 else { return 0 }
        let u = UInt32(b[off]) | (UInt32(b[off + 1]) << 8) | (UInt32(b[off + 2]) << 16) | (UInt32(b[off + 3]) << 24)
        return Int32(bitPattern: u)
    }

    private func writeI32(_ v: Int32) -> [UInt8] {
        let u = UInt32(bitPattern: v)
        return [UInt8(u & 0xff), UInt8((u >> 8) & 0xff), UInt8((u >> 16) & 0xff), UInt8((u >> 24) & 0xff)]
    }

    private func clampQ31(_ v: Double) -> Int32 {
        let scaled = v * Double(1 << 31)
        if scaled >= Double(Int32.max) { return Int32.max }
        if scaled <= Double(Int32.min) { return Int32.min }
        return Int32(scaled)
    }

    private func interpCurve(_ idx: Double, knots: [Double], logInterp: Bool = false) -> Int32 {
        let x = max(0.0, min(255.0, idx))
        for j in 0..<(Self.knotPositions.count - 1) {
            let x0 = Self.knotPositions[j], x1 = Self.knotPositions[j + 1]
            if x >= x0 && x <= x1 {
                let u = (x - x0) / max(1e-6, x1 - x0)
                let v0 = knots[j], v1 = knots[j + 1]
                let val = (logInterp && v0 > 0 && v1 > 0) ? (v0 * pow(v1 / v0, u)) : (v0 + (v1 - v0) * u)
                return clampQ31(val)
            }
        }
        return clampQ31(knots.last ?? 0)
    }

    private func invertCurve(_ raw: Int32, knots: [Double], descending: Bool = false) -> Double {
        let target = Double(raw) / Double(1 << 31)
        for j in 0..<(Self.knotPositions.count - 1) {
            let v0 = knots[j], v1 = knots[j + 1]
            let inRange = descending ? (target <= v0 && target >= v1) : (target >= v0 && target <= v1)
            if inRange {
                let denom = v1 - v0
                let u = abs(denom) > 1e-9 ? (target - v0) / denom : 0.0
                return Self.knotPositions[j] + max(0, min(1, u)) * (Self.knotPositions[j + 1] - Self.knotPositions[j])
            }
        }
        return abs(target - knots[0]) < abs(target - (knots.last ?? 0)) ? 0.0 : 255.0
    }

    private func encodeGateAttackMs(_ ms: Double) -> Int32 {
        let theta = 5000.0 / (max(2.0, min(200.0, ms)) * 48000.0)
        let c = cos(theta)
        return clampQ31((c - 1.0) + sqrt(max(0.0, c * c - 4.0 * c + 3.0)))
    }

    private func decodeGateAttackMs(_ raw: Int32) -> Double {
        let v = max(0.000105, min(0.616, Double(raw) / Double(1 << 31)))
        let u = v + 1.0
        let cosVal = max(-1.0, min(1.0, (3.0 - u * u) / (4.0 - 2.0 * u)))
        return max(2.0, min(200.0, 5000.0 / (48000.0 * max(1e-6, acos(cosVal)))))
    }

    // Safe, non-blocking mute via CoreAudio Input Gain ONLY (never writes Gate=0dB into onboard flash!)
    func setHardwareMuteAsync(_ muted: Bool, restoreGainDb: Double) {
        if let devId = CoreAudioHelper.findRodeNT1DeviceID() {
            CoreAudioHelper.setInputGainDb(deviceId: devId, db: muted ? 0.0 : max(20.0, restoreGainDb))
        }
    }

    func readHardwareSettings(completion: @escaping (Bool, RodeDSPSettings?, Bool) -> Void) {
        performOnHIDLoop { [weak self] in
            guard let self = self, self.refreshDeviceOnLoopIfNeeded() else {
                DispatchQueue.main.async { completion(false, nil, false) }; return
            }
            var st = RodeDSPSettings()
            var healedStuckMute = false
            if let devId = CoreAudioHelper.findRodeNT1DeviceID(), let gain = CoreAudioHelper.getInputGainDb(deviceId: devId) {
                st.inputGainDb = (gain * 2.0).rounded() / 2.0
            }
            var hpfReq = [UInt8](repeating: 0, count: 27); hpfReq[0] = 0x01; hpfReq[1] = 0x01
            if let r = self.xferOnQueue(outID: 8, inID: 7, payload: hpfReq), r.count >= 4, r[2] == 0x41 {
                st.hpfMode = min(2, Int(r[3]))
            } else {
                DispatchQueue.main.async { completion(false, nil, false) }; return
            }
            if let en = self.getGranular(0, 0) { st.compEnabled = en[0] != 0 }
            if let th = self.getGranular(0, 1) { st.compThresholdDb = ((1.0 - self.invertCurve(self.readI32(th, 0), knots: Self.compThreshKnots) / 255.0) * 60.0 - 60.0).rounded() }
            if let sh = self.getGranular(0, 2) { st.compRatio = ((1.5 + (Double(sh[0]) / 255.0) * 3.0) * 10.0).rounded() / 10.0 }
            if let ak = self.getGranular(0, 3) { st.compAttackMs = (0.1 * pow(100.0, self.invertCurve(self.readI32(ak, 0), knots: Self.compAtkKnots, descending: true) / 255.0) * 10.0).rounded() / 10.0 }
            if let rl = self.getGranular(0, 4) { st.compReleaseMs = (5.0 * pow(40.0, self.invertCurve(self.readI32(rl, 0), knots: Self.compRelKnots, descending: true) / 255.0)).rounded() }
            if let gn = self.getGranular(0, 5) { st.compGainDb = ((self.invertCurve(self.readI32(gn, 0), knots: Self.compGainKnots) / 255.0) * 9.0 * 2.0).rounded() / 2.0 }

            if let en = self.getGranular(1, 0) { st.gateEnabled = en[0] != 0 }
            if let th = self.getGranular(1, 1) {
                let lin = Double(self.readI32(th, 0)) / Double(1 << 31)
                st.gateThresholdDb = lin > 1e-6 ? max(-85.0, min(0.0, (20.0 * log10(lin)).rounded())) : -80.0
            }
            if let ak = self.getGranular(1, 2) { st.gateAttackMs = self.decodeGateAttackMs(self.readI32(ak, 0)).rounded() }
            if let hd = self.getGranular(1, 3) { st.gateHoldMs = max(10.0, min(500.0, (1.0 / (max(1e-7, Double(self.readI32(hd, 0)) / Double(1 << 31)) * 48.0)).rounded())) }
            if let rl = self.getGranular(1, 4) { st.gateReleaseMs = max(20.0, min(1000.0, (1.0 / (max(1e-7, Double(self.readI32(rl, 0)) / Double(1 << 31)) * 48.0)).rounded())) }
            if let hy = self.getGranular(1, 5) {
                let lin = Double(self.readI32(hy, 0)) / Double(1 << 31)
                st.gateHysteresisDb = lin > 1e-6 ? max(-24.0, min(0.0, (20.0 * log10(lin)).rounded())) : -12.0
            }

            if let en = self.getGranular(2, 0) { st.exciterEnabled = en[0] != 0 }
            if let mx = self.getGranular(2, 1), mx.count >= 5 { st.exciterMixPct = (Double(mx[4]) / 255.0 * 100.0).rounded() }
            if let tn = self.getGranular(2, 2), tn.count >= 9 { st.exciterTuneHz = (600.0 + Double(tn[8]) / 255.0 * 4400.0).rounded() }
            if let hm = self.getGranular(2, 3) { st.exciterHarmonics = Int(hm[0]) }

            if let en = self.getGranular(3, 0) { st.bigBottomEnabled = en[0] != 0 }
            if let dr = self.getGranular(3, 1), dr.count >= 5 { st.bigBottomDrivePct = (Double(dr[4]) / 255.0 * 100.0).rounded() }
            if let tn = self.getGranular(3, 2) { st.bigBottomTuneHz = (60.0 + Double(tn[0]) / 255.0 * 240.0).rounded() }

            // Auto-heal stuck hardware mute (e.g. Gate >= -8 dB or Gain <= 1 dB left in onboard DSP after force-quit!)
            if (st.gateEnabled && st.gateThresholdDb > -8.0) || st.inputGainDb <= 1.0 {
                let savedGain = UserDefaults.standard.double(forKey: "mr_audio_premute_gain_db")
                let targetGain = savedGain >= 15.0 ? savedGain : 40.0
                if st.inputGainDb <= 1.0 {
                    st.inputGainDb = targetGain
                    if let devId = CoreAudioHelper.findRodeNT1DeviceID() {
                        _ = CoreAudioHelper.setInputGainDb(deviceId: devId, db: targetGain)
                    }
                }
                if st.gateEnabled && st.gateThresholdDb > -8.0 {
                    st.gateThresholdDb = -38.0
                    _ = self.setGranular(1, 1, data: self.writeI32(self.clampQ31(pow(10.0, -38.0 / 20.0))))
                }
                healedStuckMute = true
                AudioLogger.shared.log("HEAL", "Auto-recovered RØDE NT1 from stuck mute (Gain=\(st.inputGainDb)dB, Gate=\(st.gateThresholdDb)dB)")
            }

            AudioLogger.shared.log("HID", "Synced RØDE NT1 DSP: Gain=\(st.inputGainDb)dB HPF=\(st.hpfLabel) Gate=\(st.gateThresholdDb)dB")
            DispatchQueue.main.async { completion(true, st, healedStuckMute) }
        }
    }

    func applyHardwareSettings(_ s: RodeDSPSettings, previous: RodeDSPSettings?, completion: @escaping (Bool) -> Void) {
        performOnHIDLoop { [weak self] in
            guard let self = self else { return }
            var allOk = true
            if previous == nil || abs((previous?.inputGainDb ?? -999) - s.inputGainDb) > 0.2 {
                if let devId = CoreAudioHelper.findRodeNT1DeviceID() { _ = CoreAudioHelper.setInputGainDb(deviceId: devId, db: s.inputGainDb) }
            }
            guard self.refreshDeviceOnLoopIfNeeded() else { DispatchQueue.main.async { completion(false) }; return }

            if previous == nil || previous?.hpfMode != s.hpfMode {
                var req = [UInt8](repeating: 0, count: 27); req[0] = 0x01; req[1] = 0x00; req[2] = UInt8(max(0, min(2, s.hpfMode)))
                if let r = self.xferOnQueue(outID: 8, inID: 7, payload: req), r.count >= 3 { allOk = allOk && (r[2] == 0x41) } else { allOk = false }
            }
            if previous == nil || previous?.gateEnabled != s.gateEnabled { allOk = self.setGranular(1, 0, data: [s.gateEnabled ? 1 : 0]) && allOk }
            if previous == nil || abs((previous?.gateThresholdDb ?? -999) - s.gateThresholdDb) > 0.25 {
                allOk = self.setGranular(1, 1, data: self.writeI32(self.clampQ31(pow(10.0, max(-90.0, min(0.0, s.gateThresholdDb)) / 20.0)))) && allOk
            }
            if previous == nil || abs((previous?.gateAttackMs ?? -999) - s.gateAttackMs) > 0.5 {
                allOk = self.setGranular(1, 2, data: self.writeI32(self.encodeGateAttackMs(s.gateAttackMs))) && allOk
            }
            if previous == nil || abs((previous?.gateHoldMs ?? -999) - s.gateHoldMs) > 1.0 {
                allOk = self.setGranular(1, 3, data: self.writeI32(self.clampQ31(1.0 / (max(10.0, min(500.0, s.gateHoldMs)) * 48.0)))) && allOk
            }
            if previous == nil || abs((previous?.gateReleaseMs ?? -999) - s.gateReleaseMs) > 1.0 {
                allOk = self.setGranular(1, 4, data: self.writeI32(self.clampQ31(1.0 / (max(20.0, min(1000.0, s.gateReleaseMs)) * 48.0)))) && allOk
            }
            if previous == nil || abs((previous?.gateHysteresisDb ?? -999) - s.gateHysteresisDb) > 0.25 {
                allOk = self.setGranular(1, 5, data: self.writeI32(self.clampQ31(pow(10.0, max(-24.0, min(0.0, s.gateHysteresisDb)) / 20.0)))) && allOk
            }
            if previous == nil || previous?.compEnabled != s.compEnabled { allOk = self.setGranular(0, 0, data: [s.compEnabled ? 1 : 0]) && allOk }
            if previous == nil || abs((previous?.compThresholdDb ?? -999) - s.compThresholdDb) > 0.25 {
                let idx = (1.0 - (max(-60.0, min(0.0, s.compThresholdDb)) + 60.0) / 60.0) * 255.0
                allOk = self.setGranular(0, 1, data: self.writeI32(self.interpCurve(idx, knots: Self.compThreshKnots))) && allOk
            }
            if previous == nil || abs((previous?.compRatio ?? -999) - s.compRatio) > 0.04 {
                allOk = self.setGranular(0, 2, data: [UInt8(max(0, min(255, Int(round((max(1.5, min(4.5, s.compRatio)) - 1.5) / 3.0 * 255.0)))))]) && allOk
            }
            if previous == nil || abs((previous?.compAttackMs ?? -999) - s.compAttackMs) > 0.05 {
                let norm = max(0.0, min(1.0, log10(max(0.1, min(10.0, s.compAttackMs)) / 0.1) / log10(100.0)))
                allOk = self.setGranular(0, 3, data: self.writeI32(self.interpCurve(norm * 255.0, knots: Self.compAtkKnots, logInterp: true))) && allOk
            }
            if previous == nil || abs((previous?.compReleaseMs ?? -999) - s.compReleaseMs) > 0.5 {
                let norm = max(0.0, min(1.0, log10(max(5.0, min(200.0, s.compReleaseMs)) / 5.0) / log10(40.0)))
                allOk = self.setGranular(0, 4, data: self.writeI32(self.interpCurve(norm * 255.0, knots: Self.compRelKnots, logInterp: true))) && allOk
            }
            if previous == nil || abs((previous?.compGainDb ?? -999) - s.compGainDb) > 0.1 {
                allOk = self.setGranular(0, 5, data: self.writeI32(self.interpCurve(max(0.0, min(9.0, s.compGainDb)) / 9.0 * 255.0, knots: Self.compGainKnots))) && allOk
            }
            if previous == nil || previous?.exciterEnabled != s.exciterEnabled { allOk = self.setGranular(2, 0, data: [s.exciterEnabled ? 1 : 0]) && allOk }
            if previous == nil || abs((previous?.exciterMixPct ?? -999) - s.exciterMixPct) > 0.5 {
                let idx = max(0.0, min(100.0, s.exciterMixPct)) / 100.0 * 255.0
                var p = self.writeI32(self.interpCurve(idx, knots: Self.aeMixKnots)); p.append(UInt8(max(0, min(255, Int(round(idx))))))
                allOk = self.setGranular(2, 1, data: p) && allOk
            }
            if previous == nil || abs((previous?.exciterTuneHz ?? -999) - s.exciterTuneHz) > 15.0 {
                let idx = (max(600.0, min(5000.0, s.exciterTuneHz)) - 600.0) / 4400.0 * 255.0
                var p = self.writeI32(self.interpCurve(idx, knots: Self.aeTune1Knots))
                p.append(contentsOf: self.writeI32(self.interpCurve(idx, knots: Self.aeTune2Knots)))
                p.append(UInt8(max(0, min(255, Int(round(idx))))))
                allOk = self.setGranular(2, 2, data: p) && allOk
            }
            if previous == nil || previous?.bigBottomEnabled != s.bigBottomEnabled { allOk = self.setGranular(3, 0, data: [s.bigBottomEnabled ? 1 : 0]) && allOk }
            if previous == nil || abs((previous?.bigBottomDrivePct ?? -999) - s.bigBottomDrivePct) > 0.5 {
                let idx = max(0.0, min(100.0, s.bigBottomDrivePct)) / 100.0 * 255.0
                var p = self.writeI32(self.interpCurve(idx, knots: Self.aeMixKnots)); p.append(UInt8(max(0, min(255, Int(round(idx))))))
                allOk = self.setGranular(3, 1, data: p) && allOk
            }
            if previous == nil || abs((previous?.bigBottomTuneHz ?? -999) - s.bigBottomTuneHz) > 1.0 {
                let idx = (max(60.0, min(300.0, s.bigBottomTuneHz)) - 60.0) / 240.0 * 255.0
                allOk = self.setGranular(3, 2, data: [UInt8(max(0, min(255, Int(round(idx)))))]) && allOk
            }
            DispatchQueue.main.async { completion(allOk) }
        }
    }
}

// MARK: - Room Acoustic Profiles (Now Linked to OBS AI RNNoise!)
struct RoomAudioProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var icon: String
    var isBuiltIn: Bool
    var subtitle: String
    var loudnessTarget: String
    var measuredFloorDb: Double?
    var preferObsRnnoise: Bool?
    var dsp: RodeDSPSettings

    static let builtInProfiles: [RoomAudioProfile] = [
        RoomAudioProfile(
            id: "builtin_construction", name: "Стройка за окном", icon: "hammer.fill", isBuiltIn: true,
            subtitle: "HPF 150Hz • Гейт -33 dB • OBS AI RNNoise ON • Без суб-баса",
            loudnessTarget: LoudnessTarget.podcast.rawValue, measuredFloorDb: -39.0, preferObsRnnoise: true,
            dsp: RodeDSPSettings(
                inputGainDb: 39.0, hpfMode: 2,
                gateEnabled: true, gateThresholdDb: -33.0, gateAttackMs: 15.0, gateHoldMs: 45.0, gateReleaseMs: 150.0, gateHysteresisDb: -7.0,
                compEnabled: true, compThresholdDb: -23.0, compRatio: 2.4, compAttackMs: 0.7, compReleaseMs: 22.0, compGainDb: 2.0,
                exciterEnabled: true, exciterMixPct: 55.0, exciterTuneHz: 3500.0, exciterHarmonics: 31,
                bigBottomEnabled: false, bigBottomDrivePct: 20.0, bigBottomTuneHz: 100.0
            )
        ),
        RoomAudioProfile(
            id: "builtin_studio", name: "Тихая студия", icon: "sparkles", isBuiltIn: true,
            subtitle: "HPF 75Hz • Мягкий гейт -45 dB • OBS RNNoise OFF • Тёплый бархат",
            loudnessTarget: LoudnessTarget.podcast.rawValue, measuredFloorDb: -54.0, preferObsRnnoise: false,
            dsp: RodeDSPSettings(
                inputGainDb: 43.0, hpfMode: 1,
                gateEnabled: true, gateThresholdDb: -45.0, gateAttackMs: 25.0, gateHoldMs: 70.0, gateReleaseMs: 240.0, gateHysteresisDb: -9.0,
                compEnabled: true, compThresholdDb: -25.0, compRatio: 2.0, compAttackMs: 0.8, compReleaseMs: 25.0, compGainDb: 2.0,
                exciterEnabled: true, exciterMixPct: 60.0, exciterTuneHz: 3500.0, exciterHarmonics: 31,
                bigBottomEnabled: true, bigBottomDrivePct: 55.0, bigBottomTuneHz: 88.0
            )
        ),
        RoomAudioProfile(
            id: "builtin_echo", name: "Комната с эхом", icon: "house.fill", isBuiltIn: true,
            subtitle: "HPF 150Hz • Быстрый релиз 135ms • Лёгкий компрессор 1.8:1",
            loudnessTarget: LoudnessTarget.calls.rawValue, measuredFloorDb: -44.0, preferObsRnnoise: false,
            dsp: RodeDSPSettings(
                inputGainDb: 40.0, hpfMode: 2,
                gateEnabled: true, gateThresholdDb: -36.0, gateAttackMs: 20.0, gateHoldMs: 40.0, gateReleaseMs: 135.0, gateHysteresisDb: -8.0,
                compEnabled: true, compThresholdDb: -20.0, compRatio: 1.8, compAttackMs: 1.0, compReleaseMs: 30.0, compGainDb: 1.5,
                exciterEnabled: true, exciterMixPct: 45.0, exciterTuneHz: 3700.0, exciterHarmonics: 31,
                bigBottomEnabled: true, bigBottomDrivePct: 28.0, bigBottomTuneHz: 95.0
            )
        ),
        RoomAudioProfile(
            id: "builtin_office", name: "Офис / Шум", icon: "wind", isBuiltIn: true,
            subtitle: "HPF 150Hz • Гейт -37 dB • OBS RNNoise ON • Режет кондиционер",
            loudnessTarget: LoudnessTarget.calls.rawValue, measuredFloorDb: -43.0, preferObsRnnoise: true,
            dsp: RodeDSPSettings(
                inputGainDb: 41.0, hpfMode: 2,
                gateEnabled: true, gateThresholdDb: -37.0, gateAttackMs: 20.0, gateHoldMs: 55.0, gateReleaseMs: 180.0, gateHysteresisDb: -9.0,
                compEnabled: true, compThresholdDb: -23.0, compRatio: 2.2, compAttackMs: 0.8, compReleaseMs: 24.0, compGainDb: 2.0,
                exciterEnabled: true, exciterMixPct: 55.0, exciterTuneHz: 3400.0, exciterHarmonics: 31,
                bigBottomEnabled: true, bigBottomDrivePct: 32.0, bigBottomTuneHz: 95.0
            )
        )
    ]
}

// MARK: - Mic / Vocal Character Presets for RØDE NT1 5th Gen
struct MicVoicePreset: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var icon: String
    var isBuiltIn: Bool
    var subtitle: String
    var compEnabled: Bool
    var compThresholdDb: Double
    var compRatio: Double
    var compAttackMs: Double
    var compReleaseMs: Double
    var compGainDb: Double
    var bigBottomEnabled: Bool
    var bigBottomDrivePct: Double
    var bigBottomTuneHz: Double
    var exciterEnabled: Bool
    var exciterMixPct: Double
    var exciterTuneHz: Double
    var fullDspOverride: RodeDSPSettings? = nil

    static let builtInPresets: [MicVoicePreset] = [
        MicVoicePreset(
            id: "mic_radio", name: "Радио / Диктор", icon: "radio.fill", isBuiltIn: true,
            subtitle: "Плотный бархат • Comp 2.8:1 (+3.5 dB) • Big Bottom 72% • Exciter 65%",
            compEnabled: true, compThresholdDb: -26.0, compRatio: 2.8, compAttackMs: 0.6, compReleaseMs: 20.0, compGainDb: 3.5,
            bigBottomEnabled: true, bigBottomDrivePct: 72.0, bigBottomTuneHz: 85.0,
            exciterEnabled: true, exciterMixPct: 65.0, exciterTuneHz: 3500.0
        ),
        MicVoicePreset(
            id: "mic_podcast", name: "Подкаст", icon: "mic.fill", isBuiltIn: true,
            subtitle: "Сбалансированный студийный • Comp 2.1:1 (+2.0 dB) • Big Bottom 52% • Exciter 58%",
            compEnabled: true, compThresholdDb: -24.0, compRatio: 2.1, compAttackMs: 0.8, compReleaseMs: 25.0, compGainDb: 2.0,
            bigBottomEnabled: true, bigBottomDrivePct: 52.0, bigBottomTuneHz: 90.0,
            exciterEnabled: true, exciterMixPct: 58.0, exciterTuneHz: 3500.0
        ),
        MicVoicePreset(
            id: "mic_calls", name: "Созвоны / Meet", icon: "video.fill", isBuiltIn: true,
            subtitle: "Чёткая разборчивость речи • Comp 2.3:1 • Сдержанный бас 25% • Exciter 62%",
            compEnabled: true, compThresholdDb: -22.0, compRatio: 2.3, compAttackMs: 0.7, compReleaseMs: 22.0, compGainDb: 2.0,
            bigBottomEnabled: true, bigBottomDrivePct: 25.0, bigBottomTuneHz: 105.0,
            exciterEnabled: true, exciterMixPct: 62.0, exciterTuneHz: 3100.0
        ),
        MicVoicePreset(
            id: "mic_bright", name: "Яркий голос", icon: "sun.max.fill", isBuiltIn: true,
            subtitle: "Воздух и чёткость дикции • Comp 2.2:1 (+2.5 dB) • Exciter 78% @ 4.0 kHz",
            compEnabled: true, compThresholdDb: -23.0, compRatio: 2.2, compAttackMs: 0.7, compReleaseMs: 24.0, compGainDb: 2.5,
            bigBottomEnabled: true, bigBottomDrivePct: 35.0, bigBottomTuneHz: 95.0,
            exciterEnabled: true, exciterMixPct: 78.0, exciterTuneHz: 4000.0
        ),
        MicVoicePreset(
            id: "mic_asmr", name: "Мягкий / ASMR", icon: "ear.fill", isBuiltIn: true,
            subtitle: "Интимная подача и шёпот • Мягкий Comp 1.7:1 (+3.0 dB) • Exciter 70% @ 4.2 kHz",
            compEnabled: true, compThresholdDb: -28.0, compRatio: 1.7, compAttackMs: 1.5, compReleaseMs: 40.0, compGainDb: 3.0,
            bigBottomEnabled: true, bigBottomDrivePct: 45.0, bigBottomTuneHz: 80.0,
            exciterEnabled: true, exciterMixPct: 70.0, exciterTuneHz: 4200.0
        ),
        MicVoicePreset(
            id: "mic_raw", name: "Чистый / Raw", icon: "waveform", isBuiltIn: true,
            subtitle: "Без окраса APHEX (Comp / Big Bottom / Exciter OFF) — для вокала и DAW",
            compEnabled: false, compThresholdDb: -24.0, compRatio: 2.0, compAttackMs: 0.8, compReleaseMs: 25.0, compGainDb: 0.0,
            bigBottomEnabled: false, bigBottomDrivePct: 0.0, bigBottomTuneHz: 90.0,
            exciterEnabled: false, exciterMixPct: 0.0, exciterTuneHz: 3500.0
        )
    ]
}

// MARK: - Biquads, Themes, Targets, Source Mode
struct BiquadFilter {
    var b0: Float; var b1: Float; var b2: Float
    var a1: Float; var a2: Float
    var z1: Float = 0; var z2: Float = 0
    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + z1; z1 = b1 * x - a1 * y + z2; z2 = b2 * x - a2 * y; return y
    }
    static func kWeightShelf48k() -> BiquadFilter {
        BiquadFilter(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285, a1: -1.69065929318241, a2: 0.73248077421585)
    }
    static func kWeightHighPass48k() -> BiquadFilter {
        BiquadFilter(b0: 1.0, b1: -2.0, b2: 1.0, a1: -1.99004745483398, a2: 0.99007225036621)
    }
}

enum MeterTheme: String, CaseIterable {
    case miniCyber = "MiniMeters"
    case fabProQ   = "FabFilter"
    case magmaHeat = "Magma"
    case prismCool = "TDR Prism"

    var primary: Color {
        switch self {
        case .miniCyber: return Color(red: 0.35, green: 0.88, blue: 1.00)
        case .fabProQ:   return Color(red: 1.00, green: 0.72, blue: 0.14)
        case .magmaHeat: return Color(red: 1.00, green: 0.36, blue: 0.45)
        case .prismCool: return Color(red: 0.34, green: 0.94, blue: 0.68)
        }
    }
    var secondary: Color {
        switch self {
        case .miniCyber: return Color(red: 0.68, green: 0.42, blue: 1.00)
        case .fabProQ:   return Color(red: 1.00, green: 0.35, blue: 0.10)
        case .magmaHeat: return Color(red: 1.00, green: 0.85, blue: 0.25)
        case .prismCool: return Color(red: 0.22, green: 0.68, blue: 1.00)
        }
    }
    var bgDark: Color {
        switch self {
        case .miniCyber: return Color(red: 0.045, green: 0.050, blue: 0.068)
        case .fabProQ:   return Color(red: 0.060, green: 0.055, blue: 0.050)
        case .magmaHeat: return Color(red: 0.052, green: 0.036, blue: 0.058)
        case .prismCool: return Color(red: 0.040, green: 0.058, blue: 0.064)
        }
    }
    func heatColor(_ v: Float) -> Color {
        let t = Double(max(0, min(1, v)))
        switch self {
        case .miniCyber:
            if t < 0.22 { return Color(red: 0.04, green: 0.06, blue: 0.16 + t * 2.1) }
            if t < 0.55 { let u = (t - 0.22) / 0.33; return Color(red: 0.16 * u, green: 0.24 + u * 0.62, blue: 0.65 + u * 0.35) }
            let u = (t - 0.55) / 0.45; return Color(red: 0.16 + u * 0.84, green: 0.86 + u * 0.14, blue: 1.0)
        case .fabProQ:
            if t < 0.30 { return Color(red: 0.12 + t * 1.4, green: 0.07 + t * 0.5, blue: 0.04) }
            if t < 0.70 { let u = (t - 0.30) / 0.40; return Color(red: 0.54 + u * 0.46, green: 0.22 + u * 0.52, blue: 0.05 + u * 0.08) }
            let u = (t - 0.70) / 0.30; return Color(red: 1.0, green: 0.74 + u * 0.26, blue: 0.13 + u * 0.75)
        case .magmaHeat:
            if t < 0.25 { let u = t / 0.25; return Color(red: 0.08 + u * 0.35, green: 0.03 + u * 0.05, blue: 0.18 + u * 0.38) }
            if t < 0.65 { let u = (t - 0.25) / 0.40; return Color(red: 0.43 + u * 0.57, green: 0.08 + u * 0.28, blue: 0.56 - u * 0.34) }
            let u = (t - 0.65) / 0.35; return Color(red: 1.0, green: 0.36 + u * 0.62, blue: 0.22 + u * 0.55)
        case .prismCool:
            if t < 0.30 { return Color(red: 0.03, green: 0.10 + t * 1.2, blue: 0.16 + t * 1.4) }
            if t < 0.70 { let u = (t - 0.30) / 0.40; return Color(red: 0.05 + u * 0.28, green: 0.46 + u * 0.48, blue: 0.58 + u * 0.22) }
            let u = (t - 0.70) / 0.30; return Color(red: 0.33 + u * 0.65, green: 0.94 + u * 0.06, blue: 0.80 + u * 0.20)
        }
    }

    func heatRGBA(_ v: Float) -> (UInt8, UInt8, UInt8, UInt8) {
        if v < 0.035 { return (0, 0, 0, 0) }
        let t = Double(max(0, min(1, v)))
        let r, g, b: Double
        switch self {
        case .miniCyber:
            if t < 0.22 { r = 0.04; g = 0.06; b = 0.16 + t * 2.1 }
            else if t < 0.55 { let u = (t - 0.22) / 0.33; r = 0.16 * u; g = 0.24 + u * 0.62; b = 0.65 + u * 0.35 }
            else { let u = (t - 0.55) / 0.45; r = 0.16 + u * 0.84; g = 0.86 + u * 0.14; b = 1.0 }
        case .fabProQ:
            if t < 0.30 { r = 0.12 + t * 1.4; g = 0.07 + t * 0.5; b = 0.04 }
            else if t < 0.70 { let u = (t - 0.30) / 0.40; r = 0.54 + u * 0.46; g = 0.22 + u * 0.52; b = 0.05 + u * 0.08 }
            else { let u = (t - 0.70) / 0.30; r = 1.0; g = 0.74 + u * 0.26; b = 0.13 + u * 0.75 }
        case .magmaHeat:
            if t < 0.25 { let u = t / 0.25; r = 0.08 + u * 0.35; g = 0.03 + u * 0.05; b = 0.18 + u * 0.38 }
            else if t < 0.65 { let u = (t - 0.25) / 0.40; r = 0.43 + u * 0.57; g = 0.08 + u * 0.28; b = 0.56 - u * 0.34 }
            else { let u = (t - 0.65) / 0.35; r = 1.0; g = 0.36 + u * 0.62; b = 0.22 + u * 0.55 }
        case .prismCool:
            if t < 0.30 { r = 0.03; g = 0.10 + t * 1.2; b = 0.16 + t * 1.4 }
            else if t < 0.70 { let u = (t - 0.30) / 0.40; r = 0.05 + u * 0.28; g = 0.46 + u * 0.48; b = 0.58 + u * 0.22 }
            else { let u = (t - 0.70) / 0.30; r = 0.33 + u * 0.65; g = 0.94 + u * 0.06; b = 0.80 + u * 0.20 }
        }
        return (
            UInt8(max(0, min(255, Int(r * 255.0)))),
            UInt8(max(0, min(255, Int(g * 255.0)))),
            UInt8(max(0, min(255, Int(b * 255.0)))),
            255
        )
    }
}

enum LoudnessTarget: String, CaseIterable {
    case youtube   = "YouTube (-14)"
    case podcast   = "Podcast (-16)"
    case calls     = "Meet/Zoom (-18)"
    case broadcast = "EBU R128 (-23)"
    var lufs: Float {
        switch self { case .youtube: return -14; case .podcast: return -16; case .calls: return -18; case .broadcast: return -23 }
    }
    var shortLabel: String {
        switch self { case .youtube: return "YT -14"; case .podcast: return "POD -16"; case .calls: return "CALL -18"; case .broadcast: return "EBU -23" }
    }
}

enum MeterLayoutMode: String, CaseIterable { case bar = "Bar", quad = "Quad", voice = "Voice" }
enum AudioSourceMode: String, CaseIterable { case microphone = "Mic", systemAudio = "System" }

struct ColoredWaveSlice {
    var amplitude: Float; var lowWeight: Float; var midWeight: Float; var highWeight: Float
    var color: Color {
        let total = max(0.001, lowWeight + midWeight + highWeight)
        let l = pow(Double(lowWeight / total), 0.75); let m = pow(Double(midWeight / total), 0.75); let h = pow(Double(highWeight / total), 0.75)
        let norm = max(0.001, l + m + h)
        let ln = l / norm; let mn = m / norm; let hn = h / norm
        return Color(red: min(1.0, ln * 1.00 + mn * 0.08 + hn * 0.85), green: min(1.0, ln * 0.28 + mn * 0.92 + hn * 0.42), blue: min(1.0, ln * 0.22 + mn * 1.00 + hn * 1.00))
    }
}

// MARK: - Persistent App Config
struct AudioMetersConfig: Codable {
    var selectedDeviceUID: String?
    var preferRode: Bool?
    var theme: String
    var layoutMode: String
    var loudnessTarget: String
    var spectrumTilt: Double
    var alwaysOnTop: Bool
    var showWaveform: Bool
    var showOscilloscope: Bool
    var showSpectrum: Bool
    var showSpectrogram: Bool
    var showLoudness: Bool
    var showStereo: Bool
    var showTargetCurve: Bool
    var showVocalZones: Bool
    var showRodeDrawer: Bool
    var notchHudEnabled: Bool?
    var simplePreCallMode: Bool?
    var liveAutopilotEnabled: Bool?
    var autoAdaptiveGuard: Bool
    var activeProfileId: String?
    var customProfiles: [RoomAudioProfile]
    var activeMicPresetId: String?
    var customMicPresets: [MicVoicePreset]?
    var slotADsp: RodeDSPSettings?
    var slotBDsp: RodeDSPSettings?
    var windowOpacity: Double
    var lang: String
    var windowX: Double?
    var windowY: Double?
    var windowW: Double?
    var windowH: Double?
}

// MARK: - Acoustic Scan / Clap RT60 Report
struct AcousticScanReport {
    let modeTitle: String
    let environmentLabel: String
    let diagnosisDetail: String
    let noiseFloorDb: Double
    let peakImpulseDb: Double
    let rumbleDb: Double
    let rt60Seconds: Double?
    let speechLufs: Double?
    let peakSpeechDb: Double?
    let suggestedDsp: RodeDSPSettings
    let suggestedRnnoise: Bool
    let appliedToHardware: Bool
}

// MARK: - Titled Floating Studio Panel
final class FloatingMetersPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Isolated Real-Time Meter Stream (Prevents AppKit NSSlider AutoLayout Storms!)
final class MeterStreamState: ObservableObject {
    @Published var tick: UInt64 = 0

    var spectrumCurve: [Float] = Array(repeating: 0, count: AudioAnalyzerEngine.spectrumBins)
    var spectrumPeaks: [Float] = Array(repeating: 0, count: AudioAnalyzerEngine.spectrumBins)
    var frozenSpectrum: [Float] = Array(repeating: 0, count: AudioAnalyzerEngine.spectrumBins)
    var coloredWave: [ColoredWaveSlice] = Array(repeating: ColoredWaveSlice(amplitude: 0, lowWeight: 0.3, midWeight: 0.5, highWeight: 0.2), count: AudioAnalyzerEngine.waveSlicesCount)
    var oscilloscope: [Float] = Array(repeating: 0, count: AudioAnalyzerEngine.oscPointsCount)
    var spectrogram: [[Float]] = Array(repeating: Array(repeating: 0, count: AudioAnalyzerEngine.spectrogramRows), count: AudioAnalyzerEngine.spectrogramCols)
    var lufsHistory: [Float] = Array(repeating: -60.0, count: AudioAnalyzerEngine.lufsHistoryCount)
    var stereoXY: [(Float, Float)] = Array(repeating: (0, 0), count: AudioAnalyzerEngine.stereoPointsCount)
    var stereoCorrelation: Float = 1.0

    var peakDb: Float = -60.0
    var peakHoldDb: Float = -60.0
    var rmsDb: Float = -60.0
    var momentaryLufs: Float = -60.0
    var shortTermLufs: Float = -60.0
    var integratedLufs: Float = -60.0
    var dynamicsPlrDb: Float = 0.0
    var noiseFloorDb: Float = -60.0
    var dominantFreqHz: Double = 0
    var dominantNote: String = "—"
    var isClipping: Bool = false

    // Real-Time Voice Studio & Notch Dynamic Island Metrics
    var orbPhase: Double = 0
    var voicePitchHz: Double = 0
    var voicePitchNote: String = "—"
    var voicePitchHistory: [Float] = Array(repeating: -1, count: 96) // -1 = unvoiced/pause, 0...1 = 70...340 Hz log2
    var voiceToneX: Float = 0.0        // -1 = boomy/muddy, 0 = radio sweet-spot, +1 = harsh/sibilant
    var voiceLoudnessY: Float = -0.75  // -1 = too quiet, 0 = target LUFS, +1 = hot/clipping
    var sweetSpotTrail: [(Float, Float)] = Array(repeating: (0, -0.75), count: 26)
    var voiceWarmth: Float = 0.0       // 85...240 Hz chest resonance (0...1)
    var voiceClarity: Float = 0.0      // 1.8...5.0 kHz speech intelligibility (0...1)
    var voiceAirSib: Float = 0.0       // 5.5...11 kHz air / sibilance (0...1)
    var notchBars: [Float] = Array(repeating: 0.06, count: 8)
    var voiceCoachText: String = "Говорите в микрофон — прицел покажет баланс и дистанцию"
    var voiceCoachState: Int = 0       // 0 = idle, 1 = sweet-spot green, 2 = adjust cyan, 3 = warn orange
}

// MARK: - Flagship Engine v2.6 (Mic + System Audio + RØDE HID + OBS RNNoise + Voice Check + A/B + RT60 + Global Mute)
final class AudioAnalyzerEngine: NSObject, ObservableObject, AVAudioPlayerDelegate {
    let stream = MeterStreamState()

    // Source & Runtime
    @Published var sourceMode: AudioSourceMode = .microphone
    @Published var devices: [AudioInputDevice] = []
    @Published var selectedDeviceUID: String = ""
    @Published var activeDeviceName: String = "RØDE NT1 5th Gen"
    @Published var activeSampleRate: Double = 48000
    @Published var activeChannels: Int = 1
    @Published var isRunning: Bool = false
    @Published var permissionDenied: Bool = false
    @Published var awaitingMicPrompt: Bool = false
    @Published var tccZeroSignalWarning: Bool = false
    @Published var systemAudioPermissionError: String = ""
    @Published var toastMessage: String = ""
    var preferRodeWhenAvailable: Bool = true

    // Visual & Layout Controls
    @Published var theme: MeterTheme = .miniCyber
    @Published var layoutMode: MeterLayoutMode = .quad
    @Published var loudnessTarget: LoudnessTarget = .podcast
    @Published var spectrumTilt: Double = 4.5
    @Published var alwaysOnTop: Bool = false
    @Published var isFrozen: Bool = false
    @Published var showWaveform: Bool = true
    @Published var showOscilloscope: Bool = false
    @Published var showSpectrum: Bool = true
    @Published var showSpectrogram: Bool = true
    @Published var showLoudness: Bool = true
    @Published var showStereo: Bool = false
    @Published var showTargetCurve: Bool = true
    @Published var showVocalZones: Bool = true
    @Published var showRodeDrawer: Bool = true
    @Published var notchHudEnabled: Bool = true
    @Published var windowOpacity: Double = 1.0
    @Published var lang: String = {
        let pref = Locale.preferredLanguages.first ?? "en"
        return pref.lowercased().hasPrefix("ru") ? "ru" : "en"
    }()

    // Live RØDE NT1 5th Gen Hardware State + A/B Slots + Bit-Depth + Global Mute
    @Published var rodeConnected: Bool = false
    @Published var rodeSyncing: Bool = false
    @Published var rodeStreamFormatLabel: String = "24-bit • 48kHz"
    @Published var rodeIsFloat32: Bool = false
    @Published var showFineDspPopover: Bool = false
    @Published var rodeDsp: RodeDSPSettings = RodeDSPSettings()
    @Published var previousRodeDsp: RodeDSPSettings? = nil
    @Published var activeABSlot: String = "A"
    @Published var slotADsp: RodeDSPSettings = RodeDSPSettings()
    @Published var slotBDsp: RodeDSPSettings = RoomAudioProfile.builtInProfiles[1].dsp
    @Published var isGlobalMuted: Bool = false
    @Published var isGateOpen: Bool = false
    @Published var gateNearBreakthrough: Bool = false

    // OBS Studio WebSocket Bridge (AI RNNoise Turbo Mode + Lip-Sync!)
    @Published var obsConnected: Bool = false
    @Published var obsRnnoiseEnabled: Bool = false

    // Multi-Room Profiles & Mic Voice Presets & Adaptive Guard (1 Hz UI pill — zero redraw storm!)
    @Published var customProfiles: [RoomAudioProfile] = []
    @Published var activeProfileId: String = ""
    @Published var autoAdaptiveGuard: Bool = false
    @Published var liveNoiseStatus: String = "Тихо"
    @Published var uiNoiseFloorDb: Float = -54.0
    var liveRumbleDb: Float = -68.0
    @Published var showSaveRoomPopover: Bool = false
    @Published var newRoomName: String = ""

    @Published var customMicPresets: [MicVoicePreset] = []
    @Published var activeMicPresetId: String = ""
    @Published var showSaveMicPresetPopover: Bool = false
    @Published var newMicPresetName: String = ""

    var allProfiles: [RoomAudioProfile] { RoomAudioProfile.builtInProfiles + customProfiles }
    var allMicPresets: [MicVoicePreset] { MicVoicePreset.builtInPresets + customMicPresets }

    // Instant 5s Voice Check (Record -> Auto Playback into Headphones!)
    @Published var voiceCheckPhase: String = "" // "", "recording", "playing"
    @Published var voiceCheckCountdown: Int = 0

    // Buffer Dimensions
    static let spectrumBins = 64
    static let waveSlicesCount = 150
    static let oscPointsCount = 140
    static let spectrogramCols = 76
    static let spectrogramRows = 32
    static let lufsHistoryCount = 96
    static let stereoPointsCount = 90

    // Acoustic Scan / Calibration / Clap RT60 Echo Test / Live AI Autopilot State
    @Published var simplePreCallMode: Bool = true
    @Published var liveAutopilotEnabled: Bool = true
    @Published var assistantStatusText: String = "🤖 Автопилот ВКЛ: сам балансирует дистанцию голоса и шум за окном"
    @Published var assistantActionLabel: String = ""
    @Published var assistantAccentKind: Int = 0
    @Published var preCallStep1Done: Bool = false
    @Published var preCallStep2Done: Bool = false
    @Published var preCallSummaryText: String = ""
    @Published var isScanning: Bool = false
    @Published var scanMode: String = "" // "preCall7s", "noise5s", "full10s", "clapEcho"
    @Published var scanCountdown: Int = 0
    @Published var scanPhase: String = "" // "quiet", "speak", "waitClap", "captureTail"
    @Published var scanReport: AcousticScanReport? = nil
    @Published var showScanPopover: Bool = false
    @Published var showTargetsGuidePopover: Bool = false

    var onAlwaysOnTopChanged: ((Bool) -> Void)?
    var onOpacityChanged: ((Double) -> Void)?
    var onLayoutChanged: ((MeterLayoutMode, Bool) -> Void)?
    var onSimpleModeChanged: ((Bool) -> Void)?
    var onMuteStateChanged: ((Bool) -> Void)?
    var onNotchHudChanged: ((Bool) -> Void)?
    var onHideMainWindowToNotch: (() -> Void)?
    var onMenuBarMeterTick: (() -> Void)?
    var isWindowVisible: (() -> Bool)?
    var savedWindowFrame: NSRect? = nil

    // Hardware Bridges
    private let rodeBridge = RodeNT1HardwareBridge()
    private let obsBridge = OBSWebSocketBridge()
    private var micCaptureTap: MicAudioCaptureTap?
    private var sysAudioTap: SystemAudioTap?
    private var coreAudioDevListener: AudioObjectPropertyListenerBlock?
    private var coreAudioDefListener: AudioObjectPropertyListenerBlock?
    private var hotplugWorkItem: DispatchWorkItem?
    private var lastWrittenRodeDsp: RodeDSPSettings? = nil
    private var preMuteRodeDsp: RodeDSPSettings? = nil
    private var rodeWriteWorkItem: DispatchWorkItem?
    private var zeroSignalFrames: Int = 0
    private var loggedFirstLiveSignal: Bool = false

    // Voice Check Player & Recorder
    private var voiceCheckTimer: Timer?
    private var voiceCheckSamples: [Float] = []
    private var isRecordingVoiceCheck: Bool = false
    private var voicePlayer: AVAudioPlayer?

    // Clap RT60 Echo Test Buffer
    private var isWaitingForClap: Bool = false
    private var isCapturingClapTail: Bool = false
    private var clapTailSamples: [Float] = []
    private let clapTailTargetSamples = 48000 + 24000 // 1.5s @ 48kHz

    // Audio Engine & DSP Internals
    private let fftSize = 2048
    private var fftSetup: FFTSetup?
    private var hannWindow: [Float] = []
    private var ringL: [Float] = []
    private var ringR: [Float] = []
    private var ringWriteIdx: Int = 0
    private var ringLock = os_unfair_lock()

    // 10s Rolling WAV Clip Buffer
    private let clipBufferCapacity = 48000 * 10
    private var clipRing: [Float] = []
    private var clipWriteIdx: Int = 0
    private var clipFilled: Int = 0

    private var displayTimer: Timer?
    private var authPollTimer: Timer?
    private var saveWorkItem: DispatchWorkItem?
    private var lufsHistoryTick: Int = 0

    // Loudness K-Weighting (30 Hz Windowing: 12 frames = 400ms Momentary, 90 frames = 3.0s Short-Term)
    private var kwShelf = BiquadFilter.kWeightShelf48k()
    private var kwHP = BiquadFilter.kWeightHighPass48k()
    private var momentaryRing: [Float] = Array(repeating: 1e-10, count: 12)
    private var momentaryIdx: Int = 0
    private var shortTermRing: [Float] = Array(repeating: 1e-10, count: 90)
    private var shortTermIdx: Int = 0
    private var integratedEnergySum: Double = 0
    private var integratedBlockCount: Int = 0
    private var peakHoldTimer: Int = 0
    private var clipHoldTimer: Int = 0
    private var noiseFloorEstimate: Float = -54.0
    private var rumbleEstimate: Float = -68.0
    private var gateHoldFrames: Int = 0

    // Adaptive Guard
    private var guardQuietSamples: [Float] = []
    private var guardRumbleSamples: [Float] = []
    private var guardTick: Int = 0
    private var lastAutoGuardApplyTime: Date = .distantPast

    // Scanner Accumulators
    private var scanTimer: Timer?
    private var scanStep: Int = 0
    private var scanQuietRms: [Float] = []
    private var scanQuietPeaks: [Float] = []
    private var scanQuietRumble: [Float] = []
    private var scanQuietMid: [Float] = []
    private var scanQuietHigh: [Float] = []
    private var scanSpeechRms: [Float] = []
    private var scanSpeechLufs: [Float] = []
    private var scanSpeechPeakMax: Float = -60.0
    private var scanMud: [Float] = []
    private var scanPres: [Float] = []
    private var scanSib: [Float] = []
    private var preScanRodeDsp: RodeDSPSettings? = nil
    private var preScanBaselineGainDb: Double = 42.0
    private var safeSoftVoiceGateCeilingDb: Double = -35.0

    // Live Smart Assistant & Distance/Loudness Autopilot Accumulators
    private var apVoicedLufs: [Float] = []
    private var apVoicedRms: [Float] = []
    private var apVoicedProximityDiff: [Float] = []
    private var apVoicedPeakMax: Float = -60.0
    private var lastAutopilotAdjustTime: Date = .distantPast
    private var pendingAutopilotAutoApply: (RodeDSPSettings, String)? = nil
    private var pendingAutopilotQueuedAt: Date = .distantPast
    private var pendingAssistantDsp: RodeDSPSettings? = nil
    private var pendingAssistantLabel: String = ""
    var notchFlashLabel: String = ""
    var notchFlashUntil: Date = .distantPast

    // Log Frequency Tables
    private var specBinRanges: [(Int, Int)] = []
    private var specBandCenterHz: [Float] = []
    private var waterfallBinRanges: [(Int, Int)] = []

    static let vocalTargetCurve: [Float] = {
        var pts = [Float](repeating: 0, count: spectrumBins)
        for i in 0..<spectrumBins {
            let x = Float(i) / Float(spectrumBins - 1)
            let hpfRoll  = 1.0 / (1.0 + exp(-(x - 0.14) * 18.0))
            let body     = 0.62 * exp(-pow((x - 0.27) / 0.16, 2))
            let midFill  = 0.44 * exp(-pow((x - 0.48) / 0.22, 2))
            let presence = 0.56 * exp(-pow((x - 0.72) / 0.16, 2))
            let airRoll  = 1.0 - 0.45 / (1.0 + exp(-(x - 0.88) * 14.0))
            pts[i] = min(0.85, max(0.08, (0.20 + body + midFill + presence) * hpfRoll * airRoll))
        }
        return pts
    }()

    private let cfgKey = "mraudiometers_pro_config_v3"
    func tr(_ ru: String, _ en: String) -> String { lang == "ru" ? ru : en }

    override init() {
        super.init()
        ringL = Array(repeating: 0, count: fftSize * 2)
        ringR = Array(repeating: 0, count: fftSize * 2)
        clipRing = Array(repeating: 0, count: clipBufferCapacity)
        hannWindow = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&hannWindow, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))
        fftSetup = vDSP_create_fftsetup(vDSP_Length(log2(Double(fftSize))), FFTRadix(kFFTRadix2))

        loadConfig()
        refreshDevices(autoSwitchIfRodeAppears: true)
        rebuildBinTables(sampleRate: activeSampleRate)

        obsBridge.onConnectionChanged = { [weak self] ok in self?.obsConnected = ok }
        obsBridge.onRnnoiseStateChanged = { [weak self] en in self?.obsRnnoiseEnabled = en }
        rodeBridge.onHardwareHotplugChanged = { [weak self] attached in
            guard let self = self else { return }
            if attached {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    self?.syncFromRodeHardware(silent: true, retryCount: 2)
                }
            } else {
                self.rodeConnected = false
            }
        }

        let isShot = CommandLine.arguments.contains("--screenshot") || CommandLine.arguments.contains("--screenshot-quad") || CommandLine.arguments.contains("--screenshot-voice") || CommandLine.arguments.contains("--screenshot-simple")
        if isShot {
            if CommandLine.arguments.contains("--screenshot-simple") {
                simplePreCallMode = true
                liveAutopilotEnabled = true
                preCallStep1Done = true
                preCallSummaryText = "Улица отсечена (HPF 150Hz) • Тихий голос усилен (+45dB)"
                assistantStatusText = "🤖 Автопилот: вы говорите дальше (30 см) → плавно поднял Gain до 45 dB (+теплота)"
                assistantAccentKind = 1
            } else if CommandLine.arguments.contains("--screenshot") {
                simplePreCallMode = false; layoutMode = .bar; showRodeDrawer = false
            } else if CommandLine.arguments.contains("--screenshot-voice") {
                simplePreCallMode = false; layoutMode = .voice; showRodeDrawer = true
            } else {
                simplePreCallMode = false; layoutMode = .quad; showRodeDrawer = true
            }
            populateDemoVisualization()
        }
    }

    func startAfterWindowReady() {
        setupAudioHotplugObservers()
        if let hijackedBt = CoreAudioHelper.protectRodeFromBluetoothMicHijack() {
            AudioLogger.shared.log("BT-GUARD", "Restored macOS Default Input to RØDE NT1 (blocked '\(hijackedBt)' HFP hijack)")
        }
        if let unmutedOut = CoreAudioHelper.unmuteDefaultOutputIfNeeded() {
            AudioLogger.shared.log("OUT-GUARD", "Unmuted macOS Default Output '\(unmutedOut)'")
        }
        obsBridge.start()
        requestMicAndStart()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.syncFromRodeHardware(silent: true, retryCount: 2)
        }
        GlobalHotkeyManager.shared.onMuteToggle = { [weak self] in self?.toggleGlobalMute() }
        GlobalHotkeyManager.shared.registerMuteHotkey()
    }

    deinit {
        ensureUnmutedOnExit()
        GlobalHotkeyManager.shared.unregister()
        obsBridge.stop()
        stopEngine()
        if let s = fftSetup { vDSP_destroy_fftsetup(s) }
    }

    func ensureUnmutedOnExit() {
        if isGlobalMuted {
            let restoreGain = preMuteRodeDsp?.inputGainDb ?? max(38.0, rodeDsp.inputGainDb)
            rodeBridge.setHardwareMuteAsync(false, restoreGainDb: restoreGain)
            obsBridge.setObsMicMuted(false)
            isGlobalMuted = false
        }
    }

    private func setupAudioHotplugObservers() {
        let triggerHotplug: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.hotplugWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                let oldUID = self.selectedDeviceUID
                let oldCount = self.devices.count
                if let hijackedBt = CoreAudioHelper.protectRodeFromBluetoothMicHijack() {
                    AudioLogger.shared.log("BT-GUARD", "Restored macOS Default Input to RØDE NT1 (blocked '\(hijackedBt)' HFP mic hijack)")
                    self.showToast(self.tr("🎧 Наушники в A2DP (микрофон: RØDE NT1)", "🎧 Headphones kept in A2DP (Mic: RØDE NT1)"))
                }
                if let unmutedOut = CoreAudioHelper.unmuteDefaultOutputIfNeeded() {
                    AudioLogger.shared.log("OUT-GUARD", "Unmuted Default Output '\(unmutedOut)'")
                }
                self.refreshDevices(autoSwitchIfRodeAppears: true)
                AudioLogger.shared.log("HOTPLUG", "Devices updated (\(oldCount) -> \(self.devices.count)), active='\(self.activeDeviceName)'")
                if self.sourceMode == .microphone && (self.selectedDeviceUID != oldUID || !self.isRunning) {
                    self.restartEngine()
                    if self.activeDeviceName.localizedCaseInsensitiveContains("RØDE") || self.activeDeviceName.localizedCaseInsensitiveContains("RODE") || self.activeDeviceName.localizedCaseInsensitiveContains("NT1") {
                        self.showToast(self.tr("🎙 Подключён \(self.activeDeviceName)", "🎙 Connected \(self.activeDeviceName)"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                            self?.syncFromRodeHardware(silent: true, retryCount: 2)
                        }
                    }
                }
            }
            self.hotplugWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.50, execute: item)
        }

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { _, _ in triggerHotplug() }
        coreAudioDevListener = devBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devAddr, DispatchQueue.main, devBlock)

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { _, _ in triggerHotplug() }
        coreAudioDefListener = defBlock
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defAddr, DispatchQueue.main, defBlock)

        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasConnectedNotification, object: nil, queue: .main) { _ in triggerHotplug() }
        NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: .main) { _ in triggerHotplug() }
    }

    // MARK: - Persistence
    func loadConfig() {
        guard let raw = UserDefaults.standard.data(forKey: cfgKey),
              let c = try? JSONDecoder().decode(AudioMetersConfig.self, from: raw) else { return }
        if let uid = c.selectedDeviceUID { selectedDeviceUID = uid }
        preferRodeWhenAvailable = c.preferRode ?? true
        if let t = MeterTheme(rawValue: c.theme) { theme = t }
        if let lm = MeterLayoutMode(rawValue: c.layoutMode) { layoutMode = lm }
        if let lt = LoudnessTarget(rawValue: c.loudnessTarget) { loudnessTarget = lt }
        spectrumTilt = c.spectrumTilt
        alwaysOnTop = c.alwaysOnTop
        showWaveform = c.showWaveform
        showOscilloscope = c.showOscilloscope
        showSpectrum = c.showSpectrum
        showSpectrogram = c.showSpectrogram
        showLoudness = c.showLoudness
        showStereo = c.showStereo
        showTargetCurve = c.showTargetCurve
        showVocalZones = c.showVocalZones
        showRodeDrawer = c.showRodeDrawer
        let isShotRun = CommandLine.arguments.contains("--screenshot") || CommandLine.arguments.contains("--screenshot-quad") || CommandLine.arguments.contains("--screenshot-voice") || CommandLine.arguments.contains("--screenshot-simple")
        if !isShotRun && !UserDefaults.standard.bool(forKey: "mr_audio_notch_restored_v33_live") {
            UserDefaults.standard.set(true, forKey: "mr_audio_notch_restored_v33_live")
            notchHudEnabled = true
            DispatchQueue.main.async { [weak self] in self?.saveConfigNow() }
        } else if let nh = c.notchHudEnabled {
            notchHudEnabled = nh
        } else {
            notchHudEnabled = true
            layoutMode = .voice
        }
        simplePreCallMode = c.simplePreCallMode ?? true
        liveAutopilotEnabled = c.liveAutopilotEnabled ?? true
        autoAdaptiveGuard = c.liveAutopilotEnabled ?? true
        assistantStatusText = liveAutopilotEnabled
            ? tr("🤖 Автопилот ВКЛ: сам балансирует дистанцию голоса и шум за окном", "🤖 Autopilot ON: auto-balances voice distance & street noise")
            : tr("💡 Советник ВКЛ: подскажет в 1 клик, если голос станет тихо или шумно", "💡 Advisor ON: suggests 1-click fixes if too quiet or noisy")
        activeProfileId = c.activeProfileId ?? ""
        customProfiles = c.customProfiles
        activeMicPresetId = c.activeMicPresetId ?? ""
        customMicPresets = c.customMicPresets ?? []
        if let a = c.slotADsp { slotADsp = a }
        if let b = c.slotBDsp { slotBDsp = b }
        windowOpacity = max(0.65, min(1.0, c.windowOpacity))
        lang = c.lang
        if let x = c.windowX, let y = c.windowY, let w = c.windowW, let h = c.windowH {
            savedWindowFrame = NSRect(x: x, y: y, width: w, height: h)
        }
    }

    func scheduleSaveConfig() {
        guard !CommandLine.arguments.contains("--screenshot") && !CommandLine.arguments.contains("--screenshot-quad") && !CommandLine.arguments.contains("--screenshot-voice") && !CommandLine.arguments.contains("--screenshot-simple") else { return }
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.saveConfigNow() }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    func saveConfigNow() {
        guard !CommandLine.arguments.contains("--screenshot") && !CommandLine.arguments.contains("--screenshot-quad") && !CommandLine.arguments.contains("--screenshot-voice") && !CommandLine.arguments.contains("--screenshot-simple") else { return }
        let c = AudioMetersConfig(
            selectedDeviceUID: selectedDeviceUID, preferRode: preferRodeWhenAvailable,
            theme: theme.rawValue, layoutMode: layoutMode.rawValue,
            loudnessTarget: loudnessTarget.rawValue, spectrumTilt: spectrumTilt, alwaysOnTop: alwaysOnTop,
            showWaveform: showWaveform, showOscilloscope: showOscilloscope, showSpectrum: showSpectrum,
            showSpectrogram: showSpectrogram, showLoudness: showLoudness, showStereo: showStereo,
            showTargetCurve: showTargetCurve, showVocalZones: showVocalZones, showRodeDrawer: showRodeDrawer,
            notchHudEnabled: notchHudEnabled, simplePreCallMode: simplePreCallMode, liveAutopilotEnabled: liveAutopilotEnabled, autoAdaptiveGuard: autoAdaptiveGuard,
            activeProfileId: activeProfileId, customProfiles: customProfiles,
            activeMicPresetId: activeMicPresetId, customMicPresets: customMicPresets,
            slotADsp: slotADsp, slotBDsp: slotBDsp, windowOpacity: windowOpacity, lang: lang,
            windowX: savedWindowFrame.map { Double($0.origin.x) }, windowY: savedWindowFrame.map { Double($0.origin.y) },
            windowW: savedWindowFrame.map { Double($0.size.width) }, windowH: savedWindowFrame.map { Double($0.size.height) }
        )
        if let data = try? JSONEncoder().encode(c) { UserDefaults.standard.set(data, forKey: cfgKey) }
    }

    // MARK: - Global Hardware Mute (⌘⇧M — Safe CoreAudio Gain Mute + OBS Sync!)
    func toggleGlobalMute() {
        if !isGlobalMuted {
            preMuteRodeDsp = rodeDsp
            if rodeDsp.inputGainDb >= 10.0 {
                UserDefaults.standard.set(rodeDsp.inputGainDb, forKey: "mr_audio_premute_gain_db")
            }
            isGlobalMuted = true
            rodeBridge.setHardwareMuteAsync(true, restoreGainDb: rodeDsp.inputGainDb)
            obsBridge.setObsMicMuted(true)
            onMuteStateChanged?(true)
            showToast(tr("🔇 МИКРОФОН ВЫКЛЮЧЕН (⌘⇧M)", "🔇 MIC MUTED (⌘⇧M)"))
        } else {
            let saved = UserDefaults.standard.double(forKey: "mr_audio_premute_gain_db")
            let restoreGain = preMuteRodeDsp?.inputGainDb ?? (saved >= 15.0 ? saved : 40.0)
            isGlobalMuted = false
            rodeBridge.setHardwareMuteAsync(false, restoreGainDb: restoreGain)
            obsBridge.setObsMicMuted(false)
            onMuteStateChanged?(false)
            showToast(tr("🎙 Микрофон включён", "🎙 Mic Live"))
        }
    }

    // MARK: - OBS AI RNNoise Turbo Toggle
    func toggleObsRnnoise() {
        guard obsConnected else {
            showToast(tr("⚠ Откройте OBS Studio для AI RNNoise", "⚠ Open OBS Studio for AI RNNoise"))
            return
        }
        let target = !obsRnnoiseEnabled
        obsBridge.setRnnoiseEnabled(target)
        showToast(target
                  ? tr("🚧 OBS AI RNNoise ВКЛ (режет перфоратор + авто Lip-Sync)", "🚧 OBS AI RNNoise ON (+Lip-Sync comp)")
                  : tr("✨ OBS AI RNNoise ВЫКЛ (чистый RØDE + Lip-Sync)", "✨ OBS AI RNNoise OFF"))
    }

    // MARK: - RØDE NT1 5th Gen Hardware Sync, A/B Comparison & Live Control
    func refreshRodeStreamFormatBadge() {
        if let devId = CoreAudioHelper.findRodeNT1DeviceID() {
            let info = CoreAudioHelper.getPhysicalStreamBadge(deviceId: devId)
            if rodeStreamFormatLabel != info.label { rodeStreamFormatLabel = info.label }
            if rodeIsFloat32 != info.isFloat32 { rodeIsFloat32 = info.isFloat32 }
        }
    }

    func syncFromRodeHardware(silent: Bool = false, retryCount: Int = 1) {
        refreshRodeStreamFormatBadge()
        rodeSyncing = true
        rodeBridge.readHardwareSettings { [weak self] ok, settings, healedMute in
            guard let self = self else { return }
            self.rodeSyncing = false
            self.rodeConnected = ok
            if ok, let st = settings {
                if st.inputGainDb >= 15.0 {
                    UserDefaults.standard.set(st.inputGainDb, forKey: "mr_audio_premute_gain_db")
                }
                self.rodeDsp = st
                self.lastWrittenRodeDsp = st
                if self.activeABSlot == "A" { self.slotADsp = st } else { self.slotBDsp = st }
                if healedMute {
                    self.showToast(self.tr("🔧 Восстановлен звук RØDE NT1 (снят залипший Mute → Gain \(Int(st.inputGainDb))dB)", "🔧 Recovered RØDE NT1 from stuck mute"))
                } else if !silent {
                    self.showToast(self.tr("✓ Считано с RØDE NT1 (Gain \(Int(st.inputGainDb))dB, HPF \(st.hpfLabel))", "✓ Synced from RØDE NT1"))
                }
            } else if retryCount > 0 && CoreAudioHelper.findRodeNT1DeviceID() != nil {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.syncFromRodeHardware(silent: silent, retryCount: retryCount - 1)
                }
            } else if !silent {
                self.showToast(self.tr("RØDE NT1 5th Gen не найден по USB", "RØDE NT1 5th Gen USB not found"))
            }
        }
    }

    func switchABSlot(_ slot: String) {
        guard slot != activeABSlot else { return }
        if activeABSlot == "A" { slotADsp = rodeDsp } else { slotBDsp = rodeDsp }
        activeABSlot = slot
        let target = slot == "A" ? slotADsp : slotBDsp
        applyRodeSettingsNow(target, label: tr("Слот \(slot)", "Slot \(slot)"))
        scheduleSaveConfig()
    }

    func copyCurrentABToOther() {
        if activeABSlot == "A" {
            slotADsp = rodeDsp; slotBDsp = rodeDsp
            showToast(tr("📋 Слот A → скопирован в B", "📋 Copied A → B"))
        } else {
            slotBDsp = rodeDsp; slotADsp = rodeDsp
            showToast(tr("📋 Слот B → скопирован в A", "📋 Copied B → A"))
        }
        scheduleSaveConfig()
    }

    func updateRodeParam(_ mutate: (inout RodeDSPSettings) -> Void) {
        if isGlobalMuted { toggleGlobalMute() }
        if previousRodeDsp == nil { previousRodeDsp = rodeDsp }
        mutate(&rodeDsp)
        if activeABSlot == "A" { slotADsp = rodeDsp } else { slotBDsp = rodeDsp }
        activeProfileId = ""
        activeMicPresetId = ""
        scheduleRodeHardwareWrite(immediate: false)
    }

    func toggleLiveAutopilot() {
        liveAutopilotEnabled.toggle()
        autoAdaptiveGuard = liveAutopilotEnabled
        pendingAutopilotAutoApply = nil
        pendingAssistantDsp = nil
        assistantActionLabel = ""
        assistantAccentKind = 0
        assistantStatusText = liveAutopilotEnabled
            ? tr("🤖 Автопилот ВКЛ: сам плавно держит громкость голоса и отсекает улицу", "🤖 Autopilot ON: auto-balances voice distance & street noise")
            : tr("💡 Режим Советника: сам не крутит ручки, а предлагает поправить в 1 клик", "💡 Advisor Mode: suggests 1-click fixes instead of auto-changing")
        scheduleSaveConfig()
    }

    func acceptAssistantSuggestion() {
        guard let next = pendingAssistantDsp else { return }
        let lbl = pendingAssistantLabel
        pendingAssistantDsp = nil
        assistantActionLabel = ""
        assistantAccentKind = 1
        assistantStatusText = "✓ \(lbl)"
        lastAutopilotAdjustTime = Date()
        if rodeConnected {
            applyRodeSettingsNow(next, label: lbl)
        } else {
            rodeDsp = next
        }
        scheduleSaveConfig()
    }

    func applyRodeSettingsNow(_ target: RodeDSPSettings, label: String? = nil) {
        if isGlobalMuted {
            isGlobalMuted = false
            obsBridge.setObsMicMuted(false)
            onMuteStateChanged?(false)
        }
        let deltaGain = Float(target.inputGainDb - rodeDsp.inputGainDb)
        if abs(deltaGain) >= 0.5 {
            noiseFloorEstimate += deltaGain
            safeSoftVoiceGateCeilingDb = max(-48.0, min(-32.0, safeSoftVoiceGateCeilingDb + Double(deltaGain)))
            for idx in 0..<guardQuietSamples.count { guardQuietSamples[idx] += deltaGain }
        }
        apVoicedLufs.removeAll(keepingCapacity: true)
        apVoicedRms.removeAll(keepingCapacity: true)
        apVoicedProximityDiff.removeAll(keepingCapacity: true)
        apVoicedPeakMax = -60.0
        pendingAssistantDsp = nil
        assistantActionLabel = ""

        previousRodeDsp = rodeDsp
        rodeDsp = target
        if activeABSlot == "A" { slotADsp = target } else { slotBDsp = target }
        rodeWriteWorkItem?.cancel()
        rodeSyncing = true
        let prev = lastWrittenRodeDsp
        rodeBridge.applyHardwareSettings(target, previous: prev) { [weak self] ok in
            guard let self = self else { return }
            self.rodeSyncing = false
            self.rodeConnected = ok
            if ok {
                self.lastWrittenRodeDsp = target
                if let lbl = label { self.showToast("✓ RØDE NT1: \(lbl)") }
            } else {
                self.showToast(self.tr("⚠ Ошибка записи в RØDE NT1", "⚠ Failed writing to RØDE NT1"))
            }
        }
    }

    func undoLastRodeChange() {
        guard let prev = previousRodeDsp else { return }
        let restore = prev; previousRodeDsp = nil
        applyRodeSettingsNow(restore, label: tr("Откат настроек", "Restored previous DSP"))
    }

    private func scheduleRodeHardwareWrite(immediate: Bool) {
        rodeWriteWorkItem?.cancel()
        let snap = rodeDsp
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let prev = self.lastWrittenRodeDsp
            self.rodeBridge.applyHardwareSettings(snap, previous: prev) { [weak self] ok in
                guard let self = self else { return }
                self.rodeConnected = ok
                if ok { self.lastWrittenRodeDsp = snap }
            }
        }
        rodeWriteWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediate ? 0.01 : 0.14), execute: work)
    }

    // MARK: - Room Profiles & Mic Voice Presets
    func applyRoomProfile(_ profile: RoomAudioProfile) {
        activeProfileId = profile.id
        if let lt = LoudnessTarget(rawValue: profile.loudnessTarget) { loudnessTarget = lt }
        if let rn = profile.preferObsRnnoise, obsConnected {
            obsBridge.setRnnoiseEnabled(rn)
        }
        applyRodeSettingsNow(profile.dsp, label: profile.name)
        scheduleSaveConfig()
    }

    func saveCurrentAsCustomRoom(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let profile = RoomAudioProfile(
            id: "room_\(UUID().uuidString.prefix(8))", name: trimmed, icon: "door.left.hand.open", isBuiltIn: false,
            subtitle: "HPF \(rodeDsp.hpfLabel) • Gate \(Int(rodeDsp.gateThresholdDb))dB • Gain \(Int(rodeDsp.inputGainDb))dB",
            loudnessTarget: loudnessTarget.rawValue, measuredFloorDb: Double(stream.noiseFloorDb.rounded()),
            preferObsRnnoise: obsRnnoiseEnabled, dsp: rodeDsp
        )
        customProfiles.append(profile); activeProfileId = profile.id
        newRoomName = ""; showSaveRoomPopover = false; showScanPopover = false
        scheduleSaveConfig()
        showToast(tr("💾 Комната «\(trimmed)» сохранена", "💾 Room '\(trimmed)' saved"))
    }

    func deleteCustomRoom(_ id: String) {
        customProfiles.removeAll { $0.id == id }
        if activeProfileId == id { activeProfileId = "" }
        scheduleSaveConfig()
    }

    func applyMicVoicePreset(_ preset: MicVoicePreset) {
        activeMicPresetId = preset.id
        var next = rodeDsp
        if let full = preset.fullDspOverride {
            next = full
            applyRodeSettingsNow(next, label: tr("Мик: \(preset.name)", "Mic: \(preset.name)"))
        } else {
            next.compEnabled = preset.compEnabled; next.compThresholdDb = preset.compThresholdDb
            next.compRatio = preset.compRatio; next.compAttackMs = preset.compAttackMs
            next.compReleaseMs = preset.compReleaseMs; next.compGainDb = preset.compGainDb
            next.exciterEnabled = preset.exciterEnabled; next.exciterMixPct = preset.exciterMixPct; next.exciterTuneHz = preset.exciterTuneHz

            if activeProfileId == "builtin_construction" && preset.bigBottomEnabled {
                next.bigBottomEnabled = true
                next.bigBottomDrivePct = min(28.0, preset.bigBottomDrivePct)
                next.bigBottomTuneHz = max(95.0, preset.bigBottomTuneHz)
                applyRodeSettingsNow(next, label: tr("Голос: \(preset.name) (HPF/Gate стройки сохранены)", "Voice: \(preset.name) (room guard kept)"))
            } else {
                next.bigBottomEnabled = preset.bigBottomEnabled
                next.bigBottomDrivePct = preset.bigBottomDrivePct
                next.bigBottomTuneHz = preset.bigBottomTuneHz
                applyRodeSettingsNow(next, label: tr("Голос: \(preset.name)", "Voice: \(preset.name)"))
            }
        }
        scheduleSaveConfig()
    }

    func saveCurrentAsCustomMicPreset(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = MicVoicePreset(
            id: "mic_custom_\(UUID().uuidString.prefix(8))", name: trimmed, icon: "dial.high.fill", isBuiltIn: false,
            subtitle: "Gain \(Int(rodeDsp.inputGainDb))dB • HPF \(rodeDsp.hpfLabel) • Comp \(String(format: "%.1f", rodeDsp.compRatio)):1",
            compEnabled: rodeDsp.compEnabled, compThresholdDb: rodeDsp.compThresholdDb, compRatio: rodeDsp.compRatio,
            compAttackMs: rodeDsp.compAttackMs, compReleaseMs: rodeDsp.compReleaseMs, compGainDb: rodeDsp.compGainDb,
            bigBottomEnabled: rodeDsp.bigBottomEnabled, bigBottomDrivePct: rodeDsp.bigBottomDrivePct, bigBottomTuneHz: rodeDsp.bigBottomTuneHz,
            exciterEnabled: rodeDsp.exciterEnabled, exciterMixPct: rodeDsp.exciterMixPct, exciterTuneHz: rodeDsp.exciterTuneHz,
            fullDspOverride: rodeDsp
        )
        customMicPresets.append(preset); activeMicPresetId = preset.id
        newMicPresetName = ""; showSaveMicPresetPopover = false
        scheduleSaveConfig()
        showToast(tr("💾 Пресет мик. «\(trimmed)» сохранён", "💾 Mic preset '\(trimmed)' saved"))
    }

    func deleteCustomMicPreset(_ id: String) {
        customMicPresets.removeAll { $0.id == id }
        if activeMicPresetId == id { activeMicPresetId = "" }
        scheduleSaveConfig()
    }

    // MARK: - Instant Voice Check (Record 4-5s -> Immediate Playback into Headphones!)
    func toggleVoiceCheck(durationSeconds: Int = 5) {
        if !voiceCheckPhase.isEmpty {
            stopVoiceCheck()
            return
        }
        if isGlobalMuted { toggleGlobalMute() }
        if sourceMode != .microphone { setSourceMode(.microphone) }
        let dur = max(3, min(8, durationSeconds))
        os_unfair_lock_lock(&ringLock)
        voiceCheckSamples.removeAll(keepingCapacity: true)
        voiceCheckSamples.reserveCapacity(Int(activeSampleRate * Double(dur) + 8000))
        isRecordingVoiceCheck = true
        os_unfair_lock_unlock(&ringLock)

        voiceCheckPhase = "recording"
        voiceCheckCountdown = dur
        voiceCheckTimer?.invalidate()
        var secsLeft = dur
        voiceCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            secsLeft -= 1
            if secsLeft > 0 {
                self.voiceCheckCountdown = secsLeft
            } else {
                t.invalidate()
                self.finishRecordingAndPlayVoiceCheck()
            }
        }
    }

    private func finishRecordingAndPlayVoiceCheck() {
        os_unfair_lock_lock(&ringLock)
        isRecordingVoiceCheck = false
        let pcm = voiceCheckSamples
        voiceCheckSamples.removeAll()
        os_unfair_lock_unlock(&ringLock)

        guard pcm.count > 4000 else {
            stopVoiceCheck()
            showToast(tr("Нет сигнала для воспроизведения", "No audio captured"))
            return
        }
        let tmpUrl = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("mr_audio_voicecheck.wav")
        try? FileManager.default.removeItem(at: tmpUrl)
        if let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: activeSampleRate, channels: 1, interleaved: false),
           let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count)) {
            buf.frameLength = AVAudioFrameCount(pcm.count)
            if let ch = buf.floatChannelData?[0] {
                pcm.withUnsafeBufferPointer { src in ch.update(from: src.baseAddress!, count: pcm.count) }
            }
            if let file = try? AVAudioFile(forWriting: tmpUrl, settings: format.settings) {
                try? file.write(from: buf)
                if let player = try? AVAudioPlayer(contentsOf: tmpUrl) {
                    player.delegate = self
                    voicePlayer = player
                    voiceCheckPhase = "playing"
                    voiceCheckCountdown = Int(ceil(player.duration))
                    player.play()
                    var rem = voiceCheckCountdown
                    voiceCheckTimer?.invalidate()
                    voiceCheckTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
                        guard let self = self else { t.invalidate(); return }
                        rem -= 1
                        if rem > 0 && self.voicePlayer?.isPlaying == true {
                            self.voiceCheckCountdown = rem
                        } else {
                            t.invalidate()
                        }
                    }
                    return
                }
            }
        }
        stopVoiceCheck()
    }

    func stopVoiceCheck() {
        voiceCheckTimer?.invalidate(); voiceCheckTimer = nil
        os_unfair_lock_lock(&ringLock)
        isRecordingVoiceCheck = false
        voiceCheckSamples.removeAll()
        os_unfair_lock_unlock(&ringLock)
        voicePlayer?.stop(); voicePlayer = nil
        voiceCheckPhase = ""; voiceCheckCountdown = 0
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            self.stopVoiceCheck()
            self.preCallStep2Done = true
            self.showToast(self.tr("✓ Проверено — звук готов к звонку!", "✓ Checked — ready for your call!"))
        }
    }

    // MARK: - Source Switching (Microphone vs macOS System Audio via ScreenCaptureKit)
    func setSourceMode(_ mode: AudioSourceMode) {
        guard mode != sourceMode else { return }
        sourceMode = mode
        systemAudioPermissionError = ""
        resetLoudnessStats()
        restartEngine()
    }

    func refreshDevices(autoSwitchIfRodeAppears: Bool = true) {
        let list = CoreAudioHelper.listInputDevices()
        devices = list
        let rodeDev = list.first(where: {
            $0.name.localizedCaseInsensitiveContains("NT1")
            || $0.name.localizedCaseInsensitiveContains("RØDE")
            || $0.name.localizedCaseInsensitiveContains("RODE")
        })
        if autoSwitchIfRodeAppears && preferRodeWhenAvailable, let rode = rodeDev {
            selectedDeviceUID = rode.uid
        } else if selectedDeviceUID.isEmpty || !list.contains(where: { $0.uid == selectedDeviceUID }) {
            if let rode = rodeDev {
                selectedDeviceUID = rode.uid
            } else {
                let defId = CoreAudioHelper.defaultInputDeviceID()
                if let def = list.first(where: { $0.id == defId }) ?? list.first { selectedDeviceUID = def.uid }
            }
        }
        if let dev = list.first(where: { $0.uid == selectedDeviceUID }) {
            activeDeviceName = dev.name; activeSampleRate = dev.sampleRate; activeChannels = dev.inputChannels
        }
        refreshRodeStreamFormatBadge()
    }

    func selectDevice(uid: String) {
        let rodeIsPresent = devices.contains(where: {
            $0.name.localizedCaseInsensitiveContains("NT1")
            || $0.name.localizedCaseInsensitiveContains("RØDE")
            || $0.name.localizedCaseInsensitiveContains("RODE")
        })
        if let picked = devices.first(where: { $0.uid == uid }) {
            let pickedIsRode = picked.name.localizedCaseInsensitiveContains("NT1")
                || picked.name.localizedCaseInsensitiveContains("RØDE")
                || picked.name.localizedCaseInsensitiveContains("RODE")
            if pickedIsRode {
                preferRodeWhenAvailable = true
            } else if rodeIsPresent {
                preferRodeWhenAvailable = false
            }
            activeDeviceName = picked.name; activeSampleRate = picked.sampleRate; activeChannels = picked.inputChannels
        }
        selectedDeviceUID = uid
        sourceMode = .microphone
        refreshRodeStreamFormatBadge()
        resetLoudnessStats(); scheduleSaveConfig(); restartEngine()
    }

    func setLayoutMode(_ mode: MeterLayoutMode) { layoutMode = mode; onLayoutChanged?(mode, showRodeDrawer); scheduleSaveConfig() }
    func toggleRodeDrawer() { showRodeDrawer.toggle(); onLayoutChanged?(layoutMode, showRodeDrawer); scheduleSaveConfig() }
    func toggleSimplePreCallMode() {
        simplePreCallMode.toggle()
        onSimpleModeChanged?(simplePreCallMode)
        scheduleSaveConfig()
    }
    func toggleNotchHud() { notchHudEnabled.toggle(); onNotchHudChanged?(notchHudEnabled); scheduleSaveConfig() }
    func hideMainWindowToNotch() {
        if !notchHudEnabled { notchHudEnabled = true; onNotchHudChanged?(true); scheduleSaveConfig() }
        onHideMainWindowToNotch?()
    }
    func setAlwaysOnTop(_ enabled: Bool) { alwaysOnTop = enabled; onAlwaysOnTopChanged?(enabled); scheduleSaveConfig() }
    func setOpacity(_ val: Double) { windowOpacity = val; onOpacityChanged?(val); scheduleSaveConfig() }
    func toggleFreeze() { isFrozen.toggle(); if isFrozen { stream.frozenSpectrum = stream.spectrumCurve }; stream.tick &+= 1 }

    func resetLoudnessStats() {
        integratedEnergySum = 0; integratedBlockCount = 0; stream.integratedLufs = -60.0
        stream.peakHoldDb = -60.0; stream.isClipping = false
        stream.lufsHistory = Array(repeating: -60.0, count: Self.lufsHistoryCount)
        stream.spectrumPeaks = Array(repeating: 0, count: Self.spectrumBins)
        stream.tick &+= 1
    }

    func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.2) { [weak self] in
            if self?.toastMessage == msg { self?.toastMessage = "" }
        }
    }

    func saveLast10SecondsClip() {
        os_unfair_lock_lock(&ringLock)
        let count = min(clipFilled, clipBufferCapacity)
        guard count > 4000 else { os_unfair_lock_unlock(&ringLock); showToast(tr("Буфер пока пуст", "Audio buffer empty")); return }
        var pcm = [Float](repeating: 0, count: count)
        var idx = clipWriteIdx - count; if idx < 0 { idx += clipBufferCapacity }
        for i in 0..<count { pcm[i] = clipRing[(idx + i) % clipBufferCapacity] }
        os_unfair_lock_unlock(&ringLock)

        let dir = "\(NSHomeDirectory())/Desktop/PixelProCam/Captures"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let outUrl = URL(fileURLWithPath: "\(dir)/AudioCheck_\(df.string(from: Date())).wav")

        if let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: activeSampleRate, channels: 1, interleaved: false),
           let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) {
            buf.frameLength = AVAudioFrameCount(count)
            if let ch = buf.floatChannelData?[0] { pcm.withUnsafeBufferPointer { src in ch.update(from: src.baseAddress!, count: count) } }
            if let file = try? AVAudioFile(forWriting: outUrl, settings: format.settings) {
                try? file.write(from: buf)
                showToast(tr("💾 Сохранено 10с → Captures", "💾 Saved 10s WAV → Captures"))
                NSWorkspace.shared.activateFileViewerSelecting([outUrl]); return
            }
        }
        showToast(tr("Ошибка сохранения WAV", "WAV save failed"))
    }

    // MARK: - Audio Capture Engine (Mic AVCaptureSession Float32 OR System ScreenCaptureKit)
    func requestMicAndStart() {
        let st = AVCaptureDevice.authorizationStatus(for: .audio)
        AudioLogger.shared.log("TCC", "Microphone authorizationStatus = \(st.rawValue)")
        switch st {
        case .authorized:
            authPollTimer?.invalidate(); authPollTimer = nil
            awaitingMicPrompt = false
            permissionDenied = false
            startEngine()
        case .notDetermined:
            awaitingMicPrompt = true
            permissionDenied = false
            NSApp.activate(ignoringOtherApps: true)
            startAuthPollTimer()
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                AudioLogger.shared.log("TCC", "requestAccess callback granted = \(granted)")
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.awaitingMicPrompt = false
                    self.permissionDenied = !granted
                    if granted {
                        self.authPollTimer?.invalidate(); self.authPollTimer = nil
                        self.startEngine()
                    }
                }
            }
        default:
            awaitingMicPrompt = false
            permissionDenied = true
            startAuthPollTimer()
        }
    }

    private func startAuthPollTimer() {
        authPollTimer?.invalidate()
        authPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            let cur = AVCaptureDevice.authorizationStatus(for: .audio)
            if cur == .authorized {
                t.invalidate()
                self.authPollTimer = nil
                self.awaitingMicPrompt = false
                self.permissionDenied = false
                AudioLogger.shared.log("TCC", "Microphone authorized via poll — starting engine!")
                if !self.isRunning && self.sourceMode == .microphone {
                    self.startEngine()
                }
            } else if cur == .denied || cur == .restricted {
                self.awaitingMicPrompt = false
                if !self.permissionDenied { self.permissionDenied = true }
            }
        }
    }

    func resetMicrophoneTCCAndRelaunch() {
        AudioLogger.shared.log("TCC", "User requested TCC Microphone reset & relaunch")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        task.arguments = ["reset", "Microphone", "es.mrmo.MrAudioMeters"]
        try? task.run()
        task.waitUntilExit()
        let appURL = FileManager.default.fileExists(atPath: "/Applications/Mr. Audio Meters.app")
            ? URL(fileURLWithPath: "/Applications/Mr. Audio Meters.app")
            : URL(fileURLWithPath: Bundle.main.bundlePath)
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, _ in
            DispatchQueue.main.async { exit(0) }
        }
    }

    func restartEngine() { stopEngine(); startEngine() }

    func stopEngine() {
        displayTimer?.invalidate(); displayTimer = nil
        micCaptureTap?.stop(); micCaptureTap = nil
        sysAudioTap?.stop(); sysAudioTap = nil
        isRunning = false
    }

    private func pushSamplesIntoRing(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count n: Int) {
        os_unfair_lock_lock(&ringLock)
        let rLen = ringL.count
        var clapCapturedDone = false
        for i in 0..<n {
            let l = left[i]; let r = right[i]
            let mono = 0.5 * (l + r)
            ringL[ringWriteIdx] = l; ringR[ringWriteIdx] = r
            ringWriteIdx = (ringWriteIdx + 1) % rLen
            clipRing[clipWriteIdx] = mono
            clipWriteIdx = (clipWriteIdx + 1) % clipBufferCapacity

            if isRecordingVoiceCheck { voiceCheckSamples.append(mono) }

            // Clap RT60 impulse detection & tail capture
            if isWaitingForClap {
                let absVal = abs(mono)
                let floorLin = powf(10.0, noiseFloorEstimate / 20.0)
                if absVal > max(0.16, floorLin * 8.0) { // Sharp clap > -16 dBFS & +18 dB over room floor
                    isWaitingForClap = false
                    isCapturingClapTail = true
                    clapTailSamples.removeAll(keepingCapacity: true)
                    clapTailSamples.reserveCapacity(clapTailTargetSamples)
                    clapTailSamples.append(mono)
                }
            } else if isCapturingClapTail {
                clapTailSamples.append(mono)
                if clapTailSamples.count >= clapTailTargetSamples {
                    isCapturingClapTail = false
                    clapCapturedDone = true
                }
            }
        }
        clipFilled = min(clipBufferCapacity, clipFilled + n)
        os_unfair_lock_unlock(&ringLock)

        if clapCapturedDone {
            DispatchQueue.main.async { [weak self] in self?.finishClapEchoTest() }
        }
    }

    func startEngine() {
        stopEngine()
        if sourceMode == .systemAudio {
            activeSampleRate = 48000; activeChannels = 2
            rebuildBinTables(sampleRate: 48000)
            let tap = SystemAudioTap()
            tap.onAudioSamples = { [weak self] l, r in
                l.withUnsafeBufferPointer { lb in
                    r.withUnsafeBufferPointer { rb in
                        guard let lp = lb.baseAddress, let rp = rb.baseAddress else { return }
                        self?.pushSamplesIntoRing(left: lp, right: rp, count: min(l.count, r.count))
                    }
                }
            }
            tap.onPermissionError = { [weak self] msg in
                self?.systemAudioPermissionError = msg
                self?.isRunning = false
            }
            sysAudioTap = tap
            tap.start()
            isRunning = true
            startDisplayLoop()
            return
        }

        zeroSignalFrames = 0
        tccZeroSignalWarning = false
        loggedFirstLiveSignal = false

        let tap = MicAudioCaptureTap()
        tap.onActiveDeviceResolved = { [weak self] name, uid in
            guard let self = self else { return }
            self.activeDeviceName = name
            self.selectedDeviceUID = uid
            self.refreshRodeStreamFormatBadge()
        }
        tap.onAudioSamples = { [weak self] l, r, sr, ch in
            guard let self = self else { return }
            if abs(sr - self.activeSampleRate) > 10.0 {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.activeSampleRate = sr
                    self.activeChannels = ch
                    self.rebuildBinTables(sampleRate: sr)
                }
            }
            l.withUnsafeBufferPointer { lb in
                r.withUnsafeBufferPointer { rb in
                    guard let lp = lb.baseAddress, let rp = rb.baseAddress else { return }
                    self.pushSamplesIntoRing(left: lp, right: rp, count: min(l.count, r.count))
                }
            }
        }
        tap.onError = { [weak self] _ in
            DispatchQueue.main.async { self?.isRunning = false }
        }
        if tap.start(preferredUID: selectedDeviceUID, preferRode: preferRodeWhenAvailable) {
            micCaptureTap = tap
            isRunning = true
            startDisplayLoop()
        } else {
            isRunning = false
        }
    }

    private func rebuildBinTables(sampleRate: Double) {
        let nyquist = sampleRate / 2.0
        let binHz = sampleRate / Double(fftSize)
        let maxBin = fftSize / 2 - 1
        func buildLogBands(count: Int, minHz: Double, maxHz: Double) -> ([(Int, Int)], [Float]) {
            var ranges: [(Int, Int)] = []; var centers: [Float] = []
            for i in 0..<count {
                let f0 = minHz * pow(maxHz / minHz, Double(i) / Double(count))
                let f1 = minHz * pow(maxHz / minHz, Double(i + 1) / Double(count))
                let b0 = max(1, min(maxBin, Int(floor(f0 / binHz))))
                let b1 = max(b0, min(maxBin, Int(ceil(f1 / binHz))))
                ranges.append((b0, b1)); centers.append(Float(sqrt(f0 * f1)))
            }
            return (ranges, centers)
        }
        let (rSpec, cSpec) = buildLogBands(count: Self.spectrumBins, minHz: 25.0, maxHz: min(20000.0, nyquist))
        specBinRanges = rSpec; specBandCenterHz = cSpec
        let (rWf, _) = buildLogBands(count: Self.spectrogramRows, minHz: 45.0, maxHz: min(16000.0, nyquist))
        waterfallBinRanges = rWf
    }

    // MARK: - 30 FPS Hardware vDSP Processing (Zero AppKit Layout Overhead!)
    private func startDisplayLoop() {
        displayTimer?.invalidate()
        displayTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.processAudioFrame()
        }
        if let t = displayTimer { RunLoop.main.add(t, forMode: .common) }
    }

    private static let noteNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    private func freqToNoteName(_ hz: Double) -> String {
        guard hz >= 30.0 && hz <= 18000.0 else { return "—" }
        let midi = Int(round(69.0 + 12.0 * log2(hz / 440.0)))
        return "\(Self.noteNames[((midi % 12) + 12) % 12])\((midi / 12) - 1)"
    }

    private func processAudioFrame() {
        var samplesL = [Float](repeating: 0, count: fftSize)
        var samplesR = [Float](repeating: 0, count: fftSize)
        os_unfair_lock_lock(&ringLock)
        let rLen = ringL.count
        var startIdx = ringWriteIdx - fftSize; if startIdx < 0 { startIdx += rLen }
        for i in 0..<fftSize { let p = (startIdx + i) % rLen; samplesL[i] = ringL[p]; samplesR[i] = ringR[p] }
        os_unfair_lock_unlock(&ringLock)

        var mono = [Float](repeating: 0, count: fftSize)
        for i in 0..<fftSize { mono[i] = 0.5 * (samplesL[i] + samplesR[i]) }

        let recentCount = 1600; let recentOffset = fftSize - recentCount
        var maxAbs: Float = 0; var sumSq: Float = 0; var kwSumSq: Float = 0
        var sumLR: Float = 0; var sumLL: Float = 0; var sumRR: Float = 0
        for i in recentOffset..<fftSize {
            let m = mono[i]; let l = samplesL[i]; let r = samplesR[i]
            let a = max(abs(l), abs(r)); if a > maxAbs { maxAbs = a }
            sumSq += m * m
            let ks = kwHP.process(kwShelf.process(m)); kwSumSq += ks * ks
            sumLR += l * r; sumLL += l * l; sumRR += r * r
        }

        let rms = sqrt(sumSq / Float(recentCount))
        let curPeakDb = max(-72.0, 20.0 * log10(max(maxAbs, 1e-6)))
        let curRmsDb  = max(-72.0, 20.0 * log10(max(rms, 1e-6)))
        let corrDenom = sqrt(sumLL * sumRR)
        let curCorr: Float = corrDenom > 1e-9 ? max(-1, min(1, sumLR / corrDenom)) : 1.0

        // Detect macOS TCC silent-zero stream vs live analog mic signal!
        if sourceMode == .microphone && !isGlobalMuted {
            let isVirtualDev = activeDeviceName.localizedCaseInsensitiveContains("BlackHole") || activeDeviceName.localizedCaseInsensitiveContains("NoMachine")
            if maxAbs > 0 {
                zeroSignalFrames = 0
                if tccZeroSignalWarning { tccZeroSignalWarning = false }
                if !loggedFirstLiveSignal {
                    loggedFirstLiveSignal = true
                    AudioLogger.shared.log("SIGNAL", "Live non-zero audio confirmed on '\(activeDeviceName)' (peak=\(String(format: "%.1f", curPeakDb)) dBFS)")
                }
            } else if !isVirtualDev {
                zeroSignalFrames += 1
                if zeroSignalFrames == 75 && !tccZeroSignalWarning {
                    tccZeroSignalWarning = true
                    AudioLogger.shared.log("TCC-WARN", "75 frames of exact 0.0 detected on '\(activeDeviceName)' — macOS TCC likely zeroing stream")
                }
            }
        }

        // Live Noise Gate HUD status — ONLY publish when Bool actually flips!
        let gateThresh = Float(rodeDsp.gateThresholdDb)
        let closeThresh = gateThresh + Float(rodeDsp.gateHysteresisDb)
        let nextGateOpen: Bool
        let nextGateNear: Bool
        if !rodeDsp.gateEnabled {
            nextGateOpen = true
            nextGateNear = false
        } else if curPeakDb >= gateThresh {
            nextGateOpen = true
            gateHoldFrames = max(2, Int((rodeDsp.gateHoldMs + rodeDsp.gateReleaseMs * 0.4) / 33.3))
            nextGateNear = false
        } else if isGateOpen && (curPeakDb >= closeThresh || gateHoldFrames > 0) {
            if gateHoldFrames > 0 { gateHoldFrames -= 1 }
            nextGateOpen = true
            nextGateNear = false
        } else {
            nextGateOpen = false
            nextGateNear = (curPeakDb >= gateThresh - 4.5)
        }
        if isGateOpen != nextGateOpen { isGateOpen = nextGateOpen }
        if gateNearBreakthrough != nextGateNear { gateNearBreakthrough = nextGateNear }

        let frameKwPwr = kwSumSq / Float(recentCount)
        momentaryRing[momentaryIdx] = frameKwPwr; momentaryIdx = (momentaryIdx + 1) % momentaryRing.count
        shortTermRing[shortTermIdx] = frameKwPwr; shortTermIdx = (shortTermIdx + 1) % shortTermRing.count
        let momMean = momentaryRing.reduce(0, +) / Float(momentaryRing.count)
        let stMean  = shortTermRing.reduce(0, +) / Float(shortTermRing.count)
        let momLufs = max(-70.0, -0.691 + 10.0 * log10(max(momMean, 1e-10)))
        let stLufs  = max(-70.0, -0.691 + 10.0 * log10(max(stMean, 1e-10)))

        if momLufs > -45.0 { integratedEnergySum += Double(frameKwPwr); integratedBlockCount += 1 }
        let intLufs: Float = integratedBlockCount > 5
            ? max(-70.0, Float(-0.691 + 10.0 * log10(max(integratedEnergySum / Double(integratedBlockCount), 1e-10))))
            : stLufs

        if curRmsDb < noiseFloorEstimate { noiseFloorEstimate = noiseFloorEstimate * 0.85 + curRmsDb * 0.15 }
        else { noiseFloorEstimate = noiseFloorEstimate * 0.992 + curRmsDb * 0.008 }

        var nextPeakHold = stream.peakHoldDb
        if curPeakDb >= nextPeakHold { nextPeakHold = curPeakDb; peakHoldTimer = 45 }
        else if peakHoldTimer > 0 { peakHoldTimer -= 1 }
        else { nextPeakHold = max(curPeakDb, nextPeakHold - 0.55) }
        let plr = (stLufs > -50.0) ? max(0, min(30, nextPeakHold - stLufs)) : 0

        var nextClipping = stream.isClipping
        if curPeakDb > -0.8 { nextClipping = true; clipHoldTimer = 45 }
        else if clipHoldTimer > 0 { clipHoldTimer -= 1 }
        else { nextClipping = false }

        // Pitch-Locked Oscilloscope
        var zeroCrossIdx = fftSize - Self.oscPointsCount * 3
        for i in (fftSize - 700)..<(fftSize - Self.oscPointsCount * 2 - 2) {
            if mono[i] <= 0 && mono[i + 1] > 0 { zeroCrossIdx = i; break }
        }
        var newOsc = [Float](repeating: 0, count: Self.oscPointsCount)
        for i in 0..<Self.oscPointsCount { newOsc[i] = mono[min(fftSize - 1, zeroCrossIdx + i * 2)] }

        // Stereo Goniometer XY
        var newXY: [(Float, Float)] = []; newXY.reserveCapacity(Self.stereoPointsCount)
        let stepXY = recentCount / Self.stereoPointsCount
        for i in 0..<Self.stereoPointsCount {
            let idx = recentOffset + i * stepXY; let l = samplesL[idx]; let r = samplesR[idx]
            newXY.append(((l - r) * 0.7071, (l + r) * 0.7071))
        }

        // Hardware vDSP FFT
        var windowed = [Float](repeating: 0, count: fftSize)
        vDSP_vmul(mono, 1, hannWindow, 1, &windowed, 1, vDSP_Length(fftSize))
        let halfN = fftSize / 2
        var realp = [Float](repeating: 0, count: halfN); var imagp = [Float](repeating: 0, count: halfN); var mags = [Float](repeating: 0, count: halfN)
        realp.withUnsafeMutableBufferPointer { rBuf in
            imagp.withUnsafeMutableBufferPointer { iBuf in
                var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                windowed.withUnsafeBytes { rawPtr in
                    vDSP_ctoz(rawPtr.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                if let setup = fftSetup {
                    vDSP_fft_zrip(setup, &split, 1, vDSP_Length(log2(Double(fftSize))), FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &mags, 1, vDSP_Length(halfN))
                }
            }
        }

        let normScale = Float(fftSize * fftSize) / 4.0
        let binHz = Float(activeSampleRate) / Float(fftSize)
        let tiltF = Float(spectrumTilt)
        var magDb = [Float](repeating: -85, count: halfN)
        var domBin = 0; var domPwr: Float = 0
        var lowE: Float = 0; var midE: Float = 0; var highE: Float = 0
        var rumbleSum: Float = 0; var rumbleBins: Int = 0

        for i in 1..<halfN {
            let pwr = mags[i] / normScale; let freq = Float(i) * binHz
            if freq >= 55 && freq <= 6000 && pwr > domPwr { domPwr = pwr; domBin = i }
            if freq >= 20 && freq <= 150 { rumbleSum += pwr; rumbleBins += 1 }
            if freq < 250 { lowE += pwr } else if freq < 2400 { midE += pwr } else { highE += pwr }
            magDb[i] = 20.0 * log10(sqrt(max(pwr, 1e-12))) + tiltF * log2(max(freq / 300.0, 0.08))
        }

        let curRumbleDb = 10.0 * log10(max(rumbleSum / Float(max(1, rumbleBins)), 1e-12))
        rumbleEstimate = rumbleEstimate * 0.88 + curRumbleDb * 0.12
        let domHz = (curRmsDb > -48 && domBin > 0) ? Double(domBin) * Double(binHz) : 0
        let domNote = domHz > 0 ? freqToNoteName(domHz) : "—"

        var newWave = stream.coloredWave; newWave.removeFirst()
        newWave.append(ColoredWaveSlice(amplitude: min(1.0, maxAbs * 1.35), lowWeight: sqrt(lowE) * 0.9, midWeight: sqrt(midE) * 1.4, highWeight: sqrt(highE) * 2.8))

        var newCurve = stream.spectrumCurve; var newPeaks = stream.spectrumPeaks
        for b in 0..<Self.spectrumBins {
            let (b0, b1) = specBinRanges[b]; var pk: Float = -85
            for k in b0...b1 { if magDb[k] > pk { pk = magDb[k] } }
            let norm = max(0, min(1, (pk + 70.0) / 66.0))
            let sm = norm > newCurve[b] ? (newCurve[b] * 0.30 + norm * 0.70) : (newCurve[b] * 0.75 + norm * 0.25)
            newCurve[b] = sm; newPeaks[b] = max(sm, newPeaks[b] - 0.009)
        }

        var wfCol = [Float](repeating: 0, count: Self.spectrogramRows)
        for r in 0..<Self.spectrogramRows {
            let (b0, b1) = waterfallBinRanges[r]; var pk: Float = -85
            for k in b0...b1 { if magDb[k] > pk { pk = magDb[k] } }
            wfCol[r] = max(0, min(1, (pk + 66.0) / 60.0))
        }
        var newSpec = stream.spectrogram; newSpec.removeFirst(); newSpec.append(wfCol)

        lufsHistoryTick += 1
        var newLufsHist = stream.lufsHistory
        if lufsHistoryTick >= 4 { lufsHistoryTick = 0; newLufsHist.removeFirst(); newLufsHist.append(stLufs) }

        func bandRawDb(_ f0: Float, _ f1: Float) -> Float {
            let i0 = max(1, Int(f0 / binHz)); let i1 = min(halfN - 1, Int(f1 / binHz))
            var s: Float = 0; for k in i0...i1 { s += mags[k] / normScale }
            return 10.0 * log10(max(s / Float(max(1, i1 - i0 + 1)), 1e-12))
        }

        if isScanning {
            if scanPhase == "quiet" {
                scanQuietRms.append(curRmsDb); scanQuietPeaks.append(curPeakDb)
                scanQuietRumble.append(curRumbleDb); scanQuietMid.append(bandRawDb(150, 1000)); scanQuietHigh.append(bandRawDb(1000, 8000))
            } else if scanPhase == "speak" {
                let quietRef: Float = scanQuietRms.isEmpty ? -52.0 : scanQuietRms.sorted()[scanQuietRms.count / 2]
                let speechGateFloor = max(-52.0, quietRef + 3.2)
                if curRmsDb > speechGateFloor {
                    scanSpeechRms.append(curRmsDb)
                    scanSpeechLufs.append(momLufs)
                    if curPeakDb > scanSpeechPeakMax { scanSpeechPeakMax = curPeakDb }
                    scanMud.append(bandRawDb(120, 320)); scanPres.append(bandRawDb(2000, 5000)); scanSib.append(bandRawDb(5500, 9000))
                }
            }
        }

        // Real-Time Vocal Intelligence: HPS Fundamental Pitch (runs even below Gate so soft speech is always seen!)
        let pitchProbeActive = !isGlobalMuted && curRmsDb > max(-48.0, noiseFloorEstimate + 3.2)
        var hpsPitchHz: Double = 0
        if pitchProbeActive {
            let kMin = max(2, Int(ceil(72.0 / Double(binHz))))
            let kMax = min(halfN / 3 - 1, Int(floor(335.0 / Double(binHz))))
            var bestScore: Float = 0
            var bestK = 0
            if kMin <= kMax {
                for k in kMin...kMax {
                    let p1 = mags[k] / normScale
                    let p2 = mags[min(halfN - 1, k * 2)] / normScale
                    let p3 = mags[min(halfN - 1, k * 3)] / normScale
                    let score = p1 * powf(max(p2, 1e-11), 0.52) * powf(max(p3, 1e-11), 0.30)
                    if score > bestScore { bestScore = score; bestK = k }
                }
            }
            if bestK > 1 && bestScore > 1e-13 {
                let a = logf(max(mags[bestK - 1], 1e-12))
                let b = logf(max(mags[bestK], 1e-12))
                let c = logf(max(mags[bestK + 1], 1e-12))
                let denom = a - 2.0 * b + c
                let delta = abs(denom) > 1e-6 ? max(-0.5, min(0.5, 0.5 * (a - c) / denom)) : 0.0
                hpsPitchHz = (Double(bestK) + Double(delta)) * Double(binHz)
            }
        }

        let warmRawDb = bandRawDb(85, 250)
        let mudRawDb  = bandRawDb(110, 340)
        let presRawDb = bandRawDb(1800, 4800)
        let airRawDb  = bandRawDb(5500, 11000)

        // Accumulate confirmed pitched human voice frames for Smart Distance & Loudness Assistant / Autopilot
        let isHumanVoiced = !isScanning && voiceCheckPhase.isEmpty && sourceMode == .microphone && !isGlobalMuted && hpsPitchHz >= 72.0 && hpsPitchHz <= 335.0
        if isHumanVoiced {
            apVoicedLufs.append(momLufs)
            apVoicedRms.append(curRmsDb)
            apVoicedProximityDiff.append(warmRawDb - presRawDb)
            if curPeakDb > apVoicedPeakMax { apVoicedPeakMax = curPeakDb }
            if apVoicedLufs.count > 75 {
                apVoicedLufs.removeFirst()
                apVoicedRms.removeFirst()
                apVoicedProximityDiff.removeFirst()
            }
        }

        // Smooth Breath-Pause Autopilot Executor: applies queued Gain/DSP micro-steps during brief syllable/breath dips!
        if let (queuedDsp, queuedMsg) = pendingAutopilotAutoApply {
            let now = Date()
            let inBreathDip = !isHumanVoiced || !nextGateOpen || curRmsDb < -33.0
            if inBreathDip || now.timeIntervalSince(pendingAutopilotQueuedAt) > 1.25 {
                pendingAutopilotAutoApply = nil
                lastAutopilotAdjustTime = now
                assistantAccentKind = 1
                assistantStatusText = queuedMsg
                notchFlashLabel = "АВТО \(Int(queuedDsp.inputGainDb))dB"
                notchFlashUntil = now.addingTimeInterval(4.0)
                if rodeConnected {
                    applyRodeSettingsNow(queuedDsp, label: nil)
                } else {
                    rodeDsp = queuedDsp
                }
                scheduleSaveConfig()
            }
        }

        guardTick += 1
        // Only collect background street/room noise during true unvoiced pauses (hpsPitchHz == 0 guarantees soft speech is NEVER treated as noise!)
        if hpsPitchHz == 0 && !nextGateOpen && curRmsDb < -35.0 && !isScanning && sourceMode == .microphone && !isGlobalMuted {
            guardQuietSamples.append(curRmsDb); guardRumbleSamples.append(curRumbleDb)
            if guardQuietSamples.count > 90 { guardQuietSamples.removeFirst() }
            if guardRumbleSamples.count > 90 { guardRumbleSamples.removeFirst() }
        }
        if guardTick >= 30 {
            guardTick = 0
            let nextStatus: String
            if noiseFloorEstimate > -41.0 || rumbleEstimate > -50.0 { nextStatus = tr("⚠ Шум/Стройка", "⚠ High Noise") }
            else if noiseFloorEstimate > -48.0 { nextStatus = tr("Умеренный фон", "Moderate") }
            else { nextStatus = tr("Тихо", "Quiet") }
            if liveNoiseStatus != nextStatus { liveNoiseStatus = nextStatus }
            if abs(noiseFloorEstimate - uiNoiseFloorDb) >= 0.5 { uiNoiseFloorDb = noiseFloorEstimate }
            refreshRodeStreamFormatBadge()
            evaluateSmartVoiceAssistant(now: Date())
        }

        liveRumbleDb = rumbleEstimate

        let normBand = { (db: Float, floor: Float, span: Float) -> Float in
            max(0, min(1, (db - floor) / span))
        }
        let targetWarm = isGlobalMuted ? 0 : normBand(warmRawDb, -62, 42)
        let targetClar = isGlobalMuted ? 0 : normBand(presRawDb, -68, 42)
        let targetAir  = isGlobalMuted ? 0 : normBand(airRawDb, -74, 42)
        stream.voiceWarmth  = stream.voiceWarmth * 0.72 + targetWarm * 0.28
        stream.voiceClarity = stream.voiceClarity * 0.70 + targetClar * 0.30
        stream.voiceAirSib  = stream.voiceAirSib * 0.68 + targetAir * 0.32

        let energyDrive = isGlobalMuted ? 0.0 : Double(max(0.0, min(1.0, (curRmsDb + 52.0) / 38.0)))
        stream.orbPhase += 0.038 + energyDrive * 0.11

        var newPitchHist = stream.voicePitchHistory
        newPitchHist.removeFirst()
        if hpsPitchHz >= 70.0 && hpsPitchHz <= 345.0 {
            let smPitch = stream.voicePitchHz > 65.0 ? (stream.voicePitchHz * 0.62 + hpsPitchHz * 0.38) : hpsPitchHz
            stream.voicePitchHz = smPitch
            stream.voicePitchNote = freqToNoteName(smPitch)
            let pNorm = Float(max(0.0, min(1.0, log2(smPitch / 72.0) / log2(335.0 / 72.0))))
            newPitchHist.append(pNorm)
        } else {
            stream.voicePitchHz = stream.voicePitchHz * 0.85
            if stream.voicePitchHz < 65.0 { stream.voicePitchHz = 0; stream.voicePitchNote = "—" }
            newPitchHist.append(-1.0)
        }
        stream.voicePitchHistory = newPitchHist

        // 2D Sweet-Spot Coordinates & Smart Coaching
        let voicedActive = !isGlobalMuted && (nextGateOpen || hpsPitchHz >= 72.0) && curRmsDb > -46.0
        let targetLufs = loudnessTarget.lufs
        let rawY = max(-1.0, min(1.0, (momLufs - targetLufs) / 14.0))
        if voicedActive {
            // Balanced broadcast speech typically has mudRawDb ~8..11 dB above presRawDb before tilt
            let spectralTiltDiff = (presRawDb + 9.5) - mudRawDb + max(0, airRawDb - presRawDb + 4.0) * 0.6
            let rawX = max(-1.0, min(1.0, spectralTiltDiff / 12.0))
            stream.voiceToneX = stream.voiceToneX * 0.84 + rawX * 0.16
            stream.voiceLoudnessY = stream.voiceLoudnessY * 0.80 + rawY * 0.20
        } else {
            stream.voiceLoudnessY = stream.voiceLoudnessY * 0.90 + (-0.82) * 0.10
            stream.voiceToneX = stream.voiceToneX * 0.94
        }
        var newTrail = stream.sweetSpotTrail
        newTrail.removeFirst()
        newTrail.append((stream.voiceToneX, stream.voiceLoudnessY))
        stream.sweetSpotTrail = newTrail

        if isGlobalMuted {
            stream.voiceCoachState = 3
            stream.voiceCoachText = tr("🔇 Микрофон выключен (⌘⇧M — включить обратно)", "🔇 Microphone muted (⌘⇧M to unmute)")
        } else if nextClipping {
            stream.voiceCoachState = 3
            stream.voiceCoachText = tr("⚠ Перегруз пиков! Чуть дальше от RØDE или убавьте Gain на 3 dB", "⚠ Peak clipping! Step back slightly or lower Gain by 3 dB")
        } else if !voicedActive {
            stream.voiceCoachState = 0
            stream.voiceCoachText = rodeDsp.gateEnabled
                ? tr("🛡 Гейт закрыт (\(Int(rodeDsp.gateThresholdDb)) dB) — фоновый шум отсечён", "🛡 Gate closed — background noise blocked")
                : tr("🎙 Говорите в микрофон — прицел покажет баланс и дистанцию", "🎙 Speak into mic to see live balance & level")
        } else if stream.voiceLoudnessY < -0.35 {
            stream.voiceCoachState = 2
            stream.voiceCoachText = tr("↔ Тиховато (\(Int(momLufs)) LUFS) — подвиньтесь ближе к RØDE или +Gain", "↔ Slightly quiet — move closer to RØDE or raise Gain")
        } else if stream.voiceLoudnessY > 0.42 {
            stream.voiceCoachState = 3
            stream.voiceCoachText = tr("⚡ Слишком громко (\(Int(momLufs)) LUFS) — чуть дальше от микрофона", "⚡ Too hot — step back slightly from mic")
        } else if stream.voiceToneX < -0.38 {
            stream.voiceCoachState = 3
            stream.voiceCoachText = tr("⚠ Много гула/бубнежа — включите HPF 150 Hz или убавьте Big Bottom", "⚠ Boomy low-end — enable 150Hz HPF or lower Big Bottom")
        } else if stream.voiceToneX > 0.42 {
            stream.voiceCoachState = 2
            stream.voiceCoachText = tr("✨ Яркие «С-Ш» — говорите чуть мимо оси капсюля или убавьте Exciter", "✨ Sharp sibilance — speak slightly off-axis or lower Exciter")
        } else {
            stream.voiceCoachState = 1
            stream.voiceCoachText = tr("✓ Идеальный бархатный радио-голос (\(String(format: "%.1f", stLufs)) LUFS)", "✓ Broadcast Sweet-Spot (\(String(format: "%.1f", stLufs)) LUFS)")
        }

        // 8 Silky Vocal Bars for MacBook Notch Dynamic Island & Menu Bar
        let notchBandIdx = [6, 12, 19, 26, 33, 40, 47, 54]
        var nextNotch = stream.notchBars
        for i in 0..<8 {
            let v = isGlobalMuted ? 0.04 : max(0.05, min(1.0, newCurve[notchBandIdx[i]] * 1.18))
            nextNotch[i] = v > nextNotch[i] ? (nextNotch[i] * 0.30 + v * 0.70) : (nextNotch[i] * 0.72 + v * 0.28)
        }
        stream.notchBars = nextNotch

        stream.peakDb = curPeakDb; stream.peakHoldDb = nextPeakHold; stream.rmsDb = curRmsDb
        stream.momentaryLufs = momLufs; stream.shortTermLufs = stLufs; stream.integratedLufs = intLufs
        stream.dynamicsPlrDb = plr; stream.noiseFloorDb = noiseFloorEstimate; stream.isClipping = nextClipping
        stream.dominantFreqHz = domHz; stream.dominantNote = domNote
        stream.stereoCorrelation = stream.stereoCorrelation * 0.72 + curCorr * 0.28

        if !isFrozen {
            stream.spectrumCurve = newCurve; stream.spectrumPeaks = newPeaks; stream.coloredWave = newWave
            stream.oscilloscope = newOsc; stream.spectrogram = newSpec; stream.lufsHistory = newLufsHist; stream.stereoXY = newXY
        }
        if (isWindowVisible?() ?? true) || notchHudEnabled {
            stream.tick &+= 1
        }
        if guardTick % 4 == 0 {
            onMenuBarMeterTick?()
        }
    }

    // MARK: - Live Smart Voice Assistant & Distance/Street Autopilot
    private func evaluateSmartVoiceAssistant(now: Date) {
        guard !isScanning && voiceCheckPhase.isEmpty && sourceMode == .microphone && !isGlobalMuted && pendingAutopilotAutoApply == nil else { return }

        // 1. Evaluate Voiced Speech Loudness & Physical Mic Distance (only from confirmed human pitch frames!)
        if apVoicedLufs.count >= 45 && now.timeIntervalSince(lastAutopilotAdjustTime) > 5.0 {
            let sortedLufs = apVoicedLufs.sorted()
            let medLufs = Double(sortedLufs[sortedLufs.count / 2])
            let sortedRms = apVoicedRms.sorted()
            let soft20Rms = Double(sortedRms[max(0, Int(Double(sortedRms.count) * 0.20))])
            let proxDiff = Double(apVoicedProximityDiff.reduce(0, +)) / Double(apVoicedProximityDiff.count)

            // Keep Gate ceiling safely below the user's real softest spoken syllables
            safeSoftVoiceGateCeilingDb = max(-48.0, min(-32.0, (soft20Rms - 3.0).rounded()))

            let gateChoppingSoftWords = rodeDsp.gateEnabled && rodeDsp.gateThresholdDb > (soft20Rms - 2.0)

            if medLufs < -20.2 || gateChoppingSoftWords {
                let isFarFromMic = proxDiff < 3.8
                let deficit = max(1.5, min(5.0, -16.8 - medLufs))
                let maxSafeStep = max(0.0, -4.5 - Double(apVoicedPeakMax))
                let rawStep = min(2.0, min(maxSafeStep, max(1.0, ceil(deficit * 0.55))))
                let nextGain = min(50.0, (rodeDsp.inputGainDb + rawStep).rounded())
                let actualDelta = nextGain - rodeDsp.inputGainDb
                let nextMakeUp = min(5.5, ((rodeDsp.compGainDb + (actualDelta < 1.0 ? 1.0 : 0.5)) * 2.0).rounded() / 2.0)

                if actualDelta < 0.5 && (nextMakeUp - rodeDsp.compGainDb) < 0.4 && !gateChoppingSoftWords {
                    pendingAssistantDsp = nil
                    assistantActionLabel = ""
                    assistantAccentKind = 2
                    assistantStatusText = tr("🤖 Усиление уже на максимуме (50 dB) — просто подвиньте микрофон на 10–15 см ближе",
                                             "🤖 Gain is already at 50 dB max — move mic 10–15 cm closer")
                    return
                }

                var next = rodeDsp
                next.inputGainDb = nextGain
                next.compEnabled = true
                next.compGainDb = nextMakeUp
                next.gateThresholdDb = max(-52.0, min(-33.0, min(next.gateThresholdDb + actualDelta, (soft20Rms + actualDelta - 3.2).rounded())))
                if isFarFromMic {
                    next.bigBottomEnabled = true
                    next.bigBottomDrivePct = min(52.0, next.bigBottomDrivePct + 6.0)
                }

                if liveAutopilotEnabled {
                    let msg = isFarFromMic
                        ? tr("🤖 Автопилот: вы дальше от мик. → плавно поднял Gain до \(Int(nextGain)) dB (+теплота)",
                             "🤖 Autopilot: further from mic → raised Gain to \(Int(nextGain)) dB (+warmth)")
                        : tr("🤖 Автопилот: вы говорите тише → плавно поднял Gain до \(Int(nextGain)) dB",
                             "🤖 Autopilot: softer voice → raised Gain to \(Int(nextGain)) dB")
                    pendingAutopilotAutoApply = (next, msg)
                    pendingAutopilotQueuedAt = now
                } else {
                    pendingAssistantDsp = next
                    pendingAssistantLabel = tr("Усиление поднято до \(Int(nextGain)) dB", "Gain raised to \(Int(nextGain)) dB")
                    assistantAccentKind = 2
                    assistantStatusText = isFarFromMic
                        ? tr("🤖 Вы дальше от мик. (\(Int(medLufs)) dB) — повысить Gain до \(Int(nextGain)) dB?",
                             "🤖 Further from mic (\(Int(medLufs)) dB) — raise Gain to \(Int(nextGain)) dB?")
                        : tr("🤖 Вы говорите тихо (\(Int(medLufs)) dB) — повысить Gain до \(Int(nextGain)) dB?",
                             "🤖 Speaking softly (\(Int(medLufs)) dB) — raise Gain to \(Int(nextGain)) dB?")
                    assistantActionLabel = tr("⚡ Повысить до \(Int(nextGain)) dB", "⚡ Boost to \(Int(nextGain)) dB")
                }
                return
            } else if medLufs > -13.0 || apVoicedPeakMax > -2.0 {
                let nextGain = max(30.0, (rodeDsp.inputGainDb - 2.0).rounded())
                let actualDelta = nextGain - rodeDsp.inputGainDb
                let nextMakeUp = max(1.5, ((rodeDsp.compGainDb - 0.5) * 2.0).rounded() / 2.0)
                if abs(actualDelta) >= 1.0 || abs(nextMakeUp - rodeDsp.compGainDb) >= 0.4 {
                    var next = rodeDsp
                    next.inputGainDb = nextGain
                    next.compGainDb = nextMakeUp
                    next.gateThresholdDb = max(-52.0, next.gateThresholdDb + actualDelta)
                    if proxDiff > 11.0 {
                        next.bigBottomDrivePct = max(22.0, next.bigBottomDrivePct - 6.0)
                    }
                    if liveAutopilotEnabled {
                        let msg = tr("🤖 Автопилот: голос стал громче/ближе → мягко убавил Gain до \(Int(nextGain)) dB",
                                     "🤖 Autopilot: louder/closer voice → eased Gain to \(Int(nextGain)) dB")
                        pendingAutopilotAutoApply = (next, msg)
                        pendingAutopilotQueuedAt = now
                    } else {
                        pendingAssistantDsp = next
                        pendingAssistantLabel = tr("Усиление снижено до \(Int(nextGain)) dB", "Gain lowered to \(Int(nextGain)) dB")
                        assistantAccentKind = 2
                        assistantStatusText = tr("🤖 Слишком громко (\(Int(medLufs)) dB) — убавить Gain до \(Int(nextGain)) dB?",
                                                 "🤖 Too loud (\(Int(medLufs)) dB) — lower Gain to \(Int(nextGain)) dB?")
                        assistantActionLabel = tr("⚡ Убавить до \(Int(nextGain)) dB", "⚡ Lower to \(Int(nextGain)) dB")
                    }
                    return
                }
            } else {
                pendingAssistantDsp = nil
                assistantActionLabel = ""
                if now.timeIntervalSince(lastAutopilotAdjustTime) > 8.0 {
                    assistantAccentKind = 0
                    assistantStatusText = liveAutopilotEnabled
                        ? tr("🤖 Автопилот ВКЛ: голос в балансе (\(Int(medLufs)) dB), дистанция и улица под контролем",
                             "🤖 Autopilot ON: voice balanced (\(Int(medLufs)) dB), distance & street guarded")
                        : tr("✓ Голос в отличном балансе (\(Int(medLufs)) dB) — корректировка не нужна",
                             "✓ Voice is well balanced (\(Int(medLufs)) dB)")
                }
            }
        }

        // 2. Evaluate Unvoiced Street / Background Noise Shifts during Pauses
        if guardQuietSamples.count >= 60 && now.timeIntervalSince(lastAutoGuardApplyTime) > 6.0 {
            let sortedQuiet = guardQuietSamples.sorted()
            let p40Floor = Double(sortedQuiet[Int(Double(sortedQuiet.count) * 0.40)])
            let p90Noise = Double(sortedQuiet[Int(Double(sortedQuiet.count) * 0.90)])
            let meanRumble = Double(guardRumbleSamples.reduce(0, +)) / Double(guardRumbleSamples.count)
            let targetGate = max(-50.0, min(safeSoftVoiceGateCeilingDb, max(p40Floor + 5.5, p90Noise + 1.5).rounded()))
            let wantHpf150 = (meanRumble > -52.0 || p40Floor > -44.0)
            let targetHpf = wantHpf150 ? 2 : 1

            if abs(targetGate - rodeDsp.gateThresholdDb) >= 3.0 || targetHpf != rodeDsp.hpfMode {
                var next = rodeDsp
                next.gateEnabled = true
                next.gateThresholdDb = targetGate
                next.hpfMode = targetHpf

                if liveAutopilotEnabled || autoAdaptiveGuard {
                    lastAutoGuardApplyTime = now
                    assistantAccentKind = 1
                    notchFlashLabel = wantHpf150 ? "ЩИТ 150Hz" : "БАС 75Hz"
                    notchFlashUntil = now.addingTimeInterval(4.0)
                    assistantStatusText = wantHpf150
                        ? tr("🤖 Автопилот: шум за окном вырос → включил фильтр 150 Hz и Gate \(Int(targetGate)) dB",
                             "🤖 Autopilot: street noise rose → enabled 150Hz HPF & Gate \(Int(targetGate)) dB")
                        : tr("🤖 Автопилот: за окном стихло → вернул глубокий бас (HPF 75 Hz, Gate \(Int(targetGate)) dB)",
                             "🤖 Autopilot: outside quieted down → restored 75Hz HPF")
                    if obsConnected { obsBridge.setRnnoiseEnabled(wantHpf150 && p40Floor > -43.0) }
                    if rodeConnected {
                        applyRodeSettingsNow(next, label: nil)
                    } else {
                        rodeDsp = next
                    }
                    scheduleSaveConfig()
                } else if pendingAssistantDsp == nil {
                    pendingAssistantDsp = next
                    pendingAssistantLabel = wantHpf150 ? tr("Защита от улицы включена", "Street shield ON") : tr("Мягкий студийный режим", "Quiet studio mode")
                    assistantAccentKind = 2
                    assistantStatusText = wantHpf150
                        ? tr("🤖 За окном усилился шум (\(Int(p40Floor)) dB) — включить защиту 150 Hz?",
                             "🤖 Street noise increased — enable 150 Hz shield?")
                        : tr("🤖 За окном стало тихо — вернуть мягкий студийный режим?",
                             "🤖 Street is quiet — restore warm studio mode?")
                    assistantActionLabel = wantHpf150 ? tr("🛡 Защитить", "🛡 Shield") : tr("✨ Смягчить", "✨ Relax")
                }
            }
        }
    }

    // MARK: - Clap RT60 Room Reverb / Echo Test (Schroeder Backward Integration)
    func startClapEchoTest() {
        if isScanning { cancelScan(); return }
        if sourceMode != .microphone { setSourceMode(.microphone) }
        isScanning = true
        scanMode = "clapEcho"
        scanPhase = "waitClap"
        scanCountdown = 6
        scanReport = nil
        showScanPopover = false

        os_unfair_lock_lock(&ringLock)
        clapTailSamples.removeAll()
        isWaitingForClap = true
        isCapturingClapTail = false
        os_unfair_lock_unlock(&ringLock)

        scanTimer?.invalidate()
        var rem = 6
        scanTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if self.isCapturingClapTail {
                self.scanPhase = "captureTail"
                return
            }
            rem -= 1
            if rem > 0 {
                self.scanCountdown = rem
            } else {
                t.invalidate()
                self.cancelScan()
                self.showToast(tr("Хлопок не услышан — хлопните громче перед микрофоном", "No clap detected — clap louder near mic"))
            }
        }
    }

    private func finishClapEchoTest() {
        scanTimer?.invalidate(); scanTimer = nil
        isScanning = false; scanPhase = ""; scanMode = ""

        os_unfair_lock_lock(&ringLock)
        let raw = clapTailSamples
        clapTailSamples.removeAll()
        os_unfair_lock_unlock(&ringLock)

        guard raw.count >= 24000 else { return }
        let sr = activeSampleRate

        // 1. Estimate room noise energy from last 250ms of the 1.5s buffer
        let tailLen = min(raw.count / 4, Int(sr * 0.25))
        let tailStart = raw.count - tailLen
        var noisePwr: Double = 0
        for i in tailStart..<raw.count { noisePwr += Double(raw[i] * raw[i]) }
        noisePwr /= Double(max(1, tailLen))

        // 2. Schroeder backward energy integration in 5ms blocks (up to 1.2s after clap peak)
        let blockSamples = max(1, Int(sr * 0.005))
        let maxSamples = min(raw.count - tailLen, Int(sr * 1.2))
        let numBlocks = maxSamples / blockSamples
        guard numBlocks > 20 else { return }

        var blockE = [Double](repeating: 0, count: numBlocks)
        for b in 0..<numBlocks {
            var s: Double = 0
            let i0 = b * blockSamples
            for k in i0..<(i0 + blockSamples) { s += Double(raw[k] * raw[k]) }
            blockE[b] = max(0, (s / Double(blockSamples)) - noisePwr * 1.15)
        }
        var schroeder = [Double](repeating: 0, count: numBlocks)
        var cum: Double = 0
        for b in stride(from: numBlocks - 1, through: 0, by: -1) {
            cum += blockE[b]
            schroeder[b] = cum
        }
        let maxE = max(schroeder[0], 1e-12)
        let decayDb = schroeder.map { 10.0 * log10(max($0 / maxE, 1e-9)) }

        // 3. Measure T20 (-5 dB -> -25 dB) and extrapolate RT60 = T20 * 3
        let idx5  = decayDb.firstIndex(where: { $0 <= -5.0 }) ?? 1
        let idx25 = decayDb.firstIndex(where: { $0 <= -25.0 }) ?? (numBlocks - 1)
        let t20 = max(0.04, Double(max(1, idx25 - idx5)) * 0.005)
        let rt60 = max(0.14, min(1.80, t20 * 3.0))

        var dsp = rodeDsp
        let envLabel: String
        let diag: String
        if rt60 > 0.52 {
            envLabel = tr("🏠 Гулкая комната / Эхо (RT60: \(String(format: "%.2f", rt60))с)", "🏠 Echoey Room (RT60: \(String(format: "%.2f", rt60))s)")
            diag = tr("Сильные отражения стен! Ускорен Release гейта (125 ms), ослаблен компрессор (1.8:1), чтобы не вытягивать хвосты эха, включён HPF 150 Hz.",
                      "Noticeable room reverb! Fast gate release (125ms), lighter 1.8:1 compressor, and 150 Hz HPF applied.")
            dsp.hpfMode = 2
            dsp.gateEnabled = true
            dsp.gateReleaseMs = 125.0
            dsp.gateHoldMs = 35.0
            dsp.compEnabled = true
            dsp.compThresholdDb = -20.0
            dsp.compRatio = 1.8
            dsp.compGainDb = 1.5
            dsp.bigBottomEnabled = true
            dsp.bigBottomDrivePct = 28.0
            dsp.exciterMixPct = 45.0
        } else if rt60 > 0.32 {
            envLabel = tr("🛋 Жилая комната (RT60: \(String(format: "%.2f", rt60))с)", "🛋 Normal Room (RT60: \(String(format: "%.2f", rt60))s)")
            diag = tr("Умеренная реверберация жилого помещения. Подобран сбалансированный компрессор 2.0:1 и чистый релиз гейта 170 ms.",
                      "Moderate living-room reflections. Balanced 2.0:1 compressor and clean 170ms gate release.")
            dsp.hpfMode = 1
            dsp.gateEnabled = true
            dsp.gateReleaseMs = 170.0
            dsp.compEnabled = true
            dsp.compThresholdDb = -23.0
            dsp.compRatio = 2.0
            dsp.compGainDb = 2.0
            dsp.bigBottomDrivePct = 42.0
        } else {
            envLabel = tr("🎙 Сухая студийная акустика (RT60: \(String(format: "%.2f", rt60))с)", "🎙 Dry Studio Room (RT60: \(String(format: "%.2f", rt60))s)")
            diag = tr("Отличное поглощение — эха почти нет! Можно смело использовать плотный компрессор и тёплый Big Bottom.",
                      "Very dry studio acoustics! Safe for rich broadcast compression & warm Big Bottom.")
            dsp.hpfMode = 1
            dsp.gateReleaseMs = 230.0
            dsp.compThresholdDb = -25.0
            dsp.compRatio = 2.3
            dsp.bigBottomEnabled = true
            dsp.bigBottomDrivePct = 55.0
        }

        let applied = rodeConnected
        if applied { applyRodeSettingsNow(dsp, label: "RT60 \(String(format: "%.2f", rt60))с") }

        scanReport = AcousticScanReport(
            modeTitle: tr("👏 Тест эха комнаты (RT60)", "👏 Clap Room Echo Test (RT60)"),
            environmentLabel: envLabel, diagnosisDetail: diag,
            noiseFloorDb: Double(stream.noiseFloorDb), peakImpulseDb: Double(stream.peakHoldDb), rumbleDb: Double(liveRumbleDb),
            rt60Seconds: rt60, speechLufs: nil, peakSpeechDb: nil,
            suggestedDsp: dsp, suggestedRnnoise: obsRnnoiseEnabled, appliedToHardware: applied
        )
        NSApp.activate(ignoringOtherApps: true)
        showScanPopover = true
    }

    // MARK: - 1-Button Idiot-Proof Pre-Call Auto-Setup (3s Street Noise + 4s Quiet Voice -> Hardware RØDE DSP!)
    func startSmartPreCallSetup() {
        if isScanning { cancelScan(); return }
        if !voiceCheckPhase.isEmpty { stopVoiceCheck() }
        if isGlobalMuted { toggleGlobalMute() }
        if sourceMode != .microphone { setSourceMode(.microphone) }

        preScanRodeDsp = rodeDsp
        let baseGain: Double = 42.0
        preScanBaselineGainDb = rodeConnected ? baseGain : rodeDsp.inputGainDb
        if rodeConnected {
            // Temporarily open Gate & bypass Compressor during the 7s probe so we measure TRUE street floor & TRUE soft speech!
            var probe = rodeDsp
            probe.inputGainDb = baseGain
            probe.hpfMode = 1
            probe.gateEnabled = false
            probe.compEnabled = false
            probe.bigBottomEnabled = false
            probe.exciterEnabled = false
            rodeBridge.applyHardwareSettings(probe, previous: lastWrittenRodeDsp) { [weak self] ok in
                if ok { self?.lastWrittenRodeDsp = probe }
            }
        }

        isScanning = true
        scanMode = "preCall7s"
        scanReport = nil
        showScanPopover = false
        scanQuietRms.removeAll(); scanQuietPeaks.removeAll(); scanQuietRumble.removeAll()
        scanQuietMid.removeAll(); scanQuietHigh.removeAll()
        scanSpeechRms.removeAll(); scanSpeechLufs.removeAll()
        scanMud.removeAll(); scanPres.removeAll(); scanSib.removeAll()
        scanSpeechPeakMax = -60.0
        scanStep = 0
        scanPhase = "quiet"
        scanCountdown = 3

        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.scanStep += 1
            if self.scanStep < 3 {
                self.scanPhase = "quiet"
                self.scanCountdown = 3 - self.scanStep
            } else if self.scanStep < 7 {
                self.scanPhase = "speak"
                self.scanCountdown = 7 - self.scanStep
            } else {
                t.invalidate()
                self.finishSmartPreCallSetup()
            }
        }
    }

    private func finishSmartPreCallSetup() {
        isScanning = false; scanPhase = ""; scanMode = ""
        func mean(_ a: [Float], _ fb: Double) -> Double { a.isEmpty ? fb : Double(a.reduce(0, +)) / Double(a.count) }
        func pct(_ a: [Float], _ p: Double, _ fb: Double) -> Double {
            guard !a.isEmpty else { return fb }
            let s = a.sorted(); return Double(s[min(s.count - 1, max(0, Int(Double(s.count) * p)))])
        }

        let baseGain = preScanBaselineGainDb
        let rawFloorDb   = pct(scanQuietRms, 0.50, -49.0)
        let rawNoise90Db = pct(scanQuietPeaks, 0.88, rawFloorDb + 6.5)
        let rawRumbleDb  = mean(scanQuietRumble, -58.0)

        let spokeEnough = scanSpeechRms.count >= 6
        let rawSpeechMedRms  = spokeEnough ? pct(scanSpeechRms, 0.50, -25.0) : -25.5
        let rawSpeechSoftRms = spokeEnough ? pct(scanSpeechRms, 0.20, rawSpeechMedRms - 5.0) : -30.5
        let rawSpeechLufs    = spokeEnough ? mean(scanSpeechLufs, rawSpeechMedRms) : -24.5
        let rawSpeechPeak    = spokeEnough ? Double(scanSpeechPeakMax) : -12.0

        // 1. Preamp Gain: lift soft/quiet voice cleanly to ~ -19.0 LUFS pre-compressor while protecting peak headroom (<= -5 dBFS)
        let desiredPreCompLufs = -19.0
        let rawGainStep = (desiredPreCompLufs - rawSpeechLufs) * 0.80
        let maxSafeGainStep = -5.0 - rawSpeechPeak
        let clampedStep = max(-5.0, min(8.0, min(rawGainStep, maxSafeGainStep)))
        let newGain = max(37.0, min(50.0, (baseGain + clampedStep).rounded()))
        let deltaGain = newGain - baseGain

        // 2. Project exact post-preamp levels inside RØDE APHEX DSP
        let postFloorDb      = rawFloorDb + deltaGain
        let postNoise90Db    = rawNoise90Db + deltaGain
        let postSoftSpeechDb = rawSpeechSoftRms + deltaGain
        let postSpeechMedDb  = rawSpeechMedRms + deltaGain
        let postSpeechLufs   = rawSpeechLufs + deltaGain

        // 3. Street Rumble Filter: 150 Hz HPF cuts traffic/wind/construction boom before Gate & Voice
        let isNoisyStreet = (rawRumbleDb > -53.0) || (rawFloorDb > -46.0) || (rawNoise90Db > -40.0)
        let hpfAfterReduction = isNoisyStreet ? 2.0 : 0.0

        // 4. Whisper-Safe Noise Gate: closes cleanly on street noise, NEVER chops quiet voice syllables!
        let streetGateTarget = max(postFloorDb + 5.0, postNoise90Db + 1.0) - hpfAfterReduction
        let softVoiceCeiling = max(postFloorDb + 3.0, postSoftSpeechDb - 3.2)
        let finalGateThresh  = max(-52.0, min(-33.0, min(streetGateTarget, softVoiceCeiling).rounded()))
        safeSoftVoiceGateCeilingDb = max(-45.0, min(-33.0, softVoiceCeiling.rounded()))

        // 5. Intimate Soft-Voice Leveling Compressor + Make-Up Gain (brings calm speech up to rich -16.5 LUFS!)
        let compThresh = max(-31.0, min(-20.0, (postSpeechMedDb - 4.5).rounded()))
        let neededMakeUp = max(2.0, min(5.5, ((-16.2 - postSpeechLufs) * 0.78 * 2.0).rounded() / 2.0))

        // 6. Velvet Chest Body (Big Bottom AFTER HPF & Gate) + Crisp Low-Volume Diction (Aural Exciter)
        let voiceTooBoomy = spokeEnough && (mean(scanMud, -44.0) > mean(scanPres, -46.0) + 11.0)
        let voiceTooSharp = spokeEnough && (mean(scanSib, -55.0) > mean(scanPres, -46.0) - 3.0)

        var dsp = preScanRodeDsp ?? rodeDsp
        dsp.inputGainDb      = newGain
        dsp.hpfMode          = isNoisyStreet ? 2 : 1
        dsp.gateEnabled      = true
        dsp.gateThresholdDb  = finalGateThresh
        dsp.gateAttackMs     = 8.0
        dsp.gateHoldMs       = 95.0
        dsp.gateReleaseMs    = isNoisyStreet ? 185.0 : 230.0
        dsp.gateHysteresisDb = -8.0

        dsp.compEnabled      = true
        dsp.compThresholdDb  = compThresh
        dsp.compRatio        = 2.4
        dsp.compAttackMs     = 2.5
        dsp.compReleaseMs    = 85.0
        dsp.compGainDb       = neededMakeUp

        dsp.bigBottomEnabled  = true
        dsp.bigBottomTuneHz   = isNoisyStreet ? 115.0 : 95.0
        dsp.bigBottomDrivePct = voiceTooBoomy ? 22.0 : (isNoisyStreet ? 36.0 : 48.0)

        dsp.exciterEnabled    = true
        dsp.exciterTuneHz     = 3400.0
        dsp.exciterMixPct     = voiceTooSharp ? 34.0 : 54.0

        previousRodeDsp = preScanRodeDsp
        preScanRodeDsp = nil
        autoAdaptiveGuard = true
        guardQuietSamples.removeAll(); guardRumbleSamples.removeAll()

        let wantRnnoise = isNoisyStreet && rawFloorDb > -44.5
        if obsConnected { obsBridge.setRnnoiseEnabled(wantRnnoise) }

        let streetBadge = isNoisyStreet
            ? tr("Шум улицы отсечён (HPF 150Hz • Gate \(Int(finalGateThresh))dB)", "Street shield ON (HPF 150Hz • Gate \(Int(finalGateThresh))dB)")
            : tr("Чистый фон (HPF 75Hz • Gate \(Int(finalGateThresh))dB)", "Clean room (HPF 75Hz • Gate \(Int(finalGateThresh))dB)")
        let voiceBadge = tr("Тихий голос усилен (Gain \(Int(newGain))dB + Бархат)", "Soft voice boosted (Gain \(Int(newGain))dB + Velvet)")
        preCallSummaryText = "\(streetBadge) • \(voiceBadge)"
        preCallStep1Done = true
        notchFlashLabel = "✓ ГОТОВО"
        notchFlashUntil = Date().addingTimeInterval(4.5)

        if rodeConnected {
            applyRodeSettingsNow(dsp, label: tr("Готово к звонку", "Pre-Call Ready"))
        } else {
            rodeDsp = dsp
            showToast(tr("✓ Настройки рассчитаны (подключите RØDE NT1 по USB)", "✓ Settings ready (connect RØDE NT1 USB)"))
        }
        scheduleSaveConfig()
    }

    // MARK: - Smart Noise Auto-Scanner (5s Pure Room Noise OR 10s Room + Voice)
    func startNoiseAutoScan(fullWithVoice: Bool) {
        if isScanning { cancelScan(); return }
        if sourceMode != .microphone { setSourceMode(.microphone) }
        preScanRodeDsp = nil
        isScanning = true
        scanMode = fullWithVoice ? "full10s" : "noise5s"
        scanReport = nil; showScanPopover = false
        scanQuietRms.removeAll(); scanQuietPeaks.removeAll(); scanQuietRumble.removeAll()
        scanQuietMid.removeAll(); scanQuietHigh.removeAll()
        scanSpeechRms.removeAll(); scanSpeechLufs.removeAll(); scanMud.removeAll(); scanPres.removeAll(); scanSib.removeAll()
        scanSpeechPeakMax = -60.0
        scanStep = 0; scanPhase = "quiet"; scanCountdown = fullWithVoice ? 4 : 5

        scanTimer?.invalidate()
        scanTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            self.scanStep += 1
            if self.scanMode == "noise5s" {
                if self.scanStep < 5 { self.scanPhase = "quiet"; self.scanCountdown = 5 - self.scanStep }
                else { t.invalidate(); self.finishAcousticScan(withVoice: false) }
            } else {
                if self.scanStep < 4 { self.scanPhase = "quiet"; self.scanCountdown = 4 - self.scanStep }
                else if self.scanStep < 10 { self.scanPhase = "speak"; self.scanCountdown = 10 - self.scanStep }
                else { t.invalidate(); self.finishAcousticScan(withVoice: true) }
            }
        }
    }

    func cancelScan() {
        scanTimer?.invalidate(); scanTimer = nil
        os_unfair_lock_lock(&ringLock)
        isWaitingForClap = false; isCapturingClapTail = false; clapTailSamples.removeAll()
        os_unfair_lock_unlock(&ringLock)
        if let restore = preScanRodeDsp {
            preScanRodeDsp = nil
            if rodeConnected {
                rodeBridge.applyHardwareSettings(restore, previous: lastWrittenRodeDsp) { [weak self] ok in
                    if ok { self?.lastWrittenRodeDsp = restore }
                }
            }
        }
        isScanning = false; scanPhase = ""; scanMode = ""
    }

    private func finishAcousticScan(withVoice: Bool) {
        isScanning = false; scanPhase = ""
        func mean(_ a: [Float], _ fb: Double) -> Double { a.isEmpty ? fb : Double(a.reduce(0, +)) / Double(a.count) }
        func pct(_ a: [Float], _ p: Double, _ fb: Double) -> Double {
            guard !a.isEmpty else { return fb }
            let s = a.sorted(); return Double(s[min(s.count - 1, max(0, Int(Double(s.count) * p)))])
        }

        let floorDb   = pct(scanQuietRms, 0.50, Double(stream.noiseFloorDb))
        let peakImp   = pct(scanQuietPeaks, 0.95, floorDb + 8.0)
        let rumbleDb  = mean(scanQuietRumble, Double(liveRumbleDb))
        let midNoise  = mean(scanQuietMid, -58.0)
        let highNoise = mean(scanQuietHigh, -62.0)

        var dsp = rodeDsp
        let envLabel: String; let diag: String; let wantRnnoise: Bool
        let isHeavyConstruction = (rumbleDb > -50.0) || (floorDb > -41.0) || (peakImp > -28.0 && (peakImp - floorDb) > 12.0)
        let isModerateNoise     = (floorDb > -48.0) || (midNoise > -52.0) || (highNoise > -56.0)

        if isHeavyConstruction {
            envLabel = tr("🏗 Стройка / Сильный внешний шум", "🏗 Construction / Heavy Rumble")
            diag = tr("Обнаружен низкий гул (\(Int(rumbleDb)) dB) и всплески до \(Int(peakImp)) dB. Включён HPF 150 Hz, жёсткий Gate, отключён Big Bottom и активирован OBS AI RNNoise.",
                      "Heavy rumble (\(Int(rumbleDb)) dB) & spikes to \(Int(peakImp)) dB. Enabled 150Hz HPF, tight gate, OBS AI RNNoise.")
            wantRnnoise = true
            dsp.hpfMode = 2; dsp.gateEnabled = true
            dsp.gateThresholdDb = max(-42.0, min(-26.0, max(floorDb + 8.0, peakImp + 1.5).rounded()))
            dsp.gateAttackMs = 15.0; dsp.gateHoldMs = 45.0; dsp.gateReleaseMs = 150.0; dsp.gateHysteresisDb = -7.0
            dsp.bigBottomEnabled = false; dsp.bigBottomDrivePct = 20.0
            dsp.compEnabled = true; dsp.compThresholdDb = -23.0; dsp.compRatio = 2.4; dsp.compGainDb = 2.0
            dsp.exciterEnabled = true; dsp.exciterMixPct = 55.0; dsp.exciterTuneHz = 3500.0
            if !withVoice { dsp.inputGainDb = min(dsp.inputGainDb, 40.0) }
        } else if isModerateNoise {
            envLabel = tr("🏢 Помещение с фоном / Эхом", "🏢 Moderate Room / HVAC Noise")
            diag = tr("Фон комнаты \(Int(floorDb)) dB. Подобран HPF и быстрый релиз гейта для чистого голоса.",
                      "Room floor \(Int(floorDb)) dB. Applied optimal HPF & fast gate release.")
            wantRnnoise = floorDb > -44.0
            dsp.hpfMode = rumbleDb > -55.0 ? 2 : 1; dsp.gateEnabled = true
            dsp.gateThresholdDb = max(-45.0, min(-32.0, max(floorDb + 7.5, peakImp + 1.0).rounded()))
            dsp.gateAttackMs = 20.0; dsp.gateHoldMs = 50.0; dsp.gateReleaseMs = 165.0; dsp.gateHysteresisDb = -8.0
            dsp.bigBottomEnabled = true; dsp.bigBottomDrivePct = 32.0; dsp.bigBottomTuneHz = 95.0
            dsp.compEnabled = true; dsp.compThresholdDb = -22.0; dsp.compRatio = 2.0; dsp.compGainDb = 1.5
            dsp.exciterEnabled = true; dsp.exciterMixPct = 52.0; dsp.exciterTuneHz = 3500.0
            if !withVoice { dsp.inputGainDb = max(39.0, min(42.0, dsp.inputGainDb)) }
        } else {
            envLabel = tr("🎙 Тихая студийная комната", "🎙 Quiet Studio Room")
            diag = tr("Отличная тишина (\(Int(floorDb)) dB)! Включён HPF 75 Hz, мягкий гейт, тёплый APHEX и выключен OBS RNNoise.",
                      "Clean quiet room (\(Int(floorDb)) dB)! 75Hz HPF, gentle gate, warm APHEX, RNNoise OFF.")
            wantRnnoise = false
            dsp.hpfMode = 1; dsp.gateEnabled = true
            dsp.gateThresholdDb = max(-52.0, min(-42.0, (floorDb + 7.0).rounded()))
            dsp.gateAttackMs = 25.0; dsp.gateHoldMs = 70.0; dsp.gateReleaseMs = 240.0; dsp.gateHysteresisDb = -9.0
            dsp.bigBottomEnabled = true; dsp.bigBottomDrivePct = 55.0; dsp.bigBottomTuneHz = 88.0
            dsp.compEnabled = true; dsp.compThresholdDb = -25.0; dsp.compRatio = 2.0; dsp.compGainDb = 2.0
            dsp.exciterEnabled = true; dsp.exciterMixPct = 60.0; dsp.exciterTuneHz = 3500.0
            if !withVoice { dsp.inputGainDb = max(41.0, min(44.0, dsp.inputGainDb)) }
        }

        var speechLufsOut: Double? = nil; var speechPeakOut: Double? = nil
        if withVoice && !scanSpeechLufs.isEmpty {
            let avgLufs = mean(scanSpeechLufs, Double(stream.shortTermLufs)); let pk = Double(scanSpeechPeakMax)
            speechLufsOut = avgLufs; speechPeakOut = pk
            let target = Double(loudnessTarget.lufs)
            if pk > -2.5 { dsp.inputGainDb = max(28.0, (dsp.inputGainDb - 4.0).rounded()) }
            else if avgLufs < target - 4.0 { dsp.inputGainDb = min(50.0, (dsp.inputGainDb + min(5.0, (target - avgLufs) * 0.6)).rounded()) }
            else if avgLufs > target + 3.0 { dsp.inputGainDb = max(30.0, (dsp.inputGainDb - min(4.0, (avgLufs - target) * 0.6)).rounded()) }
            if mean(scanMud, -42.0) > mean(scanPres, -46.0) + 10.0 && !isHeavyConstruction { dsp.bigBottomDrivePct = 25.0 }
            if mean(scanSib, -54.0) > mean(scanPres, -46.0) - 3.5 { dsp.exciterMixPct = 30.0 }
        }

        let willApply = rodeConnected
        if willApply {
            activeProfileId = ""
            if obsConnected { obsBridge.setRnnoiseEnabled(wantRnnoise) }
            applyRodeSettingsNow(dsp, label: envLabel)
        }

        scanReport = AcousticScanReport(
            modeTitle: withVoice ? tr("🎯 Полная калибровка (Шум + Голос)", "🎯 Full Room + Voice Scan") : tr("⚡ Авто-подбор по шуму (5 сек)", "⚡ 5s Room Noise Auto-Scan"),
            environmentLabel: envLabel, diagnosisDetail: diag,
            noiseFloorDb: floorDb, peakImpulseDb: peakImp, rumbleDb: rumbleDb, rt60Seconds: nil,
            speechLufs: speechLufsOut, peakSpeechDb: speechPeakOut,
            suggestedDsp: dsp, suggestedRnnoise: wantRnnoise, appliedToHardware: willApply
        )
        NSApp.activate(ignoringOtherApps: true)
        showScanPopover = true
    }

    // Demo Visualization for --screenshot
    private func populateDemoVisualization() {
        isRunning = true; rodeConnected = true; obsConnected = true; obsRnnoiseEnabled = true; isGateOpen = true
        activeDeviceName = "RØDE NT1 5th Gen"; activeProfileId = "builtin_construction"; activeMicPresetId = "mic_radio"
        rodeStreamFormatLabel = "24-bit • 48kHz"; rodeIsFloat32 = false
        rodeDsp = RoomAudioProfile.builtInProfiles[0].dsp
        liveNoiseStatus = "⚠ Шум/Стройка"
        uiNoiseFloorDb = -39.2; liveRumbleDb = -46.5
        stream.peakDb = -6.8; stream.peakHoldDb = -5.2; stream.rmsDb = -15.4
        stream.momentaryLufs = -15.6; stream.shortTermLufs = -16.1; stream.integratedLufs = -16.3
        stream.dynamicsPlrDb = 10.9; stream.noiseFloorDb = -39.2
        stream.dominantFreqHz = 148; stream.dominantNote = "D3"; stream.stereoCorrelation = 0.96

        for i in 0..<Self.waveSlicesCount {
            let t = Float(i) * 0.13
            let env = min(0.95, max(0.06, 0.25 + 0.62 * abs(sin(t * 0.42)) * (0.6 + 0.4 * cos(t * 1.1))))
            stream.coloredWave[i] = ColoredWaveSlice(amplitude: env, lowWeight: 0.35 + 0.45 * abs(sin(t * 0.27)), midWeight: 0.55 + 0.35 * abs(cos(t * 0.51)), highWeight: 0.15 + 0.55 * pow(max(0, sin(t * 0.83)), 3))
        }
        for i in 0..<Self.oscPointsCount {
            let p = Float(i) / Float(Self.oscPointsCount) * 4.0 * .pi
            stream.oscilloscope[i] = sin(p) * 0.55 + sin(p * 2.0 + 0.6) * 0.28 + sin(p * 3.0) * 0.14
        }
        for b in 0..<Self.spectrumBins {
            let v = min(0.92, max(0.06, Self.vocalTargetCurve[b] * (0.88 + 0.20 * sin(Float(b) * 0.55))))
            stream.spectrumCurve[b] = v; stream.spectrumPeaks[b] = min(0.96, v + 0.08)
        }
        for c in 0..<Self.spectrogramCols {
            let mod = 0.42 + 0.58 * abs(sin(Float(c) * 0.15))
            for r in 0..<Self.spectrogramRows {
                let y = Float(r) / Float(Self.spectrogramRows)
                stream.spectrogram[c][r] = min(1.0, max(0.02, exp(-pow((y - 0.24) / 0.15, 2)) * 0.92 * mod + exp(-pow((y - 0.56) / 0.16, 2)) * 0.72 * mod + exp(-pow((y - 0.80) / 0.10, 2)) * 0.38 * mod))
            }
        }
        for i in 0..<Self.lufsHistoryCount { let t = Float(i) * 0.16; stream.lufsHistory[i] = -16.5 + sin(t) * 3.2 + cos(t * 2.3) * 1.4 }
        for i in 0..<Self.stereoPointsCount { let a = Float(i) * 0.25; stream.stereoXY[i] = (sin(a * 1.7) * 0.22, cos(a) * 0.72) }

        stream.orbPhase = 2.35
        stream.voicePitchHz = 118.0
        stream.voicePitchNote = "A#2"
        stream.voiceWarmth = 0.72
        stream.voiceClarity = 0.84
        stream.voiceAirSib = 0.46
        stream.voiceToneX = 0.06
        stream.voiceLoudnessY = 0.04
        stream.voiceCoachState = 1
        stream.voiceCoachText = "✓ Идеальный бархатный радио-голос (-16.1 LUFS)"
        stream.notchBars = [0.42, 0.76, 0.92, 0.68, 0.85, 0.64, 0.48, 0.30]
        for i in 0..<26 {
            let u = Float(i) / 25.0
            stream.sweetSpotTrail[i] = (-0.22 * (1 - u) + 0.06 * u + 0.07 * sin(u * 6.0), -0.35 * (1 - u) + 0.04 * u + 0.06 * cos(u * 5.0))
        }
        for i in 0..<96 {
            let t = Float(i) * 0.14
            stream.voicePitchHistory[i] = (i % 28 < 4) ? -1.0 : (0.31 + 0.11 * sin(t) + 0.05 * cos(t * 2.4))
        }
        stream.tick &+= 1
    }
}

// MARK: - Standard Titled macOS Studio UI v2.5
struct AudioMetersView: View {
    @ObservedObject var eng: AudioAnalyzerEngine

    var body: some View {
        Group {
            if eng.simplePreCallMode {
                SimplePreCallView(eng: eng)
            } else {
                proStudioBody
            }
        }
        .background(eng.theme.bgDark)
        .preferredColorScheme(.dark)
    }

    private var proStudioBody: some View {
        VStack(spacing: 0) {
            // ROW 1: Main Controls (Logo, Simple Toggle, Source Mic/System, Device, Bar/Quad/Voice, Voice Check, Scanners, Notch, Mute, RØDE DSP)
            HStack(spacing: 4.5) {
                if let logoPath = Bundle.main.path(forResource: "mo_audio_logo", ofType: "png") ?? Bundle.main.path(forResource: "mo_logo", ofType: "png"),
                   let nsImg = NSImage(contentsOfFile: logoPath) {
                    Image(nsImage: nsImg).resizable().aspectRatio(contentMode: .fit).frame(width: 22, height: 22)
                }

                // 1-Click Switch back to Simple 2-Button Pre-Call Mode!
                Button(action: { eng.toggleSimplePreCallMode() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "wand.and.stars")
                        Text(eng.tr("Простой", "Simple")).lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .heavy))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(Color.green.opacity(0.24))
                    .foregroundColor(.green)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.green.opacity(0.65), lineWidth: 0.9))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Вернуться в простой 2-кнопочный режим «Перед звонком»", "Switch to Simple 2-Button Pre-Call Mode"))

                // Mic vs System Audio Switcher (MiniMeters!)
                HStack(spacing: 1.5) {
                    iconLayoutPill("mic.fill", eng.tr("Мик", "Mic"), active: eng.sourceMode == .microphone) { eng.setSourceMode(.microphone) }
                    iconLayoutPill("speaker.wave.2.fill", eng.tr("Сист.", "Sys"), active: eng.sourceMode == .systemAudio) { eng.setSourceMode(.systemAudio) }
                }

                // Input Device Menu (when in Mic mode)
                if eng.sourceMode == .microphone {
                    Menu {
                        ForEach(eng.devices) { dev in
                            Button((dev.uid == eng.selectedDeviceUID ? "✅ " : "") + "\(dev.name) • \(Int(dev.sampleRate/1000))kHz") {
                                eng.selectDevice(uid: dev.uid)
                            }
                        }
                        Divider()
                        Button(eng.tr("🔄 Обновить входы и RØDE USB", "🔄 Refresh Inputs & RØDE USB")) {
                            eng.preferRodeWhenAvailable = true
                            eng.refreshDevices(autoSwitchIfRodeAppears: true)
                            eng.restartEngine()
                            eng.syncFromRodeHardware(silent: false, retryCount: 2)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Circle().fill(eng.isGlobalMuted ? Color.red : (eng.isRunning ? Color.green : Color.orange)).frame(width: 6, height: 6)
                            Text(eng.activeDeviceName).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
                        }
                    }
                    .menuStyle(.borderedButton).controlSize(.small).frame(maxWidth: 142)
                }

                // BAR / QUAD / VOICE Switcher
                HStack(spacing: 1.5) {
                    layoutPill("BAR", active: eng.layoutMode == .bar) { eng.setLayoutMode(.bar) }
                    layoutPill("QUAD", active: eng.layoutMode == .quad) { eng.setLayoutMode(.quad) }
                    iconLayoutPill("sparkles", eng.tr("ГОЛОС", "VOICE"), active: eng.layoutMode == .voice) { eng.setLayoutMode(.voice) }
                }
                .fixedSize()

                // 5s Room Noise Auto-Scan
                Button(action: { eng.startNoiseAutoScan(fullWithVoice: false) }) {
                    HStack(spacing: 3) {
                        Image(systemName: eng.isScanning && eng.scanMode == "noise5s" ? "waveform.circle.fill" : "bolt.fill")
                        Text(eng.isScanning && eng.scanMode == "noise5s" ? eng.tr("Тихо \(eng.scanCountdown)с", "Quiet \(eng.scanCountdown)s") : eng.tr("Шум 5с", "Noise 5s"))
                            .lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(eng.isScanning && eng.scanMode == "noise5s" ? Color.orange : Color.orange.opacity(0.20))
                    .foregroundColor(eng.isScanning && eng.scanMode == "noise5s" ? .white : .orange)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Замерить шум комнаты/стройки за 5с и настроить RØDE + RNNoise", "5s Room/Construction noise auto-setup"))

                // 10s Voice + Noise Calibration
                Button(action: { eng.startNoiseAutoScan(fullWithVoice: true) }) {
                    HStack(spacing: 3) {
                        Image(systemName: eng.isScanning && eng.scanMode == "full10s" ? "waveform.circle.fill" : "target")
                        if eng.isScanning && eng.scanMode == "full10s" {
                            Text(eng.scanPhase == "quiet" ? eng.tr("Тихо \(eng.scanCountdown)с", "Quiet \(eng.scanCountdown)s") : eng.tr("Речь \(eng.scanCountdown)с", "Speak \(eng.scanCountdown)s"))
                                .lineLimit(1)
                        } else {
                            Text(eng.tr("Голос 10с", "Voice 10s")).lineLimit(1)
                        }
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(eng.isScanning && eng.scanMode == "full10s" ? (eng.scanPhase == "quiet" ? Color.orange : Color.red) : eng.theme.primary.opacity(0.18))
                    .foregroundColor(eng.isScanning && eng.scanMode == "full10s" ? .white : eng.theme.primary)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .popover(isPresented: $eng.showScanPopover, arrowEdge: .bottom) { scanResultPopoverView }

                // Clap RT60 Room Echo Test!
                Button(action: { eng.startClapEchoTest() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "hands.clap.fill")
                        if eng.isScanning && eng.scanMode == "clapEcho" {
                            Text(eng.scanPhase == "captureTail" ? eng.tr("Анализ...", "Analyzing...") : eng.tr("Хлопок! \(eng.scanCountdown)с", "Clap! \(eng.scanCountdown)s"))
                                .lineLimit(1)
                        } else {
                            Text(eng.tr("Эхо", "Echo")).lineLimit(1)
                        }
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(eng.isScanning && eng.scanMode == "clapEcho" ? Color.teal : Color.teal.opacity(0.18))
                    .foregroundColor(eng.isScanning && eng.scanMode == "clapEcho" ? .white : .teal)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Хлопок в ладоши → замер времени эха комнаты (RT60) и автонастройка релиза/компрессора", "Clap RT60 room echo measurement"))

                // Instant 5s Voice Check (Record 5s -> Instant Headphone Playback!)
                Button(action: { eng.toggleVoiceCheck() }) {
                    HStack(spacing: 3) {
                        Image(systemName: eng.voiceCheckPhase == "recording" ? "record.circle" : (eng.voiceCheckPhase == "playing" ? "speaker.wave.2.fill" : "headphones"))
                        if eng.voiceCheckPhase == "recording" {
                            Text(eng.tr("Запись \(eng.voiceCheckCountdown)с", "Rec \(eng.voiceCheckCountdown)s")).lineLimit(1)
                        } else if eng.voiceCheckPhase == "playing" {
                            Text(eng.tr("Слушаем \(eng.voiceCheckCountdown)с", "Play \(eng.voiceCheckCountdown)s")).lineLimit(1)
                        } else {
                            Text(eng.tr("Тест 5с", "Check 5s")).lineLimit(1)
                        }
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background(eng.voiceCheckPhase == "recording" ? Color.red : (eng.voiceCheckPhase == "playing" ? Color.green : Color.white.opacity(0.08)))
                    .foregroundColor(eng.voiceCheckPhase.isEmpty ? .primary.opacity(0.9) : .white)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Запишет 5 секунд твоего голоса и сразу проиграет в наушники для проверки пресета", "Record 5s voice check and instantly play back in headphones"))

                // 10s WAV + Freeze
                Button(action: { eng.saveLast10SecondsClip() }) {
                    Image(systemName: "waveform.badge.plus").font(.system(size: 10.5, weight: .bold))
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(Color.white.opacity(0.08)).foregroundColor(.primary.opacity(0.85)).cornerRadius(5)
                }
                .buttonStyle(.plain)
                .help(eng.tr("Сохранить последние 10с в WAV (Captures/)", "Save last 10s audio to WAV"))

                Button(action: { eng.toggleFreeze() }) {
                    Image(systemName: "snowflake").font(.system(size: 10.5, weight: .bold))
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(eng.isFrozen ? Color.cyan : Color.white.opacity(0.08))
                        .foregroundColor(eng.isFrozen ? .black : .secondary).cornerRadius(5)
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                // MacBook Notch Dynamic Island Toggle + Collapse-to-Notch!
                HStack(spacing: 2) {
                    Button(action: { eng.toggleNotchHud() }) {
                        HStack(spacing: 3) {
                            Image(systemName: "menubar.dock.rectangle")
                            Text(eng.tr("Чёлка", "Notch")).lineLimit(1)
                        }
                        .font(.system(size: 9.5, weight: .bold))
                        .padding(.horizontal, 6.5).padding(.vertical, 4)
                        .background(eng.notchHudEnabled ? Color.cyan.opacity(0.24) : Color.white.opacity(0.08))
                        .foregroundColor(eng.notchHudEnabled ? .cyan : .secondary)
                        .cornerRadius(5)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(eng.tr("Dynamic Island вокруг чёлки MacBook (невидим при демонстрации экрана; клик слева = Mute, справа = окно)", "Dynamic Island voice wave around MacBook Notch"))

                    if eng.notchHudEnabled {
                        Button(action: { eng.hideMainWindowToNotch() }) {
                            Image(systemName: "arrow.up.and.line.horizontal.and.arrow.down")
                                .font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 5).padding(.vertical, 4.5)
                                .background(Color.cyan.opacity(0.15))
                                .foregroundColor(.cyan)
                                .cornerRadius(5)
                        }
                        .buttonStyle(.plain)
                        .help(eng.tr("Скрыть большое окно — оставить только живую волну в чёлке MacBook (клик по чёлке вернёт окно)", "Hide main window and keep only Notch Dynamic Island active"))
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                // Voice Targets & dB Reference Guide Popover ("Ориентиры")
                Button(action: { eng.showTargetsGuidePopover.toggle() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "questionmark.circle.fill")
                        Text(eng.tr("Нормы", "Guide")).lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .bold))
                    .padding(.horizontal, 6.5).padding(.vertical, 4)
                    .background(eng.showTargetsGuidePopover ? eng.theme.primary.opacity(0.26) : Color.white.opacity(0.08))
                    .foregroundColor(eng.showTargetsGuidePopover ? eng.theme.primary : .secondary)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Шпаргалка нормальных значений dB / LUFS / Gate / Pitch", "Reference guide for healthy voice dB / LUFS / Gate / Pitch levels"))
                .popover(isPresented: $eng.showTargetsGuidePopover, arrowEdge: .bottom) { targetsGuidePopoverView }

                // Global Hardware Mute Button (⌘⇧M)
                Button(action: { eng.toggleGlobalMute() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: eng.isGlobalMuted ? "mic.slash.fill" : "mic.fill")
                        Text(eng.isGlobalMuted ? "MUTED" : "⌘⇧M").lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                    .frame(minWidth: 50)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(eng.isGlobalMuted ? Color.red : Color.white.opacity(0.08))
                    .foregroundColor(eng.isGlobalMuted ? .white : .secondary)
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Аппаратный Mute микрофона RØDE + OBS из любого приложения (⌘⇧M)", "Global Hardware Mute RØDE + OBS (⌘⇧M)"))

                // RØDE Hardware DSP Drawer Toggle
                Button(action: { eng.toggleRodeDrawer() }) {
                    HStack(spacing: 4) {
                        Circle().fill(eng.rodeConnected ? Color.green : Color.gray).frame(width: 6, height: 6)
                        Text("RØDE DSP").lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 7.5).padding(.vertical, 4)
                    .background(eng.showRodeDrawer ? Color.green.opacity(0.24) : Color.white.opacity(0.08))
                    .foregroundColor(eng.showRodeDrawer ? .green : .primary.opacity(0.85))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                // Pro Settings Menu
                Menu {
                    Section(eng.tr("Цель громкости (Youlean)", "Loudness Target")) {
                        ForEach(LoudnessTarget.allCases, id: \.self) { lt in
                            Button((eng.loudnessTarget == lt ? "✅ " : "") + lt.rawValue) { eng.loudnessTarget = lt; eng.scheduleSaveConfig() }
                        }
                    }
                    Section(eng.tr("Наклон спектра", "Spectrum Tilt")) {
                        Button((eng.spectrumTilt == 0.0 ? "✅ " : "") + "0 dB/oct (Flat)")         { eng.spectrumTilt = 0.0; eng.scheduleSaveConfig() }
                        Button((eng.spectrumTilt == 3.0 ? "✅ " : "") + "+3.0 dB/oct (TDR Prism)") { eng.spectrumTilt = 3.0; eng.scheduleSaveConfig() }
                        Button((eng.spectrumTilt == 4.5 ? "✅ " : "") + "+4.5 dB/oct (FabFilter)") { eng.spectrumTilt = 4.5; eng.scheduleSaveConfig() }
                    }
                    Section(eng.tr("Оверлеи спектра", "Overlays")) {
                        Button((eng.showTargetCurve ? "✅ " : "") + eng.tr("Эталонная кривая голоса", "Vocal Target Curve")) { eng.showTargetCurve.toggle(); eng.scheduleSaveConfig() }
                        Button((eng.showVocalZones ? "✅ " : "") + eng.tr("Зоны частот (HPF / Гул / С-Ш)", "Vocal Freq Zones")) { eng.showVocalZones.toggle(); eng.scheduleSaveConfig() }
                    }
                    Section(eng.tr("Цветовая тема", "Color Theme")) {
                        ForEach(MeterTheme.allCases, id: \.self) { t in
                            Button((eng.theme == t ? "✅ " : "") + t.rawValue) { eng.theme = t; eng.scheduleSaveConfig() }
                        }
                    }
                    if eng.layoutMode == .bar {
                        Section(eng.tr("Модули в режиме BAR", "Bar Modules")) {
                            Button((eng.showWaveform ? "✅ " : "") + "Multi-Band Waveform") { eng.showWaveform.toggle(); eng.scheduleSaveConfig() }
                            Button((eng.showOscilloscope ? "✅ " : "") + "Oscilloscope")    { eng.showOscilloscope.toggle(); eng.scheduleSaveConfig() }
                            Button((eng.showSpectrum ? "✅ " : "") + "FabFilter Spectrum")  { eng.showSpectrum.toggle(); eng.scheduleSaveConfig() }
                            Button((eng.showSpectrogram ? "✅ " : "") + "Mel Spectrogram")  { eng.showSpectrogram.toggle(); eng.scheduleSaveConfig() }
                            Button((eng.showStereo ? "✅ " : "") + "Stereometer")           { eng.showStereo.toggle(); eng.scheduleSaveConfig() }
                            Button((eng.showLoudness ? "✅ " : "") + "Youlean Loudness")    { eng.showLoudness.toggle(); eng.scheduleSaveConfig() }
                        }
                    }
                    Divider()
                    Button((LaunchAgentManager.isEnabled ? "✅ " : "") + eng.tr("🚀 Запускать при входе в macOS", "🚀 Launch at Login")) {
                        LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled)
                        eng.showToast(LaunchAgentManager.isEnabled ? eng.tr("🚀 Автозапуск включён", "🚀 Launch at Login ON") : eng.tr("Автозапуск выключен", "Launch at Login OFF"))
                    }
                    Button(eng.tr("🎚 Открыть RØDE Central", "🎚 Open RØDE Central")) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/RODE Central.app"))
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundColor(eng.theme.primary)
                }
                .menuStyle(.borderedButton).controlSize(.small).frame(width: 30)

                // Always on Top
                Button(action: { eng.setAlwaysOnTop(!eng.alwaysOnTop) }) {
                    Image(systemName: eng.alwaysOnTop ? "pin.fill" : "pin").font(.system(size: 10))
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .background(eng.alwaysOnTop ? Color.indigo : Color.white.opacity(0.08))
                        .foregroundColor(.white).cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 9)
            .frame(height: 36)
            .background(Color.black.opacity(0.36))

            hairlineH

            // ROW 2: Room Profiles + OBS AI RNNoise Turbo Button + Adaptive Guard + Toast
            HStack(spacing: 6) {
                HStack(spacing: 4.5) {
                    Circle().fill(eng.uiNoiseFloorDb > -41 ? Color.red : (eng.uiNoiseFloorDb > -48 ? Color.orange : Color.green)).frame(width: 6, height: 6)
                    Text(String(format: "%@ %.0fdB", eng.liveNoiseStatus, eng.uiNoiseFloorDb))
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundColor(eng.uiNoiseFloorDb > -41 ? .orange : .secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 7).padding(.vertical, 3.5)
                .background(Color.white.opacity(0.05)).cornerRadius(5)
                .fixedSize(horizontal: true, vertical: false)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(eng.allProfiles) { prof in
                            let isActive = eng.activeProfileId == prof.id
                            HStack(spacing: 3) {
                                Button(action: { eng.applyRoomProfile(prof) }) {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: prof.icon).font(.system(size: 9.5))
                                        Text(prof.name).font(.system(size: 10, weight: isActive ? .bold : .semibold))
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                                    .background(isActive ? eng.theme.primary.opacity(0.26) : Color.white.opacity(0.06))
                                    .foregroundColor(isActive ? eng.theme.primary : .primary.opacity(0.85))
                                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(isActive ? eng.theme.primary.opacity(0.75) : Color.clear, lineWidth: 1))
                                    .cornerRadius(5)
                                }
                                .buttonStyle(.plain)
                                .help(prof.subtitle)

                                if !prof.isBuiltIn {
                                    Button(action: { eng.deleteCustomRoom(prof.id) }) {
                                        Image(systemName: "xmark.circle.fill").font(.system(size: 9.5)).foregroundColor(.secondary.opacity(0.7))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }

                        Button(action: {
                            NSApp.activate(ignoringOtherApps: true)
                            eng.showSaveRoomPopover.toggle()
                        }) {
                            HStack(spacing: 2.5) { Image(systemName: "plus"); Text(eng.tr("Комната", "Room")).lineLimit(1) }
                                .font(.system(size: 10, weight: .semibold))
                                .padding(.horizontal, 7).padding(.vertical, 3.5)
                                .background(Color.white.opacity(0.06)).foregroundColor(.secondary).cornerRadius(5)
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .popover(isPresented: $eng.showSaveRoomPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(eng.tr("Сохранить текущую комнату", "Save Current Room Profile")).font(.system(size: 12, weight: .bold))
                                TextField(eng.tr("Напр.: Кабинет (стройка), Спальня...", "e.g. Office, Bedroom..."), text: $eng.newRoomName)
                                    .textFieldStyle(.roundedBorder).frame(width: 240)
                                    .onSubmit {
                                        if !eng.newRoomName.trimmingCharacters(in: .whitespaces).isEmpty {
                                            eng.saveCurrentAsCustomRoom(name: eng.newRoomName)
                                        }
                                    }
                                HStack {
                                    Spacer()
                                    Button(eng.tr("Отмена", "Cancel")) { eng.showSaveRoomPopover = false }.controlSize(.small)
                                    Button(eng.tr("Сохранить", "Save")) { eng.saveCurrentAsCustomRoom(name: eng.newRoomName) }
                                        .buttonStyle(.borderedProminent).controlSize(.small)
                                        .disabled(eng.newRoomName.trimmingCharacters(in: .whitespaces).isEmpty)
                                }
                            }.padding(12)
                        }
                    }
                }

                if !eng.toastMessage.isEmpty {
                    Text(eng.toastMessage)
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(.green)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                }

                if eng.previousRodeDsp != nil {
                    Button(action: { eng.undoLastRodeChange() }) {
                        Image(systemName: "arrow.uturn.backward").font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 3.5)
                            .background(Color.white.opacity(0.08)).foregroundColor(.orange).cornerRadius(5)
                    }.buttonStyle(.plain).fixedSize().help(eng.tr("Откатить последнее изменение RØDE", "Undo last RØDE DSP change"))
                }

                // OBS AI RNNoise Turbo Button ("Перфоратор" Killer!)
                Button(action: { eng.toggleObsRnnoise() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "waveform.and.magnifyingglass")
                        Text(eng.obsRnnoiseEnabled ? "RNNoise ON" : "RNNoise").lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .bold))
                    .frame(minWidth: 74)
                    .padding(.horizontal, 6).padding(.vertical, 3.5)
                    .background(eng.obsRnnoiseEnabled ? Color.orange.opacity(0.30) : Color.white.opacity(0.06))
                    .foregroundColor(eng.obsRnnoiseEnabled ? .orange : (eng.obsConnected ? .secondary : .secondary.opacity(0.45)))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(eng.obsRnnoiseEnabled ? Color.orange.opacity(0.8) : Color.clear, lineWidth: 1))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.obsConnected
                      ? eng.tr("Нейросетевой шумодав OBS RNNoise — вырезает перфоратор даже ВО ВРЕМЯ речи", "OBS AI RNNoise — suppresses construction noise even while speaking")
                      : eng.tr("Запустите OBS Studio, чтобы управлять AI RNNoise прямо отсюда", "Start OBS Studio to toggle AI RNNoise"))

                if !eng.assistantActionLabel.isEmpty {
                    Button(action: { eng.acceptAssistantSuggestion() }) {
                        Text(eng.assistantActionLabel)
                            .font(.system(size: 9.5, weight: .heavy))
                            .lineLimit(1)
                            .padding(.horizontal, 7).padding(.vertical, 3.5)
                            .background(Color.green.opacity(0.26))
                            .foregroundColor(.green)
                            .cornerRadius(5)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(eng.assistantStatusText)
                }

                // Live Voice Distance & Street Noise Autopilot
                Button(action: { eng.toggleLiveAutopilot() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: eng.liveAutopilotEnabled ? "sparkles.rectangle.stack.fill" : "lightbulb.fill")
                        Text(eng.liveAutopilotEnabled ? eng.tr("Автопилот", "Autopilot") : eng.tr("Советник", "Advisor")).lineLimit(1)
                    }
                    .font(.system(size: 9.5, weight: .bold))
                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                    .background(eng.liveAutopilotEnabled ? Color.purple.opacity(0.32) : Color.white.opacity(0.06))
                    .foregroundColor(eng.liveAutopilotEnabled ? Color(red: 0.85, green: 0.68, blue: 1.0) : .orange)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(eng.liveAutopilotEnabled ? Color.purple.opacity(0.75) : Color.orange.opacity(0.45), lineWidth: 1))
                    .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.assistantStatusText)
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Color.black.opacity(0.24))

            hairlineH

            // Permission Banners
            AudioPermissionBannersView(eng: eng)

            // METERS WORKSPACE (Dedicated Leaf NSHostingView: Zero Outer AppKit NSSlider Layout!)
            HostedMetersWorkspace(eng: eng, stream: eng.stream)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(minHeight: eng.layoutMode == .bar ? 115 : 286)

            if eng.showRodeDrawer {
                hairlineH
                RodeDSPDrawerView(eng: eng)
            }
        }
    }

    private var hairlineH: some View { Rectangle().fill(Color.white.opacity(0.09)).frame(height: 0.6) }

    private func layoutPill(_ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label).font(.system(size: 9.5, weight: .heavy, design: .monospaced)).lineLimit(1)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .background(active ? Color.white.opacity(0.20) : Color.white.opacity(0.05))
                .foregroundColor(active ? .white : .secondary).cornerRadius(4.5)
        }.buttonStyle(.plain).fixedSize()
    }

    private func iconLayoutPill(_ icon: String, _ label: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 8.5, weight: .bold))
                Text(label).font(.system(size: 9.5, weight: .bold)).lineLimit(1)
            }
            .padding(.horizontal, 6).padding(.vertical, 4)
            .background(active ? eng.theme.primary.opacity(0.24) : Color.white.opacity(0.05))
            .foregroundColor(active ? eng.theme.primary : .secondary).cornerRadius(4.5)
        }.buttonStyle(.plain).fixedSize()
    }

    @ViewBuilder
    private var targetsGuidePopoverView: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Image(systemName: "waveform.badge.magnifyingglass").foregroundColor(eng.theme.primary)
                Text(eng.tr("Нормальные ориентиры голоса (шпаргалка)", "Healthy Voice Level Reference Guide"))
                    .font(.system(size: 12.5, weight: .heavy, design: .rounded))
                Spacer()
            }
            Text(eng.tr("В цифровом звуке потолок перегруза — это 0 dB, поэтому все рабочие уровни со знаком минус (ближе к 0 = громче).",
                        "In digital audio 0 dB is the clipping ceiling, so all healthy levels are negative (closer to 0 = louder)."))
                .font(.system(size: 10)).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            guideRow(
                badge: "-18 … -14 dB",
                badgeCol: .green,
                title: eng.tr("В чёлке / Громкость речи (LUFS)", "Notch / Speech Loudness (LUFS)"),
                desc: eng.tr("• -16 dB — эталон плотного подкаста / радио (горит зелёным)\n• -24 … -19 dB — спокойный естественный голос на созвоне (напр. -22 dB — чистый уровень без перегруза; хочешь плотнее — добавь +3…4 dB Gain)",
                             "• -16 dB — podcast/broadcast sweet spot (turns green)\n• -24 … -19 dB — natural conversational call level")
            )
            guideRow(
                badge: "-12 … -3 dB",
                badgeCol: .cyan,
                title: eng.tr("Пики громкости (PEAK)", "True Peaks (PEAK)"),
                desc: eng.tr("Безопасный запас. Если видишь CLIP (> -1 dB) — убавь Gain на 3–4 dB.",
                             "Safe headroom. If CLIP lights up (> -1 dB), lower Gain by 3–4 dB.")
            )
            guideRow(
                badge: "-55 … -46 dB",
                badgeCol: .purple,
                title: eng.tr("Шум комнаты (FLOOR) и Порог GATE", "Room Floor & Noise Gate"),
                desc: eng.tr("Тихая комната: ниже -48 dB. Порог Gate ставь на 6–8 dB выше фона: в паузе CLOSED, на первой букве речи — OPEN.",
                             "Quiet room: below -48 dB. Set Gate Threshold 6–8 dB above floor (CLOSED in silence, OPEN when speaking).")
            )
            guideRow(
                badge: "85–165 Hz",
                badgeCol: .orange,
                title: eng.tr("Режим ГОЛОС: Сфера и Интонация", "VOICE Mode: Orb & Pitch"),
                desc: eng.tr("Зелёный прицел = баланс громкости и тембра. Бархат 50–80%, Чёткость 65–90%. Живая речь плавно гуляет по высоте в зелёной зоне 85–165 Hz.",
                             "Green bullseye = balanced tone & loudness. Warmth 50–80%, Clarity 65–90%, Pitch glides smoothly in 85–165 Hz.")
            )
        }
        .padding(13)
        .frame(width: 390)
    }

    private func guideRow(badge: String, badgeCol: Color, title: String, desc: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(badge)
                    .font(.system(size: 9.5, weight: .heavy, design: .monospaced))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(badgeCol.opacity(0.18))
                    .foregroundColor(badgeCol)
                    .cornerRadius(4)
                Text(title).font(.system(size: 10.5, weight: .bold))
            }
            Text(desc)
                .font(.system(size: 9.5))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var scanResultPopoverView: some View {
        if let r = eng.scanReport {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.modeTitle).font(.system(size: 13, weight: .heavy, design: .rounded))
                        Text(r.environmentLabel).font(.system(size: 11, weight: .bold)).foregroundColor(.orange)
                    }
                    Spacer()
                    if r.appliedToHardware {
                        Text(eng.tr("✓ В RØDE NT1", "✓ Applied"))
                            .font(.system(size: 10, weight: .bold)).padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Color.green.opacity(0.22)).foregroundColor(.green).cornerRadius(5)
                    }
                }
                Text(r.diagnosisDetail).font(.system(size: 10.5)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                HStack(spacing: 8) {
                    if let rt60 = r.rt60Seconds {
                        calBox("RT60 Эхо", String(format: "%.2f с", rt60), ok: rt60 < 0.40)
                    }
                    calBox(eng.tr("Фон", "Floor"), String(format: "%.0f dB", r.noiseFloorDb), ok: r.noiseFloorDb < -46)
                    if r.rt60Seconds == nil {
                        calBox(eng.tr("Пик шума", "Spike"), String(format: "%.0f dB", r.peakImpulseDb), ok: r.peakImpulseDb < -35)
                        calBox(eng.tr("Гул <150Hz", "Rumble"), String(format: "%.0f dB", r.rumbleDb), ok: r.rumbleDb < -52)
                    }
                    if let lufs = r.speechLufs {
                        calBox("LUFS", String(format: "%.1f", lufs), ok: abs(lufs - Double(eng.loudnessTarget.lufs)) <= 4.0)
                    }
                }
                Divider()
                calRow("Input Gain:", "\(Int(r.suggestedDsp.inputGainDb)) dB")
                calRow("High-Pass:", r.suggestedDsp.hpfLabel)
                calRow("Noise Gate:", "ON • Threshold \(Int(r.suggestedDsp.gateThresholdDb)) dB • Rel \(Int(r.suggestedDsp.gateReleaseMs)) ms")
                calRow("Compressor:", "ON • \(Int(r.suggestedDsp.compThresholdDb)) dB • \(String(format: "%.1f", r.suggestedDsp.compRatio)):1 • +\(String(format: "%.1f", r.suggestedDsp.compGainDb)) dB")
                calRow("Big Bottom:", r.suggestedDsp.bigBottomEnabled ? "ON (\(Int(r.suggestedDsp.bigBottomDrivePct))%)" : "OFF")
                calRow("OBS RNNoise:", r.suggestedRnnoise ? "ON (\(eng.tr("режет стройку в речи", "AI noise guard")))" : "OFF (\(eng.tr("чистый звук", "pure DSP")))")
                Divider()
                HStack(spacing: 6) {
                    TextField(eng.tr("Название комнаты (напр. Спальня, Кабинет)...", "Room name (e.g. Office)..."), text: $eng.newRoomName)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                        .onSubmit {
                            let fallback = eng.newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? (r.rt60Seconds != nil ? eng.tr("Комната \(String(format: "%.2fс", r.rt60Seconds!))", "Room \(String(format: "%.2fs", r.rt60Seconds!))") : eng.tr("Моя комната", "My Room"))
                                : eng.newRoomName
                            eng.saveCurrentAsCustomRoom(name: fallback)
                        }
                    Button(eng.tr("💾 Сохранить комнату", "💾 Save Room")) {
                        let fallback = eng.newRoomName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? (r.rt60Seconds != nil ? eng.tr("Комната \(String(format: "%.2fс", r.rt60Seconds!))", "Room \(String(format: "%.2fs", r.rt60Seconds!))") : eng.tr("Моя комната", "My Room"))
                            : eng.newRoomName
                        eng.saveCurrentAsCustomRoom(name: fallback)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if !r.appliedToHardware {
                        Button(eng.tr("Применить", "Apply")) { eng.applyRodeSettingsNow(r.suggestedDsp, label: r.environmentLabel) }
                            .buttonStyle(.bordered).controlSize(.small)
                    } else if eng.previousRodeDsp != nil {
                        Button(eng.tr("↩ Откат", "↩ Undo")) { eng.undoLastRodeChange(); eng.showScanPopover = false }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
            }.padding(14).frame(width: 465)
        } else {
            Text(eng.tr("Нажмите «Шум 5с» или «Эхо» для замера", "Click Noise 5s or Echo to scan")).padding(12)
        }
    }

    private func calBox(_ k: String, _ v: String, ok: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.system(size: 8.5)).foregroundColor(.secondary)
            Text(v).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundColor(ok ? .green : .orange)
        }.padding(6).frame(maxWidth: .infinity, alignment: .leading).background(Color.white.opacity(0.05)).cornerRadius(5)
    }

    private func calRow(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(k).font(.system(size: 10.5, weight: .bold)).foregroundColor(eng.theme.primary).frame(width: 96, alignment: .leading)
            Text(v).font(.system(size: 10.5)).foregroundColor(.primary)
            Spacer()
        }
    }
}

// MARK: - Shared Permission Banners
struct AudioPermissionBannersView: View {
    @ObservedObject var eng: AudioAnalyzerEngine

    var body: some View {
        if eng.awaitingMicPrompt && eng.sourceMode == .microphone {
            HStack(spacing: 8) {
                Image(systemName: "mic.badge.plus").foregroundColor(.cyan)
                Text(eng.tr("Нажмите «Разрешить» во всплывающем окне macOS, чтобы пустить звук с RØDE NT1", "Click 'Allow' in the macOS popup to enable RØDE NT1"))
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.cyan).lineLimit(1)
                Spacer()
                Button(eng.tr("Показать запрос", "Prompt")) { eng.requestMicAndStart() }.buttonStyle(.borderedProminent).controlSize(.small)
                Button(eng.tr("Настройки", "Settings")) {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(u) }
                }.buttonStyle(.bordered).controlSize(.small)
            }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.cyan.opacity(0.14))
        } else if eng.permissionDenied && eng.sourceMode == .microphone {
            HStack(spacing: 8) {
                Image(systemName: "mic.slash.fill").foregroundColor(.orange)
                Text(eng.tr("Дайте доступ к Микрофону: Системные настройки → Конфиденциальность → Микрофон", "Grant Microphone access in System Settings"))
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.orange).lineLimit(1)
                Spacer()
                Button(eng.tr("🔓 Запросить заново", "🔓 Re-request")) { eng.resetMicrophoneTCCAndRelaunch() }.buttonStyle(.borderedProminent).controlSize(.small)
                Button(eng.tr("Настройки", "Settings")) {
                    if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(u) }
                }.buttonStyle(.bordered).controlSize(.small)
            }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.orange.opacity(0.14))
        } else if eng.tccZeroSignalWarning && eng.sourceMode == .microphone {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text(eng.tr("macOS глушит микрофон после обновления — обновите доступ в 1 клик:", "macOS is muting microphone after update — refresh in 1 click:"))
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.orange).lineLimit(1)
                Spacer()
                Button(eng.tr("🔓 Обновить доступ", "🔓 Refresh Mic")) {
                    eng.resetMicrophoneTCCAndRelaunch()
                }.buttonStyle(.borderedProminent).controlSize(.small)
            }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.orange.opacity(0.16))
        } else if !eng.systemAudioPermissionError.isEmpty && eng.sourceMode == .systemAudio {
            HStack(spacing: 8) {
                Image(systemName: "speaker.slash.fill").foregroundColor(.orange)
                Text(eng.tr("Для захвата системного звука дайте доступ к Записи экрана и системного аудио", "Grant Screen & System Audio Recording permission"))
                    .font(.system(size: 10.5, weight: .semibold)).foregroundColor(.orange).lineLimit(1)
                Spacer()
                Button(eng.tr("Вернуть Мик", "Back to Mic")) { eng.setSourceMode(.microphone) }.buttonStyle(.borderedProminent).controlSize(.small)
            }.padding(.horizontal, 12).padding(.vertical, 6).background(Color.orange.opacity(0.14))
        }
    }
}

// MARK: - 2-Button Idiot-Proof Pre-Call Studio View ("Сел -> Нажал ① -> Нажал ② -> Пошёл в звонок!")
struct SimplePreCallView: View {
    @ObservedObject var eng: AudioAnalyzerEngine

    private var isStep1Running: Bool { eng.isScanning && eng.scanMode == "preCall7s" }
    private var isStep2Running: Bool { !eng.voiceCheckPhase.isEmpty }

    private var step1Title: String {
        if isStep1Running {
            return eng.scanPhase == "quiet"
                ? eng.tr("🤫 Молчим (\(eng.scanCountdown)с) — слушаю улицу...", "🤫 Stay quiet (\(eng.scanCountdown)s) — measuring street...")
                : eng.tr("🗣 Говорите негромко (\(eng.scanCountdown)с)...", "🗣 Speak calmly (\(eng.scanCountdown)s)...")
        }
        return eng.preCallStep1Done
            ? eng.tr("✓ ① Голос и шумозащита настроены", "✓ ① Voice & Street Shield Ready")
            : eng.tr("① Сделать красиво под шум улицы", "① Auto-Tune Voice & Street Shield")
    }

    private var step1Subtitle: String {
        if isStep1Running {
            return eng.scanPhase == "quiet"
                ? eng.tr("Замеряю гул за окном, чтобы отсечь его в паузах", "Measuring outside rumble to block it in pauses")
                : eng.tr("Скажите любую фразу своим обычным спокойным голосом", "Say any sentence in your normal calm/quiet voice")
        }
        return eng.preCallStep1Done && !eng.preCallSummaryText.isEmpty
            ? eng.preCallSummaryText
            : eng.tr("3 сек тишины + 4 сек обычной негромкой речи (всё само)", "3s silence + 4s calm speech — sets RØDE DSP automatically")
    }

    private var step2Title: String {
        if eng.voiceCheckPhase == "recording" {
            return eng.tr("🎙 Говорите (\(eng.voiceCheckCountdown)с) — идёт запись...", "🎙 Speak (\(eng.voiceCheckCountdown)s) — recording...")
        } else if eng.voiceCheckPhase == "playing" {
            return eng.tr("🎧 Слушаем в наушниках (\(eng.voiceCheckCountdown)с)...", "🎧 Playing back in headphones (\(eng.voiceCheckCountdown)s)...")
        }
        return eng.preCallStep2Done
            ? eng.tr("✓ ② Проверено — идите в звонок!", "✓ ② Checked — Join Your Call!")
            : eng.tr("② Проверить себя в наушниках", "② Hear Yourself in Headphones")
    }

    private var step2Subtitle: String {
        if eng.voiceCheckPhase == "recording" {
            return eng.tr("Скажите пару слов так, как будете говорить на звонке", "Speak calmly just like you will on the call")
        } else if eng.voiceCheckPhase == "playing" {
            return eng.tr("Вот так вас сейчас слышат собеседники (клик — стоп)", "This is exactly how callers hear you right now")
        }
        return eng.tr("4 сек записи → сразу проиграет вам в наушники", "Records 4s and plays right back into your headphones")
    }

    var body: some View {
        VStack(spacing: 0) {
            // Minimal Clean Top Header
            HStack(spacing: 8) {
                if let logoPath = Bundle.main.path(forResource: "mo_audio_logo", ofType: "png") ?? Bundle.main.path(forResource: "mo_logo", ofType: "png"),
                   let nsImg = NSImage(contentsOfFile: logoPath) {
                    Image(nsImage: nsImg).resizable().aspectRatio(contentMode: .fit).frame(width: 22, height: 22)
                }

                Menu {
                    ForEach(eng.devices) { dev in
                        Button((dev.uid == eng.selectedDeviceUID ? "✅ " : "") + dev.name) {
                            eng.selectDevice(uid: dev.uid)
                        }
                    }
                    Divider()
                    Button(eng.tr("🔄 Обновить микрофон RØDE USB", "🔄 Refresh RØDE USB")) {
                        eng.preferRodeWhenAvailable = true
                        eng.refreshDevices(autoSwitchIfRodeAppears: true)
                        eng.restartEngine()
                        eng.syncFromRodeHardware(silent: false, retryCount: 2)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(eng.isGlobalMuted ? Color.red : (eng.rodeConnected || eng.isRunning ? Color.green : Color.orange))
                            .frame(width: 7, height: 7)
                        Text(eng.activeDeviceName).font(.system(size: 11, weight: .bold)).lineLimit(1)
                    }
                }
                .menuStyle(.borderedButton).controlSize(.small).frame(maxWidth: 185)

                // Quiet / Noisy Window Badge
                HStack(spacing: 4.5) {
                    Circle()
                        .fill(eng.uiNoiseFloorDb > -41 ? Color.orange : (eng.uiNoiseFloorDb > -48 ? Color.yellow : Color.green))
                        .frame(width: 6, height: 6)
                    Text(eng.uiNoiseFloorDb > -44
                         ? eng.tr("За окном шумно (\(Int(eng.uiNoiseFloorDb)) dB)", "Noisy outside (\(Int(eng.uiNoiseFloorDb)) dB)")
                         : eng.tr("Фон спокойный (\(Int(eng.uiNoiseFloorDb)) dB)", "Calm background (\(Int(eng.uiNoiseFloorDb)) dB)"))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.white.opacity(0.05))
                .cornerRadius(6)
                .fixedSize(horizontal: true, vertical: false)

                // Live Autopilot vs 1-Click Advisor Toggle
                Button(action: { eng.toggleLiveAutopilot() }) {
                    HStack(spacing: 4) {
                        Image(systemName: eng.liveAutopilotEnabled ? "sparkles" : "lightbulb.fill")
                        Text(eng.liveAutopilotEnabled ? eng.tr("Автопилот ВКЛ", "Autopilot ON") : eng.tr("Советник", "Advisor"))
                            .lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 8).padding(.vertical, 4.5)
                    .background(eng.liveAutopilotEnabled ? Color.purple.opacity(0.28) : Color.orange.opacity(0.18))
                    .foregroundColor(eng.liveAutopilotEnabled ? Color(red: 0.86, green: 0.72, blue: 1.0) : .orange)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(eng.liveAutopilotEnabled ? Color.purple.opacity(0.70) : Color.orange.opacity(0.55), lineWidth: 0.9)
                    )
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Автопилот ВКЛ — сам плавно подстраивает усиление под дистанцию до микрофона и шум за окном. Клик — переключить в режим «Советник в 1 клик».",
                             "Autopilot ON auto-balances mic gain for distance & street noise. Click to switch to 1-Click Advisor mode."))

                Spacer(minLength: 4)

                // MacBook Notch Dynamic Island Toggle + Collapse-to-Notch!
                HStack(spacing: 3) {
                    Button(action: { eng.toggleNotchHud() }) {
                        HStack(spacing: 4) {
                            Image(systemName: "menubar.dock.rectangle")
                            Text(eng.notchHudEnabled ? eng.tr("Чёлка ВКЛ", "Notch ON") : eng.tr("Чёлка", "Notch"))
                                .lineLimit(1)
                        }
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 8).padding(.vertical, 4.5)
                        .background(eng.notchHudEnabled ? Color.cyan.opacity(0.24) : Color.white.opacity(0.07))
                        .foregroundColor(eng.notchHudEnabled ? .cyan : .secondary)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(eng.notchHudEnabled ? Color.cyan.opacity(0.65) : Color.clear, lineWidth: 0.9)
                        )
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .fixedSize(horizontal: true, vertical: false)
                    .help(eng.tr("Включить / выключить живой индикатор с Автопилотом вокруг чёлки MacBook (невидим на демонстрации экрана)",
                                 "Toggle MacBook Notch Dynamic Island with Live Autopilot status"))

                    if eng.notchHudEnabled {
                        Button(action: { eng.hideMainWindowToNotch() }) {
                            Image(systemName: "arrow.up.and.line.horizontal.and.arrow.down")
                                .font(.system(size: 9.5, weight: .bold))
                                .padding(.horizontal, 6).padding(.vertical, 5)
                                .background(Color.cyan.opacity(0.15))
                                .foregroundColor(.cyan)
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(eng.tr("Убрать это окно — оставить только чёлку с Автопилотом (клик справа по чёлке вернёт окно)",
                                     "Hide main window and leave only MacBook Notch Autopilot Island active"))
                    }
                }
                .fixedSize(horizontal: true, vertical: false)

                // Hardware Mute (⌘⇧M)
                Button(action: { eng.toggleGlobalMute() }) {
                    HStack(spacing: 4) {
                        Image(systemName: eng.isGlobalMuted ? "mic.slash.fill" : "mic.fill")
                        Text(eng.isGlobalMuted ? "MUTED" : "⌘⇧M").lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .heavy, design: .monospaced))
                    .frame(minWidth: 56)
                    .padding(.horizontal, 7).padding(.vertical, 4.5)
                    .background(eng.isGlobalMuted ? Color.red : Color.white.opacity(0.08))
                    .foregroundColor(eng.isGlobalMuted ? .white : .secondary)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)

                // Expand to Full PRO Studio Mode
                Button(action: { eng.toggleSimplePreCallMode() }) {
                    HStack(spacing: 3.5) {
                        Image(systemName: "slider.horizontal.3")
                        Text("PRO").lineLimit(1)
                    }
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8).padding(.vertical, 4.5)
                    .background(Color.white.opacity(0.07))
                    .foregroundColor(.secondary)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .help(eng.tr("Открыть расширенный режим PRO Студия (графики спектра, эквалайзер и ручные ползунки RØDE)", "Open full PRO Studio mode"))
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Color.black.opacity(0.36))

            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.6)

            AudioPermissionBannersView(eng: eng)

            // Center Visual Voice Orb (Isolated Leaf NSHostingView — 30 FPS with 0% AutoLayout!)
            HostedSimpleOrbWorkspace(eng: eng, stream: eng.stream)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 0.6)

            // SMART ASSISTANT + 2 BIG PRE-CALL BUTTONS
            VStack(spacing: 8) {
                smartAssistantBannerView

                HStack(spacing: 10) {
                    step1CardButton
                    step2CardButton
                }

                // Bottom 1-Line Pre-Call Ritual Hint
                HStack(spacing: 6) {
                    Image(systemName: eng.preCallStep1Done ? "checkmark.seal.fill" : "sparkles")
                        .font(.system(size: 10))
                        .foregroundColor(eng.preCallStep1Done ? .green : .cyan)
                    Text(eng.preCallStep1Done
                         ? eng.tr("Всё сохранено прямо в чип микрофона RØDE NT1 — можно сразу идти в звонок (Zoom / Meet / Telegram)!",
                                  "Saved directly into RØDE NT1 onboard DSP — you can join Zoom / Meet / Telegram right away!")
                         : eng.tr("Ритуал перед звонком: сядьте в 10–15 см от микрофона  →  нажмите ①  →  проверьте ②  →  открывайте звонок.",
                                  "Pre-call ritual: sit 10–15 cm from mic → click ① → check ② → start your call."))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(eng.preCallStep1Done ? .green.opacity(0.92) : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)

                    Spacer(minLength: 4)

                    if eng.previousRodeDsp != nil {
                        Button(action: { eng.undoLastRodeChange() }) {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.uturn.backward")
                                Text(eng.tr("Откат", "Undo")).lineLimit(1)
                            }
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundColor(.orange)
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                }
                .frame(height: 16)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color.black.opacity(0.30))
        }
    }

    private var smartAssistantBannerView: some View {
        let accent: Color = eng.assistantAccentKind == 1 ? .green : (eng.assistantAccentKind == 2 ? .orange : Color(red: 0.84, green: 0.70, blue: 1.0))
        return HStack(spacing: 8) {
            Text(eng.assistantStatusText)
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundColor(accent)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            Spacer(minLength: 4)

            if !eng.assistantActionLabel.isEmpty {
                Button(action: { eng.acceptAssistantSuggestion() }) {
                    Text(eng.assistantActionLabel)
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .lineLimit(1)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(Color.green.opacity(0.28))
                        .foregroundColor(.green)
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.green.opacity(0.75), lineWidth: 0.9))
                        .cornerRadius(5)
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(accent.opacity(0.09))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(accent.opacity(0.30), lineWidth: 0.8))
        .cornerRadius(7)
    }

    private var step1CardButton: some View {
        let circleCol: Color = isStep1Running ? (eng.scanPhase == "quiet" ? .orange : .cyan) : (eng.preCallStep1Done ? .green : eng.theme.primary)
        let iconName: String = isStep1Running ? (eng.scanPhase == "quiet" ? "ear.and.waveform" : "waveform.and.mic") : (eng.preCallStep1Done ? "checkmark" : "wand.and.stars")
        let bgCol: Color = isStep1Running ? (eng.scanPhase == "quiet" ? Color.orange.opacity(0.25) : Color.cyan.opacity(0.24)) : (eng.preCallStep1Done ? Color.green.opacity(0.18) : eng.theme.primary.opacity(0.20))
        let strokeCol: Color = isStep1Running ? (eng.scanPhase == "quiet" ? .orange : .cyan) : (eng.preCallStep1Done ? Color.green.opacity(0.75) : eng.theme.primary.opacity(0.70))
        return preCallActionCard(
            circleCol: circleCol,
            iconName: iconName,
            iconFg: .black,
            title: step1Title,
            subtitle: step1Subtitle,
            bgCol: bgCol,
            strokeCol: strokeCol,
            action: { eng.startSmartPreCallSetup() }
        )
    }

    private var step2CardButton: some View {
        let circleCol: Color
        let iconName: String
        let bgCol: Color
        let strokeCol: Color
        let iconFg: Color = (isStep2Running || eng.preCallStep2Done) ? .white : .primary
        if eng.voiceCheckPhase == "recording" {
            circleCol = .red; iconName = "record.circle"; bgCol = Color.red.opacity(0.24); strokeCol = Color.white.opacity(0.65)
        } else if eng.voiceCheckPhase == "playing" {
            circleCol = .green; iconName = "speaker.wave.2.fill"; bgCol = Color.green.opacity(0.24); strokeCol = Color.white.opacity(0.65)
        } else if eng.preCallStep2Done {
            circleCol = Color.green.opacity(0.85); iconName = "checkmark"; bgCol = Color.green.opacity(0.12); strokeCol = Color.green.opacity(0.55)
        } else {
            circleCol = Color.white.opacity(0.16); iconName = "headphones"; bgCol = Color.white.opacity(0.06); strokeCol = Color.white.opacity(0.14)
        }
        return preCallActionCard(
            circleCol: circleCol,
            iconName: iconName,
            iconFg: iconFg,
            title: step2Title,
            subtitle: step2Subtitle,
            bgCol: bgCol,
            strokeCol: strokeCol,
            action: { eng.toggleVoiceCheck(durationSeconds: 4) }
        )
    }

    private func preCallActionCard(circleCol: Color, iconName: String, iconFg: Color, title: String, subtitle: String, bgCol: Color, strokeCol: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(circleCol).frame(width: 34, height: 34)
                    Image(systemName: iconName).font(.system(size: 15, weight: .bold)).foregroundColor(iconFg)
                }
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(title)
                        .font(.system(size: 12.5, weight: .heavy, design: .rounded))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                    Text(subtitle)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(.white.opacity(0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 58, maxHeight: 58)
            .background(RoundedRectangle(cornerRadius: 10).fill(bgCol))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(strokeCol, lineWidth: 1.15))
        }
        .buttonStyle(.plain)
    }
}

struct HostedSimpleOrbWorkspace: NSViewRepresentable {
    let eng: AudioAnalyzerEngine
    let stream: MeterStreamState

    func makeNSView(context: Context) -> NSHostingView<SimpleOrbStageView> {
        let hv = NSHostingView(rootView: SimpleOrbStageView(eng: eng, stream: stream))
        hv.sizingOptions = []
        return hv
    }

    func updateNSView(_ nsView: NSHostingView<SimpleOrbStageView>, context: Context) {
        nsView.rootView = SimpleOrbStageView(eng: eng, stream: stream)
    }
}

struct SimpleOrbStageView: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private var humanStatus: (String, Color) {
        if eng.isGlobalMuted {
            return (eng.tr("🔇 Микрофон выключен — собеседники вас не слышат (⌘⇧M)", "🔇 Microphone is muted (⌘⇧M)"), .red)
        }
        if eng.isScanning && eng.scanMode == "preCall7s" {
            if eng.scanPhase == "quiet" {
                return (eng.tr("🤫 Помолчите пару секунд — слушаю уровень шума за окном...", "🤫 Stay quiet — measuring outside street noise..."), .orange)
            } else {
                return (eng.tr("🗣 Говорите спокойно и негромко: «Раз, два, три, проверяю микрофон перед звонком»", "🗣 Speak calmly at your normal soft volume..."), .cyan)
            }
        }
        if eng.voiceCheckPhase == "recording" {
            return (eng.tr("🎙 Записываю 4 секунды вашего голоса для проверки...", "🎙 Recording 4 seconds of your voice..."), .red)
        }
        if eng.voiceCheckPhase == "playing" {
            return (eng.tr("🎧 Слушайте в наушниках — так ваш голос сейчас звучит в звонке!", "🎧 Listen in headphones — this is how you sound on calls!"), .green)
        }
        if stream.isClipping {
            return (eng.tr("⚠️ Чуть дальше от микрофона (слишком громкий пик)", "⚠️ Slightly further from mic (peak clipping)"), .orange)
        }
        if eng.isGateOpen && stream.shortTermLufs > -44 {
            if stream.shortTermLufs < -24.0 {
                return (eng.tr("💡 Совет для негромкой речи: подвиньтесь ближе к микрофону (10–15 см) — голос станет глубже", "💡 Tip for soft speech: move 10–15 cm from mic for deeper tone"), .cyan)
            }
            return (eng.tr("✅ Красивый бархатный голос — вас отлично слышно даже негромко!", "✅ Warm velvet voice — crystal clear even when speaking softly!"), Color(red: 0.32, green: 0.96, blue: 0.68))
        }
        return (eng.tr("🤫 В паузе чисто — шум за окном отсечён", "🤫 Clean silence in pauses — street noise blocked"), .white.opacity(0.60))
    }

    var body: some View {
        let _ = stream.tick
        let (msg, col) = humanStatus
        VStack(spacing: 0) {
            LiquidVoiceOrbCanvas(eng: eng, stream: stream)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 7) {
                Circle().fill(col).frame(width: 7, height: 7)
                Text(msg)
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundColor(col)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .padding(.horizontal, 14)
            .frame(height: 28)
            .background(Color.white.opacity(0.04))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(col.opacity(0.32), lineWidth: 0.8))
            .cornerRadius(7)
            .padding(.horizontal, 14)
            .padding(.bottom, 7)
        }
    }
}

// MARK: - Dedicated Leaf NSHostingView Boundary (Isolates 30Hz Canvas from Outer AppKit Sliders!)
struct HostedMetersWorkspace: NSViewRepresentable {
    let eng: AudioAnalyzerEngine
    let stream: MeterStreamState

    func makeNSView(context: Context) -> NSHostingView<MetersWorkspaceView> {
        let hv = NSHostingView(rootView: MetersWorkspaceView(eng: eng, stream: stream))
        hv.sizingOptions = []
        return hv
    }

    func updateNSView(_ nsView: NSHostingView<MetersWorkspaceView>, context: Context) {}
}

// MARK: - Isolated Pure-Canvas Meters Workspace (Zero AppKit Subview Layout Overhead!)
struct MetersWorkspaceView: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private var hairlineV: some View { Rectangle().fill(Color.white.opacity(0.08)).frame(width: 0.6) }
    private var hairlineH: some View { Rectangle().fill(Color.white.opacity(0.09)).frame(height: 0.6) }

    var body: some View {
        let _ = stream.tick
        Group {
            if eng.layoutMode == .voice {
                VoiceCoachWorkspaceView(eng: eng, stream: stream)
                    .frame(minHeight: 286)
            } else if eng.layoutMode == .bar {
                HStack(spacing: 0) {
                    if eng.showWaveform {
                        meterCell("WAVEFORM", badge: eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone ? (eng.isGateOpen ? "GATE OPEN" : "GATE CLOSED") : "MULTI-BAND") {
                            MultiBandWaveformCanvas(
                                slices: stream.coloredWave,
                                gateEnabled: eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone,
                                gateThresholdDb: eng.rodeDsp.gateThresholdDb,
                                isGateOpen: eng.isGateOpen
                            )
                        }.frame(minWidth: 160)
                        hairlineV
                    }
                    if eng.showOscilloscope {
                        meterCell("OSCILLOSCOPE", badge: stream.dominantNote) { OscilloscopeCanvas(samples: stream.oscilloscope, theme: eng.theme) }.frame(minWidth: 120, maxWidth: 170)
                        hairlineV
                    }
                    if eng.showSpectrum {
                        meterCell("SPECTRUM", badge: stream.dominantFreqHz > 0 ? String(format: "%.0fHz %@", stream.dominantFreqHz, stream.dominantNote) : "+\(String(format: "%.1f", eng.spectrumTilt))dB/o") {
                            FabFilterSpectrumCanvas(curve: stream.spectrumCurve, peaks: stream.spectrumPeaks, frozen: eng.isFrozen ? stream.frozenSpectrum : nil, theme: eng.theme, showTargetCurve: eng.showTargetCurve, showVocalZones: eng.showVocalZones)
                        }.frame(minWidth: 260)
                        hairlineV
                    }
                    if eng.showSpectrogram {
                        meterCell("SPECTROGRAM", badge: "MEL") { SpectrogramCanvas(grid: stream.spectrogram, theme: eng.theme) }.frame(minWidth: 150)
                        hairlineV
                    }
                    if eng.showStereo {
                        meterCell("STEREOMETER", badge: String(format: "Φ %+.2f", stream.stereoCorrelation)) { StereometerCanvas(points: stream.stereoXY, correlation: stream.stereoCorrelation, theme: eng.theme) }.frame(width: 118)
                        hairlineV
                    }
                    if eng.showLoudness { YouleanLoudnessCell(eng: eng, stream: stream).frame(width: 245) }
                }
                .frame(minHeight: 115)
            } else {
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        meterCell(eng.sourceMode == .systemAudio ? "SYSTEM AUDIO SPECTRUM (25Hz–20kHz)" : "FABFILTER / TDR SPECTRUM (25Hz–20kHz)",
                                  badge: stream.dominantFreqHz > 0 ? String(format: "Peak: %.0f Hz (%@) • +%.1f dB/oct", stream.dominantFreqHz, stream.dominantNote, eng.spectrumTilt) : "+\(String(format: "%.1f", eng.spectrumTilt)) dB/oct") {
                            FabFilterSpectrumCanvas(curve: stream.spectrumCurve, peaks: stream.spectrumPeaks, frozen: eng.isFrozen ? stream.frozenSpectrum : nil, theme: eng.theme, showTargetCurve: eng.showTargetCurve, showVocalZones: eng.showVocalZones)
                        }
                        hairlineV
                        YouleanLoudnessCell(eng: eng, stream: stream).frame(width: 295)
                    }
                    .frame(minHeight: 155)
                    hairlineH
                    HStack(spacing: 0) {
                        meterCell("MULTI-BAND WAVEFORM + GATE LINE",
                                  badge: eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone
                                    ? String(format: "RMS %.1f dB • GATE %@", stream.rmsDb, eng.isGateOpen ? "OPEN" : "CLOSED")
                                    : String(format: "RMS %.1f dB", stream.rmsDb)) {
                            MultiBandWaveformCanvas(
                                slices: stream.coloredWave,
                                gateEnabled: eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone,
                                gateThresholdDb: eng.rodeDsp.gateThresholdDb,
                                isGateOpen: eng.isGateOpen
                            )
                        }
                        hairlineV
                        meterCell("MEL SPECTROGRAM", badge: eng.theme.rawValue.uppercased()) { SpectrogramCanvas(grid: stream.spectrogram, theme: eng.theme) }
                        hairlineV
                        meterCell("OSCILLOSCOPE", badge: stream.dominantNote) { OscilloscopeCanvas(samples: stream.oscilloscope, theme: eng.theme) }.frame(width: 165)
                        hairlineV
                        meterCell("STEREOMETER", badge: String(format: "Φ %+.2f", stream.stereoCorrelation)) { StereometerCanvas(points: stream.stereoXY, correlation: stream.stereoCorrelation, theme: eng.theme) }.frame(width: 140)
                    }
                    .frame(minHeight: 130)
                }
            }
        }
    }

    private func meterCell<Content: View>(_ title: String, badge: String, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .top) {
                HStack {
                    Text(title).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.45))
                    Spacer()
                    Text(badge).font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(eng.theme.primary.opacity(0.88))
                }
                .padding(.horizontal, 7).padding(.top, 4)
                .allowsHitTesting(false)
            }
    }
}

// MARK: - Beautiful & Useful "ГОЛОС" Studio Workspace (Liquid Siri Orb + 2D Sweet-Spot Radar + Pitch Register)
struct VoiceCoachWorkspaceView: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private var hairlineV: some View { Rectangle().fill(Color.white.opacity(0.08)).frame(width: 0.6) }

    var body: some View {
        let _ = stream.tick
        HStack(spacing: 0) {
            // 1. LEFT: 2D Radio Voice Sweet-Spot Radar + Smart Vocal Coach
            VoiceSweetSpotRadarCanvas(eng: eng, stream: stream)
                .frame(width: 292)

            hairlineV

            // 2. CENTER: Liquid Plasma Voice Orb + Silk Ribbons + RØDE Gate Halo
            LiquidVoiceOrbCanvas(eng: eng, stream: stream)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            hairlineV

            // 3. RIGHT: Fundamental Voice Pitch Trail & Timbre Balance
            VoicePitchRegisterCanvas(eng: eng, stream: stream)
                .frame(width: 298)
        }
    }
}

struct VoiceSweetSpotRadarCanvas: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private var coachAccent: Color {
        switch stream.voiceCoachState {
        case 1: return Color(red: 0.28, green: 0.96, blue: 0.65)
        case 2: return Color(red: 0.35, green: 0.86, blue: 1.00)
        case 3: return Color(red: 1.00, green: 0.56, blue: 0.24)
        default: return Color.white.opacity(0.55)
        }
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let h = size.height
            let radarTop: CGFloat = 24
            let radarBot: CGFloat = h - 34
            let rH = max(60, radarBot - radarTop)
            let cx = w * 0.5
            let cy = radarTop + rH * 0.5
            let rx = min(w * 0.41, rH * 0.44)
            let ry = min(rH * 0.42, w * 0.40)

            // Outer & inner target rings
            for scale: CGFloat in [1.0, 0.66, 0.34] {
                let rect = CGRect(x: cx - rx * scale, y: cy - ry * scale, width: rx * 2 * scale, height: ry * 2 * scale)
                ctx.stroke(Path(ellipseIn: rect), with: .color(Color.white.opacity(scale == 0.34 ? 0.16 : 0.07)), lineWidth: 0.8)
            }

            // Sweet-Spot Emerald Bullseye Zone
            let sweetRect = CGRect(x: cx - rx * 0.36, y: cy - ry * 0.34, width: rx * 0.72, height: ry * 0.68)
            ctx.fill(Path(ellipseIn: sweetRect), with: .color(Color.green.opacity(0.11)))
            ctx.stroke(Path(ellipseIn: sweetRect), with: .color(Color.green.opacity(0.50)), style: StrokeStyle(lineWidth: 1.0, dash: [4, 3]))

            // Crosshairs
            var ch = Path()
            ch.move(to: CGPoint(x: cx - rx * 1.06, y: cy)); ch.addLine(to: CGPoint(x: cx + rx * 1.06, y: cy))
            ch.move(to: CGPoint(x: cx, y: cy - ry * 1.06)); ch.addLine(to: CGPoint(x: cx, y: cy + ry * 1.06))
            ctx.stroke(ch, with: .color(Color.white.opacity(0.08)), lineWidth: 0.7)

            // Quadrant & Axis Labels
            let axisFont = Font.system(size: 7.5, weight: .bold, design: .monospaced)
            ctx.draw(Text(eng.tr("ГРОМКО", "LOUD")).font(axisFont).foregroundColor(.white.opacity(0.35)), at: CGPoint(x: cx, y: radarTop + 7))
            ctx.draw(Text(eng.tr("ТИХО", "QUIET")).font(axisFont).foregroundColor(.white.opacity(0.35)), at: CGPoint(x: cx, y: radarBot - 5))
            ctx.draw(Text(eng.tr("БУБНЁЖ", "BOOMY")).font(axisFont).foregroundColor(.orange.opacity(0.55)), at: CGPoint(x: 28, y: cy - 8))
            ctx.draw(Text(eng.tr("РЕЗКО", "BRIGHT")).font(axisFont).foregroundColor(.cyan.opacity(0.55)), at: CGPoint(x: w - 26, y: cy - 8))
            ctx.draw(Text(eng.tr("РАДИО", "SWEET")).font(.system(size: 7, weight: .heavy, design: .monospaced)).foregroundColor(.green.opacity(0.55)), at: CGPoint(x: cx, y: cy + ry * 0.22))

            // Smooth Glowing Comet Trail
            let trail = stream.sweetSpotTrail
            if trail.count > 1 {
                for i in 1..<trail.count {
                    let frac = CGFloat(i) / CGFloat(trail.count - 1)
                    let p0 = CGPoint(x: cx + CGFloat(trail[i - 1].0) * rx, y: cy - CGFloat(trail[i - 1].1) * ry)
                    let p1 = CGPoint(x: cx + CGFloat(trail[i].0) * rx, y: cy - CGFloat(trail[i].1) * ry)
                    var seg = Path(); seg.move(to: p0); seg.addLine(to: p1)
                    ctx.stroke(seg, with: .color(coachAccent.opacity(0.08 + 0.58 * Double(frac))), style: StrokeStyle(lineWidth: 1.0 + 2.6 * frac, lineCap: .round))
                }
            }

            // Live Cursor Orb
            let curX = cx + CGFloat(stream.voiceToneX) * rx
            let curY = cy - CGFloat(stream.voiceLoudnessY) * ry
            ctx.fill(Path(ellipseIn: CGRect(x: curX - 11, y: curY - 11, width: 22, height: 22)), with: .color(coachAccent.opacity(0.24)))
            ctx.fill(Path(ellipseIn: CGRect(x: curX - 5.5, y: curY - 5.5, width: 11, height: 11)), with: .color(coachAccent))
            ctx.fill(Path(ellipseIn: CGRect(x: curX - 2.2, y: curY - 2.2, width: 4.4, height: 4.4)), with: .color(.white))
        }
        .overlay(alignment: .top) {
            HStack {
                Text(eng.tr("ПРИЦЕЛ РАДИО-ГОЛОСА", "VOICE SWEET-SPOT"))
                    .font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.45))
                Spacer()
                Text("ЦЕЛЬ \(Int(eng.loudnessTarget.lufs)) LUFS")
                    .font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(eng.theme.primary.opacity(0.88))
            }
            .padding(.horizontal, 8).padding(.top, 5).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 5) {
                Circle().fill(coachAccent).frame(width: 6, height: 6)
                Text(stream.voiceCoachText)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(coachAccent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Color.white.opacity(0.045))
            .cornerRadius(5)
            .padding(.horizontal, 7).padding(.bottom, 6)
            .allowsHitTesting(false)
        }
    }
}

struct LiquidVoiceOrbCanvas: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private func buildHarmonicOrbPath(cx: CGFloat, cy: CGFloat, baseR: CGFloat, amp: CGFloat, phase: Double, warm: Double, clar: Double, air: Double, seed: Double) -> Path {
        let ptsCount = 72
        var pts: [CGPoint] = []
        pts.reserveCapacity(ptsCount)
        for i in 0..<ptsCount {
            let a = Double(i) / Double(ptsCount) * 2.0 * .pi
            let w1 = sin(a * 2.0 + phase * 1.1 + seed) * (0.04 + warm * 0.14)
            let w2 = cos(a * 3.0 - phase * 1.45 + seed * 1.7) * (0.03 + clar * 0.12)
            let w3 = sin(a * 5.0 + phase * 2.1 - seed * 0.8) * (0.015 + air * 0.085)
            let r = baseR * (1.0 + amp * 0.30 + CGFloat(w1 + w2 + w3))
            pts.append(CGPoint(x: cx + CGFloat(cos(a)) * r, y: cy + CGFloat(sin(a)) * r))
        }
        var path = Path()
        guard !pts.isEmpty else { return path }
        let firstMid = CGPoint(x: (pts[ptsCount - 1].x + pts[0].x) * 0.5, y: (pts[ptsCount - 1].y + pts[0].y) * 0.5)
        path.move(to: firstMid)
        for i in 0..<ptsCount {
            let next = pts[(i + 1) % ptsCount]
            let mid = CGPoint(x: (pts[i].x + next.x) * 0.5, y: (pts[i].y + next.y) * 0.5)
            path.addQuadCurve(to: mid, control: pts[i])
        }
        path.closeSubpath()
        return path
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width; let h = size.height
            let cx = w * 0.5; let cy = h * 0.51
            let minDim = min(w, h)
            let warm = Double(stream.voiceWarmth)
            let clar = Double(stream.voiceClarity)
            let air  = Double(stream.voiceAirSib)
            let ph   = stream.orbPhase
            let rmsLin = CGFloat(max(0.0, min(1.0, (stream.rmsDb + 54.0) / 42.0)))
            let muted = eng.isGlobalMuted

            // 1. Ambient Aurora Glow behind the Orb
            let glowR = minDim * (0.42 + rmsLin * 0.16)
            let auraCol1 = muted ? Color.red.opacity(0.22) : Color(red: 0.18 + warm * 0.72, green: 0.52 + clar * 0.38, blue: 0.95 - warm * 0.35).opacity(0.22)
            ctx.fill(
                Path(ellipseIn: CGRect(x: cx - glowR, y: cy - glowR, width: glowR * 2, height: glowR * 2)),
                with: .radialGradient(Gradient(colors: [auraCol1, Color.purple.opacity(0.08), .clear]), center: CGPoint(x: cx, y: cy), startRadius: 4, endRadius: glowR)
            )

            // 2. Three Flowing Siri / Apple Silk Sine Ribbons across full width
            let ribbonSpecs: [(Double, Double, Color, CGFloat)] = [
                (1.6, warm * 26.0 + 4.0, Color(red: 1.00, green: 0.64, blue: 0.20).opacity(muted ? 0.10 : 0.32), 1.8),
                (2.5, clar * 30.0 + 5.0, Color(red: 0.24, green: 0.90, blue: 1.00).opacity(muted ? 0.10 : 0.38), 2.0),
                (3.7, air  * 22.0 + 3.0, Color(red: 0.76, green: 0.42, blue: 1.00).opacity(muted ? 0.10 : 0.30), 1.5)
            ]
            let steps = 84
            for (idx, spec) in ribbonSpecs.enumerated() {
                var rPath = Path()
                let idxD = Double(idx)
                let phaseShift = ph * (1.1 + idxD * 0.35) + idxD * 1.2
                for s in 0...steps {
                    let u = Double(s) / Double(steps)
                    let x = CGFloat(u) * w
                    let env = Foundation.sin(u * Double.pi)
                    let angle: Double = u * Double.pi * 2.0 * spec.0 + phaseShift
                    let wave = Foundation.sin(angle)
                    let y = cy + CGFloat(wave * spec.1 * env)
                    if s == 0 { rPath.move(to: CGPoint(x: x, y: y)) } else { rPath.addLine(to: CGPoint(x: x, y: y)) }
                }
                ctx.stroke(rPath, with: .color(spec.2), lineWidth: spec.3)
            }

            // 3. RØDE Hardware Noise Gate Threshold Ring
            if eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone {
                let gateNorm = CGFloat(max(0.14, min(0.65, (Float(eng.rodeDsp.gateThresholdDb) + 60.0) / 48.0)))
                let gateR = minDim * (0.19 + gateNorm * 0.15)
                let gateOpen = eng.isGateOpen && !muted
                let gateColor = muted ? Color.red.opacity(0.45) : (gateOpen ? Color.green.opacity(0.55) : Color.orange.opacity(0.42))
                ctx.stroke(
                    Path(ellipseIn: CGRect(x: cx - gateR, y: cy - gateR, width: gateR * 2, height: gateR * 2)),
                    with: .color(gateColor),
                    style: StrokeStyle(lineWidth: 1.1, dash: [5, 4])
                )
            }

            // 4. Multi-Layer Liquid Harmonic Voice Orb
            let baseR = minDim * 0.215
            let outerOrb = buildHarmonicOrbPath(cx: cx, cy: cy, baseR: baseR * 1.14, amp: rmsLin, phase: ph, warm: warm, clar: clar, air: air, seed: 0.0)
            let midOrb   = buildHarmonicOrbPath(cx: cx, cy: cy, baseR: baseR * 0.94, amp: rmsLin * 0.85, phase: -ph * 0.85, warm: clar, clar: warm, air: air, seed: 1.9)
            let innerOrb = buildHarmonicOrbPath(cx: cx, cy: cy, baseR: baseR * 0.66, amp: rmsLin * 0.60, phase: ph * 1.3, warm: warm, clar: clar, air: air, seed: 3.4)

            let cWarm = muted ? Color.red : Color(red: 1.00, green: 0.58, blue: 0.18)
            let cClar = muted ? Color(red: 0.8, green: 0.1, blue: 0.2) : Color(red: 0.20, green: 0.92, blue: 0.98)
            let cAir  = muted ? Color(red: 0.5, green: 0.05, blue: 0.15) : Color(red: 0.68, green: 0.38, blue: 1.00)

            ctx.fill(
                outerOrb,
                with: .linearGradient(
                    Gradient(colors: [cWarm.opacity(0.32 + warm * 0.30), cClar.opacity(0.30 + clar * 0.30), cAir.opacity(0.28 + air * 0.25)]),
                    startPoint: CGPoint(x: cx - baseR, y: cy + baseR),
                    endPoint: CGPoint(x: cx + baseR, y: cy - baseR)
                )
            )
            ctx.stroke(outerOrb, with: .color(cClar.opacity(0.75)), lineWidth: 1.6)

            ctx.fill(
                midOrb,
                with: .linearGradient(
                    Gradient(colors: [cClar.opacity(0.48), cAir.opacity(0.38), cWarm.opacity(0.44)]),
                    startPoint: CGPoint(x: cx - baseR * 0.8, y: cy - baseR * 0.8),
                    endPoint: CGPoint(x: cx + baseR * 0.8, y: cy + baseR * 0.8)
                )
            )
            ctx.stroke(midOrb, with: .color(Color.white.opacity(0.45)), lineWidth: 1.1)

            ctx.fill(
                innerOrb,
                with: .radialGradient(
                    Gradient(colors: [Color.white.opacity(muted ? 0.35 : 0.88), cClar.opacity(0.55), .clear]),
                    center: CGPoint(x: cx - baseR * 0.12, y: cy - baseR * 0.14),
                    startRadius: 2,
                    endRadius: baseR * 0.72
                )
            )
        }
        .overlay(alignment: .top) {
            HStack {
                Text(eng.tr("ЖИВАЯ СФЕРА ГОЛОСА • RØDE APHEX", "LIQUID VOICE ORB • RØDE APHEX"))
                    .font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.45))
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 6) {
                    if eng.rodeDsp.gateEnabled && eng.sourceMode == .microphone {
                        Text(eng.isGateOpen && !eng.isGlobalMuted ? "● GATE OPEN" : "○ GATE CLOSED")
                            .font(.system(size: 8, weight: .heavy, design: .monospaced))
                            .foregroundColor(eng.isGateOpen && !eng.isGlobalMuted ? .green : .orange)
                            .lineLimit(1)
                            .frame(minWidth: 74, alignment: .trailing)
                    }
                    Text(String(format: "%.1f LUFS", stream.shortTermLufs))
                        .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                        .foregroundColor(abs(stream.shortTermLufs - eng.loudnessTarget.lufs) <= 3.0 ? .green : eng.theme.primary)
                        .lineLimit(1)
                }
                .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 10).padding(.top, 5).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 10) {
                orbStatPill(eng.tr("БАРХАТ / ГРУДЬ", "WARMTH"), pct: Int((stream.voiceWarmth * 100).rounded()), color: Color(red: 1.0, green: 0.65, blue: 0.22))
                orbStatPill(eng.tr("ЧЁТКОСТЬ", "CLARITY"), pct: Int((stream.voiceClarity * 100).rounded()), color: Color(red: 0.25, green: 0.92, blue: 0.98))
                orbStatPill(eng.tr("ВОЗДУХ", "AIR"), pct: Int((stream.voiceAirSib * 100).rounded()), color: Color(red: 0.76, green: 0.48, blue: 1.0))
            }
            .padding(.bottom, 7).allowsHitTesting(false)
        }
    }

    private func orbStatPill(_ title: String, pct: Int, color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 5, height: 5)
            Text(title).font(.system(size: 7.5, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.5)).lineLimit(1)
            Text("\(pct)%").font(.system(size: 8.5, weight: .heavy, design: .monospaced)).foregroundColor(color).lineLimit(1).frame(minWidth: 26, alignment: .trailing)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Color.black.opacity(0.42))
        .cornerRadius(4)
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct VoicePitchRegisterCanvas: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState

    private func normHz(_ hz: Double) -> CGFloat {
        CGFloat(max(0.0, min(1.0, log2(hz / 72.0) / log2(335.0 / 72.0))))
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width
            let topPad: CGFloat = 24
            let botPad: CGFloat = 46
            let plotH = max(50, size.height - topPad - botPad)

            // Shaded Broadcast Chest Register (85 Hz ... 165 Hz)
            let y165 = topPad + plotH * (1.0 - normHz(165.0))
            let y85  = topPad + plotH * (1.0 - normHz(85.0))
            ctx.fill(Path(CGRect(x: 0, y: y165, width: w, height: max(4, y85 - y165))), with: .color(Color.green.opacity(0.08)))
            ctx.draw(
                Text(eng.tr("ГРУДНОЙ РЕГИСТР 85–165 Hz", "CHEST REGISTER 85–165 Hz"))
                    .font(.system(size: 7, weight: .bold, design: .monospaced))
                    .foregroundColor(.green.opacity(0.55)),
                at: CGPoint(x: w - 68, y: y165 + 8)
            )

            // Frequency Reference Lines
            for hz in [90.0, 130.0, 190.0, 280.0] {
                let y = topPad + plotH * (1.0 - normHz(hz))
                var g = Path(); g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(g, with: .color(Color.white.opacity(0.055)), lineWidth: 0.6)
                ctx.draw(
                    Text("\(Int(hz))Hz").font(.system(size: 7, weight: .medium, design: .monospaced)).foregroundColor(.white.opacity(0.32)),
                    at: CGPoint(x: 18, y: y - 5)
                )
            }

            // Smooth Voiced Pitch Melody Segments (breaks cleanly on unvoiced breaths!)
            let hist = stream.voicePitchHistory
            let n = hist.count
            if n > 1 {
                let dx = w / CGFloat(n - 1)
                var seg = Path()
                var inSeg = false
                var lastPt: CGPoint = .zero
                for i in 0..<n {
                    let v = hist[i]
                    if v >= 0 {
                        let pt = CGPoint(x: CGFloat(i) * dx, y: topPad + plotH * (1.0 - CGFloat(v)))
                        if !inSeg {
                            seg.move(to: pt)
                            inSeg = true
                        } else {
                            let mid = CGPoint(x: (lastPt.x + pt.x) * 0.5, y: (lastPt.y + pt.y) * 0.5)
                            seg.addQuadCurve(to: mid, control: lastPt)
                        }
                        lastPt = pt
                    } else if inSeg {
                        seg.addLine(to: lastPt)
                        ctx.stroke(seg, with: .color(eng.theme.primary.opacity(0.28)), style: StrokeStyle(lineWidth: 5.0, lineCap: .round))
                        ctx.stroke(seg, with: .color(eng.theme.primary), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                        seg = Path()
                        inSeg = false
                    }
                }
                if inSeg {
                    seg.addLine(to: lastPt)
                    ctx.stroke(seg, with: .color(eng.theme.primary.opacity(0.28)), style: StrokeStyle(lineWidth: 5.0, lineCap: .round))
                    ctx.stroke(seg, with: .color(eng.theme.primary), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                    ctx.fill(Path(ellipseIn: CGRect(x: lastPt.x - 3.5, y: lastPt.y - 3.5, width: 7, height: 7)), with: .color(.white))
                }
            }
        }
        .overlay(alignment: .top) {
            HStack {
                Text(eng.tr("ИНТОНАЦИЯ (PITCH)", "PITCH MELODY"))
                    .font(.system(size: 8, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.45))
                Spacer()
                Text(stream.voicePitchHz > 65 ? String(format: "%.0f Hz • %@", stream.voicePitchHz, stream.voicePitchNote) : "— Hz")
                    .font(.system(size: 9, weight: .heavy, design: .monospaced)).foregroundColor(eng.theme.primary)
            }
            .padding(.horizontal, 8).padding(.top, 5).allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            HStack(spacing: 6) {
                miniTimbreBar(eng.tr("ГРУДЬ", "BODY"), val: stream.voiceWarmth, col: Color(red: 1.0, green: 0.64, blue: 0.20))
                miniTimbreBar(eng.tr("ДИКЦИЯ", "PRES"), val: stream.voiceClarity, col: Color(red: 0.25, green: 0.92, blue: 0.98))
                miniTimbreBar(eng.tr("ВОЗДУХ", "AIR"), val: stream.voiceAirSib, col: Color(red: 0.76, green: 0.45, blue: 1.0))
            }
            .padding(.horizontal, 8).padding(.bottom, 7).allowsHitTesting(false)
        }
    }

    private func miniTimbreBar(_ lbl: String, val: Float, col: Color) -> some View {
        VStack(alignment: .leading, spacing: 2.5) {
            HStack {
                Text(lbl).font(.system(size: 7, weight: .bold, design: .monospaced)).foregroundColor(.secondary)
                Spacer(minLength: 0)
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2).fill(Color.white.opacity(0.08))
                    RoundedRectangle(cornerRadius: 2).fill(col).frame(width: max(2, g.size.width * CGFloat(max(0, min(1, val)))))
                }
            }.frame(height: 4.5)
        }
        .padding(.horizontal, 6).padding(.vertical, 4)
        .background(Color.white.opacity(0.04)).cornerRadius(4)
    }
}

// MARK: - MacBook Notch Dynamic Island Voice HUD (Invisible on Screen Share!)
final class NotchVoiceIslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct NotchVoiceIslandView: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState
    let hasHardwareNotch: Bool
    let notchGapWidth: CGFloat
    let leftWingWidth: CGFloat
    let rightWingWidth: CGFloat
    let onToggleWindow: () -> Void

    private static let barPalette: [Color] = [
        Color(red: 1.00, green: 0.45, blue: 0.32),
        Color(red: 1.00, green: 0.72, blue: 0.22),
        Color(red: 0.35, green: 0.96, blue: 0.68),
        Color(red: 0.22, green: 0.92, blue: 1.00),
        Color(red: 0.28, green: 0.76, blue: 1.00),
        Color(red: 0.55, green: 0.54, blue: 1.00),
        Color(red: 0.78, green: 0.44, blue: 1.00),
        Color(red: 0.98, green: 0.42, blue: 0.82)
    ]

    private func islandPath(in size: CGSize) -> Path {
        let w = size.width; let h = size.height
        if !hasHardwareNotch {
            return Path(roundedRect: CGRect(x: 2, y: 2, width: w - 4, height: h - 4), cornerRadius: (h - 4) * 0.5)
        }
        // True Apple Dynamic Island S-curve top ears flush with screen top (y = 0)
        let ear: CGFloat = 10
        let botR: CGFloat = 14
        var p = Path()
        p.move(to: CGPoint(x: 0, y: 0))
        p.addQuadCurve(to: CGPoint(x: ear, y: ear), control: CGPoint(x: ear, y: 0))
        p.addLine(to: CGPoint(x: ear, y: h - botR))
        p.addQuadCurve(to: CGPoint(x: ear + botR, y: h), control: CGPoint(x: ear, y: h))
        p.addLine(to: CGPoint(x: w - ear - botR, y: h))
        p.addQuadCurve(to: CGPoint(x: w - ear, y: h - botR), control: CGPoint(x: w - ear, y: h))
        p.addLine(to: CGPoint(x: w - ear, y: ear))
        p.addQuadCurve(to: CGPoint(x: w, y: 0), control: CGPoint(x: w - ear, y: 0))
        p.closeSubpath()
        return p
    }

    var body: some View {
        let _ = stream.tick
        ZStack {
            Canvas { ctx, size in
                let shape = islandPath(in: size)
                let muted = eng.isGlobalMuted
                let clip = stream.isClipping
                let isFlashing = Date() < eng.notchFlashUntil && !eng.notchFlashLabel.isEmpty
                let speakingGood = !muted && !clip && eng.isGateOpen && stream.shortTermLufs >= -23.5

                let rimCol: Color
                if muted {
                    rimCol = Color.red.opacity(0.55)
                } else if isFlashing {
                    rimCol = Color(red: 0.72, green: 0.50, blue: 1.0).opacity(0.65)
                } else if speakingGood {
                    rimCol = Color(red: 0.30, green: 0.95, blue: 0.68).opacity(0.32)
                } else {
                    rimCol = Color.white.opacity(0.12)
                }

                ctx.fill(shape, with: .color(.black))
                ctx.stroke(shape, with: .color(rimCol), lineWidth: 0.85)

                let earPad: CGFloat = hasHardwareNotch ? 10 : 6
                let midY = size.height * 0.52

                // LEFT WING: Mini Liquid Voice Orb + Human Autopilot Status ("✓ ХОРОШО" / "✓ АВТО" / "АВТО 45dB")
                let orbX = earPad + 12
                let orbR: CGFloat = muted ? 5.0 : (5.0 + CGFloat(stream.voiceClarity) * 2.1)
                let orbCol: Color
                let statusStr: String
                let statusCol: Color

                if muted {
                    orbCol = .red
                    statusStr = "MUTE"
                    statusCol = .red
                } else if clip {
                    orbCol = .orange
                    statusStr = eng.tr("ГРОМКО", "HOT")
                    statusCol = .orange
                } else if isFlashing {
                    orbCol = Color(red: 0.80, green: 0.56, blue: 1.0)
                    statusStr = eng.notchFlashLabel
                    statusCol = Color(red: 0.88, green: 0.72, blue: 1.0)
                } else if !eng.assistantActionLabel.isEmpty {
                    orbCol = .orange
                    statusStr = eng.tr("ТИХО ↗", "BOOST")
                    statusCol = .orange
                } else if eng.isGateOpen && stream.shortTermLufs > -46 {
                    if stream.shortTermLufs < -23.5 {
                        orbCol = .cyan
                        statusStr = eng.tr("БЛИЖЕ", "CLOSER")
                        statusCol = .cyan
                    } else {
                        orbCol = Color(red: 0.28, green: 0.96, blue: 0.68)
                        statusStr = eng.tr("✓ ХОРОШО", "✓ GOOD")
                        statusCol = Color(red: 0.36, green: 0.98, blue: 0.72)
                    }
                } else {
                    orbCol = eng.liveAutopilotEnabled
                        ? Color(red: 0.66, green: 0.52, blue: 1.0).opacity(0.80)
                        : Color.white.opacity(0.35)
                    statusStr = eng.liveAutopilotEnabled ? eng.tr("✓ АВТО", "✓ AUTO") : eng.tr("✓ ТИХО", "✓ QUIET")
                    statusCol = eng.liveAutopilotEnabled
                        ? Color(red: 0.82, green: 0.72, blue: 1.0).opacity(0.90)
                        : Color.white.opacity(0.55)
                }

                ctx.fill(Path(ellipseIn: CGRect(x: orbX - orbR * 1.5, y: midY - orbR * 1.5, width: orbR * 3.0, height: orbR * 3.0)), with: .color(orbCol.opacity(0.24)))
                ctx.fill(Path(ellipseIn: CGRect(x: orbX - orbR, y: midY - orbR, width: orbR * 2, height: orbR * 2)), with: .color(orbCol))

                ctx.draw(
                    Text(statusStr).font(.system(size: 9.0, weight: .heavy, design: .rounded)).foregroundColor(statusCol),
                    at: CGPoint(x: earPad + 59, y: midY)
                )

                // RIGHT WING: 8 Silky Symmetric Vocal Frequency Bars
                let rightStart = hasHardwareNotch ? (earPad + leftWingWidth + notchGapWidth + 8) : (size.width * 0.50)
                let barsAvailW = (size.width - earPad - 8) - rightStart
                let step = max(5.0, barsAvailW / 8.0)
                let barW = max(2.6, step * 0.58)
                let maxBarH = size.height * 0.64
                for i in 0..<8 {
                    let amp = muted ? CGFloat(0.08) : CGFloat(stream.notchBars[i])
                    let bh = max(3.0, amp * maxBarH)
                    let bx = rightStart + CGFloat(i) * step
                    let rect = CGRect(x: bx, y: midY - bh * 0.5, width: barW, height: bh)
                    let col = muted ? Color.red.opacity(0.55) : Self.barPalette[i]
                    ctx.fill(Path(roundedRect: rect, cornerRadius: barW * 0.5), with: .color(col))
                }
            }

            // Invisible Left/Right Click Targets (Left = Mute ⌘⇧M, Right = Toggle Studio Window!)
            HStack(spacing: 0) {
                Color.white.opacity(0.001)
                    .frame(width: (hasHardwareNotch ? 10 : 6) + leftWingWidth)
                    .onTapGesture { eng.toggleGlobalMute() }
                    .help(eng.tr("Клик: Вкл/Выкл микрофон (⌘⇧M)", "Click: Mute/Unmute Mic (⌘⇧M)"))
                if hasHardwareNotch {
                    Spacer().frame(width: notchGapWidth)
                }
                Color.white.opacity(0.001)
                    .frame(maxWidth: .infinity)
                    .onTapGesture { onToggleWindow() }
                    .help(eng.tr("Клик: Показать / скрыть окно Mr. Audio Meters", "Click: Show / Hide Mr. Audio Meters"))
            }
        }
    }
}

// MARK: - Live RØDE NT1 5th Gen Hardware DSP Drawer (With A/B Slots, 32-bit/24-bit Badge, Fine DSP & Live Gate LED!)
struct RodeDSPDrawerView: View {
    @ObservedObject var eng: AudioAnalyzerEngine

    var body: some View {
        VStack(spacing: 6) {
            // Drawer Header + Bit-Depth Badge + FabFilter A/B Switcher + Fine DSP Popover!
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(eng.rodeConnected ? Color.green : Color.orange).frame(width: 7, height: 7)
                    Text(eng.rodeConnected
                         ? eng.tr("RØDE NT1 5th Gen • Прямая связь USB HID + APHEX DSP", "RØDE NT1 5th Gen • Direct USB HID + APHEX DSP")
                         : eng.tr("RØDE NT1 5th Gen не подключён (проверьте USB)", "RØDE NT1 5th Gen not connected"))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(eng.rodeConnected ? .primary : .orange)
                        .lineLimit(1)
                }

                if eng.rodeConnected {
                    Text(eng.rodeStreamFormatLabel)
                        .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                        .lineLimit(1)
                        .padding(.horizontal, 5.5).padding(.vertical, 2)
                        .background((eng.rodeIsFloat32 ? Color.cyan : Color.green).opacity(0.16))
                        .foregroundColor(eng.rodeIsFloat32 ? .cyan : .green)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke((eng.rodeIsFloat32 ? Color.cyan : Color.green).opacity(0.5), lineWidth: 0.8))
                        .cornerRadius(4)
                        .fixedSize(horizontal: true, vertical: false)
                        .help(eng.rodeIsFloat32
                              ? eng.tr("Режим 32-bit Float (Dual-ADC без клиппинга; для активной работы встроенного APHEX DSP в созвонах рекомендуется 24-bit)", "32-bit Float Dual-ADC mode")
                              : eng.tr("Режим 24-bit PCM • Полная аппаратная обработка APHEX DSP и аналоговый Gain на борту микрофона", "24-bit PCM • Full onboard APHEX DSP active"))
                }

                // A / B Hardware Comparison Slots!
                HStack(spacing: 2) {
                    abBtn("A", active: eng.activeABSlot == "A") { eng.switchABSlot("A") }
                    abBtn("B", active: eng.activeABSlot == "B") { eng.switchABSlot("B") }
                    Button(eng.activeABSlot == "A" ? "A→B" : "B→A") { eng.copyCurrentABToOther() }
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 2.5)
                        .background(Color.white.opacity(0.07)).foregroundColor(.secondary).cornerRadius(4)
                        .buttonStyle(.plain)
                        .help(eng.tr("Скопировать настройки в другой слот для A/B сравнения", "Copy current DSP to other slot for A/B comparison"))
                }

                Spacer()

                // Fine-Tune Gate & Compressor Attack / Hold / Hysteresis / Release Popover!
                Button(action: { eng.showFineDspPopover.toggle() }) {
                    HStack(spacing: 3) {
                        Image(systemName: "tuningfork")
                        Text(eng.tr("Тонко", "Fine DSP"))
                    }
                    .font(.system(size: 9.5, weight: .semibold))
                }
                .buttonStyle(.bordered).controlSize(.mini)
                .popover(isPresented: $eng.showFineDspPopover, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(eng.tr("Тонкая настройка RØDE NT1 DSP", "Fine-Tune RØDE NT1 Hardware DSP"))
                            .font(.system(size: 12, weight: .bold))
                        Divider()
                        Text("NOISE GATE (ADVANCED)").font(.system(size: 9, weight: .heavy, design: .monospaced)).foregroundColor(eng.theme.primary)
                        dspSlider(label: "Attack", valStr: String(format: "%.0f ms", eng.rodeDsp.gateAttackMs),
                                  value: Binding(get: { eng.rodeDsp.gateAttackMs }, set: { v in eng.updateRodeParam { $0.gateAttackMs = v.rounded() } }), range: 2...150)
                        dspSlider(label: "Hold", valStr: String(format: "%.0f ms", eng.rodeDsp.gateHoldMs),
                                  value: Binding(get: { eng.rodeDsp.gateHoldMs }, set: { v in eng.updateRodeParam { $0.gateHoldMs = (v / 5).rounded() * 5 } }), range: 10...300)
                        dspSlider(label: "Hysteresis", valStr: String(format: "%.0f dB", eng.rodeDsp.gateHysteresisDb),
                                  value: Binding(get: { eng.rodeDsp.gateHysteresisDb }, set: { v in eng.updateRodeParam { $0.gateHysteresisDb = v.rounded() } }), range: -20...(-1))
                        Divider()
                        Text("COMPRESSOR (ADVANCED)").font(.system(size: 9, weight: .heavy, design: .monospaced)).foregroundColor(eng.theme.primary)
                        dspSlider(label: "Attack", valStr: String(format: "%.1f ms", eng.rodeDsp.compAttackMs),
                                  value: Binding(get: { eng.rodeDsp.compAttackMs }, set: { v in eng.updateRodeParam { $0.compAttackMs = (v * 10).rounded() / 10 } }), range: 0.1...10.0)
                        dspSlider(label: "Release", valStr: String(format: "%.0f ms", eng.rodeDsp.compReleaseMs),
                                  value: Binding(get: { eng.rodeDsp.compReleaseMs }, set: { v in eng.updateRodeParam { $0.compReleaseMs = v.rounded() } }), range: 5...200)
                        dspSlider(label: "Make-Up Gain", valStr: String(format: "+%.1f dB", eng.rodeDsp.compGainDb),
                                  value: Binding(get: { eng.rodeDsp.compGainDb }, set: { v in eng.updateRodeParam { $0.compGainDb = (v * 2).rounded() / 2 } }), range: 0...9.0)
                    }
                    .padding(13).frame(width: 265)
                }

                Button(action: { eng.syncFromRodeHardware(silent: false) }) {
                    HStack(spacing: 3) { Image(systemName: "arrow.clockwise"); Text(eng.tr("Считать с мик.", "Read Mic")) }
                        .font(.system(size: 9.5, weight: .semibold))
                }.buttonStyle(.bordered).controlSize(.mini)

                Button(action: { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/RODE Central.app")) }) {
                    Text("RØDE Central ↗").font(.system(size: 9.5, weight: .semibold)).lineLimit(1)
                }.buttonStyle(.bordered).controlSize(.mini)
            }
            .padding(.horizontal, 10).padding(.top, 7)
            .frame(height: 28)

            // Mic / Vocal Tone Presets Strip
            HStack(spacing: 6) {
                Text(eng.tr("МИК ПРЕСЕТЫ:", "MIC PRESETS:"))
                    .font(.system(size: 8.5, weight: .heavy, design: .monospaced)).foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(eng.allMicPresets) { preset in
                            let isActive = eng.activeMicPresetId == preset.id
                            HStack(spacing: 3) {
                                Button(action: { eng.applyMicVoicePreset(preset) }) {
                                    HStack(spacing: 3.5) {
                                        Image(systemName: preset.icon).font(.system(size: 9))
                                        Text(preset.name).font(.system(size: 9.5, weight: isActive ? .bold : .semibold))
                                    }
                                    .padding(.horizontal, 7.5).padding(.vertical, 3)
                                    .background(isActive ? eng.theme.secondary.opacity(0.32) : Color.white.opacity(0.055))
                                    .foregroundColor(isActive ? Color(red: 0.86, green: 0.72, blue: 1.0) : .primary.opacity(0.85))
                                    .overlay(RoundedRectangle(cornerRadius: 4.5).stroke(isActive ? eng.theme.secondary.opacity(0.85) : Color.clear, lineWidth: 1))
                                    .cornerRadius(4.5)
                                }.buttonStyle(.plain).help(preset.subtitle)

                                if !preset.isBuiltIn {
                                    Button(action: { eng.deleteCustomMicPreset(preset.id) }) {
                                        Image(systemName: "xmark.circle.fill").font(.system(size: 9)).foregroundColor(.secondary.opacity(0.7))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }

                        Button(action: {
                            NSApp.activate(ignoringOtherApps: true)
                            eng.showSaveMicPresetPopover.toggle()
                        }) {
                            HStack(spacing: 2.5) { Image(systemName: "plus"); Text(eng.tr("Пресет", "Preset")).lineLimit(1) }
                                .font(.system(size: 9.5, weight: .semibold))
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Color.white.opacity(0.06)).foregroundColor(.secondary).cornerRadius(4.5)
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .popover(isPresented: $eng.showSaveMicPresetPopover, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(eng.tr("Сохранить пресет микрофона", "Save RØDE Mic Preset")).font(.system(size: 12, weight: .bold))
                                TextField(eng.tr("Напр.: Мой дикторский, Стрим...", "e.g. Broadcast, Stream..."), text: $eng.newMicPresetName)
                                    .textFieldStyle(.roundedBorder).frame(width: 235)
                                    .onSubmit {
                                        if !eng.newMicPresetName.trimmingCharacters(in: .whitespaces).isEmpty {
                                            eng.saveCurrentAsCustomMicPreset(name: eng.newMicPresetName)
                                        }
                                    }
                                HStack {
                                    Spacer()
                                    Button(eng.tr("Отмена", "Cancel")) { eng.showSaveMicPresetPopover = false }.controlSize(.small)
                                    Button(eng.tr("Сохранить", "Save")) { eng.saveCurrentAsCustomMicPreset(name: eng.newMicPresetName) }
                                        .buttonStyle(.borderedProminent).controlSize(.small)
                                        .disabled(eng.newMicPresetName.trimmingCharacters(in: .whitespaces).isEmpty)
                                }
                            }.padding(12)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)

            // 5 Hardware DSP Channel Cards
            HStack(spacing: 7) {
                // 1. Preamp & HPF
                dspCard(title: "PREAMP & HPF", enabled: .constant(true), showToggle: false) {
                    dspSlider(label: "Gain", valStr: String(format: "%.0f dB", eng.rodeDsp.inputGainDb),
                              value: Binding(get: { eng.rodeDsp.inputGainDb }, set: { v in eng.updateRodeParam { $0.inputGainDb = v.rounded() } }), range: 0...60)
                    HStack(spacing: 3) {
                        Text("HPF").font(.system(size: 9, weight: .bold)).foregroundColor(.secondary)
                        Spacer()
                        ForEach([(0, "OFF"), (1, "75Hz"), (2, "150Hz")], id: \.0) { (mode, lbl) in
                            Button(lbl) { eng.updateRodeParam { $0.hpfMode = mode } }
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(eng.rodeDsp.hpfMode == mode ? eng.theme.primary.opacity(0.28) : Color.white.opacity(0.06))
                                .foregroundColor(eng.rodeDsp.hpfMode == mode ? eng.theme.primary : .secondary)
                                .cornerRadius(4).buttonStyle(.plain)
                        }
                    }
                }

                // 2. Noise Gate (with Live OPEN / CLOSED Hardware Status LED!)
                dspCard(title: "GATE",
                        statusBadge: eng.rodeDsp.gateEnabled ? (eng.isGateOpen ? ("OPEN", .green) : (eng.gateNearBreakthrough ? ("NEAR", .orange) : ("CLOSED", .gray))) : nil,
                        enabled: Binding(get: { eng.rodeDsp.gateEnabled }, set: { v in eng.updateRodeParam { $0.gateEnabled = v } })) {
                    dspSlider(label: "Thresh", valStr: String(format: "%.0f dB", eng.rodeDsp.gateThresholdDb),
                              value: Binding(get: { eng.rodeDsp.gateThresholdDb }, set: { v in eng.updateRodeParam { $0.gateThresholdDb = v.rounded() } }), range: -70...(-15))
                    dspSlider(label: "Release", valStr: String(format: "%.0f ms", eng.rodeDsp.gateReleaseMs),
                              value: Binding(get: { eng.rodeDsp.gateReleaseMs }, set: { v in eng.updateRodeParam { $0.gateReleaseMs = (v / 10).rounded() * 10 } }), range: 50...450)
                }

                // 3. Compressor
                dspCard(title: "COMPRESSOR", enabled: Binding(get: { eng.rodeDsp.compEnabled }, set: { v in eng.updateRodeParam { $0.compEnabled = v } })) {
                    dspSlider(label: "Thresh", valStr: String(format: "%.0f dB", eng.rodeDsp.compThresholdDb),
                              value: Binding(get: { eng.rodeDsp.compThresholdDb }, set: { v in eng.updateRodeParam { $0.compThresholdDb = v.rounded() } }), range: -50...(-5))
                    VStack(spacing: 1.5) {
                        HStack(spacing: 3) {
                            Text("Ratio").font(.system(size: 9)).foregroundColor(.secondary).lineLimit(1)
                            Text(String(format: "%.1f:1", eng.rodeDsp.compRatio)).font(.system(size: 9, weight: .bold, design: .monospaced)).lineLimit(1)
                            Spacer()
                            Button("−") { eng.updateRodeParam { $0.compGainDb = max(0, (($0.compGainDb - 0.5) * 2).rounded() / 2) } }
                                .buttonStyle(.plain).font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).background(Color.white.opacity(0.08)).cornerRadius(3)
                            Text(String(format: "+%.1f", eng.rodeDsp.compGainDb)).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(eng.theme.primary).lineLimit(1)
                            Button("+") { eng.updateRodeParam { $0.compGainDb = min(9, (($0.compGainDb + 0.5) * 2).rounded() / 2) } }
                                .buttonStyle(.plain).font(.system(size: 9, weight: .bold)).padding(.horizontal, 3).background(Color.white.opacity(0.08)).cornerRadius(3)
                        }
                        .frame(height: 13)
                        Slider(value: Binding(get: { eng.rodeDsp.compRatio }, set: { v in eng.updateRodeParam { $0.compRatio = (v * 10).rounded() / 10 } }), in: 1.5...4.5).controlSize(.mini)
                    }
                }

                // 4. APHEX Big Bottom
                dspCard(title: "BIG BOTTOM", enabled: Binding(get: { eng.rodeDsp.bigBottomEnabled }, set: { v in eng.updateRodeParam { $0.bigBottomEnabled = v } })) {
                    dspSlider(label: "Drive", valStr: String(format: "%.0f%%", eng.rodeDsp.bigBottomDrivePct),
                              value: Binding(get: { eng.rodeDsp.bigBottomDrivePct }, set: { v in eng.updateRodeParam { $0.bigBottomDrivePct = v.rounded() } }), range: 0...100)
                    dspSlider(label: "Tune", valStr: String(format: "%.0f Hz", eng.rodeDsp.bigBottomTuneHz),
                              value: Binding(get: { eng.rodeDsp.bigBottomTuneHz }, set: { v in eng.updateRodeParam { $0.bigBottomTuneHz = v.rounded() } }), range: 60...240)
                }

                // 5. APHEX Aural Exciter
                dspCard(title: "AURAL EXCITER", enabled: Binding(get: { eng.rodeDsp.exciterEnabled }, set: { v in eng.updateRodeParam { $0.exciterEnabled = v } })) {
                    dspSlider(label: "Mix", valStr: String(format: "%.0f%%", eng.rodeDsp.exciterMixPct),
                              value: Binding(get: { eng.rodeDsp.exciterMixPct }, set: { v in eng.updateRodeParam { $0.exciterMixPct = v.rounded() } }), range: 0...100)
                    dspSlider(label: "Tune", valStr: String(format: "%.1f kHz", eng.rodeDsp.exciterTuneHz / 1000.0),
                              value: Binding(get: { eng.rodeDsp.exciterTuneHz }, set: { v in eng.updateRodeParam { $0.exciterTuneHz = (v / 100).rounded() * 100 } }), range: 600...5000)
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 9)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.black.opacity(0.32))
    }

    private func abBtn(_ lbl: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(lbl, action: action)
            .font(.system(size: 9, weight: .heavy, design: .monospaced))
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(active ? eng.theme.primary.opacity(0.30) : Color.white.opacity(0.06))
            .foregroundColor(active ? eng.theme.primary : .secondary)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(active ? eng.theme.primary.opacity(0.8) : Color.clear, lineWidth: 0.9))
            .cornerRadius(4).buttonStyle(.plain)
    }

    private func dspCard<Content: View>(title: String, statusBadge: (String, Color)? = nil, enabled: Binding<Bool>, showToggle: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 8.5, weight: .heavy, design: .monospaced))
                    .foregroundColor(enabled.wrappedValue ? eng.theme.primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                if let (bTxt, bCol) = statusBadge {
                    HStack(spacing: 2.5) {
                        Circle().fill(bCol).frame(width: 5, height: 5)
                        Text(bTxt).font(.system(size: 7.5, weight: .heavy, design: .monospaced)).foregroundColor(bCol).lineLimit(1)
                    }
                    .frame(width: 50)
                    .padding(.vertical, 1)
                    .background(bCol.opacity(0.16)).cornerRadius(3)
                }
                Spacer(minLength: 2)
                if showToggle { Toggle("", isOn: enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini) }
            }
            .frame(height: 18)
            content().opacity(enabled.wrappedValue ? 1.0 : 0.42).disabled(!enabled.wrappedValue)
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 84, maxHeight: 84, alignment: .top)
        .background(Color.white.opacity(0.045))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color.white.opacity(0.08), lineWidth: 0.8))
        .cornerRadius(7)
    }

    private func dspSlider(label: String, valStr: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(spacing: 1.5) {
            HStack {
                Text(label).font(.system(size: 9)).foregroundColor(.secondary).lineLimit(1)
                Spacer()
                Text(valStr).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundColor(.primary).lineLimit(1)
            }
            .frame(height: 13)
            Slider(value: value, in: range).controlSize(.mini)
        }
    }
}

// MARK: - 1. Multi-Band Waveform + Visual Noise Gate Threshold Overlay!
struct MultiBandWaveformCanvas: View {
    let slices: [ColoredWaveSlice]
    let gateEnabled: Bool
    let gateThresholdDb: Double
    let isGateOpen: Bool

    var body: some View {
        Canvas { ctx, size in
            let w = size.width; let h = size.height; let midY = h * 0.54
            for frac in [0.24, 0.54, 0.84] {
                var p = Path(); p.move(to: CGPoint(x: 0, y: h * frac)); p.addLine(to: CGPoint(x: w, y: h * frac))
                ctx.stroke(p, with: .color(Color.white.opacity(frac == 0.54 ? 0.12 : 0.04)), lineWidth: 0.6)
            }
            let count = slices.count
            if count > 0 {
                let dx = w / CGFloat(count); let barW = max(1.0, dx * 0.86)
                for i in 0..<count {
                    let s = slices[i]
                    let amp = max(1.0, CGFloat(s.amplitude) * (h * 0.42))
                    let rect = CGRect(x: CGFloat(i) * dx, y: midY - amp, width: barW, height: amp * 2.0)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 0.7), with: .color(s.color.opacity(0.92)))
                }
            }
            // Crisp symmetric dashed Noise Gate Threshold lines!
            if gateEnabled {
                let linAmp = min(0.95, CGFloat(pow(10.0, gateThresholdDb / 20.0)) * 1.35)
                let dy = max(3.5, linAmp * (h * 0.42))
                let gateCol: Color = isGateOpen ? Color.green.opacity(0.65) : Color.orange.opacity(0.75)
                for sign in [-1.0, 1.0] {
                    var gp = Path()
                    let y = midY + CGFloat(sign) * dy
                    gp.move(to: CGPoint(x: 0, y: y)); gp.addLine(to: CGPoint(x: w, y: y))
                    ctx.stroke(gp, with: .color(gateCol), style: StrokeStyle(lineWidth: 0.9, dash: [4, 3]))
                }
                let pillY = max(16, midY - dy - 13)
                ctx.fill(Path(roundedRect: CGRect(x: 5, y: pillY, width: 56, height: 11), cornerRadius: 3), with: .color(Color.black.opacity(0.72)))
                let lbl = Text("GATE \(Int(gateThresholdDb))dB").font(.system(size: 7, weight: .bold, design: .monospaced)).foregroundColor(gateCol)
                ctx.draw(lbl, at: CGPoint(x: 33, y: pillY + 5.5))
            }
        }
    }
}

// MARK: - 2..6 Canvases (Oscilloscope, FabFilter Spectrum, Spectrogram, Stereometer, Youlean Loudness)
struct OscilloscopeCanvas: View {
    let samples: [Float]; let theme: MeterTheme
    var body: some View {
        Canvas { ctx, size in
            let w = size.width; let h = size.height; let midY = h * 0.54
            var cLine = Path(); cLine.move(to: CGPoint(x: 0, y: midY)); cLine.addLine(to: CGPoint(x: w, y: midY))
            ctx.stroke(cLine, with: .color(Color.white.opacity(0.08)), lineWidth: 0.6)
            guard samples.count > 1 else { return }
            let dx = w / CGFloat(samples.count - 1); var path = Path()
            for i in 0..<samples.count {
                let y = midY - CGFloat(max(-1, min(1, samples[i] * 1.45))) * (h * 0.40)
                if i == 0 { path.move(to: CGPoint(x: 0, y: y)) } else { path.addLine(to: CGPoint(x: CGFloat(i) * dx, y: y)) }
            }
            ctx.stroke(path, with: .color(theme.primary.opacity(0.32)), lineWidth: 4.0)
            ctx.stroke(path, with: .color(theme.primary), lineWidth: 1.5)
        }
    }
}

struct FabFilterSpectrumCanvas: View {
    let curve: [Float]; let peaks: [Float]; let frozen: [Float]?
    let theme: MeterTheme; let showTargetCurve: Bool; let showVocalZones: Bool

    private func buildSmoothPath(values: [Float], w: CGFloat, h: CGFloat, topPad: CGFloat) -> Path {
        var path = Path(); let n = values.count; guard n > 1 else { return path }
        let usableH = h - topPad; let dx = w / CGFloat(n - 1)
        var pts: [CGPoint] = []; pts.reserveCapacity(n)
        for i in 0..<n { pts.append(CGPoint(x: CGFloat(i) * dx, y: topPad + usableH * (1.0 - CGFloat(values[i])))) }
        path.move(to: pts[0])
        for i in 1..<n {
            let mid = CGPoint(x: (pts[i - 1].x + pts[i].x) * 0.5, y: (pts[i - 1].y + pts[i].y) * 0.5)
            path.addQuadCurve(to: mid, control: pts[i - 1])
        }
        path.addLine(to: pts[n - 1]); return path
    }

    var body: some View {
        Canvas { ctx, size in
            let w = size.width; let h = size.height - 13; let topPad: CGFloat = 15
            if showVocalZones {
                for (x0, x1, col) in [(CGFloat(0.00), CGFloat(0.25), Color.red.opacity(0.06)), (0.25, 0.40, Color.orange.opacity(0.055)), (0.65, 0.79, Color.green.opacity(0.06)), (0.81, 0.90, Color.yellow.opacity(0.055))] {
                    ctx.fill(Path(CGRect(x: w * x0, y: topPad, width: w * (x1 - x0), height: h - topPad)), with: .color(col))
                }
            }
            for frac in [0.25, 0.5, 0.75] {
                var g = Path(); let y = topPad + (h - topPad) * frac
                g.move(to: CGPoint(x: 0, y: y)); g.addLine(to: CGPoint(x: w, y: y))
                ctx.stroke(g, with: .color(Color.white.opacity(0.055)), lineWidth: 0.6)
            }
            for (lbl, pos) in [("50", CGFloat(0.10)), ("150", 0.27), ("500", 0.45), ("1k", 0.55), ("3k", 0.71), ("8k", 0.86), ("16k", 0.96)] {
                var vLine = Path(); vLine.move(to: CGPoint(x: w * pos, y: topPad)); vLine.addLine(to: CGPoint(x: w * pos, y: h))
                ctx.stroke(vLine, with: .color(Color.white.opacity(0.045)), lineWidth: 0.6)
                ctx.draw(Text(lbl).font(.system(size: 7.5, weight: .medium, design: .monospaced)).foregroundColor(.white.opacity(0.40)), at: CGPoint(x: w * pos, y: h + 6.5))
            }
            if showTargetCurve {
                ctx.stroke(buildSmoothPath(values: AudioAnalyzerEngine.vocalTargetCurve, w: w, h: h, topPad: topPad), with: .color(Color.yellow.opacity(0.30)), style: StrokeStyle(lineWidth: 1.0, dash: [4, 4]))
            }
            ctx.stroke(buildSmoothPath(values: peaks, w: w, h: h, topPad: topPad), with: .color(theme.secondary.opacity(0.45)), lineWidth: 1.0)
            let mainStroke = buildSmoothPath(values: frozen ?? curve, w: w, h: h, topPad: topPad)
            var fillPath = mainStroke; fillPath.addLine(to: CGPoint(x: w, y: h)); fillPath.addLine(to: CGPoint(x: 0, y: h)); fillPath.closeSubpath()
            ctx.fill(fillPath, with: .linearGradient(Gradient(colors: [theme.primary.opacity(0.42), theme.secondary.opacity(0.14), theme.primary.opacity(0.01)]), startPoint: CGPoint(x: 0, y: topPad), endPoint: CGPoint(x: 0, y: h)))
            ctx.stroke(mainStroke, with: .color(frozen != nil ? .cyan : theme.primary), lineWidth: 1.7)
        }
    }
}

struct SpectrogramCanvas: View {
    let grid: [[Float]]; let theme: MeterTheme
    private static let colorSpace = CGColorSpaceCreateDeviceRGB()

    var body: some View {
        Canvas { ctx, size in
            let cols = grid.count; guard cols > 0 else { return }
            let rows = grid[0].count; guard rows > 0 else { return }
            var rgba = [UInt8](repeating: 0, count: cols * rows * 4)
            for c in 0..<cols {
                let colData = grid[c]
                for r in 0..<rows {
                    let y = rows - 1 - r
                    let off = (y * cols + c) * 4
                    let (cr, cg, cb, ca) = theme.heatRGBA(colData[r])
                    rgba[off] = cr; rgba[off + 1] = cg; rgba[off + 2] = cb; rgba[off + 3] = ca
                }
            }
            if let provider = CGDataProvider(data: Data(rgba) as CFData),
               let cgImg = CGImage(
                   width: cols, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cols * 4,
                   space: Self.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
               ) {
                ctx.draw(Image(decorative: cgImg, scale: 1.0), in: CGRect(origin: .zero, size: size))
            }
        }
    }
}

struct StereometerCanvas: View {
    let points: [(Float, Float)]; let correlation: Float; let theme: MeterTheme
    var body: some View {
        Canvas { ctx, size in
            let w = size.width; let h = size.height - 14
            let cx = w * 0.5; let cy = h * 0.54; let rad = min(w, h) * 0.40
            for angle in [0.0, .pi / 4.0, .pi / 2.0, 3.0 * .pi / 4.0] {
                var p = Path(); let dx = CGFloat(cos(angle)) * rad; let dy = CGFloat(sin(angle)) * rad
                p.move(to: CGPoint(x: cx - dx, y: cy - dy)); p.addLine(to: CGPoint(x: cx + dx, y: cy + dy))
                ctx.stroke(p, with: .color(Color.white.opacity(0.07)), lineWidth: 0.6)
            }
            ctx.stroke(Path(ellipseIn: CGRect(x: cx - rad, y: cy - rad, width: rad * 2, height: rad * 2)), with: .color(Color.white.opacity(0.08)), lineWidth: 0.7)
            if points.count > 1 {
                var trace = Path()
                for i in 0..<points.count {
                    let px = cx + CGFloat(max(-1, min(1, points[i].0 * 1.6))) * rad
                    let py = cy - CGFloat(max(-1, min(1, points[i].1 * 1.6))) * rad
                    if i == 0 { trace.move(to: CGPoint(x: px, y: py)) } else { trace.addLine(to: CGPoint(x: px, y: py)) }
                }
                ctx.stroke(trace, with: .color(theme.primary.opacity(0.82)), lineWidth: 1.3)
            }
            let barY = size.height - 9
            ctx.fill(Path(roundedRect: CGRect(x: 8, y: barY, width: w - 16, height: 4), cornerRadius: 2), with: .color(Color.white.opacity(0.08)))
            let markerX = 8 + (w - 16) * CGFloat((correlation + 1.0) * 0.5)
            ctx.fill(Path(roundedRect: CGRect(x: min(w * 0.5, markerX), y: barY, width: abs(markerX - w * 0.5), height: 4), cornerRadius: 2), with: .color((correlation >= 0 ? Color.green : Color.red).opacity(0.85)))
            ctx.fill(Path(CGRect(x: markerX - 1, y: barY - 1, width: 2, height: 6)), with: .color(.white))
        }
    }
}

struct YouleanLoudnessCell: View {
    @ObservedObject var eng: AudioAnalyzerEngine
    @ObservedObject var stream: MeterStreamState
    private func normLufs(_ v: Float) -> CGFloat { CGFloat(max(0, min(1, (v + 48.0) / 48.0))) }
    private func normDb(_ v: Float) -> CGFloat   { CGFloat(max(0, min(1, (v + 60.0) / 60.0))) }

    var body: some View {
        let _ = stream.tick
        HStack(spacing: 0) {
            Color.clear
                .frame(width: 98)
                .overlay(alignment: .leading) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(eng.loudnessTarget.shortLabel).font(.system(size: 8, weight: .heavy, design: .monospaced)).foregroundColor(eng.theme.primary)
                            Spacer()
                            Button(action: { eng.resetLoudnessStats() }) {
                                Image(systemName: "arrow.counterclockwise").font(.system(size: 8.5, weight: .bold)).foregroundColor(.secondary)
                            }.buttonStyle(.plain)
                        }
                        youleanRow("INT",   String(format: "%.1f", stream.integratedLufs), color: abs(stream.integratedLufs - eng.loudnessTarget.lufs) <= 3.0 ? .green : eng.theme.primary)
                        youleanRow("SHORT", String(format: "%.1f", stream.shortTermLufs), color: .primary.opacity(0.9))
                        youleanRow("PEAK",  String(format: "%.1f", stream.peakHoldDb), color: stream.isClipping ? .red : .yellow)
                        youleanRow("PLR",   String(format: "%.1f", stream.dynamicsPlrDb), color: (stream.dynamicsPlrDb >= 7.0 && stream.dynamicsPlrDb <= 16.0) ? .green : .orange)
                        youleanRow("FLOOR", String(format: "%.0f", stream.noiseFloorDb), color: stream.noiseFloorDb > -42 ? .orange : .secondary)
                    }.padding(.horizontal, 8).padding(.vertical, 6)
                }

            Rectangle().fill(Color.white.opacity(0.06)).frame(width: 0.6)

            Canvas { ctx, size in
                let w = size.width; let h = size.height; let target = eng.loudnessTarget.lufs
                let targetY = h * (1.0 - normLufs(target))
                let bandTop = h * (1.0 - normLufs(target + 2.5)); let bandBot = h * (1.0 - normLufs(target - 2.5))
                ctx.fill(Path(CGRect(x: 0, y: bandTop, width: w, height: max(2, bandBot - bandTop))), with: .color(Color.green.opacity(0.10)))
                var tLine = Path(); tLine.move(to: CGPoint(x: 0, y: targetY)); tLine.addLine(to: CGPoint(x: w, y: targetY))
                ctx.stroke(tLine, with: .color(Color.green.opacity(0.55)), style: StrokeStyle(lineWidth: 0.9, dash: [3, 3]))
                let hist = stream.lufsHistory; let n = hist.count; guard n > 1 else { return }
                let dx = w / CGFloat(n - 1)
                for i in 0..<n {
                    let v = hist[i]; if v <= -47.5 { continue }
                    let x = CGFloat(i) * dx; let y = h * (1.0 - normLufs(v))
                    let col: Color = v > target + 2.5 ? .red : (v >= target - 3.0 ? .green : eng.theme.primary)
                    ctx.fill(Path(CGRect(x: x, y: y, width: max(1.0, dx), height: h - y)), with: .color(col.opacity(0.32)))
                    ctx.fill(Path(CGRect(x: x, y: y, width: max(1.0, dx), height: 1.6)), with: .color(col))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                Text("LUFS HISTORY").font(.system(size: 7.5, weight: .bold, design: .monospaced)).foregroundColor(.white.opacity(0.42)).padding(.leading, 6).padding(.top, 4).allowsHitTesting(false)
            }

            Canvas { ctx, size in
                let barH = max(4, size.height - 10)
                let bgRect = CGRect(x: 0, y: 5, width: size.width, height: barH)
                ctx.fill(Path(roundedRect: bgRect, cornerRadius: 2), with: .color(Color.white.opacity(0.07)))
                let fillH = max(2, barH * normDb(stream.peakDb))
                let fillRect = CGRect(x: 0, y: 5 + barH - fillH, width: size.width, height: fillH)
                ctx.fill(
                    Path(roundedRect: fillRect, cornerRadius: 2),
                    with: .linearGradient(Gradient(colors: [.green, .green, .yellow, .orange, .red]), startPoint: CGPoint(x: 0, y: 5 + barH), endPoint: CGPoint(x: 0, y: 5))
                )
                let holdY = max(5, min(5 + barH - 2, 5 + barH * (1.0 - normDb(stream.peakHoldDb))))
                ctx.fill(Path(CGRect(x: 0, y: holdY, width: size.width, height: 1.8)), with: .color(stream.isClipping ? .red : .white))
            }
            .frame(width: 11)
            .padding(.trailing, 6)
        }
    }

    private func youleanRow(_ k: String, _ v: String, color: Color) -> some View {
        HStack(spacing: 2) {
            Text(k).font(.system(size: 8.5, weight: .bold, design: .monospaced)).foregroundColor(.secondary)
            Spacer()
            Text(v).font(.system(size: 10, weight: .heavy, design: .monospaced)).foregroundColor(color)
        }
    }
}

// MARK: - AppDelegate (Standard Titled macOS Window + Full-Screen Overlay + Menu Bar + Global Mute Status)
final class MetersAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    var window: FloatingMetersPanel!
    var notchPanel: NotchVoiceIslandPanel?
    var statusItem: NSStatusItem!
    let eng = AudioAnalyzerEngine()
    private var isTerminating = false
    private var hiddenToNotchOnly = false

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: eng.tr("Скрыть Mr. Audio Meters", "Hide Mr. Audio Meters"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: eng.tr("Показать все", "Show All"), action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        let qItem = NSMenuItem(title: eng.tr("Выйти из Mr. Audio Meters", "Quit Mr. Audio Meters"), action: #selector(quitApp), keyEquivalent: "q")
        qItem.target = self
        appMenu.addItem(qItem)
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: eng.tr("Правка", "Edit"))
        editMenu.addItem(withTitle: eng.tr("Отменить", "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: eng.tr("Повторить", "Redo"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: eng.tr("Вырезать", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: eng.tr("Копировать", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: eng.tr("Вставить", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: eng.tr("Выбрать все", "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu

        let winMenuItem = NSMenuItem()
        mainMenu.addItem(winMenuItem)
        let winMenu = NSMenu(title: eng.tr("Окно", "Window"))
        winMenu.addItem(withTitle: eng.tr("Свернуть", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let closeItem = NSMenuItem(title: eng.tr("Закрыть и выйти", "Close & Quit"), action: #selector(quitApp), keyEquivalent: "w")
        closeItem.target = self
        winMenu.addItem(closeItem)
        winMenuItem.submenu = winMenu

        NSApp.mainMenu = mainMenu
    }

    private func idealSize(for mode: MeterLayoutMode, drawer: Bool, simple: Bool) -> NSSize {
        if simple {
            return NSSize(width: 825, height: 470)
        }
        let baseH: CGFloat = mode == .bar ? 215 : 412
        let extra: CGFloat = drawer ? 178 : 0
        let w: CGFloat = 1140
        return NSSize(width: w, height: baseH + extra)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.appearance = NSAppearance(named: .darkAqua)
        setupMainMenu()
        let isShotBar    = CommandLine.arguments.contains("--screenshot")
        let isShotQuad   = CommandLine.arguments.contains("--screenshot-quad")
        let isShotVoice  = CommandLine.arguments.contains("--screenshot-voice")
        let isShotSimple = CommandLine.arguments.contains("--screenshot-simple")

        let defaultFrame: NSRect
        if isShotSimple {
            defaultFrame = NSRect(x: 100, y: 100, width: 825, height: 470)
        } else if isShotBar {
            defaultFrame = NSRect(x: 100, y: 100, width: 1140, height: 225)
        } else if isShotQuad || isShotVoice {
            defaultFrame = NSRect(x: 100, y: 100, width: 1140, height: 595)
        } else if eng.simplePreCallMode, let scr = NSScreen.main?.visibleFrame {
            let sz = idealSize(for: eng.layoutMode, drawer: eng.showRodeDrawer, simple: true)
            let cx = eng.savedWindowFrame?.midX ?? scr.midX
            let cy = eng.savedWindowFrame?.midY ?? scr.midY
            let ox = max(scr.minX + 16, min(scr.maxX - sz.width - 16, cx - sz.width * 0.5))
            let oy = max(scr.minY + 16, min(scr.maxY - sz.height - 16, cy - sz.height * 0.5))
            defaultFrame = NSRect(x: ox, y: oy, width: sz.width, height: sz.height)
        } else if let saved = eng.savedWindowFrame,
                  NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            let minW = max(1130, saved.width)
            defaultFrame = NSRect(x: saved.origin.x, y: saved.origin.y, width: minW, height: saved.height)
        } else if let scr = NSScreen.main?.visibleFrame {
            let sz = idealSize(for: eng.layoutMode, drawer: eng.showRodeDrawer, simple: eng.simplePreCallMode)
            let w = min(sz.width, scr.width - 36); let h = min(sz.height, scr.height - 60)
            defaultFrame = NSRect(x: scr.midX - w / 2, y: scr.midY - h / 2, width: w, height: h)
        } else {
            defaultFrame = NSRect(x: 100, y: 100, width: 780, height: 420)
        }

        window = FloatingMetersPanel(contentRect: defaultFrame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.delegate = self
        window.title = "Mr. Audio Meters — Перед звонком (RØDE NT1)"
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = false
        window.isMovableByWindowBackground = false
        window.minSize = NSSize(width: 720, height: 195)
        window.maxSize = NSSize(width: 2400, height: 1100)
        window.backgroundColor = NSColor(calibratedRed: 0.045, green: 0.050, blue: 0.068, alpha: 1.0)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.worksWhenModal = true
        window.alphaValue = CGFloat(eng.windowOpacity)
        let hosting = NSHostingView(rootView: AudioMetersView(eng: eng))
        hosting.sizingOptions = []
        window.contentView = hosting
        eng.isWindowVisible = { [weak self] in self?.window?.occlusionState.contains(.visible) ?? true }

        eng.onAlwaysOnTopChanged = { [weak self] enabled in self?.applyAlwaysOnTop(enabled) }
        eng.onOpacityChanged = { [weak self] val in self?.window?.alphaValue = CGFloat(val) }
        eng.onLayoutChanged = { [weak self] mode, drawer in self?.animateResize(mode: mode, drawer: drawer) }
        eng.onSimpleModeChanged = { [weak self] _ in
            guard let self = self else { return }
            self.animateResize(mode: self.eng.layoutMode, drawer: self.eng.showRodeDrawer)
        }
        eng.onMuteStateChanged = { [weak self] muted in self?.updateMenuBarMuteIcon(muted) }
        eng.onNotchHudChanged = { [weak self] enabled in self?.applyNotchHud(enabled) }
        eng.onHideMainWindowToNotch = { [weak self] in self?.collapseMainWindowToNotch() }
        eng.onMenuBarMeterTick = { [weak self] in self?.refreshLiveMenuBarGraphic() }
        applyAlwaysOnTop(eng.alwaysOnTop)

        if isShotBar || isShotQuad || isShotVoice || isShotSimple {
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let win = self?.window, let content = win.contentView else { NSApp.terminate(nil); return }
                let targetView = content.superview ?? content
                targetView.layoutSubtreeIfNeeded()
                if let rep = targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds) {
                    targetView.cacheDisplay(in: targetView.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        let fname = isShotSimple ? "audio_meters_simple.png" : (isShotVoice ? "audio_meters_voice.png" : (isShotQuad ? "audio_meters_quad.png" : "audio_meters_bar.png"))
                        try? png.write(to: URL(fileURLWithPath: "\(NSHomeDirectory())/Desktop/PixelProCam/assets/screenshots/\(fname)"))
                    }
                }
                NSApp.terminate(nil)
            }
            return
        }

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        setupMenuBar()
        applyNotchHud(eng.notchHudEnabled)
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.eng.notchHudEnabled else { return }
            self.applyNotchHud(true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            self?.eng.startAfterWindowReady()
        }
    }

    func applyNotchHud(_ enabled: Bool) {
        if !enabled {
            notchPanel?.orderOut(nil)
            notchPanel = nil
            if hiddenToNotchOnly { showWin() }
            return
        }
        let targetScreen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let scr = targetScreen else { return }
        let safeTop = scr.safeAreaInsets.top
        let hasNotch = safeTop > 0
        let leftWing: CGFloat = 104
        let rightWing: CGFloat = 96
        let notchGap: CGFloat
        let panelW: CGFloat
        let panelH: CGFloat
        let originX: CGFloat
        let originY: CGFloat

        if hasNotch {
            let nLeft  = scr.auxiliaryTopLeftArea?.maxX ?? (scr.frame.midX - 92.5)
            let nRight = scr.auxiliaryTopRightArea?.minX ?? (scr.frame.midX + 92.5)
            notchGap = max(140, nRight - nLeft)
            let ear: CGFloat = 10
            panelW = ear + leftWing + notchGap + rightWing + ear
            panelH = max(32, safeTop) + 2
            let centerX = (nLeft + nRight) * 0.5
            originX = centerX - panelW * 0.5
            originY = scr.frame.maxY - panelH
        } else {
            notchGap = 0
            panelW = 190
            panelH = 28
            originX = scr.frame.midX - panelW * 0.5
            originY = scr.visibleFrame.maxY - panelH - 4
        }

        let rect = NSRect(x: originX, y: originY, width: panelW, height: panelH)
        let panel: NotchVoiceIslandPanel
        if let existing = notchPanel {
            panel = existing
            panel.setFrame(rect, display: true)
        } else {
            panel = NotchVoiceIslandPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 2)
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            panel.sharingType = .none // 100% invisible on Zoom / Google Meet screen shares!
            notchPanel = panel
        }

        let root = NotchVoiceIslandView(
            eng: eng,
            stream: eng.stream,
            hasHardwareNotch: hasNotch,
            notchGapWidth: notchGap,
            leftWingWidth: leftWing,
            rightWingWidth: rightWing,
            onToggleWindow: { [weak self] in self?.toggleMainWindowFromNotch() }
        )
        let hv = NSHostingView(rootView: root)
        hv.sizingOptions = []
        panel.contentView = hv
        panel.orderFrontRegardless()
        AudioLogger.shared.log("NOTCH", "Dynamic Island Autopilot HUD active at \(NSStringFromRect(rect)) (hasNotch=\(hasNotch))")
    }

    func collapseMainWindowToNotch() {
        hiddenToNotchOnly = true
        window.orderOut(nil)
    }

    func toggleMainWindowFromNotch() {
        if window.isVisible && NSApp.isActive {
            collapseMainWindowToNotch()
        } else {
            showWin()
        }
    }

    func animateResize(mode: MeterLayoutMode, drawer: Bool) {
        guard let win = window, let scr = NSScreen.main?.visibleFrame else { return }
        let cur = win.frame; let target = idealSize(for: mode, drawer: drawer, simple: eng.simplePreCallMode)
        let newW = min(target.width, scr.width - 32); let newH = min(target.height, scr.height - 40)
        let newX = max(scr.minX + 10, min(scr.maxX - newW - 10, cur.midX - newW / 2))
        let newY = max(scr.minY + 10, min(scr.maxY - newH - 10, cur.maxY - newH))
        win.setFrame(NSRect(x: newX, y: newY, width: newW, height: newH), display: true, animate: true)
    }

    func applyAlwaysOnTop(_ enabled: Bool) {
        guard let panel = window else { return }
        if enabled {
            panel.styleMask.insert(.nonactivatingPanel)
            panel.isFloatingPanel = true; panel.hidesOnDeactivate = false
            panel.level = .statusBar; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.orderFrontRegardless()
        } else {
            panel.styleMask.remove(.nonactivatingPanel)
            panel.isFloatingPanel = false; panel.level = .normal; panel.collectionBehavior = [.fullScreenAuxiliary]
        }
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateMenuBarMuteIcon(eng.isGlobalMuted)
        let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu
    }

    func updateMenuBarMuteIcon(_ muted: Bool) {
        refreshLiveMenuBarGraphic()
    }

    func refreshLiveMenuBarGraphic() {
        guard let btn = statusItem?.button else { return }
        if eng.isGlobalMuted {
            btn.image = NSImage(systemSymbolName: "mic.slash.fill", accessibilityDescription: "MUTED")
            btn.imagePosition = .imageLeading
            btn.attributedTitle = NSAttributedString(string: " MUTED", attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.boldSystemFont(ofSize: 11.5)])
            return
        }
        btn.attributedTitle = NSAttributedString(string: "")
        btn.imagePosition = .imageOnly
        let bars = eng.stream.notchBars
        let gateOpen = eng.isGateOpen
        let img = NSImage(size: NSSize(width: 30, height: 16), flipped: false) { _ in
            let dotCol = gateOpen ? NSColor.systemGreen : NSColor.systemGray
            dotCol.setFill()
            NSBezierPath(ovalIn: NSRect(x: 1, y: 5.5, width: 5, height: 5)).fill()

            let idxMap = [0, 2, 3, 5, 7]
            let cols: [NSColor] = [
                NSColor(calibratedRed: 1.00, green: 0.68, blue: 0.22, alpha: 1),
                NSColor(calibratedRed: 0.32, green: 0.96, blue: 0.68, alpha: 1),
                NSColor(calibratedRed: 0.25, green: 0.90, blue: 1.00, alpha: 1),
                NSColor(calibratedRed: 0.45, green: 0.66, blue: 1.00, alpha: 1),
                NSColor(calibratedRed: 0.82, green: 0.48, blue: 1.00, alpha: 1)
            ]
            for i in 0..<5 {
                let amp = CGFloat(bars[idxMap[i]])
                let bh = max(2.5, min(14.0, amp * 14.0))
                let bx = 8.5 + CGFloat(i) * 4.2
                cols[i].setFill()
                NSBezierPath(roundedRect: NSRect(x: bx, y: 8.0 - bh * 0.5, width: 2.6, height: bh), xRadius: 1.3, yRadius: 1.3).fill()
            }
            return true
        }
        img.isTemplate = false
        btn.image = img
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let showItem = NSMenuItem(title: eng.tr("Открыть Mr. Audio Meters", "Show Mr. Audio Meters"), action: #selector(showWin), keyEquivalent: "")
        showItem.target = self; menu.addItem(showItem)

        let muteItem = NSMenuItem(title: eng.isGlobalMuted ? eng.tr("🎙 Включить микрофон (⌘⇧M)", "🎙 Unmute Mic (⌘⇧M)") : eng.tr("🔇 Выключить микрофон (⌘⇧M)", "🔇 Mute Mic (⌘⇧M)"), action: #selector(doMute), keyEquivalent: "")
        muteItem.target = self; menu.addItem(muteItem)

        let apItem = NSMenuItem(title: eng.tr("🤖 Живой Автопилот (Дистанция + Улица)", "🤖 Live Autopilot (Distance + Street)"), action: #selector(doAutopilot), keyEquivalent: "")
        apItem.target = self; apItem.state = eng.liveAutopilotEnabled ? .on : .off; menu.addItem(apItem)

        let rnItem = NSMenuItem(title: eng.tr("🚧 OBS AI RNNoise (Перфоратор)", "🚧 OBS AI RNNoise"), action: #selector(doRnnoise), keyEquivalent: "")
        rnItem.target = self; rnItem.state = eng.obsRnnoiseEnabled ? .on : .off; menu.addItem(rnItem)

        menu.addItem(NSMenuItem.separator())
        let preCallItem = NSMenuItem(title: eng.tr("🪄 ① Подготовить голос к звонку (7с)", "🪄 ① Pre-Call Auto-Setup (7s)"), action: #selector(runPreCallSetup), keyEquivalent: "")
        preCallItem.target = self; menu.addItem(preCallItem)
        let scanItem = NSMenuItem(title: eng.tr("⚡ Авто-подбор по шуму (5с)", "⚡ 5s Room Noise Auto-Scan"), action: #selector(runNoiseScan), keyEquivalent: "")
        scanItem.target = self; menu.addItem(scanItem)
        let clapItem = NSMenuItem(title: eng.tr("👏 Тест эха комнаты (RT60)", "👏 Clap Echo Test (RT60)"), action: #selector(runClapTest), keyEquivalent: "")
        clapItem.target = self; menu.addItem(clapItem)
        let vcItem = NSMenuItem(title: eng.tr("🎧 Проверка голоса 5с → наушники", "🎧 5s Voice Check Playback"), action: #selector(runVoiceCheck), keyEquivalent: "")
        vcItem.target = self; menu.addItem(vcItem)

        menu.addItem(NSMenuItem.separator())
        let rmHdr = NSMenuItem(title: eng.tr("🏠 Помещения", "🏠 Room Profiles"), action: nil, keyEquivalent: ""); rmHdr.isEnabled = false; menu.addItem(rmHdr)
        for p in eng.allProfiles {
            let item = NSMenuItem(title: (eng.activeProfileId == p.id ? "✓ " : "   ") + p.name, action: #selector(pickProfile(_:)), keyEquivalent: "")
            item.representedObject = p.id; item.target = self; menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())
        let micHdr = NSMenuItem(title: eng.tr("🎙 Пресеты микрофона (RØDE)", "🎙 Mic Voice Presets"), action: nil, keyEquivalent: ""); micHdr.isEnabled = false; menu.addItem(micHdr)
        for mp in eng.allMicPresets {
            let item = NSMenuItem(title: (eng.activeMicPresetId == mp.id ? "✓ " : "   ") + mp.name, action: #selector(pickMicPreset(_:)), keyEquivalent: "")
            item.representedObject = mp.id; item.target = self; menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())
        let notchItem = NSMenuItem(title: eng.tr("🏝 Волна голоса в чёлке MacBook (Dynamic Island)", "🏝 Notch Dynamic Island Voice Wave"), action: #selector(toggleNotch), keyEquivalent: "")
        notchItem.target = self; notchItem.state = eng.notchHudEnabled ? .on : .off; menu.addItem(notchItem)

        let pinItem = NSMenuItem(title: eng.tr("📌 Поверх всех окон (Full-Screen)", "📌 Always on Top"), action: #selector(togglePin), keyEquivalent: "")
        pinItem.target = self; pinItem.state = eng.alwaysOnTop ? .on : .off; menu.addItem(pinItem)

        let loginItem = NSMenuItem(title: eng.tr("🚀 Запускать при входе в macOS", "🚀 Launch at Login"), action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self; loginItem.state = LaunchAgentManager.isEnabled ? .on : .off; menu.addItem(loginItem)

        menu.addItem(NSMenuItem.separator())
        let quitItem = NSMenuItem(title: eng.tr("🚪 Выйти", "🚪 Quit"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self; menu.addItem(quitItem)
    }

    func windowDidMove(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        eng.savedWindowFrame = window.frame; eng.scheduleSaveConfig()
    }
    func windowDidResize(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window else { return }
        eng.savedWindowFrame = window.frame; eng.scheduleSaveConfig()
    }
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === window, !hiddenToNotchOnly else { return }
        AudioLogger.shared.log("APP", "Main studio window closed by user — quitting")
        quitApp()
    }

    private func performFastCleanup() {
        guard !isTerminating else { return }
        isTerminating = true
        if let win = window { eng.savedWindowFrame = win.frame }
        notchPanel?.orderOut(nil)
        notchPanel = nil
        if let si = statusItem {
            NSStatusBar.system.removeStatusItem(si)
            statusItem = nil
        }
        eng.ensureUnmutedOnExit()
        eng.saveConfigNow()
        eng.stopEngine()
    }

    func applicationWillTerminate(_ notification: Notification) {
        performFastCleanup()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWin()
        return true
    }

    // IMPORTANT: Main studio window is an NSPanel (for full-screen overlay support), which AppKit
    // excludes from its regular NSWindow count. Returning true here would make AppKit terminate the
    // app whenever any transient _NSPopoverWindow closes! Explicit main-window close is handled in windowWillClose.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    @objc func showWin()       { hiddenToNotchOnly = false; window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true) }
    @objc func toggleNotch()   { eng.toggleNotchHud() }
    @objc func doMute()        { eng.toggleGlobalMute() }
    @objc func doAutopilot()   { eng.toggleLiveAutopilot() }
    @objc func doRnnoise()     { eng.toggleObsRnnoise() }
    @objc func runPreCallSetup() { showWin(); eng.startSmartPreCallSetup() }
    @objc func runNoiseScan()  { showWin(); eng.startNoiseAutoScan(fullWithVoice: false) }
    @objc func runClapTest()   { showWin(); eng.startClapEchoTest() }
    @objc func runVoiceCheck() { showWin(); eng.toggleVoiceCheck() }
    @objc func pickProfile(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, let p = eng.allProfiles.first(where: { $0.id == id }) { eng.applyRoomProfile(p) }
    }
    @objc func pickMicPreset(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String, let mp = eng.allMicPresets.first(where: { $0.id == id }) { eng.applyMicVoicePreset(mp) }
    }
    @objc func togglePin()   { eng.setAlwaysOnTop(!eng.alwaysOnTop) }
    @objc func toggleLogin() { LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled) }
    @objc func quitApp() {
        performFastCleanup()
        NSApp.terminate(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { exit(0) }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = MetersAppDelegate()
app.delegate = delegate
app.run()
