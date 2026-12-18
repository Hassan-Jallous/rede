// MeetingAudioRing.swift
// VocaMac
//
// Bounded hand-off between a Core Audio callback and the meeting disk writer.

import CoreAudio
import Darwin
import Foundation

/// A fixed-size, single-producer / single-consumer sample buffer between a
/// Core Audio I/O callback and the meeting writer.
///
/// The producer side never blocks, never allocates and never touches the
/// disk: it takes the lock only with `os_unfair_lock_trylock` and drops the
/// buffer when the lock or the space is not available. Dropped frames are
/// counted, and the writer replaces them with silence so both tracks keep a
/// continuous timeline. Memory is fixed at `capacity` samples, however long
/// the meeting runs.
///
/// Unchecked: the indices and counters are guarded by `lock`. The sample
/// storage is written by the producer only inside the free region and read
/// by the consumer only inside the filled region; the lock hand-off orders
/// both. `writerLostFrames` is touched only by the single producer thread.
final class MeetingAudioRing: @unchecked Sendable {

    /// What one drain returned.
    struct Drained: Equatable {
        /// Samples copied into the destination, oldest first.
        var frames: Int
        /// Frames lost after those samples (buffer full); the writer
        /// replaces them with silence.
        var droppedAfter: Int
        var paddedLoss: Int = 0
    }

    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Guarded by `lock`.
    private var readIndex = 0
    private var count = 0
    private var dropped = 0
    private var paddedLoss = 0
    private var totalReceived: Int64 = 0
    private var peak: Float = 0
    private var firstHostTime: UInt64 = 0
    // Producer thread only.
    private var writerLostFrames = 0

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        storage = UnsafeMutablePointer<Float>.allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
        lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    // MARK: - Producer (real-time thread)

    /// Mixes a Core Audio buffer list to mono and stores it. Real-time safe.
    /// Returns false when the format is not 32-bit float PCM.
    @discardableResult
    func write(
        _ input: UnsafePointer<AudioBufferList>,
        format: AudioStreamBasicDescription,
        hostTime: UInt64 = 0
    ) -> Bool {
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return false }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let channels = max(1, Int(format.mChannelsPerFrame))
        if format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 {
            let available = min(channels, buffers.count)
            guard available > 0 else { return true }
            var frames = Int.max
            for index in 0..<available {
                frames = min(frames, Int(buffers[index].mDataByteSize) / MemoryLayout<Float>.size)
            }
            guard frames > 0, frames != Int.max else { return true }
            store(frames: frames, hostTime: hostTime) { frame in
                var sum: Float = 0
                for channel in 0..<available {
                    if let data = buffers[channel].mData?.assumingMemoryBound(to: Float.self) {
                        sum += data[frame]
                    }
                }
                return sum / Float(available)
            }
        } else {
            guard let first = buffers.first,
                  let data = first.mData?.assumingMemoryBound(to: Float.self) else { return true }
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            guard frames > 0 else { return true }
            store(frames: frames, hostTime: hostTime) { frame in
                var sum: Float = 0
                let base = frame * channels
                for channel in 0..<channels { sum += data[base + channel] }
                return sum / Float(channels)
            }
        }
        return true
    }

    /// Stores already-mono samples. Real-time safe; used by tests and by
    /// sources that deliver mono audio.
    func write(mono samples: UnsafeBufferPointer<Float>, hostTime: UInt64 = 0) {
        guard let base = samples.baseAddress, !samples.isEmpty else { return }
        store(frames: samples.count, hostTime: hostTime) { base[$0] }
    }

    /// Convenience for tests.
    func write(mono samples: [Float]) {
        samples.withUnsafeBufferPointer { write(mono: $0) }
    }

    private func store(frames: Int, hostTime: UInt64, sample: (Int) -> Float) {
        guard os_unfair_lock_trylock(lock) else {
            // The consumer is updating its indices. Never wait on a real-time
            // thread: remember the loss and pad it on the next write.
            writerLostFrames += frames
            return
        }
        defer { os_unfair_lock_unlock(lock) }
        if firstHostTime == 0, hostTime != 0 { firstHostTime = hostTime }
        totalReceived += Int64(frames + writerLostFrames)
        // Earlier trylock losses come before these frames: write them as
        // silence first, so the timeline stays in order.
        if writerLostFrames > 0 {
            let pad = min(writerLostFrames, capacity - count)
            if dropped == 0 {
                for _ in 0..<pad { append(0) }
                paddedLoss += pad
                dropped += writerLostFrames - pad
            } else {
                dropped += writerLostFrames
            }
            writerLostFrames = 0
        }
        // Once anything was dropped, later frames must not jump ahead of the
        // drop; they are dropped too until the consumer drains.
        guard dropped == 0 else { dropped += frames; return }
        let space = capacity - count
        let accepted = min(space, frames)
        var localPeak = peak
        for frame in 0..<accepted {
            let value = sample(frame)
            let magnitude = abs(value)
            if magnitude > localPeak { localPeak = magnitude }
            append(value)
        }
        peak = localPeak
        dropped += frames - accepted
    }

    /// Lock must be held.
    private func append(_ value: Float) {
        storage[(readIndex + count) % capacity] = value
        count += 1
    }

    // MARK: - Consumer (writer queue)

    /// Moves up to `destination.count` samples out of the ring. Dropped
    /// frames are reported only once all samples before them were taken.
    func drain(into destination: UnsafeMutableBufferPointer<Float>) -> Drained {
        guard let target = destination.baseAddress, !destination.isEmpty else { return Drained(frames: 0, droppedAfter: 0) }
        os_unfair_lock_lock(lock)
        let available = count
        let start = readIndex
        os_unfair_lock_unlock(lock)

        let frames = min(available, destination.count)
        let firstPart = min(frames, capacity - start)
        if firstPart > 0 { target.update(from: storage + start, count: firstPart) }
        if frames > firstPart { (target + firstPart).update(from: storage, count: frames - firstPart) }

        os_unfair_lock_lock(lock)
        readIndex = (readIndex + frames) % capacity
        count -= frames
        var lost = 0
        if count == 0 {
            lost = dropped
            dropped = 0
        }
        let padded = paddedLoss
        paddedLoss = 0
        os_unfair_lock_unlock(lock)
        return Drained(frames: frames, droppedAfter: lost, paddedLoss: padded)
    }

    /// The loudest sample since the last call, for level meters.
    func takePeak() -> Float {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        let value = peak
        peak = 0
        return value
    }

    /// Frames the producer has delivered so far, including dropped ones.
    var framesReceived: Int64 {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return totalReceived
    }

    /// Host time of the first delivered buffer, or 0 before any arrived.
    var firstBufferHostTime: UInt64 {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return firstHostTime
    }

    /// Samples waiting to be drained.
    var pendingCount: Int {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return count
    }
}

// MARK: - Resampling

/// Streaming box-filter resampler to 16 kHz. State carries across calls, so
/// chunk boundaries never add or lose samples: after N input samples exactly
/// `N * 16000 / inputRate` (rounded down) outputs have been produced.
struct MeetingStreamResampler {
    static let outputRate = 16_000

    let inputRate: Int
    private var phase: Int64 = 0
    private var sum: Float = 0
    private var summed = 0
    private var last: Float = 0

    init(inputRate: Double) {
        let rounded = inputRate.isFinite ? Int(inputRate.rounded()) : Self.outputRate
        self.inputRate = max(1, rounded)
    }

    /// Appends the 16 kHz version of `input` to `output`.
    mutating func process(_ input: UnsafeBufferPointer<Float>, into output: inout [Float]) {
        if inputRate == Self.outputRate {
            output.append(contentsOf: input)
            return
        }
        let inRate = Int64(inputRate)
        let outRate = Int64(Self.outputRate)
        for value in input {
            sum += value
            summed += 1
            phase += outRate
            while phase >= inRate {
                if summed > 0 {
                    last = sum / Float(summed)
                    sum = 0
                    summed = 0
                }
                output.append(last)
                phase -= inRate
            }
        }
    }
}
