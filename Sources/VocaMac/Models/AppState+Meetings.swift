// AppState+Meetings.swift
// VocaMac
//
// The seams between meetings and dictation: dictation and playback ducking
// pause while a meeting records, and meeting audio is transcribed on this
// Mac only.

import Foundation

/// Whether a meeting is recording right now. Read by dictation, which must
/// neither insert text nor lower other apps' audio during a meeting.
@MainActor
enum MeetingActivity {
    static var isRecording = false
    static let dictationPausedMessage = "Während einer Meeting-Aufnahme ist das Diktieren pausiert."
}

extension AppState {
    /// Transcribes one piece of meeting audio as German, on this Mac only.
    ///
    /// A dictation goes first: this waits while one is recording or being
    /// finished. A remote (custom endpoint) model is refused here and again
    /// inside the router when the decode starts, so a settings change while
    /// audio waits can't send it anywhere.
    func transcribeMeetingAudio(_ samples: [Float]) async throws -> MeetingUtterance {
        while isRecording || isTranscribing || isTeachingWord || isLoadingModelForRecording {
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        try Task.checkCancellation()
        guard !dictationModelSize.isRemotelyHosted else { throw MeetingTranscriptionError.remoteModelSelected }
        if !transcriber.isModelLoaded { await ensureModelLoaded() }
        guard transcriber.isModelLoaded else { throw MeetingTranscriptionError.modelUnavailable }
        let result = try await transcriber.transcribeOnDevice(
            audioData: samples, language: "de", vocabulary: recognitionHintVocabulary
        )
        return MeetingUtterance(text: result.text, words: result.segments.flatMap(\.words))
    }

    /// Whether the model meetings would use runs on this Mac.
    var meetingModelIsLocal: Bool { !dictationModelSize.isRemotelyHosted }
}

/// The production speech engine for meetings: VocaMac's selected local model.
struct AppStateMeetingSpeechEngine: MeetingSpeechEngine {
    let appState: AppState

    func transcribeGerman(_ samples: [Float]) async throws -> String {
        try await timedGerman(samples).text
    }

    func timedGerman(_ samples: [Float]) async throws -> MeetingUtterance {
        try await appState.transcribeMeetingAudio(samples)
    }
}
