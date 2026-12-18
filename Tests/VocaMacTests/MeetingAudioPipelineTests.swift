// MeetingAudioPipelineTests.swift
// VocaMacTests
//
// Ring buffer, resampling, segment files and a simulated long two-track call.

import CoreAudio
import XCTest
@testable import VocaMac

final class MeetingAudioRingTests: XCTestCase {

    func testDrainReturnsSamplesInOrderAcrossTheWrap() {
        let ring = MeetingAudioRing(capacity: 8)
        var out = [Float](repeating: 0, count: 8)
        ring.write(mono: [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }.frames, 6)
        ring.write(mono: [7, 8, 9, 10, 11])
        let drained = out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
        XCTAssertEqual(drained, MeetingAudioRing.Drained(frames: 5, droppedAfter: 0))
        XCTAssertEqual(Array(out.prefix(5)), [7, 8, 9, 10, 11])
    }

    func testFullRingDropsNewAudioAndReportsItAfterTheKeptSamples() {
        let ring = MeetingAudioRing(capacity: 4)
        ring.write(mono: [1, 2, 3])
        ring.write(mono: [4, 5, 6])
        ring.write(mono: [7])
        XCTAssertEqual(ring.pendingCount, 4, "Never holds more than its capacity")
        var small = [Float](repeating: 0, count: 2)
        let partial = small.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
        XCTAssertEqual(partial, MeetingAudioRing.Drained(frames: 2, droppedAfter: 0), "Drops come after the kept samples")
        var out = [Float](repeating: 0, count: 4)
        let rest = out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
        XCTAssertEqual(rest, MeetingAudioRing.Drained(frames: 2, droppedAfter: 3))
        XCTAssertEqual(Array(out.prefix(2)), [3, 4])
        XCTAssertEqual(ring.framesReceived, 7)
        ring.write(mono: [8])
        XCTAssertEqual(out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }, MeetingAudioRing.Drained(frames: 1, droppedAfter: 0))
    }

    func testPeakIsTakenAndReset() {
        let ring = MeetingAudioRing(capacity: 16)
        ring.write(mono: [0.1, -0.8, 0.2])
        XCTAssertEqual(ring.takePeak(), 0.8, accuracy: 0.0001)
        XCTAssertEqual(ring.takePeak(), 0)
    }

    func testInterleavedStereoIsMixedToMono() {
        let ring = MeetingAudioRing(capacity: 16)
        var samples: [Float] = [1, 0, 0.5, 0.5, -1, 1]
        let format = Self.format(channels: 2, interleaved: true)
        samples.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            )
            XCTAssertTrue(ring.write(&list, format: format, hostTime: 42))
        }
        var out = [Float](repeating: 9, count: 3)
        XCTAssertEqual(out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }.frames, 3)
        XCTAssertEqual(out, [0.5, 0.5, 0])
        XCTAssertEqual(ring.firstBufferHostTime, 42)
    }

    func testNonInterleavedChannelsAreMixedToMono() {
        let ring = MeetingAudioRing(capacity: 16)
        var left: [Float] = [1, 1, 1, 1]
        var right: [Float] = [0, 0, 0, 1]
        let format = Self.format(channels: 2, interleaved: false)
        left.withUnsafeMutableBytes { leftRaw in
            right.withUnsafeMutableBytes { rightRaw in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(leftRaw.count), mData: leftRaw.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightRaw.count), mData: rightRaw.baseAddress)
                XCTAssertTrue(ring.write(list.unsafePointer, format: format))
            }
        }
        var out = [Float](repeating: 0, count: 4)
        _ = out.withUnsafeMutableBufferPointer { ring.drain(into: $0) }
        XCTAssertEqual(out, [0.5, 0.5, 0.5, 1])
    }

    func testIntegerAudioIsRefused() {
        let ring = MeetingAudioRing(capacity: 16)
        var format = Self.format(channels: 1, interleaved: true)
        format.mFormatFlags = kAudioFormatFlagIsSignedInteger
        format.mBitsPerChannel = 16
        var data: [Int16] = [1, 2]
        data.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 4, mData: raw.baseAddress))
            XCTAssertFalse(ring.write(&list, format: format))
        }
        XCTAssertEqual(ring.pendingCount, 0)
    }

    static func format(channels: UInt32, interleaved: Bool) -> AudioStreamBasicDescription {
        var flags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked
        if !interleaved { flags |= kAudioFormatFlagIsNonInterleaved }
        let bytesPerFrame = interleaved ? 4 * channels : 4
        return AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0
        )
    }
}

final class MeetingResamplerTests: XCTestCase {

    func testOutputCountIsExactAcrossChunkBoundaries() {
        for rate in [48_000.0, 44_100, 24_000, 16_000, 8_000] {
            var resampler = MeetingStreamResampler(inputRate: rate)
            var output: [Float] = []
            let input = [Float](repeating: 0.25, count: Int(rate) * 3)
            var position = 0
            // Odd chunk sizes, as devices deliver.
            for size in [471, 512, 1_013, 333].cycled(until: input.count) {
                let end = min(input.count, position + size)
                input[position..<end].withUnsafeBufferPointer { resampler.process($0, into: &output) }
                position = end
                if position == input.count { break }
            }
            XCTAssertEqual(output.count, 48_000, "Three seconds at \(rate) Hz become exactly three seconds at 16 kHz")
            XCTAssertTrue(output.allSatisfy { abs($0 - 0.25) < 0.0001 }, "A constant stays constant at \(rate) Hz")
        }
    }
}

private extension Array where Element == Int {
    /// Repeats the sizes until they cover `total`.
    func cycled(until total: Int) -> [Int] {
        var result: [Int] = []
        var sum = 0
        while sum < total {
            for size in self {
                result.append(size)
                sum += size
            }
        }
        return result
    }
}

final class MeetingSegmentWriterTests: XCTestCase {

    func testSegmentsEndAtAPauseAfterTheMinimumAndNeverExceedTheMaximum() throws {
        let folder = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let policy = MeetingTrackWriter.Policy(minimumSeconds: 2, maximumSeconds: 4, quietRMS: 0.006)
        let writer = MeetingTrackWriter(directory: folder, prefix: "local", policy: policy)
        // 3 s speech, a pause, then 10 s without any pause.
        var closed = try writer.append(MeetingSignal.speech(seconds: 3) + MeetingSignal.silence(seconds: 0.5))
        closed += try writer.append(MeetingSignal.speech(seconds: 10))
        if let last = try writer.finish() { closed.append(last) }

        XCTAssertEqual(closed.first?.durationSeconds ?? 0, 3.38, accuracy: 0.03, "Wait for a real pause instead of splitting at a quiet syllable")
        XCTAssertTrue(closed.allSatisfy { $0.durationSeconds <= 4.001 })
        for (previous, next) in zip(closed, closed.dropFirst()) {
            XCTAssertEqual(previous.startSample + previous.sampleCount, next.startSample, "Contiguous timeline")
            XCTAssertEqual(next.index, previous.index + 1)
        }
        XCTAssertEqual(closed.reduce(0) { $0 + $1.sampleCount }, 16_000 * 13 + 8_000)
    }

    func testWAVFilesRoundTripAndStayPlayableWithoutFinish() throws {
        let folder = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = MeetingTrackWriter(directory: folder, prefix: "remote")
        let signal = MeetingSignal.speech(seconds: 1.5)
        _ = try writer.append(signal)
        // No finish: as if the app crashed. The header is already current.
        let url = folder.appendingPathComponent("remote-00001.wav")
        let samples = try MeetingWAV.readSamples(at: url)
        XCTAssertEqual(samples.count, signal.count)
        XCTAssertEqual(samples[100], signal[100], accuracy: 0.001)
        let header = try Data(contentsOf: url).prefix(44)
        XCTAssertEqual(String(decoding: header.prefix(4), as: UTF8.self), "RIFF")
        let dataSize = header.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        XCTAssertEqual(Int(UInt32(littleEndian: dataSize)), signal.count * 2)
    }

    func testRepairFixesAStaleHeaderAndATornSample() throws {
        let folder = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("local-00001.wav")
        var data = MeetingWAV.header(sampleCount: 0)
        data.append(Data(repeating: 1, count: 2_001)) // 1000 samples and half of one more
        try data.write(to: url)
        XCTAssertEqual(MeetingWAV.repair(at: url), 1_000)
        XCTAssertEqual(try Data(contentsOf: url).count, 44 + 2_000)
        XCTAssertEqual(try MeetingWAV.readSamples(at: url).count, 1_000)
    }
}

final class MeetingLongCallTests: XCTestCase {

    /// 21 minutes of a two-track call (beyond the old 20-minute limit),
    /// delivered in real-time-sized pieces and drained like the writer
    /// queue does: both timelines stay complete and contiguous, segments
    /// stay short, and the buffers never grow.
    func testTwoTrackCallBeyondTwentyMinutesStaysBoundedAndOrdered() throws {
        let folder = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let minutes = 21
        let localRing = MeetingAudioRing(capacity: 16_000 * 10)
        let remoteRing = MeetingAudioRing(capacity: 48_000 * 10)
        let local = MeetingTrackPipeline(
            speaker: .local, ring: localRing, sourceRate: 16_000,
            writer: MeetingTrackWriter(directory: folder, prefix: "local")
        )
        let remote = MeetingTrackPipeline(
            speaker: .remote, ring: remoteRing, sourceRate: 48_000,
            writer: MeetingTrackWriter(directory: folder, prefix: "remote")
        )
        let session = MeetingRecordingSession(pipelines: [local, remote])
        // Alternating turns: 5 s local speech while remote is quiet, then
        // 5 s remote speech while local is quiet.
        let localSpeech = MeetingSignal.speech(seconds: 5)
        let localQuiet = MeetingSignal.silence(seconds: 5)
        let remoteSpeech = MeetingSignal.speech(seconds: 5, rate: 48_000, frequency: 330)
        let remoteQuiet = MeetingSignal.silence(seconds: 5, rate: 48_000)
        var closed: [MeetingClosedSegment] = []
        var maxPending = 0
        // Twelve 5-second turns per minute.
        for turn in 0..<(minutes * 12) {
            let localTurn = turn.isMultiple(of: 2)
            for half in 0..<10 {
                let localPiece = localTurn ? localSpeech : localQuiet
                let remotePiece = localTurn ? remoteQuiet : remoteSpeech
                localRing.feed(Array(localPiece[(half * 8_000)..<((half + 1) * 8_000)]))
                remoteRing.feed(Array(remotePiece[(half * 24_000)..<((half + 1) * 24_000)]))
                maxPending = max(maxPending, localRing.pendingCount, remoteRing.pendingCount)
                let update = session.drainAll(finishing: false)
                XCTAssertNil(update.error)
                closed += update.closed
            }
        }
        closed += session.finish().closed

        let expected = minutes * 60 * 16_000
        for speaker in MeetingSpeaker.allCases {
            let segments = closed.filter { $0.speaker == speaker }.map(\.segment)
            XCTAssertEqual(segments.reduce(0) { $0 + $1.sampleCount }, expected, "\(speaker) keeps every sample")
            XCTAssertTrue(segments.allSatisfy { $0.durationSeconds <= 30.001 }, "\(speaker) segments stay short")
            XCTAssertGreaterThanOrEqual(segments.count, minutes * 2)
            for (previous, next) in zip(segments, segments.dropFirst()) {
                XCTAssertEqual(previous.startSample + previous.sampleCount, next.startSample)
            }
        }
        XCTAssertLessThanOrEqual(maxPending, 24_000, "Draining keeps the rings at one callback window")
        XCTAssertEqual(local.droppedFramesTotal + remote.droppedFramesTotal, 0)

        // The manifest orders both tracks on one timeline.
        var record = MeetingRecord(title: "Test", scope: .systemWide, microphoneName: nil)
        record.local.segments = closed.filter { $0.speaker == .local }.map(\.segment)
        record.remote.segments = closed.filter { $0.speaker == .remote }.map(\.segment)
        record.remote.startOffset = 0.25
        let starts = record.allSegments.map { record.track($0.speaker).startOffset + $0.segment.startSeconds }
        XCTAssertEqual(starts, starts.sorted())
        XCTAssertEqual(record.durationSeconds, Double(minutes * 60) + 0.25, accuracy: 0.01)
    }

    /// The writer stalls for 15 s with a 10 s buffer: the lost 5 s become
    /// silence, so the timeline keeps its true length and later speech its
    /// true time.
    func testWriterStallLosesAudioButNotTime() throws {
        let folder = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let ring = MeetingAudioRing(capacity: 48_000 * 10)
        let pipeline = MeetingTrackPipeline(
            speaker: .remote, ring: ring, sourceRate: 48_000,
            writer: MeetingTrackWriter(directory: folder, prefix: "remote")
        )
        ring.feed(MeetingSignal.speech(seconds: 15, rate: 48_000))
        XCTAssertEqual(ring.pendingCount, 48_000 * 10)
        let report = try pipeline.drain()
        XCTAssertEqual(report.droppedFrames, 48_000 * 5)
        ring.feed(MeetingSignal.speech(seconds: 1, rate: 48_000))
        _ = try pipeline.finish()
        XCTAssertEqual(pipeline.writer.segments.reduce(0) { $0 + $1.sampleCount }, 16_000 * 16)
    }
}
