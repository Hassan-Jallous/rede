// MeetingTranscription.swift
// VocaMac
//
// Turns a meeting's audio segments into a timestamped two-speaker transcript.

import Foundation

// MARK: - Speech regions

/// Finds spoken stretches in a segment, so each transcript line gets real
/// timestamps and long silences are never sent to the model.
enum MeetingSpeechRegions {
    static let frameSamples = 480 // 30 ms at 16 kHz

    struct Options {
        var minimumRMS: Float = 0.004
        var maximumThresholdRMS: Float = 0.02
        var noiseFactor: Float = 3
        var mergeGapSeconds: Double = 1.1
        var paddingSeconds: Double = 0.2
        var minimumSeconds: Double = 0.3
        var maximumSeconds: Double = 25
    }

    static func detect(_ samples: [Float], sampleRate: Double = MeetingSegment.sampleRate, options: Options = Options()) -> [Range<Int>] {
        guard samples.count >= frameSamples else { return [] }
        let frameCount = samples.count / frameSamples
        var levels = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { buffer in
            for frame in 0..<frameCount {
                var energy: Float = 0
                let base = frame * frameSamples
                for index in base..<(base + frameSamples) { energy += buffer[index] * buffer[index] }
                levels[frame] = (energy / Float(frameSamples)).squareRoot()
            }
        }
        // The quietest tenth of the frames estimates the background noise.
        // A segment that is speech throughout has no background to measure,
        // so the noise-based threshold is capped below normal speech level.
        let floor = levels.sorted()[frameCount / 10]
        let threshold = max(options.minimumRMS, min(floor * options.noiseFactor, options.maximumThresholdRMS))

        let frameSeconds = Double(frameSamples) / sampleRate
        let mergeGap = Int(options.mergeGapSeconds / frameSeconds)
        var frames: [Range<Int>] = []
        var start: Int?
        var lastVoiced = -1
        for (frame, level) in levels.enumerated() where level >= threshold {
            if let open = start, frame - lastVoiced > mergeGap + 1 {
                frames.append(open..<(lastVoiced + 1))
                start = frame
            } else if start == nil {
                start = frame
            }
            lastVoiced = frame
        }
        if let open = start { frames.append(open..<(lastVoiced + 1)) }

        let padding = Int(options.paddingSeconds * sampleRate)
        let minimum = Int(options.minimumSeconds * sampleRate)
        let maximum = max(frameSamples, Int(options.maximumSeconds * sampleRate))
        // Voiced runs are more than `mergeGap` apart, which is wider than
        // twice the padding, so padded regions never overlap.
        var regions: [Range<Int>] = []
        var previousEnd = 0
        for range in frames {
            let lower = max(previousEnd, range.lowerBound * frameSamples - padding)
            let upper = min(samples.count, range.upperBound * frameSamples + padding)
            guard upper - lower >= minimum else { continue }
            // Long monologues are cut into pieces the model handles well.
            var pieceStart = lower
            while pieceStart < upper {
                let pieceEnd = min(upper, pieceStart + maximum)
                regions.append(pieceStart..<pieceEnd)
                pieceStart = pieceEnd
            }
            previousEnd = upper
        }
        return regions
    }
}

// MARK: - Assembly

/// Orders lines across both tracks and leaves out echo: remote speech the
/// microphone picked up from the speakers.
enum MeetingTranscriptAssembler {
    /// Longest line the job produces (`MeetingSpeechRegions` caps pieces at
    /// 25 s), so only remote lines starting this much earlier can overlap.
    static let longestLineSeconds = 30.0

    static func assemble(_ lines: [MeetingTranscriptLine]) -> [MeetingTranscriptLine] {
        let remote = lines.filter { $0.speaker == .remote }.sorted { $0.start < $1.start }
        let kept = lines.filter { line in
            guard line.speaker == .local else { return true }
            // Binary search for the first remote line that could overlap,
            // so long meetings stay O(n log n).
            var low = 0
            var high = remote.count
            let earliest = line.start - longestLineSeconds
            while low < high {
                let middle = (low + high) / 2
                if remote[middle].start < earliest { low = middle + 1 } else { high = middle }
            }
            var index = low
            while index < remote.count, remote[index].start < line.end {
                if isEcho(local: line, of: remote[index]) { return false }
                index += 1
            }
            return true
        }
        return kept.sorted(by: order)
    }

    /// Stable reading order: start time, then remote before local at the
    /// same moment (the reply follows), then id.
    static func order(_ lhs: MeetingTranscriptLine, _ rhs: MeetingTranscriptLine) -> Bool {
        if lhs.start != rhs.start { return lhs.start < rhs.start }
        if lhs.speaker != rhs.speaker { return lhs.speaker == .remote }
        return lhs.id < rhs.id
    }

    /// A local line is echo when it overlaps a remote line in time and the same words
    /// appear in the same order. A single negation can change the meaning.
    static func isEcho(local: MeetingTranscriptLine, of remote: MeetingTranscriptLine) -> Bool {
        let overlap = min(local.end, remote.end) - max(local.start, remote.start)
        let shorter = max(0.1, min(local.end - local.start, remote.end - remote.start))
        guard overlap >= 0.5 * shorter else { return false }
        let localWords = words(local.text)
        guard localWords.count >= 2 else { return false }
        return localWords == words(remote.text)
    }

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}

// MARK: - Transcription job

/// Transcribes German speech on this Mac. The production engine refuses a
/// remote model at decode time; see `AppState.transcribeMeetingAudio`.
protocol MeetingSpeechEngine: Sendable {
    func transcribeGerman(_ samples: [Float]) async throws -> String
    func timedGerman(_ samples: [Float]) async throws -> MeetingUtterance
}

struct MeetingUtterance: Sendable {
    let text: String
    var words: [TimedWord] = []

    func times(from start: Double, to end: Double) -> [Double]? {
        let tokens = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, tokens.count == words.count else { return nil }
        var result: [Double] = []
        for (token, word) in zip(tokens, words) {
            let value = start + (word.start + word.end) / 2
            guard value.isFinite, value >= (result.last ?? start), value <= end,
                  MeetingTranscriptAssembler.words(String(token)) == MeetingTranscriptAssembler.words(word.word) else { return nil }
            result.append(value)
        }
        return result
    }
}

extension MeetingSpeechEngine {
    func timedGerman(_ samples: [Float]) async throws -> MeetingUtterance {
        try await MeetingUtterance(text: transcribeGerman(samples))
    }
}

enum MeetingTranscriptionError: LocalizedError, Equatable {
    case remoteModelSelected
    case modelUnavailable
    case unreadableAudio(String)

    var errorDescription: String? {
        switch self {
        case .remoteModelSelected:
            return "Meetings werden nur auf diesem Mac transkribiert. Wähle unter Einstellungen → Modelle ein lokales Sprachmodell und versuche es erneut."
        case .modelUnavailable:
            return "Das lokale Sprachmodell konnte nicht geladen werden."
        case .unreadableAudio(let file):
            return "Die Audiodatei \(file) ließ sich nicht lesen."
        }
    }
}

/// Transcribes the segments of a meeting one at a time.
///
/// Each finished segment is reported through `onSegment` before the next
/// one starts, so the caller can save progress: a failure or a quit loses at
/// most the segment in flight, and Retry continues from there. Memory holds
/// one segment (at most `MeetingTrackWriter.Policy.maximumSeconds`).
struct MeetingTranscriptionJob: Sendable {
    struct SegmentResult: Equatable, Sendable {
        var key: String
        var lines: [MeetingTranscriptLine]
    }

    let store: MeetingStore
    let engine: MeetingSpeechEngine
    /// Peak below which a segment is treated as silence and skipped.
    var silencePeak: Float = 0.0003

    /// Transcribes every segment of `record` not yet in `transcribedSegments`,
    /// in timeline order. During a recording `record` lists closed segments
    /// only, so the open one is never read.
    func run(
        _ record: MeetingRecord,
        onSegment: @Sendable (SegmentResult, _ done: Int, _ total: Int) async -> Void
    ) async throws {
        let all = record.allSegments
        let total = all.count
        var done = all.filter { record.transcribedSegments.contains(MeetingRecord.segmentKey($0.speaker, $0.segment)) }.count
        for item in all {
            let key = MeetingRecord.segmentKey(item.speaker, item.segment)
            guard !record.transcribedSegments.contains(key) else { continue }
            try Task.checkCancellation()
            let offset = record.track(item.speaker).startOffset
            let lines = try await transcribe(item.segment, speaker: item.speaker, offset: offset, in: record.id, key: key)
            done += 1
            await onSegment(SegmentResult(key: key, lines: lines), done, total)
            await Task.yield()
        }
    }

    func transcribe(
        _ segment: MeetingSegment, speaker: MeetingSpeaker, offset: Double, in id: UUID, key: String
    ) async throws -> [MeetingTranscriptLine] {
        guard segment.peak >= silencePeak else { return [] }
        let url = store.url(for: segment, in: id)
        let original: [Float]
        do {
            original = try MeetingWAV.readSamples(at: url)
        } catch {
            throw MeetingTranscriptionError.unreadableAudio(segment.fileName)
        }
        guard original.count == segment.sampleCount else {
            throw MeetingTranscriptionError.unreadableAudio(segment.fileName)
        }
        let samples = MeetingSpeechLevel.prepare(original)
        var lines: [MeetingTranscriptLine] = []
        for (number, region) in MeetingSpeechRegions.detect(samples).enumerated() {
            try Task.checkCancellation()
            let piece = Array(samples[region])
            let utterance = try await engine.timedGerman(piece)
            let text = utterance.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let start = offset + segment.startSeconds + Double(region.lowerBound) / MeetingSegment.sampleRate
            let end = offset + segment.startSeconds + Double(region.upperBound) / MeetingSegment.sampleRate
            lines.append(MeetingTranscriptLine(id: "\(key)-\(number)", speaker: speaker, start: start, end: end, text: text,
                needsReview: MeetingSpeechLevel.isVeryQuiet(original[region]) ? true : nil,
                wordTimes: speaker == .remote ? utterance.times(from: start, to: end) : nil))
        }
        return lines
    }
}

extension MeetingRecord {
    /// Applies one finished segment. Idempotent: a segment applied twice
    /// (a retry after a crash between save points) replaces its lines.
    mutating func apply(_ result: MeetingTranscriptionJob.SegmentResult) {
        lines.removeAll { $0.id.hasPrefix(result.key + "-") }
        lines.append(contentsOf: result.lines)
        transcribedSegments.insert(result.key)
    }
}
