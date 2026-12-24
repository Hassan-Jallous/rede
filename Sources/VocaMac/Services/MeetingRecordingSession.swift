// MeetingRecordingSession.swift
// VocaMac
//
// The writer side of a running meeting: drains both rings to disk on a
// background queue, off the real-time threads and off the main thread.

import Foundation

/// A segment that finished on one track.
struct MeetingClosedSegment: Equatable, Sendable {
    var speaker: MeetingSpeaker
    var segment: MeetingSegment
}

/// What one drain found, reported to the main actor.
struct MeetingDrainUpdate: Equatable, Sendable {
    var closed: [MeetingClosedSegment] = []
    /// Seconds of audio lost to a full buffer (written as silence).
    var droppedSeconds: [MeetingSpeaker: Double] = [:]
    var peaks: [MeetingSpeaker: Float] = [:]
    /// Source frames each ring has received since the start.
    var received: [MeetingSpeaker: Int64] = [:]
    /// Host time of each ring's first buffer, 0 until one arrived.
    var firstHostTimes: [MeetingSpeaker: UInt64] = [:]
    /// A disk error that stops the recording.
    var error: String?
}

/// Owns the track pipelines of one recording.
///
/// Unchecked: every mutable property is touched only on `queue` (the timer
/// fires there, and `finish` runs there synchronously).
final class MeetingRecordingSession: @unchecked Sendable {
    static let drainInterval: DispatchTimeInterval = .milliseconds(500)

    private let queue = DispatchQueue(label: "com.vocamac.meeting.writer", qos: .utility)
    private var pipelines: [MeetingTrackPipeline]
    private var timer: DispatchSourceTimer?
    private var failed = false

    init(pipelines: [MeetingTrackPipeline]) {
        self.pipelines = pipelines
    }

    /// Starts draining every `drainInterval`; `onUpdate` is called on the
    /// writer queue.
    func start(onUpdate: @escaping @Sendable (MeetingDrainUpdate) -> Void) {
        queue.sync {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + Self.drainInterval, repeating: Self.drainInterval, leeway: .milliseconds(100))
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                onUpdate(self.drainAll(finishing: false))
            }
            self.timer = timer
            timer.activate()
        }
    }

    /// Continues one track from another ring or at another rate.
    func replaceSource(of speaker: MeetingSpeaker, ring: MeetingAudioRing, sourceRate: Double) -> MeetingDrainUpdate {
        queue.sync {
            var update = MeetingDrainUpdate()
            guard !failed, let pipeline = pipelines.first(where: { $0.speaker == speaker }) else { return update }
            let oldRate = Double(max(1, pipeline.sourceRate))
            do {
                let report = try pipeline.replaceSource(ring: ring, sourceRate: sourceRate)
                update.closed = report.closedSegments.map { MeetingClosedSegment(speaker: speaker, segment: $0) }
                if report.droppedFrames > 0 { update.droppedSeconds[speaker] = Double(report.droppedFrames) / oldRate }
            } catch {
                failed = true
                update.error = "Die Aufnahme konnte nicht gespeichert werden. Ist der Speicher voll?"
                VocaLogger.error(.audioEngine, "Meeting segment write failed")
            }
            return update
        }
    }

    /// Stops the timer, writes everything left and closes the files.
    /// Call after the audio sources stopped.
    func finish() -> MeetingDrainUpdate {
        queue.sync {
            timer?.cancel()
            timer = nil
            return drainAll(finishing: true)
        }
    }

    /// One drain of every track. Runs on `queue`; internal for tests.
    func drainAll(finishing: Bool) -> MeetingDrainUpdate {
        var update = MeetingDrainUpdate()
        guard !failed else { return update }
        for pipeline in pipelines {
            let speaker = pipeline.speaker
            do {
                let report = finishing ? try pipeline.finish() : try pipeline.drain()
                update.closed += report.closedSegments.map { MeetingClosedSegment(speaker: speaker, segment: $0) }
                if report.droppedFrames > 0 {
                    update.droppedSeconds[speaker] = Double(report.droppedFrames) / Double(max(1, pipeline.sourceRate))
                }
            } catch {
                failed = true
                update.error = "Die Aufnahme konnte nicht gespeichert werden. Ist der Speicher voll?"
                VocaLogger.error(.audioEngine, "Meeting segment write failed")
            }
            update.peaks[speaker] = pipeline.ring.takePeak()
            update.received[speaker] = pipeline.ring.framesReceived
            update.firstHostTimes[speaker] = pipeline.ring.firstBufferHostTime
        }
        return update
    }
}
