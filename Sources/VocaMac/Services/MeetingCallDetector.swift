// MeetingCallDetector.swift
// VocaMac
//
// Notices a likely call (a meeting app or browser using the microphone) so
// VocaMac can offer to record it. It never starts a recording itself.

import AppKit
import CoreAudio
import Foundation

/// One process Core Audio knows about.
struct MeetingAudioProcess: Equatable, Sendable {
    var objectID: AudioObjectID
    var pid: pid_t
    var bundleID: String
    var isRunningInput: Bool
    var isRunningOutput: Bool
}

/// An app that looks like it is in a call.
struct MeetingCallCandidate: Equatable, Sendable {
    var appName: String
    /// The app's main bundle ID; helper processes share it as a prefix.
    var bundleID: String
    var isBrowser: Bool
}

enum MeetingCallDetector {
    /// Main bundle ID → display name of dedicated meeting apps.
    static let meetingApps: [String: String] = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.teams": "Microsoft Teams",
        "com.apple.FaceTime": "FaceTime",
        "com.cisco.webexmeetingsapp": "Webex",
        "com.webex.meetingmanager": "Webex",
        "Cisco-Systems.Spark": "Webex",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.Discord": "Discord",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "desktop.WhatsApp": "WhatsApp",
        "ru.keepcoder.Telegram": "Telegram",
        "com.skype.skype": "Skype",
        "com.gotomeeting.GoToMeeting": "GoTo Meeting",
        "com.ringcentral.glip": "RingCentral",
        "com.apple.Phone": "Telefon",
    ]

    /// Browsers, for web meetings (Meet, Teams and Zoom in the browser).
    static let browsers: [String: String] = [
        "com.google.Chrome": "Google Chrome",
        "com.apple.Safari": "Safari",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Microsoft Edge",
        "company.thebrowser.Browser": "Arc",
        "com.brave.Browser": "Brave",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.operasoftware.Opera": "Opera",
    ]

    /// The known app a (possibly helper) bundle ID belongs to.
    /// `com.google.Chrome.helper` belongs to Chrome; Safari's audio runs in
    /// `com.apple.WebKit.GPU`, which can't be tied to one browser.
    static func knownApp(for bundleID: String) -> (id: String, name: String, isBrowser: Bool)? {
        for (id, name) in meetingApps where bundleID == id || bundleID.hasPrefix(id + ".") {
            return (id, name, false)
        }
        for (id, name) in browsers where bundleID == id || bundleID.hasPrefix(id + ".") {
            return (id, name, true)
        }
        // A shared WebKit helper cannot be attributed safely to Safari.
        return nil
    }

    /// The likeliest call among the processes using the microphone, with
    /// dedicated meeting apps ahead of browsers. VocaMac's own process is
    /// never a candidate.
    static func likelyCall(among processes: [MeetingAudioProcess], ownBundleID: String?) -> MeetingCallCandidate? {
        let candidates = processes
            .filter { $0.isRunningInput && $0.bundleID != ownBundleID }
            .compactMap { knownApp(for: $0.bundleID) }
        let chosen = candidates.first { !$0.isBrowser } ?? candidates.first
        return chosen.map { MeetingCallCandidate(appName: $0.name, bundleID: $0.id, isBrowser: $0.isBrowser) }
    }

    /// The Core Audio process objects whose audio belongs to `bundleID`
    /// (the app and its helpers), for a tap limited to that app.
    static func processObjects(for bundleID: String, among processes: [MeetingAudioProcess]) -> [AudioObjectID] {
        processes
            .filter { knownApp(for: $0.bundleID)?.id == bundleID || $0.bundleID == bundleID || $0.bundleID.hasPrefix(bundleID + ".") }
            .map(\.objectID)
    }

    /// Meeting apps and browsers that currently have audio processes, so the
    /// start sheet can offer to record just one of them.
    static func recordableApps(among processes: [MeetingAudioProcess]) -> [MeetingCallCandidate] {
        var seen = Set<String>()
        var result: [MeetingCallCandidate] = []
        for process in processes {
            guard let app = knownApp(for: process.bundleID), seen.insert(app.id).inserted else { continue }
            result.append(MeetingCallCandidate(appName: app.name, bundleID: app.id, isBrowser: app.isBrowser))
        }
        return result.sorted { ($0.isBrowser ? 1 : 0, $0.appName) < ($1.isBrowser ? 1 : 0, $1.appName) }
    }

    // MARK: - Core Audio

    /// Every process Core Audio currently tracks (macOS 14.2+).
    static func audioProcesses() -> [MeetingAudioProcess] {
        guard #available(macOS 14.2, *) else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids.compactMap { id in
            guard let bundleID = stringProperty(kAudioProcessPropertyBundleID, of: id), !bundleID.isEmpty else { return nil }
            return MeetingAudioProcess(
                objectID: id,
                pid: pid_t(integerProperty(kAudioProcessPropertyPID, of: id) ?? 0),
                bundleID: bundleID,
                isRunningInput: (integerProperty(kAudioProcessPropertyIsRunningInput, of: id) ?? 0) != 0,
                isRunningOutput: (integerProperty(kAudioProcessPropertyIsRunningOutput, of: id) ?? 0) != 0
            )
        }
    }

    /// VocaMac's own process object, to leave it out of a system-wide tap.
    static func ownProcessObject() -> AudioObjectID? {
        guard #available(macOS 14.2, *) else { return nil }
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address,
            UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object
        )
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    private static func integerProperty(_ selector: AudioObjectPropertySelector, of id: AudioObjectID) -> Int32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Int32 = 0
        var size = UInt32(MemoryLayout<Int32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of id: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}

/// Polls for a likely call while the user has asked to be prompted. Each
/// call prompts once: the same app prompts again only after its microphone
/// was off for two polls.
@MainActor
final class MeetingCallMonitor {
    static let pollSeconds: TimeInterval = 5

    var onLikelyCall: ((MeetingCallCandidate) -> Void)?
    /// No prompt while a meeting is already being recorded.
    var isRecording: () -> Bool = { false }
    private var timer: Timer?
    private var prompted: String?
    private var quietPolls = 0
    private let source: () -> [MeetingAudioProcess]

    init(source: @escaping () -> [MeetingAudioProcess] = { MeetingCallDetector.audioProcesses() }) {
        self.source = source
    }

    var isRunning: Bool { timer != nil }

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: Self.pollSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        prompted = nil
        quietPolls = 0
    }

    /// One check; internal so tests can drive it without a timer.
    func poll() {
        let candidate = MeetingCallDetector.likelyCall(among: source(), ownBundleID: Bundle.main.bundleIdentifier)
        guard let candidate else {
            quietPolls += 1
            if quietPolls >= 2 { prompted = nil }
            return
        }
        quietPolls = 0
        guard !isRecording(), prompted != candidate.bundleID else { return }
        prompted = candidate.bundleID
        onLikelyCall?(candidate)
    }
}
