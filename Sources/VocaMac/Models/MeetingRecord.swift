// MeetingRecord.swift
// VocaMac
//
// The saved description of one meeting: audio segments, transcript, summary.

import Foundation

/// Where a meeting is in its life.
enum MeetingStatus: String, Codable, Sendable {
    case recording
    /// Stopped; waiting for its transcription job.
    case recorded
    case transcribing
    case summarizing
    case done
    /// Transcription stopped on an error; Retry continues where it stopped.
    case failed
}

/// What the remote track records.
enum MeetingCaptureScope: Codable, Equatable, Hashable, Sendable {
    /// Only the processes of one app (and its helpers).
    case app(name: String, bundleID: String)
    /// Everything the Mac plays, except VocaMac itself.
    case systemWide

    var disclosure: String {
        switch self {
        case .app(let name, _):
            return "Gegenüber: nur der Ton von \(name)"
        case .systemWide:
            return "Gegenüber: gesamter Systemton dieses Macs (auch Musik und Hinweistöne)"
        }
    }
}

/// One track of a meeting on disk.
struct MeetingTrack: Codable, Equatable, Sendable {
    var speaker: MeetingSpeaker
    /// Seconds between the meeting's start and this track's first sample.
    var startOffset: Double = 0
    var segments: [MeetingSegment] = []
    /// Audio lost to a full buffer, replaced by silence on disk.
    var droppedSeconds: Double = 0
    /// Shown with the meeting when the track had trouble (no signal, error).
    var issue: String?

    var durationSeconds: Double {
        segments.last.map { $0.endSeconds } ?? 0
    }
}

/// One transcribed utterance.
struct MeetingTranscriptLine: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: String
    var speaker: MeetingSpeaker
    /// Seconds from the meeting's start.
    var start: Double
    var end: Double
    var text: String
    /// Low relative volume is a cue to check the recording, never a speaker identity.
    var needsReview: Bool?
    var wordTimes: [Double]?
    var automaticVoice: String?
    var correctedVoice: String?
}

/// A point the summary found, always tied to the line it came from.
struct MeetingSummaryItem: Codable, Equatable, Hashable, Sendable {
    var text: String
    var speaker: MeetingSpeaker?
    var time: Double?
    var lineID: String?
}

struct MeetingSummary: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case appleIntelligence
        case localQwen
        case extractive

        var displayName: String {
            switch self {
            case .localQwen: return "Qwen 2.5 auf diesem Mac"
            case .appleIntelligence: return "Apple Intelligence auf diesem Mac"
            case .extractive: return "Wörtlich aus dem Transkript übernommen"
            }
        }
    }

    var highlights: [MeetingSummaryItem]?
    var agreements: [MeetingSummaryItem] = []
    var nextSteps: [MeetingSummaryItem] = []
    var openQuestions: [MeetingSummaryItem] = []
    var source: Source = .extractive

    var isEmpty: Bool { highlights?.isEmpty != false && agreements.isEmpty && nextSteps.isEmpty && openQuestions.isEmpty }
}

/// Everything VocaMac keeps about one meeting. Saved as `meeting.json` next
/// to the meeting's audio segments.
struct MeetingRecord: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var createdAt: Date
    var title: String
    var status: MeetingStatus
    var scope: MeetingCaptureScope
    var microphoneName: String?
    var local: MeetingTrack
    var remote: MeetingTrack
    /// Lines from every finished segment, in any order; see `displayLines`.
    var lines: [MeetingTranscriptLine] = []
    /// Segment keys (`local-3`) already transcribed, so a retry continues.
    var transcribedSegments: Set<String> = []
    var summary: MeetingSummary?
    var voiceNames: [String: String]?
    var requestedVoiceCount: Int?
    var voiceAnalysisDone: Bool?
    var voiceIssue: String?
    var lastError: String?
    /// Short notes shown with the meeting (recovered after a crash, …).
    var notes: [String] = []
    var endedAt: Date?

    init(id: UUID = UUID(), createdAt: Date = Date(), title: String, scope: MeetingCaptureScope, microphoneName: String?) {
        self.id = id
        self.createdAt = createdAt
        self.title = title
        self.status = .recording
        self.scope = scope
        self.microphoneName = microphoneName
        local = MeetingTrack(speaker: .local)
        remote = MeetingTrack(speaker: .remote)
    }

    func track(_ speaker: MeetingSpeaker) -> MeetingTrack {
        speaker == .local ? local : remote
    }

    mutating func updateTrack(_ speaker: MeetingSpeaker, _ change: (inout MeetingTrack) -> Void) {
        if speaker == .local { change(&local) } else { change(&remote) }
    }

    var durationSeconds: Double {
        max(local.startOffset + local.durationSeconds, remote.startOffset + remote.durationSeconds)
    }

    static func segmentKey(_ speaker: MeetingSpeaker, _ segment: MeetingSegment) -> String {
        "\(speaker.rawValue)-\(segment.index)"
    }

    /// Every segment of both tracks, in timeline order.
    var allSegments: [(speaker: MeetingSpeaker, segment: MeetingSegment)] {
        let local = local.segments.map { (speaker: MeetingSpeaker.local, segment: $0, start: self.local.startOffset + $0.startSeconds) }
        let remote = remote.segments.map { (speaker: MeetingSpeaker.remote, segment: $0, start: self.remote.startOffset + $0.startSeconds) }
        return (local + remote)
            .sorted { $0.start == $1.start ? $0.speaker == .local && $1.speaker == .remote : $0.start < $1.start }
            .map { (speaker: $0.speaker, segment: $0.segment) }
    }

    var pendingSegmentCount: Int {
        allSegments.filter { !transcribedSegments.contains(Self.segmentKey($0.speaker, $0.segment)) }.count
    }

    /// Transcript in reading order, with the microphone's copy of remote
    /// speech (echo from the speakers) left out.
    var displayLines: [MeetingTranscriptLine] {
        MeetingTranscriptAssembler.assemble(lines)
    }
}
