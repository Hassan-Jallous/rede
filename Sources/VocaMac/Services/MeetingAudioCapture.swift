// MeetingAudioCapture.swift
// VocaMac
//
// Core Audio sources for a meeting: the microphone through a device I/O
// callback, and the other participants through a process tap (macOS 14.2+).
// The callbacks only copy into a `MeetingAudioRing`; no allocation, disk
// I/O or locking that could wait happens on the real-time thread.

import AudioToolbox
import CoreAudio
import Foundation

enum MeetingCaptureError: LocalizedError, Equatable {
    case unsupported
    case noMicrophone
    case coreAudio(String, OSStatus)
    case unsupportedFormat

    var errorDescription: String? {
        switch self {
        case .unsupported: return "Meetings brauchen macOS 14.2 oder neuer."
        case .noMicrophone: return "Kein Mikrofon gefunden."
        case .coreAudio(let action, let status): return "\(action) ist fehlgeschlagen (Core Audio \(status))."
        case .unsupportedFormat: return "Das Audioformat wird nicht unterstützt."
        }
    }
}

/// One running Core Audio source feeding a ring.
@MainActor
final class MeetingAudioSource {
    let ring: MeetingAudioRing
    private(set) var sampleRate: Double = 48_000

    /// The rate the device runs at now. AirPods change it when a call opens
    /// their microphone.
    var currentRate: Double? {
        let device = aggregateID != AudioObjectID(kAudioObjectUnknown) ? aggregateID : deviceID
        guard isRunning, device != AudioObjectID(kAudioObjectUnknown),
              let rate = try? Self.streamFormat(of: device).mSampleRate, rate > 0 else { return nil }
        return rate
    }
    private var deviceID = AudioObjectID(kAudioObjectUnknown)
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let queue: DispatchQueue

    /// Ring capacity: this many seconds at 48 kHz, so the writer can stall
    /// for that long before audio is lost. Fixed memory per source.
    static let bufferSeconds = 10

    init(label: String) {
        ring = MeetingAudioRing(capacity: 48_000 * Self.bufferSeconds)
        queue = DispatchQueue(label: "com.vocamac.meeting.\(label)", qos: .userInteractive)
    }

    var isRunning: Bool { ioProcID != nil }

    // MARK: - Microphone

    /// Starts the microphone with the given Core Audio device.
    func startMicrophone(deviceID: AudioDeviceID) throws {
        let format = try Self.streamFormat(of: deviceID)
        try attach(to: deviceID, format: format, action: "Das Mikrofon zu starten")
        self.deviceID = deviceID
    }

    // MARK: - Process tap

    /// Starts a tap on `processes`, or on everything except `excluding`
    /// when `processes` is nil (system-wide).
    func startTap(processes: [AudioObjectID]?, excluding: [AudioObjectID]) throws {
        guard #available(macOS 14.2, *) else { throw MeetingCaptureError.unsupported }
        let tap: CATapDescription
        if let processes, !processes.isEmpty {
            tap = CATapDescription(stereoMixdownOfProcesses: processes)
        } else {
            tap = CATapDescription(stereoGlobalTapButExcludeProcesses: excluding)
        }
        tap.name = "VocaMac Meeting"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted

        var newTap = AudioObjectID(kAudioObjectUnknown)
        var status = AudioHardwareCreateProcessTap(tap, &newTap)
        guard status == noErr else { throw MeetingCaptureError.coreAudio("Den Systemton abzugreifen", status) }
        tapID = newTap

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "VocaMac Meeting",
            kAudioAggregateDeviceUIDKey: "com.vocamac.meeting.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tap.uuid.uuidString,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        var aggregate = AudioObjectID(kAudioObjectUnknown)
        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else {
            stop()
            throw MeetingCaptureError.coreAudio("Das Aufnahmegerät anzulegen", status)
        }
        aggregateID = aggregate
        do {
            let format = try Self.streamFormat(of: aggregate)
            try attach(to: aggregate, format: format, action: "Den Systemton aufzunehmen")
        } catch {
            stop()
            throw error
        }
    }

    // MARK: - Shared

    private func attach(to device: AudioObjectID, format: AudioStreamBasicDescription, action: String) throws {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { throw MeetingCaptureError.unsupportedFormat }
        sampleRate = format.mSampleRate > 0 ? format.mSampleRate : 48_000
        var proc: AudioDeviceIOProcID?
        var status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, queue, Self.ioBlock(ring: ring, format: format))
        guard status == noErr, let proc else { throw MeetingCaptureError.coreAudio(action, status) }
        ioProcID = proc
        status = AudioDeviceStart(device, proc)
        guard status == noErr else {
            AudioDeviceDestroyIOProcID(device, proc)
            ioProcID = nil
            throw MeetingCaptureError.coreAudio(action, status)
        }
        if aggregateID == AudioObjectID(kAudioObjectUnknown) { deviceID = device }
    }

    /// The real-time callback: a copy into the ring that never waits. Built
    /// outside the main actor so the closure carries no actor isolation.
    nonisolated private static func ioBlock(ring: MeetingAudioRing, format: AudioStreamBasicDescription) -> AudioDeviceIOBlock {
        { _, input, inputTime, _, _ in
            ring.write(input, format: format, hostTime: inputTime.pointee.mHostTime)
        }
    }

    func stop() {
        let device = aggregateID != AudioObjectID(kAudioObjectUnknown) ? aggregateID : deviceID
        if device != AudioObjectID(kAudioObjectUnknown), let ioProcID {
            AudioDeviceStop(device, ioProcID)
            AudioDeviceDestroyIOProcID(device, ioProcID)
        }
        ioProcID = nil
        if aggregateID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if tapID != AudioObjectID(kAudioObjectUnknown) {
            if #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        deviceID = AudioObjectID(kAudioObjectUnknown)
    }

    static func streamFormat(of device: AudioObjectID) throws -> AudioStreamBasicDescription {
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &format)
        guard status == noErr else { throw MeetingCaptureError.coreAudio("Das Audioformat zu lesen", status) }
        return format
    }
}

// MARK: - Backend

/// The real sources: the chosen microphone and a process tap.
@MainActor
final class CoreAudioMeetingBackend: MeetingCaptureBackend {
    private var microphone: MeetingAudioSource?
    private var tap: MeetingAudioSource?

    func start(scope: MeetingCaptureScope, microphone device: AudioDevice?) throws -> MeetingCaptureStreams {
        guard #available(macOS 14.2, *) else { throw MeetingCaptureError.unsupported }
        stop()
        var streams = MeetingCaptureStreams()

        // The other participants first: an app-only tap must not quietly
        // widen to the whole Mac.
        let tap = MeetingAudioSource(label: "remote")
        switch scope {
        case .app(let name, let bundleID):
            let objects = MeetingCallDetector.processObjects(for: bundleID, among: MeetingCallDetector.audioProcesses())
            guard !objects.isEmpty else {
                throw MeetingCaptureStartError.appNotPlaying(name)
            }
            try tap.startTap(processes: objects, excluding: [])
        case .systemWide:
            try tap.startTap(processes: nil, excluding: MeetingCallDetector.ownProcessObject().map { [$0] } ?? [])
        }
        self.tap = tap
        streams.remote = .init(ring: tap.ring, sampleRate: tap.sampleRate)

        let microphone = MeetingAudioSource(label: "local")
        if let device, let deviceID = MeetingMicrophone.deviceID(forUID: device.id) {
            do {
                try microphone.startMicrophone(deviceID: deviceID)
                self.microphone = microphone
                streams.local = .init(ring: microphone.ring, sampleRate: microphone.sampleRate)
                streams.microphoneName = device.name
            } catch {
                streams.localIssue = "Das Mikrofon ließ sich nicht starten. Aufgenommen wird nur das Gegenüber."
                VocaLogger.warning(.audioEngine, "Meeting microphone did not start")
            }
        } else {
            streams.localIssue = "Kein Mikrofon gefunden. Aufgenommen wird nur das Gegenüber."
        }
        return streams
    }

    /// The new device starts before the old one stops, so a device that
    /// refuses to start costs nothing.
    func switchMicrophone(to device: AudioDevice) -> MeetingCaptureStreams.Stream? {
        guard let deviceID = MeetingMicrophone.deviceID(forUID: device.id) else { return nil }
        let next = MeetingAudioSource(label: "local")
        do { try next.startMicrophone(deviceID: deviceID) } catch { return nil }
        microphone?.stop()
        microphone = next
        return .init(ring: next.ring, sampleRate: next.sampleRate)
    }

    func currentStreams() -> [MeetingSpeaker: MeetingCaptureStreams.Stream] {
        var streams: [MeetingSpeaker: MeetingCaptureStreams.Stream] = [:]
        if let microphone, let rate = microphone.currentRate { streams[.local] = .init(ring: microphone.ring, sampleRate: rate) }
        if let tap, let rate = tap.currentRate { streams[.remote] = .init(ring: tap.ring, sampleRate: rate) }
        return streams
    }

    func stop() {
        microphone?.stop()
        tap?.stop()
        microphone = nil
        tap = nil
    }
}

enum MeetingCaptureStartError: LocalizedError, Equatable {
    case appNotPlaying(String)
    case dictationActive

    var errorDescription: String? {
        switch self {
        case .appNotPlaying(let name):
            return "\(name) gibt gerade keinen Ton aus. Starte zuerst den Anruf oder wähle „Gesamter Systemton“."
        case .dictationActive:
            return "Beende zuerst das laufende Diktat."
        }
    }
}

// MARK: - Microphone choice

enum MeetingMicrophone {
    /// The microphone a meeting records: the one picked for this meeting while
    /// it is connected, else the system default. That is what the call itself
    /// uses, and macOS moves it to AirPods as they connect. The dictation
    /// microphone has no say: it is often fixed to the built-in one.
    /// With the lid closed the built-in microphone hears nothing, so another
    /// device wins when there is one.
    static func choose(among devices: [AudioDevice], pickedID: String?, lidClosed: Bool = false) -> AudioDevice? {
        let usable = lidClosed && devices.contains(where: { !$0.isBuiltIn }) ? devices.filter { !$0.isBuiltIn } : devices
        if let pickedID, let picked = devices.first(where: { $0.id == pickedID }) { return picked }
        return usable.first(where: \.isDefault) ?? usable.first(where: \.isBuiltIn) ?? usable.first
    }

    /// The Core Audio device for a device UID.
    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &size, &device
            )
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }
}
