// MeetingStore.swift
// VocaMac
//
// Private on-disk folder of meetings: one directory per meeting.

import Foundation

/// Reads and writes meeting folders. Thread-safe: it holds no state but the
/// root URL, and each meeting is written by one owner at a time (the
/// coordinator on the main actor).
struct MeetingStore: Sendable {
    static let manifestName = "meeting.json"

    let root: URL

    static var defaultRoot: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return support
            .appendingPathComponent(AppDistribution.storageFolderName, isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }

    func directory(for id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Creates the private folder for a new meeting.
    func createDirectory(for id: UUID) throws -> URL {
        let access: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: access)
        try? FileManager.default.setAttributes(access, ofItemAtPath: root.path)
        let folder = directory(for: id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: access)
        return folder
    }

    func save(_ record: MeetingRecord) throws {
        // Default date encoding: exact, so a saved record equals the live one.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        let url = directory(for: record.id).appendingPathComponent(Self.manifestName)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func load(_ id: UUID) -> MeetingRecord? {
        let url = directory(for: id).appendingPathComponent(Self.manifestName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let record = try? JSONDecoder().decode(MeetingRecord.self, from: data),
              record.id == id,
              record.allSegments.allSatisfy({ item in
                  let name = item.segment.fileName
                  return !name.contains("/") && name.hasSuffix(".wav")
              }) else { return nil }
        return record
    }

    /// Every saved meeting, newest first. Folders without a readable
    /// manifest are skipped, never deleted.
    func loadAll() -> [MeetingRecord] {
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        return folders
            .compactMap { UUID(uuidString: $0.lastPathComponent) }
            .compactMap { load($0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    func delete(_ id: UUID) throws {
        let folder = directory(for: id)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    func url(for segment: MeetingSegment, in id: UUID) -> URL {
        directory(for: id).appendingPathComponent(segment.fileName)
    }

    // MARK: - Recovery

    /// Brings a meeting that was still recording when the app stopped back
    /// to a usable state: repairs each WAV header from its file size,
    /// rebuilds the segment list from the files on disk and marks the meeting
    /// as recorded, so its transcription can run.
    func recoverInterrupted(_ record: MeetingRecord) -> MeetingRecord {
        guard record.status == .recording else { return record }
        var recovered = record
        for speaker in MeetingSpeaker.allCases {
            let segments = recoverSegments(speaker: speaker, in: record.id)
            recovered.updateTrack(speaker) { $0.segments = segments }
        }
        recovered.status = .recorded
        recovered.endedAt = recovered.endedAt ?? Date()
        recovered.notes.append("Die Aufnahme wurde unerwartet beendet. Gesichert sind \(MeetingFormat.duration(recovered.durationSeconds)).")
        return recovered
    }

    /// Segments of one track found on disk, in order, on a contiguous
    /// timeline (dropped audio was already written as silence).
    func recoverSegments(speaker: MeetingSpeaker, in id: UUID) -> [MeetingSegment] {
        let folder = directory(for: id)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasPrefix(speaker.filePrefix + "-") && $0.hasSuffix(".wav") }
            .sorted()
        var start = 0
        var segments: [MeetingSegment] = []
        for name in names {
            let digits = name.dropFirst(speaker.filePrefix.count + 1).dropLast(4)
            guard let index = Int(digits) else { continue }
            let url = folder.appendingPathComponent(name)
            guard let count = MeetingWAV.repair(at: url), count > 0 else { continue }
            let peak = (try? MeetingWAV.readSamples(at: url))?.reduce(Float(0)) { max($0, abs($1)) } ?? 1
            segments.append(MeetingSegment(index: index, fileName: name, startSample: start, sampleCount: count, peak: peak))
            start += count
        }
        return segments
    }
}

/// Formatting shared by views, export and notes.
enum MeetingFormat {
    /// `1:02:03` or `2:03`.
    static func timestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// `1 Std. 5 Min.`, `12 Min.`, `40 Sek.`
    static func duration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total) Sek." }
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        return hours > 0 ? "\(hours) Std. \(minutes) Min." : "\(minutes) Min."
    }
}
