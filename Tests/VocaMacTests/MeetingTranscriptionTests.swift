// MeetingTranscriptionTests.swift
// VocaMacTests
//
// Speech regions, the resumable transcription job, echo removal and the
// on-device-only guarantee.

import XCTest
@testable import VocaMac

final class MeetingTranscriptionTests: XCTestCase {

    func testSpeechRegionsFindTheSpokenStretchesWithTheirTimes() {
        let samples = MeetingSignal.silence(seconds: 2) + MeetingSignal.speech(seconds: 1.5)
            + MeetingSignal.silence(seconds: 3) + MeetingSignal.speech(seconds: 2) + MeetingSignal.silence(seconds: 1)
        let regions = MeetingSpeechRegions.detect(samples)
        XCTAssertEqual(regions.count, 2)
        XCTAssertEqual(Double(regions[0].lowerBound) / 16_000, 1.8, accuracy: 0.05)
        XCTAssertEqual(Double(regions[0].upperBound) / 16_000, 3.7, accuracy: 0.05)
        XCTAssertEqual(Double(regions[1].lowerBound) / 16_000, 6.3, accuracy: 0.05)
    }

    func testSilenceAndEmptyInputHaveNoRegions() {
        XCTAssertTrue(MeetingSpeechRegions.detect(MeetingSignal.silence(seconds: 5)).isEmpty)
        XCTAssertTrue(MeetingSpeechRegions.detect([]).isEmpty)
        XCTAssertTrue(MeetingSpeechRegions.detect([0.5, 0.5]).isEmpty)
    }

    func testLongMonologueIsCutIntoPiecesTheModelHandles() {
        let regions = MeetingSpeechRegions.detect(MeetingSignal.speech(seconds: 60))
        XCTAssertGreaterThanOrEqual(regions.count, 3)
        XCTAssertTrue(regions.allSatisfy { $0.count <= 25 * 16_000 })
        XCTAssertEqual(regions.reduce(0) { $0 + $1.count }, 60 * 16_000)
    }

    // MARK: - Job

    /// Two tracks on disk: local speaks at 1 s, remote at 4 s (offset 0.5).
    private func makeMeeting(in root: URL) throws -> (MeetingStore, MeetingRecord) {
        let store = MeetingStore(root: root)
        var record = MeetingRecord(title: "Planung", scope: .systemWide, microphoneName: "Test")
        let folder = try store.createDirectory(for: record.id)
        let local = MeetingTrackWriter(directory: folder, prefix: "local")
        _ = try local.append(MeetingSignal.silence(seconds: 1) + MeetingSignal.speech(seconds: 2) + MeetingSignal.silence(seconds: 5))
        if let segment = try local.finish() { record.local.segments = [segment] }
        let remote = MeetingTrackWriter(directory: folder, prefix: "remote")
        _ = try remote.append(MeetingSignal.silence(seconds: 3.5) + MeetingSignal.speech(seconds: 2, frequency: 330) + MeetingSignal.silence(seconds: 2))
        if let segment = try remote.finish() { record.remote.segments = [segment] }
        record.remote.startOffset = 0.5
        // A silent third segment that must never reach the model.
        let quiet = MeetingTrackWriter(directory: folder, prefix: "quiet")
        _ = try quiet.append(MeetingSignal.silence(seconds: 2))
        if var segment = try quiet.finish() {
            segment.index = 2
            segment.startSample = record.local.segments[0].sampleCount
            record.local.segments.append(segment)
        }
        record.status = .recorded
        try store.save(record)
        return (store, record)
    }

    func testJobTranscribesBothTracksInTimelineOrderAndSkipsSilence() async throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (store, record) = try makeMeeting(in: root)
        let engine = ScriptedMeetingEngine(script: ["Hallo zusammen.", "Hallo, wir hören dich."])
        let job = MeetingTranscriptionJob(store: store, engine: engine)
        let collector = ResultCollector()
        try await job.run(record) { result, done, total in await collector.add(result, done, total) }
        for result in await collector.results { record.apply(result) }

        let calls = await engine.calls
        XCTAssertEqual(calls, 2, "The silent segment is skipped without decoding")
        let lines = record.displayLines
        XCTAssertEqual(lines.map(\.speaker), [.local, .remote])
        XCTAssertEqual(lines.map(\.text), ["Hallo zusammen.", "Hallo, wir hören dich."])
        XCTAssertEqual(lines[0].start, 0.8, accuracy: 0.05)
        XCTAssertEqual(lines[1].start, 3.8, accuracy: 0.05, "Remote times include the track's start offset")
        XCTAssertEqual(record.pendingSegmentCount, 0)
        let progress = await collector.progress
        XCTAssertEqual(progress.last?.done, 3)
        XCTAssertEqual(progress.last?.total, 3)
    }

    func testFailedJobResumesWithoutRepeatingFinishedSegments() async throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var (store, record) = try makeMeeting(in: root)
        let engine = ScriptedMeetingEngine(script: ["Erster Satz.", "Zweiter Satz."], failAtCall: 2)
        let job = MeetingTranscriptionJob(store: store, engine: engine)
        let collector = ResultCollector()
        do {
            try await job.run(record) { result, done, total in await collector.add(result, done, total) }
            XCTFail("The second segment fails")
        } catch {
            XCTAssertEqual(error as? MeetingTranscriptionError, .modelUnavailable)
        }
        for result in await collector.results { record.apply(result) }
        XCTAssertEqual(record.transcribedSegments, ["local-1"])
        XCTAssertEqual(record.pendingSegmentCount, 2)

        let retry = ResultCollector()
        try await job.run(record) { result, done, total in await retry.add(result, done, total) }
        for result in await retry.results { record.apply(result) }
        XCTAssertEqual(record.displayLines.map(\.text), ["Erster Satz.", "Zweiter Satz."])
        let calls = await engine.calls
        XCTAssertEqual(calls, 3, "Only the failed segment is decoded again")
    }

    func testApplyingASegmentTwiceReplacesItsLines() {
        var record = MeetingRecord(title: "x", scope: .systemWide, microphoneName: nil)
        let line = MeetingTranscriptLine(id: "local-1-0", speaker: .local, start: 0, end: 1, text: "eins")
        record.apply(.init(key: "local-1", lines: [line]))
        record.apply(.init(key: "local-1", lines: [line]))
        record.apply(.init(key: "local-10", lines: [MeetingTranscriptLine(id: "local-10-0", speaker: .local, start: 9, end: 10, text: "zehn")]))
        XCTAssertEqual(record.lines.count, 2)
    }

    func testCancellationStopsBeforeTheNextSegment() async throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, record) = try makeMeeting(in: root)
        let engine = ScriptedMeetingEngine(script: ["a", "b", "c"])
        let task = Task {
            try await MeetingTranscriptionJob(store: store, engine: engine).run(record) { _, _, _ in }
        }
        task.cancel()
        _ = try? await task.value
        let calls = await engine.calls
        XCTAssertEqual(calls, 0)
    }

    // MARK: - Echo

    func testMicrophoneEchoOfRemoteSpeechIsLeftOut() {
        let remote = MeetingTranscriptLine(id: "remote-1-0", speaker: .remote, start: 10, end: 14, text: "Können wir das Angebot bis Freitag schicken?")
        let echo = MeetingTranscriptLine(id: "local-1-0", speaker: .local, start: 10.2, end: 13.9, text: "können wir das Angebot bis Freitag schicken")
        let reply = MeetingTranscriptLine(id: "local-1-1", speaker: .local, start: 14.5, end: 16, text: "Ja, ich schicke es morgen.")
        let overlapTalk = MeetingTranscriptLine(id: "local-2-0", speaker: .local, start: 11, end: 13, text: "Moment, ganz andere Sache hier.")
        let lines = MeetingTranscriptAssembler.assemble([reply, echo, remote, overlapTalk])
        XCTAssertEqual(lines.map(\.id), ["remote-1-0", "local-2-0", "local-1-1"])
    }

    func testEchoFilterFindsEchoLateInAVeryLongMeeting() {
        // Two hours, one line every 4 s per side, alternating topics.
        var lines: [MeetingTranscriptLine] = []
        for index in 0..<1_800 {
            let start = Double(index) * 4
            lines.append(MeetingTranscriptLine(id: "remote-\(index)-0", speaker: .remote, start: start, end: start + 3, text: "Thema \(index) gehört zum Projektplan"))
            lines.append(MeetingTranscriptLine(id: "local-\(index)-0", speaker: .local, start: start + 2, end: start + 3.9, text: "Antwort \(index) dazu passt"))
        }
        lines.append(MeetingTranscriptLine(id: "local-echo-0", speaker: .local, start: 7_000.1, end: 7_002.9, text: "Thema 1750 gehört zum Projektplan"))
        let assembled = MeetingTranscriptAssembler.assemble(lines)
        XCTAssertEqual(assembled.count, 3_600, "Only the echo line is dropped")
        XCTAssertFalse(assembled.contains { $0.id == "local-echo-0" })
        XCTAssertEqual(assembled.map(\.start), assembled.map(\.start).sorted())
    }

    // MARK: - On this Mac only

    /// Only the router can tell where a decode runs; every other
    /// conformance, the custom endpoint included, refuses meeting audio.
    func testOnDeviceTranscriptionFailsClosedOutsideTheRouter() async {
        // Built with empty settings; nothing here reads the user's endpoint.
        let endpoint = CustomEndpointService(configurationProvider: { SpeechEndpointConfiguration.decode(nil) })
        do {
            _ = try await endpoint.transcribeOnDevice(audioData: [0.1, 0.2], language: "de", vocabulary: "")
            XCTFail("The custom endpoint must refuse")
        } catch {
            XCTAssertEqual(error as? MeetingTranscriptionError, .remoteModelSelected)
        }
    }

    @MainActor
    func testAppStateNeverHandsMeetingAudioToANonRouterTranscriber() async {
        let (appState, mocks) = AppState.makeTestState()
        do {
            _ = try await appState.transcribeMeetingAudio(MeetingSignal.speech(seconds: 1))
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error as? MeetingTranscriptionError, .remoteModelSelected)
        }
        XCTAssertNil(mocks.transcriber.lastTranscribedAudioData)
    }

    @MainActor
    func testAppStateRefusesWhenTheSelectedModelIsRemote() async {
        let (appState, mocks) = AppState.makeTestState()
        appState.currentModel = nil
        appState.selectedModelSize = ModelSize.customEndpoint.rawValue
        mocks.transcriber.isModelLoaded = false
        XCTAssertFalse(appState.meetingModelIsLocal)
        do {
            _ = try await appState.transcribeMeetingAudio(MeetingSignal.speech(seconds: 1))
            XCTFail("Expected a refusal")
        } catch {
            XCTAssertEqual(error as? MeetingTranscriptionError, .remoteModelSelected)
        }
        XCTAssertTrue(mocks.transcriber.loadRequests.isEmpty, "The remote model is not even loaded")
    }
}

/// Collects job callbacks across the actor boundary.
actor ResultCollector {
    private(set) var results: [MeetingTranscriptionJob.SegmentResult] = []
    private(set) var progress: [(done: Int, total: Int)] = []

    func add(_ result: MeetingTranscriptionJob.SegmentResult, _ done: Int, _ total: Int) {
        results.append(result)
        progress.append((done, total))
    }
}
