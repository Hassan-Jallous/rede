import Foundation
import FluidAudio
import CoreML

struct MeetingVoiceTurn: Sendable {
    let start: Double
    let end: Double
    let voice: String
}

protocol MeetingDiarizing: Sendable {
    func analyze(_ record: MeetingRecord, store: MeetingStore, count: Int?) async throws -> [MeetingVoiceTurn]
}

/// Present the existing PCM segments as one logical track. Only the requested
/// windows are read. No extra recording or whole-call Float array is created.
struct MeetingTrackSource: AudioSampleSource {
    let sampleCount: Int
    let segments: [MeetingSegment]
    let directory: URL

    init(record: MeetingRecord, store: MeetingStore) throws {
        directory = store.directory(for: record.id)
        segments = record.remote.segments
        var offset = 0
        for segment in segments {
            guard segment.startSample == offset, segment.sampleCount > 0,
                  segment.sampleCount <= 480_000, !segment.fileName.contains("/") else {
                throw MeetingTranscriptionError.unreadableAudio(segment.fileName)
            }
            offset += segment.sampleCount
        }
        sampleCount = offset
    }

    func copySamples(into destination: UnsafeMutablePointer<Float>, offset: Int, count: Int) throws {
        guard count > 0 else { return }
        guard offset >= 0, offset <= sampleCount else { throw CocoaError(.fileReadCorruptFile) }
        var lower = 0
        var upper = segments.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if segments[mid].startSample + segments[mid].sampleCount <= offset { lower = mid + 1 } else { upper = mid }
        }
        var written = 0
        for segment in segments.dropFirst(lower) {
            guard written < count else { break }
            try Task.checkCancellation()
            let first = offset + written - segment.startSample
            let take = min(segment.sampleCount - first, count - written)
            let url = directory.appendingPathComponent(segment.fileName)
            let data = try Data(contentsOf: url, options: .alwaysMapped)
            guard data.count == MeetingWAV.headerSize + 2 * segment.sampleCount else {
                throw MeetingTranscriptionError.unreadableAudio(segment.fileName)
            }
            data.withUnsafeBytes { raw in
                let start = MeetingWAV.headerSize + first * 2
                for i in 0..<take {
                    let value = raw.loadUnaligned(fromByteOffset: start + i * 2, as: Int16.self)
                    destination[written + i] = Float(Int16(littleEndian: value)) / 32_768
                }
            }
            written += take
        }
        if written < count { (destination + written).update(repeating: 0, count: count - written) }
    }
}

/// Model files are loaded directly from the signed bundle. Never invoke a
/// downloader or retain the model's voice embeddings after this analysis.
struct MeetingDiarizer: MeetingDiarizing {
    var directory: URL? = Bundle.main.resourceURL?.appendingPathComponent("BundledModels/speaker-diarization")

    func analyze(_ record: MeetingRecord, store: MeetingStore, count: Int?) async throws -> [MeetingVoiceTurn] {
        guard #available(macOS 15, *), let directory else { throw MeetingTranscriptionError.modelUnavailable }
        let source = try MeetingTrackSource(record: record, store: store)
        guard source.sampleCount > 0 else { return [] }
        try Task.checkCancellation()
        let config = count.map { OfflineDiarizerConfig().withSpeakers(exactly: $0) } ?? .default
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: try Self.models(in: directory))
        let result = try await manager.process(audioSource: source, audioLoadingSeconds: 0)
        try Task.checkCancellation()
        let offset = record.remote.startOffset
        var labels: [String: String] = [:]
        var turns: [MeetingVoiceTurn] = []
        for segment in result.segments.sorted(by: { $0.startTimeSeconds < $1.startTimeSeconds }) {
            let start = Double(segment.startTimeSeconds)
            let end = Double(segment.endTimeSeconds)
            guard start.isFinite, end.isFinite, end > start else { continue }
            let label = labels[segment.speakerId] ?? String(labels.count + 1)
            labels[segment.speakerId] = label
            turns.append(MeetingVoiceTurn(start: start + offset, end: end + offset, voice: label))
        }
        return turns
    }

    private static func models(in directory: URL) throws -> OfflineDiarizerModels {
        struct Parameters: Decodable {
            struct Tensor: Decodable { let data_base64: Data }
            let tensors: [String: Tensor]
        }
        let data = try Data(contentsOf: directory.appendingPathComponent("plda-parameters.json"))
        guard let bytes = try JSONDecoder().decode(Parameters.self, from: data).tensors["psi"]?.data_base64,
              bytes.count == 128 * MemoryLayout<Float>.size else { throw CocoaError(.fileReadCorruptFile) }
        let psi = bytes.withUnsafeBytes { raw in
            (0..<128).map { Double(raw.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self)) }
        }
        func load(_ name: String, units: MLComputeUnits = .all) throws -> MLModel {
            let config = MLModelConfiguration()
            config.computeUnits = units
            return try MLModel(contentsOf: directory.appendingPathComponent(name + ".mlmodelc"), configuration: config)
        }
        return try OfflineDiarizerModels(
            segmentationModel: load("Segmentation"), fbankModel: load("FBank", units: .cpuOnly),
            embeddingModel: load("Embedding"), pldaRhoModel: load("PldaRho"),
            pldaPsi: psi, compilationDuration: 0
        )
    }
}
