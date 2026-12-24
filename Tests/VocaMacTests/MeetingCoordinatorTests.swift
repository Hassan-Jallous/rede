// MeetingCoordinatorTests.swift
// VocaMacTests
//
// Start, stop, background jobs, recovery, history and privacy, end to end
// with synthetic rings instead of hardware.

import XCTest
@testable import VocaMac

@MainActor
final class MeetingCoordinatorTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = MeetingSignal.temporaryDirectory()
        MeetingActivity.isRecording = false
    }

    override func tearDown() async throws {
        MeetingActivity.isRecording = false
        try? FileManager.default.removeItem(at: root)
    }

    private func makeCoordinator(
        backend: FakeMeetingBackend? = nil,
        engine: MeetingSpeechEngine? = nil,
        summaryModel: MeetingLanguageModel? = nil
    ) -> MeetingCoordinator {
        let coordinator = MeetingCoordinator(
            store: MeetingStore(root: root), backend: backend ?? FakeMeetingBackend(),
            callMonitor: MeetingCallMonitor(source: { [] }), defaults: TestDefaults.store
        )
        coordinator.engine = engine
        coordinator.summarizer = MeetingSummarizer(model: summaryModel)
        coordinator.transcribesWhileRecording = false
        return coordinator
    }

    func testRecordingStopTranscribeAndSummarizeEndToEnd() async throws {
        let backend = FakeMeetingBackend()
        let marker = "Zebrafinkprotokoll"
        let engine = ScriptedMeetingEngine(script: [
            "Ich schicke das \(marker) bis Freitag.",
            "Wir haben vereinbart, dass wir im März starten.",
        ])
        let coordinator = makeCoordinator(backend: backend, engine: engine)

        try coordinator.start(scope: .app(name: "Zoom", bundleID: "us.zoom.xos"), microphone: nil)
        XCTAssertTrue(MeetingActivity.isRecording, "Dictation and ducking pause")
        XCTAssertTrue(coordinator.isRecording)
        let id = try XCTUnwrap(coordinator.active?.id)
        XCTAssertEqual(coordinator.record(id)?.status, .recording)

        backend.local.feed(MeetingSignal.speech(seconds: 2) + MeetingSignal.silence(seconds: 6))
        backend.remote.feed(MeetingSignal.silence(seconds: 4, rate: 48_000) + MeetingSignal.speech(seconds: 2, rate: 48_000, frequency: 330)
            + MeetingSignal.silence(seconds: 2, rate: 48_000))
        coordinator.stop()

        XCTAssertFalse(MeetingActivity.isRecording)
        XCTAssertNil(coordinator.active)
        XCTAssertEqual(backend.stopCount, 1)
        await coordinator.waitForJobs()

        let record = try XCTUnwrap(coordinator.record(id))
        XCTAssertEqual(record.status, .done)
        XCTAssertEqual(record.displayLines.map(\.speaker), [.local, .remote])
        XCTAssertEqual(record.summary?.nextSteps.first?.text, "Ich schicke das \(marker) bis Freitag.")
        XCTAssertEqual(record.summary?.agreements.count, 1)
        XCTAssertEqual(record.durationSeconds, 8, accuracy: 0.05)

        // Saved privately and readable again.
        let saved = try XCTUnwrap(MeetingStore(root: root).load(id))
        XCTAssertEqual(saved, record)
        let folder = MeetingStore(root: root).directory(for: id)
        let permissions = try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)

        // Meeting content never reaches the diagnostic log.
        let logs = VocaLogger.readLastLines(5_000).joined(separator: "\n")
        XCTAssertFalse(logs.contains(marker))
    }

    private static let builtIn = AudioDevice(id: "builtin", name: "MacBook", isDefault: true, sampleRate: 48_000, channelCount: 1, isBuiltIn: true)
    private static let airPods = AudioDevice(id: "airpods", name: "AirPods", isDefault: true, sampleRate: 24_000, channelCount: 1)

    func testAirPodsPutInDuringTheMeetingTakeOver() async throws {
        let backend = FakeMeetingBackend()
        let coordinator = makeCoordinator(backend: backend)
        coordinator.isLidClosed = { false }
        coordinator.inputDevices = { [Self.airPods] }
        try coordinator.start(scope: .systemWide, microphone: Self.builtIn)
        let id = try XCTUnwrap(coordinator.active?.id)
        backend.local.feed(MeetingSignal.speech(seconds: 2))
        NotificationCenter.default.post(name: .vocaAudioDevicesChanged, object: nil)
        XCTAssertEqual(backend.switchedTo, ["airpods"])
        XCTAssertEqual(coordinator.active?.microphoneName, "AirPods")
        NotificationCenter.default.post(name: .vocaAudioDevicesChanged, object: nil)
        XCTAssertEqual(backend.switchedTo, ["airpods"], "No restart when nothing changed")
        backend.nextLocal?.feed(MeetingSignal.speech(seconds: 3, rate: 24_000))
        coordinator.stop()
        let record = try XCTUnwrap(coordinator.record(id))
        XCTAssertEqual(record.microphoneName, "AirPods")
        XCTAssertEqual(record.durationSeconds, 5, accuracy: 0.05, "Both devices are on the track at the right speed")
        NotificationCenter.default.post(name: .vocaAudioDevicesChanged, object: nil)
        XCTAssertEqual(backend.switchedTo.count, 1, "Nothing starts after Stop")
    }

    func testPickedMicrophoneStaysUntilItIsGone() throws {
        let backend = FakeMeetingBackend()
        let coordinator = makeCoordinator(backend: backend)
        coordinator.isLidClosed = { false }
        coordinator.inputDevices = { [Self.airPods, Self.builtIn] }
        try coordinator.start(scope: .systemWide, microphone: Self.builtIn, pickedMicrophoneID: "builtin")
        coordinator.updateMicrophone()
        XCTAssertTrue(backend.switchedTo.isEmpty)
        coordinator.inputDevices = { [Self.airPods] }
        coordinator.updateMicrophone()
        XCTAssertEqual(backend.switchedTo, ["airpods"])
        coordinator.stop()
    }

    func testMicrophoneThatNeedsAMomentIsTriedAgain() async throws {
        let backend = FakeMeetingBackend()
        backend.switchFailures = 1
        let coordinator = makeCoordinator(backend: backend)
        coordinator.isLidClosed = { false }
        coordinator.inputDevices = { [Self.airPods] }
        try coordinator.start(scope: .systemWide, microphone: Self.builtIn)
        coordinator.updateMicrophone()
        XCTAssertEqual(coordinator.active?.microphoneName, "MacBook")
        try await Task.sleep(for: .milliseconds(1_400))
        XCTAssertEqual(backend.switchedTo, ["airpods"])
        coordinator.stop()
    }

    func testRateChangeKeepsTheTrackAtTheRightSpeed() throws {
        let backend = FakeMeetingBackend()
        let coordinator = makeCoordinator(backend: backend)
        try coordinator.start(scope: .systemWide, microphone: Self.builtIn)
        let id = try XCTUnwrap(coordinator.active?.id)
        backend.remote.feed(MeetingSignal.speech(seconds: 2, rate: 48_000))
        backend.rates = [.remote: 24_000]
        coordinator.apply(MeetingDrainUpdate(), to: id)
        backend.remote.feed(MeetingSignal.speech(seconds: 2, rate: 24_000))
        coordinator.stop()
        XCTAssertEqual(try XCTUnwrap(coordinator.record(id)).durationSeconds, 4, accuracy: 0.05)
    }

    func testSwitchFillsTheTimeWithoutAMicrophone() throws {
        let folder = root.appendingPathComponent("track", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let first = MeetingAudioRing(capacity: 16_000 * 5), second = MeetingAudioRing(capacity: 24_000 * 5)
        let pipeline = MeetingTrackPipeline(
            speaker: .local, ring: first, sourceRate: 16_000, writer: MeetingTrackWriter(directory: folder, prefix: "local")
        )
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let second1 = UInt64(1_000_000_000 * Double(info.denom) / Double(info.numer))
        MeetingSignal.speech(seconds: 1).withUnsafeBufferPointer { first.write(mono: $0, hostTime: second1 * 10) }
        _ = try pipeline.replaceSource(ring: second, sourceRate: 24_000)
        MeetingSignal.speech(seconds: 1, rate: 24_000).withUnsafeBufferPointer { second.write(mono: $0, hostTime: second1 * 14) }
        let segments = try pipeline.finish().closedSegments
        XCTAssertEqual(segments.reduce(0) { $0 + $1.durationSeconds }, 5, accuracy: 0.05)
    }

    func testStartFailureLeavesNothingBehind() {
        let backend = FakeMeetingBackend()
        backend.startError = MeetingCaptureStartError.appNotPlaying("Zoom")
        let coordinator = makeCoordinator(backend: backend)
        XCTAssertThrowsError(try coordinator.start(scope: .app(name: "Zoom", bundleID: "us.zoom.xos"), microphone: nil))
        XCTAssertFalse(MeetingActivity.isRecording)
        XCTAssertTrue(coordinator.records.isEmpty)
        XCTAssertTrue(MeetingStore(root: root).loadAll().isEmpty)
    }

    func testMissingMicrophoneStillRecordsTheRemoteSideAndSaysSo() async throws {
        let backend = FakeMeetingBackend()
        backend.hasMicrophone = false
        let coordinator = makeCoordinator(backend: backend, engine: ScriptedMeetingEngine(script: ["Hallo."]))
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        backend.remote.feed(MeetingSignal.speech(seconds: 1, rate: 48_000))
        coordinator.stop()
        await coordinator.waitForJobs()
        let record = try XCTUnwrap(coordinator.record(id))
        XCTAssertNotNil(record.local.issue)
        XCTAssertTrue(record.local.segments.isEmpty)
        XCTAssertEqual(record.displayLines.map(\.speaker), [.remote])
    }

    func testFailedTranscriptionKeepsAudioAndRetryFinishes() async throws {
        let backend = FakeMeetingBackend()
        let engine = ScriptedMeetingEngine(script: ["Die Frage ist noch offen."], failAtCall: 1)
        let coordinator = makeCoordinator(backend: backend, engine: engine)
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        backend.local.feed(MeetingSignal.speech(seconds: 2))
        coordinator.stop()
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.record(id)?.status, .failed)
        XCTAssertNotNil(coordinator.record(id)?.lastError)
        XCTAssertFalse(coordinator.record(id)?.local.segments.isEmpty ?? true, "Audio is kept for Retry")

        coordinator.retry(id)
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.record(id)?.status, .done)
        XCTAssertEqual(coordinator.record(id)?.summary?.openQuestions.map(\.text), ["Die Frage ist noch offen."])
    }

    func testJobsRunOneAtATime() async throws {
        let engine = SerialCheckingEngine()
        let coordinator = makeCoordinator(engine: engine)
        for _ in 0..<3 {
            let backend = coordinator.backend as? FakeMeetingBackend
            try coordinator.start(scope: .systemWide, microphone: nil)
            backend?.local.feed(MeetingSignal.speech(seconds: 1) + MeetingSignal.silence(seconds: 1) + MeetingSignal.speech(seconds: 1))
            coordinator.stop()
        }
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.records.filter { $0.status == .done }.count, 3)
        let maximum = await engine.maximumConcurrent
        XCTAssertEqual(maximum, 1, "Low-resource mode: one decode at a time")
    }

    func testInterruptedRecordingIsRecoveredAndTranscribed() async throws {
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Abgestürzt", scope: .systemWide, microphoneName: nil)
        let folder = try store.createDirectory(for: record.id)
        let writer = MeetingTrackWriter(directory: folder, prefix: "local")
        _ = try writer.append(MeetingSignal.speech(seconds: 3))
        // The app died: no finish, the manifest still says recording and
        // lists no segments.
        try store.save(record)
        record = try XCTUnwrap(store.load(record.id))
        XCTAssertEqual(record.status, .recording)

        let recovered = store.recoverInterrupted(record)
        XCTAssertEqual(recovered.status, .recorded)
        XCTAssertEqual(recovered.local.segments.count, 1)
        XCTAssertEqual(recovered.local.durationSeconds, 3, accuracy: 0.01)
        XCTAssertFalse(recovered.notes.isEmpty)

        let coordinator = makeCoordinator(engine: ScriptedMeetingEngine(script: ["Gerettet."]))
        coordinator.finishLoading([recovered])
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.record(record.id)?.status, .done)
        XCTAssertEqual(coordinator.record(record.id)?.displayLines.first?.text, "Gerettet.")
    }

    func testDeleteRemovesAudioAndALateJobCannotBringItBack() async throws {
        let backend = FakeMeetingBackend()
        let engine = SerialCheckingEngine(delayNanoseconds: 50_000_000)
        let coordinator = makeCoordinator(backend: backend, engine: engine)
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        coordinator.delete(id)
        XCTAssertNotNil(coordinator.record(id), "A running recording can't be deleted")
        backend.local.feed(MeetingSignal.speech(seconds: 1))
        coordinator.stop()
        coordinator.delete(id)
        await coordinator.waitForJobs()
        XCTAssertNil(coordinator.record(id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: MeetingStore(root: root).directory(for: id).path))
    }

    func testLateDrainAfterStopKeepsSegmentsUniqueAndOrdered() throws {
        let coordinator = makeCoordinator()
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        let first = MeetingSegment(index: 1, fileName: "local-00001.wav", startSample: 0, sampleCount: 16_000, peak: 0.5)
        let second = MeetingSegment(index: 2, fileName: "local-00002.wav", startSample: 16_000, sampleCount: 16_000, peak: 0.5)
        coordinator.apply(MeetingDrainUpdate(closed: [.init(speaker: .local, segment: second)]), to: id)
        coordinator.apply(MeetingDrainUpdate(closed: [.init(speaker: .local, segment: first), .init(speaker: .local, segment: second)]), to: id)
        XCTAssertEqual(coordinator.record(id)?.local.segments.map(\.index), [1, 2])
        coordinator.stop()
    }

    func testDiskErrorStopsTheRecordingAndKeepsANote() throws {
        let coordinator = makeCoordinator()
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        coordinator.apply(MeetingDrainUpdate(error: "Die Aufnahme konnte nicht gespeichert werden."), to: id)
        XCTAssertFalse(coordinator.isRecording)
        XCTAssertFalse(MeetingActivity.isRecording)
        XCTAssertEqual(coordinator.record(id)?.notes.last, "Die Aufnahme konnte nicht gespeichert werden.")
    }

    func testWarningsForSilentOrStalledTracks() {
        let now = Date()
        let start = now.addingTimeInterval(-90)
        let silent = MeetingCoordinator.warnings(
            elapsed: 90, tracks: [.local, .remote],
            lastHeard: [.local: now.addingTimeInterval(-2)],
            lastReceived: [.local: now, .remote: now], now: now
        )
        XCTAssertEqual(silent.count, 1)
        XCTAssertTrue(silent[0].contains("Gegenüber"))
        let stalled = MeetingCoordinator.warnings(
            elapsed: 90, tracks: [.local], lastHeard: [.local: now],
            lastReceived: [.local: start], now: now
        )
        XCTAssertEqual(stalled, ["Das Mikrofon liefert keinen Ton mehr. Ist es noch verbunden?"])
        XCTAssertTrue(MeetingCoordinator.warnings(elapsed: 10, tracks: [.local, .remote], lastHeard: [:], lastReceived: [:], now: now).isEmpty)
    }

    func testDictationIsRefusedWhileAMeetingRecords() async {
        let (appState, mocks) = AppState.makeTestState()
        MeetingActivity.isRecording = true
        await appState.startRecording()
        XCTAssertFalse(appState.isRecording)
        XCTAssertNil(mocks.audioEngine.lastMaxDuration, "The microphone is never opened for dictation")
        XCTAssertEqual(mocks.audioDucker.duckCallCount, 0)
        XCTAssertEqual(mocks.textInjector.injectCallCount, 0)
        XCTAssertEqual(appState.errorMessage, MeetingActivity.dictationPausedMessage)
    }

    func testOnlyLargeMacsTranscribeWhileRecording() {
        XCTAssertFalse(MeetingResources.supportsLiveTranscript(physicalMemory: 8 * 1_024 * 1_024 * 1_024))
        XCTAssertTrue(MeetingResources.supportsLiveTranscript(physicalMemory: 16 * 1_024 * 1_024 * 1_024))
    }

    func testLiveTranscriptOnLargeMacsUsesClosedSegmentsOnly() async throws {
        let backend = FakeMeetingBackend()
        let engine = ScriptedMeetingEngine(script: ["Vorläufig."])
        let coordinator = makeCoordinator(backend: backend, engine: engine)
        coordinator.transcribesWhileRecording = true
        try coordinator.start(scope: .systemWide, microphone: nil)
        let id = try XCTUnwrap(coordinator.active?.id)
        let segment = try writeSegment(for: id, seconds: 2)
        coordinator.apply(MeetingDrainUpdate(closed: [.init(speaker: .local, segment: segment)]), to: id)
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.record(id)?.status, .recording)
        XCTAssertEqual(coordinator.record(id)?.displayLines.map(\.text), ["Vorläufig."])
        XCTAssertNil(coordinator.record(id)?.summary, "No summary before the meeting ends")
        coordinator.stop()
        await coordinator.waitForJobs()
        XCTAssertEqual(coordinator.record(id)?.status, .done)
        let calls = await engine.calls
        XCTAssertEqual(calls, 1, "Stop doesn't decode the provisional segment again")
    }

    private func writeSegment(for id: UUID, seconds: Double) throws -> MeetingSegment {
        let folder = MeetingStore(root: root).directory(for: id)
        let writer = MeetingTrackWriter(directory: folder, prefix: "local")
        _ = try writer.append(MeetingSignal.speech(seconds: seconds))
        return try XCTUnwrap(writer.finish())
    }
}

/// Fails the test if two decodes overlap.
actor SerialCheckingEngine: MeetingSpeechEngine {
    private var running = 0
    private(set) var maximumConcurrent = 0
    private let delay: UInt64

    init(delayNanoseconds: UInt64 = 5_000_000) { delay = delayNanoseconds }

    func transcribeGerman(_ samples: [Float]) async throws -> String {
        running += 1
        maximumConcurrent = max(maximumConcurrent, running)
        defer { running -= 1 }
        try await Task.sleep(nanoseconds: delay)
        return "Ich werde das prüfen."
    }
}

final class MeetingCallDetectorTests: XCTestCase {
    private func process(_ bundleID: String, input: Bool, id: UInt32 = 1) -> MeetingAudioProcess {
        MeetingAudioProcess(objectID: id, pid: 1, bundleID: bundleID, isRunningInput: input, isRunningOutput: true)
    }

    func testMeetingAppsWinOverBrowsersAndHelpersMapToTheirApp() {
        let processes = [
            process("com.google.Chrome.helper", input: true, id: 2),
            process("us.zoom.xos", input: true, id: 3),
        ]
        XCTAssertEqual(MeetingCallDetector.likelyCall(among: processes, ownBundleID: nil)?.appName, "Zoom")
        let browserOnly = MeetingCallDetector.likelyCall(among: [processes[0]], ownBundleID: nil)
        XCTAssertEqual(browserOnly, MeetingCallCandidate(appName: "Google Chrome", bundleID: "com.google.Chrome", isBrowser: true))
    }

    func testNoMicrophoneUseOrUnknownAppsOrVocaMacItselfIsNoCall() {
        XCTAssertNil(MeetingCallDetector.likelyCall(among: [process("us.zoom.xos", input: false)], ownBundleID: nil))
        XCTAssertNil(MeetingCallDetector.likelyCall(among: [process("com.example.recorder", input: true)], ownBundleID: nil))
        XCTAssertNil(MeetingCallDetector.likelyCall(among: [process("us.zoom.xos", input: true)], ownBundleID: "us.zoom.xos"))
    }

    func testAppTapCoversTheAppAndItsHelpersOnly() {
        let processes = [
            process("com.google.Chrome", input: false, id: 10),
            process("com.google.Chrome.helper", input: false, id: 11),
            process("com.google.Chrome.canary", input: false, id: 12),
            process("com.spotify.client", input: false, id: 13),
        ]
        XCTAssertEqual(MeetingCallDetector.processObjects(for: "com.google.Chrome", among: processes), [10, 11, 12])
        XCTAssertEqual(MeetingCallDetector.recordableApps(among: processes).map(\.appName), ["Google Chrome"])
    }

    @MainActor
    func testMonitorPromptsOncePerCallAndNeverWhileRecording() {
        var processes = [process("us.zoom.xos", input: true)]
        let monitor = MeetingCallMonitor(source: { processes })
        var prompts: [String] = []
        var recording = false
        monitor.onLikelyCall = { prompts.append($0.appName) }
        monitor.isRecording = { recording }

        monitor.poll()
        monitor.poll()
        XCTAssertEqual(prompts, ["Zoom"], "One prompt per call")
        processes = []
        monitor.poll()
        processes = [process("us.zoom.xos", input: true)]
        monitor.poll()
        XCTAssertEqual(prompts.count, 1, "A one-poll gap is the same call")
        processes = []
        monitor.poll()
        monitor.poll()
        processes = [process("us.zoom.xos", input: true)]
        recording = true
        monitor.poll()
        XCTAssertEqual(prompts.count, 1, "Never while a meeting records")
        recording = false
        monitor.poll()
        XCTAssertEqual(prompts, ["Zoom", "Zoom"], "A new call prompts again")
        XCTAssertFalse(monitor.isRunning, "Polling never starts on its own")
    }
}

final class MeetingHelpersTests: XCTestCase {
    func testMicrophoneFollowsTheSystemDefaultUnlessPicked() {
        let builtIn = AudioDevice(id: "builtin", name: "MacBook Pro Microphone", isDefault: false, sampleRate: 48_000, channelCount: 3, isBuiltIn: true)
        let airPods = AudioDevice(id: "airpods", name: "AirPods", isDefault: true, sampleRate: 24_000, channelCount: 1)
        XCTAssertEqual(MeetingMicrophone.choose(among: [builtIn, airPods], pickedID: nil)?.id, "airpods")
        XCTAssertEqual(MeetingMicrophone.choose(among: [airPods, builtIn], pickedID: "builtin")?.id, "builtin")
        XCTAssertEqual(MeetingMicrophone.choose(among: [builtIn], pickedID: "airpods")?.id, "builtin", "Picked AirPods were taken out")
        XCTAssertNil(MeetingMicrophone.choose(among: [], pickedID: nil))
        let silentDefault = AudioDevice(id: "builtin", name: "MacBook Pro Microphone", isDefault: true, sampleRate: 48_000, channelCount: 3, isBuiltIn: true)
        let headset = AudioDevice(id: "airpods", name: "AirPods", isDefault: false, sampleRate: 24_000, channelCount: 1)
        XCTAssertEqual(MeetingMicrophone.choose(among: [silentDefault, headset], pickedID: nil, lidClosed: true)?.id, "airpods",
                       "A closed lid silences the built-in microphone")
        XCTAssertEqual(MeetingMicrophone.choose(among: [silentDefault], pickedID: nil, lidClosed: true)?.id, "builtin",
                       "With nothing else connected, the built-in microphone is still offered")
    }

    func testExportListsSummaryAndTimestampedTranscript() {
        var record = MeetingRecord(title: "Plan/Review: Q1", scope: .app(name: "Zoom", bundleID: "us.zoom.xos"), microphoneName: nil)
        record.lines = [
            MeetingTranscriptLine(id: "remote-1-0", speaker: .remote, start: 65, end: 67, text: "Passt das?"),
            MeetingTranscriptLine(id: "local-1-0", speaker: .local, start: 3, end: 5, text: "Hallo."),
        ]
        record.summary = MeetingSummary(openQuestions: [MeetingSummaryItem(text: "Passt das?", speaker: .remote, time: 65)])
        let markdown = MeetingExport.markdown(record)
        XCTAssertTrue(markdown.contains("[0:03] Ich: Hallo.\n[1:05] Gegenüber: Passt das?"))
        XCTAssertTrue(markdown.contains("### Offene Fragen\n- Passt das? (1:05, Gegenüber)"))
        XCTAssertTrue(markdown.contains("nur der Ton von Zoom"))
        XCTAssertEqual(MeetingExport.fileName(for: record, extension: "md"), "Plan-Review- Q1.md")
    }

    func testFormatting() {
        XCTAssertEqual(MeetingFormat.timestamp(3_725.9), "1:02:05")
        XCTAssertEqual(MeetingFormat.timestamp(-3), "0:00")
        XCTAssertEqual(MeetingFormat.duration(40), "40 Sek.")
        XCTAssertEqual(MeetingFormat.duration(3_900), "1 Std. 5 Min.")
    }

    func testPlaybackCueFindsTheSegmentForAMeetingTime() {
        var track = MeetingTrack(speaker: .remote)
        track.startOffset = 1
        track.segments = [
            MeetingSegment(index: 1, fileName: "a", startSample: 0, sampleCount: 160_000, peak: 1),
            MeetingSegment(index: 2, fileName: "b", startSample: 160_000, sampleCount: 160_000, peak: 1),
        ]
        XCTAssertEqual(MeetingPlaybackPlanner.cue(for: track, at: 0.5), MeetingPlaybackCue(segmentPosition: 0, offsetInSegment: 0, delay: 0.5))
        XCTAssertEqual(MeetingPlaybackPlanner.cue(for: track, at: 13), MeetingPlaybackCue(segmentPosition: 1, offsetInSegment: 2, delay: 0))
        XCTAssertNil(MeetingPlaybackPlanner.cue(for: track, at: 30))
    }

    func testRecordsSurviveAnEncodeDecodeRoundTrip() throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Ä Ö Ü ß", scope: .app(name: "Teams", bundleID: "com.microsoft.teams2"), microphoneName: "Mic")
        record.transcribedSegments = ["local-1"]
        record.summary = MeetingSummary(agreements: [MeetingSummaryItem(text: "Ja", speaker: nil, time: nil)], source: .appleIntelligence)
        _ = try store.createDirectory(for: record.id)
        try store.save(record)
        XCTAssertEqual(store.load(record.id), record)
        XCTAssertEqual(store.loadAll().map(\.id), [record.id])
        // A foreign folder without a manifest is ignored, not deleted.
        let stray = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        XCTAssertEqual(store.loadAll().count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stray.path))
    }
}
