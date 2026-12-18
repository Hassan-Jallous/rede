import Foundation

/// Replays a local file at microphone speed through the regular partial and
/// final decode path. Only enabled by VOCAMAC_LIVE_TIMING=1 in file mode.
/// Timings go to stderr so stdout remains valid JSON. No transcript is logged.
enum LiveTiming {
    // Retain the CLI's original diagnostic stream across Core ML log isolation.
    static let diagnostics: FileHandle? = {
        let descriptor = Darwin.dup(STDERR_FILENO)
        guard descriptor >= 0 else { return nil }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }()

    static func measure(
        _ samples: [Float], transcriber: SpeechTranscribing, language: String?, vocabulary: String
    ) async throws -> VocaTranscription {
        let started = ProcessInfo.processInfo.systemUptime
        guard let stream = transcriber.startStreaming(
            language: language, vocabulary: vocabulary, onPartial: { text in
                report("partial (\(text.count) chars)", since: started)
            }
        ) else { throw CLIError(.transcriptionFailed, "Model not available for live preview") }
        defer { stream.cancel() }
        for offset in stride(from: 0, to: samples.count, by: 800) {
            let end = min(samples.count, offset + 800)
            let deadline = started + Double(end) / 16_000
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
            stream.append(Array(samples[offset..<end]), at: offset)
        }
        let stopped = ProcessInfo.processInfo.systemUptime
        let result = try await stream.finish(expectedSampleCount: samples.count)
        report("final after stop", since: stopped)
        return result
    }

    private static func report(_ label: String, since start: TimeInterval) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        diagnostics?.write(Data("Live \(label): \(Int(elapsed * 1_000)) ms\n".utf8))
    }
}
