// MeetingPlayer.swift
// VocaMac
//
// Plays a meeting's two tracks together from any moment.

import AVFoundation
import Foundation

/// Where a track's audio for a meeting time lives.
struct MeetingPlaybackCue: Equatable {
    var segmentPosition: Int
    var offsetInSegment: Double
    /// Seconds to wait before the track has audio (it started later).
    var delay: Double
}

enum MeetingPlaybackPlanner {
    /// The segment and offset of `track` at `time` seconds into the meeting,
    /// or nil when the track has nothing at or after that time.
    static func cue(for track: MeetingTrack, at time: Double) -> MeetingPlaybackCue? {
        let local = time - track.startOffset
        if local < 0 {
            return track.segments.isEmpty ? nil : MeetingPlaybackCue(segmentPosition: 0, offsetInSegment: 0, delay: -local)
        }
        guard let position = track.segments.firstIndex(where: { local < $0.endSeconds }) else { return nil }
        let segment = track.segments[position]
        return MeetingPlaybackCue(segmentPosition: position, offsetInSegment: max(0, local - segment.startSeconds), delay: 0)
    }
}

/// Plays both tracks of one meeting, one segment after another.
@MainActor
final class MeetingPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let shared = MeetingPlayer()

    @Published private(set) var playingMeeting: UUID?
    private var players: [MeetingSpeaker: AVAudioPlayer] = [:]
    private var positions: [MeetingSpeaker: Int] = [:]
    private var record: MeetingRecord?
    private var store: MeetingStore?

    func play(_ record: MeetingRecord, from time: Double, store: MeetingStore) {
        guard !MeetingActivity.isRecording else { return }
        stop()
        self.record = record
        self.store = store
        var started = false
        for speaker in MeetingSpeaker.allCases {
            let track = record.track(speaker)
            guard let cue = MeetingPlaybackPlanner.cue(for: track, at: max(0, time)) else { continue }
            started = start(speaker, position: cue.segmentPosition, offset: cue.offsetInSegment, delay: cue.delay) || started
        }
        playingMeeting = started ? record.id : nil
    }

    func stop() {
        players.values.forEach { $0.stop() }
        players = [:]
        positions = [:]
        record = nil
        playingMeeting = nil
    }

    @discardableResult
    private func start(_ speaker: MeetingSpeaker, position: Int, offset: Double, delay: Double) -> Bool {
        guard let record, let store, position < record.track(speaker).segments.count else { return false }
        let segment = record.track(speaker).segments[position]
        do {
            let player = try AVAudioPlayer(contentsOf: store.url(for: segment, in: record.id))
            player.delegate = self
            player.currentTime = offset
            player.prepareToPlay()
            let playing = delay > 0 ? player.play(atTime: player.deviceCurrentTime + delay) : player.play()
            guard playing else { return false }
            players[speaker] = player
            positions[speaker] = position
            return true
        } catch {
            VocaLogger.warning(.history, "Meeting segment could not be played")
            return false
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in self.advance(finished) }
    }

    private func advance(_ finished: ObjectIdentifier) {
        guard let speaker = players.first(where: { ObjectIdentifier($0.value) == finished })?.key,
              let position = positions[speaker] else { return }
        players[speaker] = nil
        if !start(speaker, position: position + 1, offset: 0, delay: 0) {
            positions[speaker] = nil
        }
        if players.isEmpty { stop() }
    }
}
