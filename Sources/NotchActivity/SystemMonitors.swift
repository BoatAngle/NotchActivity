import AppKit
import CoreAudio
import IOKit.ps
import SwiftUI

// MARK: - Power (charging + low battery)

struct PowerSnapshot: Equatable {
    var hasBattery = false
    var percent = 100
    var onAC = true
    var charging = false
}

@MainActor @Observable
final class PowerMonitor {
    private(set) var state = PowerSnapshot()
    @ObservationIgnored var onChange: ((PowerSnapshot, PowerSnapshot) -> Void)?
    @ObservationIgnored private var source: CFRunLoopSource?

    var symbol: String {
        if state.onAC { return "battery.100percent.bolt" }
        switch state.percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    var tint: Color {
        if state.onAC { return .green }
        return state.percent <= 20 ? .red : .white
    }

    func start() {
        state = Self.read()
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.refresh() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
            source = src
        }
    }

    func refresh() {
        let old = state
        let new = Self.read()
        guard new != old else { return }
        state = new
        onChange?(old, new)
    }

    nonisolated static func read() -> PowerSnapshot {
        var snap = PowerSnapshot()
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return snap }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any],
                  (desc["Type"] as? String) == "InternalBattery" else { continue }
            snap.hasBattery = true
            let cur = desc["Current Capacity"] as? Int ?? 0
            let max = desc["Max Capacity"] as? Int ?? 100
            snap.percent = max > 0 ? Int((Double(cur) / Double(max) * 100).rounded()) : cur
            snap.onAC = (desc["Power Source State"] as? String) == "AC Power"
            snap.charging = desc["Is Charging"] as? Bool ?? false
        }
        return snap
    }
}

// MARK: - Audio output (AirPods / headphones connecting, Silent Mode)

struct OutputDevice: Equatable {
    var id: AudioObjectID = 0
    var name = "Speakers"
    var symbol = "speaker.wave.2.fill"
    var isExternal = false
}

@MainActor @Observable
final class AudioMonitor {
    private(set) var device = OutputDevice()
    private(set) var muted = false
    @ObservationIgnored var onDeviceChange: ((OutputDevice) -> Void)?
    @ObservationIgnored var onMuteChange: ((Bool) -> Void)?
    @ObservationIgnored private var muteListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var muteListenerDevice: AudioObjectID = 0

    func start() {
        device = Self.currentDevice()
        muted = Self.isMuted(device.id)
        listenForMute(on: device.id)

        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.defaultDeviceChanged() }
        }
    }

    private func defaultDeviceChanged() {
        let new = Self.currentDevice()
        guard new.id != device.id else { return }
        device = new
        muted = Self.isMuted(new.id)   // a new device brings its own mute state: not a "Silent Mode" event
        listenForMute(on: new.id)
        onDeviceChange?(new)
    }

    private func listenForMute(on id: AudioObjectID) {
        var addr = Self.muteAddress
        if let old = muteListener {
            AudioObjectRemovePropertyListenerBlock(muteListenerDevice, &addr, .main, old)
            muteListener = nil
        }
        guard id != 0, AudioObjectHasProperty(id, &addr) else { return }
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let m = Self.isMuted(self.device.id)
                guard m != self.muted else { return }
                self.muted = m
                self.onMuteChange?(m)
            }
        }
        if AudioObjectAddPropertyListenerBlock(id, &addr, .main, block) == noErr {
            muteListener = block
            muteListenerDevice = id
        }
    }

    // MARK: CoreAudio reads

    nonisolated static let muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    nonisolated static func isMuted(_ id: AudioObjectID) -> Bool {
        var addr = muteAddress
        guard id != 0, AudioObjectHasProperty(id, &addr) else { return false }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr && value != 0
    }

    nonisolated static func currentDevice() -> OutputDevice {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var id: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr,
              id != 0 else { return OutputDevice() }

        var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
        var cfName: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let name = withUnsafeMutablePointer(to: &cfName) { ptr -> String in
            guard AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, ptr) == noErr,
                  let v = ptr.pointee else { return "Speakers" }
            return v.takeRetainedValue() as String
        }

        var tAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
        var transport: UInt32 = 0
        var tSize = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioObjectGetPropertyData(id, &tAddr, 0, nil, &tSize, &transport)

        let lower = name.lowercased()
        let symbol: String
        var external = true
        if lower.contains("airpods max") { symbol = "airpods.max" }
        else if lower.contains("airpods pro") { symbol = "airpods.pro" }
        else if lower.contains("airpods") { symbol = "airpods" }
        else if lower.contains("beats") { symbol = "beats.headphones" }
        else {
            switch transport {
            case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: symbol = "headphones"
            case kAudioDeviceTransportTypeAirPlay: symbol = "airplayaudio"
            case kAudioDeviceTransportTypeUSB: symbol = "hifispeaker.fill"
            case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: symbol = "tv"
            default:
                symbol = "laptopcomputer"
                external = false
            }
        }
        return OutputDevice(id: id, name: name, symbol: symbol, isExternal: external)
    }
}

// MARK: - Screen lock

/// Reports when the Mac is unlocked (Touch ID, Apple Watch, or password).
@MainActor
final class ScreenLockMonitor {
    var onUnlock: (() -> Void)?
    private var observer: NSObjectProtocol?

    func start() {
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onUnlock?() }
        }
    }
}

// MARK: - Dictation

/// Notices macOS dictation, which silences other audio without the player pausing: Music keeps
/// reporting "playing" the whole time, so without this the waveform keeps moving.
///
/// Nothing tells other apps that dictation is on, and the microphone doesn't show as in use.
/// What can be seen is the speech service (`com.apple.CoreSpeech`) playing its start and stop
/// chimes, about 2.5 s each. Recorded 2026-11-21 over four sessions: a start chime, the dictation,
/// a stop chime; switching it on and straight off again merges both chimes into one ~4 s sound.
/// So the first chime starts a session, the next one ends it, a long chime does both, and a
/// session never lasts more than a minute without a chime, so a missed one can't stick.
@MainActor @Observable
final class DictationMonitor {
    private(set) var active = false

    /// The speech service's audio clients. CoreAudio announces clients coming and going, but
    /// not their sound starting or stopping (checked 2026-11-21: no per-client notification
    /// fires), so the chimes are polled four times a second. That's one or two property reads.
    @ObservationIgnored private var speechClients: [AudioObjectID] = []
    @ObservationIgnored private var listListener: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var chiming = false
    @ObservationIgnored private var chimeStarted: Date?
    @ObservationIgnored private var sessionChime: Date?
    @ObservationIgnored private var timeout: DispatchWorkItem?

    nonisolated static let speechService = "com.apple.CoreSpeech"
    static let longestSession: TimeInterval = 60
    /// Longer than one chime: a start and a stop chime played back to back.
    static let mergedChime: TimeInterval = 3.2

    func start() {
        var addr = AudioClients.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.rescan() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main, block) == noErr {
            listListener = block
        }
        rescan()
        chiming = speechClients.contains(where: AudioClients.isPlayingSound)   // a chime already under way doesn't count
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.soundChanged() }
        }
        t.tolerance = 0.05
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    private func rescan() {
        speechClients = AudioClients.processObjects().filter { AudioClients.bundleID(of: $0) == Self.speechService }
    }

    private func soundChanged() {
        guard !speechClients.isEmpty || chiming else { return }
        let playing = speechClients.contains(where: AudioClients.isPlayingSound)
        guard playing != chiming else { return }
        chiming = playing
        let now = Date()
        if playing {
            if active { end() } else { begin(now) }
            chimeStarted = now
        } else if active, let started = chimeStarted, started == sessionChime,
                  now.timeIntervalSince(started) > Self.mergedChime {
            end()
        }
    }

    private func begin(_ now: Date) {
        islandLog.notice("Dictation started (speech chime)")
        active = true
        sessionChime = now
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.end() } }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.longestSession, execute: work)
    }

    private func end() {
        if active { islandLog.notice("Dictation ended") }
        active = false
        sessionChime = nil
        timeout?.cancel()
        timeout = nil
    }
}

// MARK: - Which apps are making sound

/// CoreAudio's list of apps using audio. Reading it needs no permission.
enum AudioClients {
    /// Safari and other WebKit apps play through this shared process, not their own.
    private static let webKitAudio = "com.apple.WebKit.GPU"

    /// Whether an app, or a helper process playing on its behalf, is sending out sound now.
    static func isPlayingSound(app: String) -> Bool {
        processObjects().contains { client in
            guard isPlayingSound(client), let id = bundleID(of: client) else { return false }
            return id == app || id.hasPrefix(app + ".")
                || (id == webKitAudio && !ScriptBridge.players.contains(app))
        }
    }

    static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func bundleID(of id: AudioObjectID) -> String? {
        var addr = address(kAudioProcessPropertyBundleID)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        return withUnsafeMutablePointer(to: &value) { ptr -> String? in
            guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr) == noErr, let v = ptr.pointee else { return nil }
            return v.takeRetainedValue() as String
        }
    }

    static func isPlayingSound(_ id: AudioObjectID) -> Bool {
        var addr = address(kAudioProcessPropertyIsRunningOutput)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr && value != 0
    }
}
