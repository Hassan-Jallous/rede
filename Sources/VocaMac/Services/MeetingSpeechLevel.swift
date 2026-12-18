import Foundation

/// A speech-level riding pass for just the recognition copy. A loud participant
/// must not determine gain for an entire track. Both tracks use independent gains.
enum MeetingSpeechLevel {
    static let hop = 320 // 20 ms at 16 kHz

    static func isVeryQuiet(_ samples: ArraySlice<Float>) -> Bool {
        guard !samples.isEmpty else { return true }
        let energy = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return energy < Float(samples.count) * 0.0032 * 0.0032
    }

    static func prepare(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        var levels: [Float] = []
        var peaks: [Float] = []
        for start in stride(from: 0, to: samples.count, by: hop) {
            let end = min(start + hop, samples.count)
            var sum: Float = 0
            var peak: Float = 0
            for i in start..<end {
                let sample = samples[i]
                sum += sample * sample
                peak = max(peak, abs(sample))
            }
            levels.append((sum / Float(end - start)).squareRoot())
            peaks.append(peak)
        }

        // Estimate the background across this bounded window. Do not chase
        // steady noise. The upper bound also lets continuous speech through.
        let floor = levels.sorted()[levels.count / 8]
        let threshold = max(0.00030, min(0.002, floor * 1.6))
        var gain: Float = 1
        var output = samples
        for index in levels.indices {
            // Look ahead for loud onsets and hold gain across short pauses.
            let region = max(0, index - 12)..<min(index + 10, levels.count)
            let loudest = levels[region].max() ?? 0
            let target = loudest < threshold ? Float(1) : min(24, max(1, 0.022 / loudest))
            let next = gain + (target - gain) * (target < gain ? 0.45 : 0.15)
            let ceiling = max(1, 0.96 / max(0.001, peaks[index]))
            let first = min(gain, ceiling)
            gain = min(next, ceiling)
            guard first != 1 || gain != 1 else { continue }
            let start = index * hop
            let end = min(start + hop, samples.count)
            let delta = (gain - first) / Float(min(32, end - start))
            for i in start..<end {
                output[i] *= first + Float(min(32, i - start + 1)) * delta
            }
        }
        return output
    }
}
