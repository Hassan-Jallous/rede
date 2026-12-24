// MeetingTrackPipeline.swift
// VocaMac
//
// Drains one capture ring, resamples it to 16 kHz and writes segments.

import Foundation

/// Which side of the conversation a track holds.
enum MeetingSpeaker: String, Codable, CaseIterable, Sendable {
    /// This Mac's microphone.
    case local
    /// What the Mac plays: the other participants.
    case remote

    var displayName: String {
        switch self {
        case .local: return "Ich"
        case .remote: return "Gegenüber"
        }
    }

    var filePrefix: String { rawValue }
}

/// Moves audio from a ring to disk on the writer queue.
///
/// Not thread-safe: every call happens on the meeting writer queue. The
/// scratch buffers are sized once from the ring, so memory does not grow
/// with the meeting's length.
final class MeetingTrackPipeline {
    struct DrainReport: Equatable {
        var closedSegments: [MeetingSegment] = []
        var drainedFrames = 0
        var droppedFrames = 0
    }

    let speaker: MeetingSpeaker
    private(set) var ring: MeetingAudioRing
    let writer: MeetingTrackWriter
    private var resampler: MeetingStreamResampler
    private var scratch: [Float]
    private var resampled: [Float] = []
    private(set) var droppedFramesTotal = 0
    private(set) var isFinished = false
    /// 16 kHz samples on this track so far, and the host time of the first.
    private var written = 0
    private var firstHostTime: UInt64 = 0
    /// A new device was swapped in: fill the time until its first buffer.
    private var needsAlignment = false

    init(speaker: MeetingSpeaker, ring: MeetingAudioRing, sourceRate: Double, writer: MeetingTrackWriter) {
        self.speaker = speaker
        self.ring = ring
        self.writer = writer
        resampler = MeetingStreamResampler(inputRate: sourceRate)
        scratch = [Float](repeating: 0, count: ring.capacity)
        resampled.reserveCapacity(ring.capacity / 2 + 16)
    }

    /// Source rate after rounding.
    var sourceRate: Int { resampler.inputRate }

    /// Continue this track from another device, or from the same one at a new
    /// rate. What the old one delivered is written first. The time without a
    /// device becomes silence, so both tracks stay in step.
    func replaceSource(ring next: MeetingAudioRing, sourceRate: Double) throws -> DrainReport {
        let report = try drain()
        guard !isFinished else { return report }
        resampler = MeetingStreamResampler(inputRate: sourceRate)
        if next !== ring {
            ring = next
            if scratch.count != next.capacity { scratch = [Float](repeating: 0, count: next.capacity) }
            needsAlignment = true
        }
        return report
    }

    /// Moves everything waiting in the ring to disk.
    func drain() throws -> DrainReport {
        guard !isFinished else { return DrainReport() }
        var report = DrainReport()
        let host = ring.firstBufferHostTime
        if firstHostTime == 0 { firstHostTime = host }
        if needsAlignment, ring.framesReceived > 0 {
            needsAlignment = false
            if host > firstHostTime, firstHostTime != 0 {
                let position = Int(MeetingCoordinator.seconds(fromHostTicks: host - firstHostTime) * Double(MeetingStreamResampler.outputRate))
                if position > written {
                    report.closedSegments += try writer.appendSilence(position - written)
                    written = position
                }
            }
        }
        while true {
            let drained = scratch.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
            if drained.frames > 0 {
                resampled.removeAll(keepingCapacity: true)
                scratch.withUnsafeBufferPointer { buffer in
                    resampler.process(UnsafeBufferPointer(rebasing: buffer[0..<drained.frames]), into: &resampled)
                }
                written += resampled.count
                report.closedSegments += try resampled.withUnsafeBufferPointer { try writer.append($0) }
                report.drainedFrames += drained.frames
            }
            droppedFramesTotal += drained.paddedLoss
            report.droppedFrames += drained.paddedLoss
            if drained.droppedAfter > 0 {
                droppedFramesTotal += drained.droppedAfter
                report.droppedFrames += drained.droppedAfter
                let silence = Int(Double(drained.droppedAfter) * Double(MeetingStreamResampler.outputRate) / Double(max(1, sourceRate)))
                written += silence
                report.closedSegments += try writer.appendSilence(silence)
            }
            if drained.frames < scratch.count { break }
        }
        return report
    }

    /// Drains what is left and closes the open segment.
    func finish() throws -> DrainReport {
        var report = try drain()
        if let last = try writer.finish() { report.closedSegments.append(last) }
        isFinished = true
        return report
    }
}
