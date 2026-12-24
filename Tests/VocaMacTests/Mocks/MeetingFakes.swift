// MeetingFakes.swift
// VocaMacTests
//
// Synthetic audio, a capture backend without hardware, and scripted speech
// and summary models for the meeting tests.

import CoreAudio
import Foundation
@testable import VocaMac

enum MeetingSignal {
    /// A tone burst standing in for speech: loud enough for every detector.
    static func speech(seconds: Double, rate: Double = 16_000, amplitude: Float = 0.3, frequency: Double = 220) -> [Float] {
        let count = Int(seconds * rate)
        return (0..<count).map { amplitude * Float(sin(2 * Double.pi * frequency * Double($0) / rate)) }
    }

    static func silence(seconds: Double, rate: Double = 16_000) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * rate))
    }

    static func temporaryDirectory(_ name: String = #function) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocaMac-meeting-tests", isDirectory: true)
            .appendingPathComponent("\(name.filter(\.isLetter))-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Rings the test fills itself, standing in for the microphone and the tap.
@MainActor
final class FakeMeetingBackend: MeetingCaptureBackend {
    let local: MeetingAudioRing
    let remote: MeetingAudioRing
    let localRate = 16_000.0
    let remoteRate = 48_000.0

    init(seconds: Int = 60) {
        local = MeetingAudioRing(capacity: 16_000 * seconds)
        remote = MeetingAudioRing(capacity: 48_000 * seconds)
    }
    var startError: Error?
    var hasMicrophone = true
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastScope: MeetingCaptureScope?

    func start(scope: MeetingCaptureScope, microphone: AudioDevice?) throws -> MeetingCaptureStreams {
        if let startError { throw startError }
        startCount += 1
        lastScope = scope
        var streams = MeetingCaptureStreams()
        streams.remote = .init(ring: remote, sampleRate: remoteRate)
        if hasMicrophone {
            streams.local = .init(ring: local, sampleRate: localRate)
            streams.microphoneName = microphone?.name ?? "Testmikrofon"
        } else {
            streams.localIssue = "Kein Mikrofon gefunden. Aufgenommen wird nur das Gegenüber."
        }
        return streams
    }

    var switchFailures = 0
    private(set) var switchedTo: [String] = []
    var nextLocal: MeetingAudioRing?
    var nextRate = 24_000.0
    var rates: [MeetingSpeaker: Double] = [:]

    func switchMicrophone(to device: AudioDevice) -> MeetingCaptureStreams.Stream? {
        if switchFailures > 0 { switchFailures -= 1; return nil }
        switchedTo.append(device.id)
        let ring = nextLocal ?? MeetingAudioRing(capacity: 24_000 * 60)
        nextLocal = ring
        return .init(ring: ring, sampleRate: nextRate)
    }

    func currentStreams() -> [MeetingSpeaker: MeetingCaptureStreams.Stream] {
        rates.reduce(into: [:]) { $0[$1.key] = .init(ring: $1.key == .local ? nextLocal ?? local : remote, sampleRate: $1.value) }
    }

    func stop() { stopCount += 1 }
}

/// Answers each piece with a scripted sentence and records what it was given.
actor ScriptedMeetingEngine: MeetingSpeechEngine {
    private var script: [String]
    private var failAtCall: Int?
    private(set) var calls = 0
    private(set) var pieceLengths: [Int] = []

    init(script: [String], failAtCall: Int? = nil) {
        self.script = script
        self.failAtCall = failAtCall
    }

    func transcribeGerman(_ samples: [Float]) async throws -> String {
        calls += 1
        pieceLengths.append(samples.count)
        if let failAtCall, calls == failAtCall {
            self.failAtCall = nil
            throw MeetingTranscriptionError.modelUnavailable
        }
        guard !script.isEmpty else { return "" }
        return script.removeFirst()
    }

    func setFailure(atCall call: Int?) { failAtCall = call.map { calls + $0 } }
}

/// A summary model with a fixed answer per call.
final class ScriptedSummaryModel: MeetingLanguageModel, @unchecked Sendable {
    // Unchecked: tests call it from one task at a time.
    var responses: [String]
    var error: Error?
    var unavailableReason: String?
    private(set) var prompts: [String] = []

    init(responses: [String], error: Error? = nil, unavailableReason: String? = nil) {
        self.responses = responses
        self.error = error
        self.unavailableReason = unavailableReason
    }

    func respond(instructions: String, prompt: String) async throws -> String {
        prompts.append(prompt)
        if let error { throw error }
        return responses.isEmpty ? "-" : responses.removeFirst()
    }
}

extension MeetingAudioRing {
    /// Writes `samples` in callback-sized pieces, like a device would.
    func feed(_ samples: [Float], chunk: Int = 512) {
        var position = 0
        while position < samples.count {
            let end = min(samples.count, position + chunk)
            samples[position..<end].withUnsafeBufferPointer { write(mono: $0) }
            position = end
        }
    }
}
