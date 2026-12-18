// MeetingSegmentWriter.swift
// VocaMac
//
// Writes one meeting track to short 16 kHz WAV segments on disk.

import Foundation

/// One finished piece of a meeting track on disk.
struct MeetingSegment: Codable, Equatable, Hashable, Sendable {
    var index: Int
    var fileName: String
    /// First sample of this segment on the track's 16 kHz timeline.
    var startSample: Int
    var sampleCount: Int
    /// Loudest sample, 0...1. Lets transcription skip silent pieces unread.
    var peak: Float

    static let sampleRate = 16_000.0

    var startSeconds: Double { Double(startSample) / Self.sampleRate }
    var durationSeconds: Double { Double(sampleCount) / Self.sampleRate }
    var endSeconds: Double { startSeconds + durationSeconds }
}

/// Minimal 16-bit mono WAV helpers. The header is rewritten after every
/// flush, so a file is valid even if the app stops without closing it.
enum MeetingWAV {
    static let headerSize = 44

    static func header(sampleCount: Int, sampleRate: Int = 16_000) -> Data {
        let dataBytes = UInt32(clamping: sampleCount * 2)
        var data = Data(capacity: headerSize)
        func put(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        func put16(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8))
        put(36 &+ dataBytes)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        put(16)
        put16(1)
        put16(1)
        put(UInt32(sampleRate))
        put(UInt32(sampleRate * 2))
        put16(2)
        put16(16)
        data.append(contentsOf: Array("data".utf8))
        put(dataBytes)
        return data
    }

    /// Samples a WAV file holds according to its size on disk, which is what
    /// a crash leaves trustworthy (the header may lag the last write).
    static func sampleCount(fileSize: Int) -> Int {
        max(0, (fileSize - headerSize) / 2)
    }

    /// Rewrites the header from the file size, and drops a trailing odd byte.
    /// Returns the sample count, or nil when the file can't be repaired.
    @discardableResult
    static func repair(at url: URL) -> Int? {
        guard let handle = try? FileHandle(forUpdating: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size >= UInt64(headerSize) else { return nil }
        let samples = sampleCount(fileSize: Int(size))
        let expectedSize = UInt64(headerSize + samples * 2)
        do {
            if expectedSize != size { try handle.truncate(atOffset: expectedSize) }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: header(sampleCount: samples))
        } catch {
            return nil
        }
        return samples
    }

    /// Reads a 16-bit mono WAV written by `MeetingTrackWriter` as floats.
    /// The length comes from the file size, so a crashed file reads in full.
    static func readSamples(at url: URL) throws -> [Float] {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= headerSize else { return [] }
        let count = sampleCount(fileSize: data.count)
        var samples = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            let base = raw.baseAddress.map { $0 + headerSize }
            guard let base else { return }
            samples.withUnsafeMutableBufferPointer { out in
                for index in 0..<count {
                    let value = Int16(littleEndian: base.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                    out[index] = Float(value) / 32_768
                }
            }
        }
        return samples
    }
}

/// Splits a track into segments at quiet moments and writes them to disk.
///
/// Not thread-safe: owned by the meeting writer queue. Memory is fixed by
/// the frame scratch and the pending write buffer, independent of how long
/// the track runs.
final class MeetingTrackWriter {
    struct Policy: Equatable {
        /// Cut on a sustained pause, never the first quiet consonant.
        var minimumSeconds: Double = 15
        /// …and unconditionally at this length.
        var maximumSeconds: Double = 30
        /// RMS below which a 20 ms frame counts as a pause.
        var quietRMS: Float = 0.00055
        var pauseSeconds: Double = 0.38
    }

    static let frameSamples = 320

    let directory: URL
    let prefix: String
    let policy: Policy
    private(set) var segments: [MeetingSegment] = []
    /// Samples written to the track timeline so far, including silence that
    /// stands in for dropped audio.
    private(set) var totalSamples = 0

    private var handle: FileHandle?
    private var current: MeetingSegment?
    private var quietSamples = 0
    private var frame: [Float] = []
    private var pending: [Int16] = []
    private let fileManager = FileManager.default

    init(directory: URL, prefix: String, policy: Policy = Policy(), startingAt existing: [MeetingSegment] = []) {
        self.directory = directory
        self.prefix = prefix
        self.policy = policy
        segments = existing
        totalSamples = existing.last.map { $0.startSample + $0.sampleCount } ?? 0
        frame.reserveCapacity(Self.frameSamples)
        pending.reserveCapacity(Int(policy.maximumSeconds * MeetingSegment.sampleRate / 4))
    }

    /// Appends 16 kHz samples. Returns segments closed by this call.
    @discardableResult
    func append(_ samples: UnsafeBufferPointer<Float>) throws -> [MeetingSegment] {
        var closed: [MeetingSegment] = []
        var position = 0
        while position < samples.count {
            let take = min(Self.frameSamples - frame.count, samples.count - position)
            frame.append(contentsOf: UnsafeBufferPointer(rebasing: samples[position..<(position + take)]))
            position += take
            if frame.count == Self.frameSamples, let segment = try finishFrame() {
                closed.append(segment)
            }
        }
        try flushPending()
        return closed
    }

    func append(_ samples: [Float]) throws -> [MeetingSegment] {
        try samples.withUnsafeBufferPointer { try append($0) }
    }

    /// Appends `count` samples of silence, for audio that was dropped.
    @discardableResult
    func appendSilence(_ count: Int) throws -> [MeetingSegment] {
        guard count > 0 else { return [] }
        let chunk = [Float](repeating: 0, count: min(count, 16_000))
        var remaining = count
        var closed: [MeetingSegment] = []
        while remaining > 0 {
            let size = min(remaining, chunk.count)
            closed += try chunk.withUnsafeBufferPointer { try append(UnsafeBufferPointer(rebasing: $0[0..<size])) }
            remaining -= size
        }
        return closed
    }

    /// Writes any partial frame and closes the open segment.
    @discardableResult
    func finish() throws -> MeetingSegment? {
        if !frame.isEmpty {
            try write(frame)
            frame.removeAll(keepingCapacity: true)
        }
        try flushPending()
        return try closeSegment()
    }

    /// The segment being written, as far as it is on disk.
    var openSegment: MeetingSegment? { current }

    // MARK: - Private

    private func finishFrame() throws -> MeetingSegment? {
        var energy: Float = 0
        for value in frame { energy += value * value }
        let rms = (energy / Float(frame.count)).squareRoot()
        quietSamples = rms < policy.quietRMS ? quietSamples + frame.count : 0
        try write(frame)
        frame.removeAll(keepingCapacity: true)
        guard let current else { return nil }
        let seconds = Double(current.sampleCount + pending.count) / MeetingSegment.sampleRate
        if seconds >= policy.maximumSeconds || (seconds >= policy.minimumSeconds && Double(quietSamples) >= policy.pauseSeconds * MeetingSegment.sampleRate) {
            try flushPending()
            return try closeSegment()
        }
        return nil
    }

    private func write(_ values: [Float]) throws {
        if current == nil { try openSegment(startSample: totalSamples) }
        var peak = current?.peak ?? 0
        for value in values {
            let clipped = value.isFinite ? max(-1, min(1, value)) : 0
            peak = max(peak, abs(clipped))
            pending.append(Int16((clipped * 32_767).rounded()))
        }
        current?.peak = peak
        totalSamples += values.count
        if pending.count >= pending.capacity { try flushPending() }
    }

    private func openSegment(startSample: Int) throws {
        let index = (segments.last?.index ?? 0) + 1
        let name = String(format: "%@-%05d.wav", prefix, index)
        let url = directory.appendingPathComponent(name)
        guard fileManager.createFile(
            atPath: url.path, contents: MeetingWAV.header(sampleCount: 0),
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forUpdating: url)
        try handle?.seekToEnd()
        current = MeetingSegment(index: index, fileName: name, startSample: startSample, sampleCount: 0, peak: 0)
    }

    private func flushPending() throws {
        guard !pending.isEmpty, let handle, var segment = current else { return }
        let bytes = pending.withUnsafeBufferPointer { buffer in
            Data(buffer: UnsafeBufferPointer(start: buffer.baseAddress, count: buffer.count))
        }
        try handle.write(contentsOf: bytes)
        segment.sampleCount += pending.count
        pending.removeAll(keepingCapacity: true)
        // Keep the header current, so the file plays even after a crash.
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: MeetingWAV.header(sampleCount: segment.sampleCount))
        try handle.seekToEnd()
        current = segment
    }

    private func closeSegment() throws -> MeetingSegment? {
        guard let segment = current else { return nil }
        try handle?.synchronize()
        try handle?.close()
        handle = nil
        current = nil
        guard segment.sampleCount > 0 else {
            try? fileManager.removeItem(at: directory.appendingPathComponent(segment.fileName))
            return nil
        }
        segments.append(segment)
        return segment
    }
}
