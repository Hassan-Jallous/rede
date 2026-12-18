// MeetingExport.swift
// VocaMac
//
// Text versions of a meeting for Copy and Export.

import Foundation

enum MeetingExport {
    /// Markdown with the summary, then the transcript with timestamps.
    static func markdown(_ record: MeetingRecord) -> String {
        var parts: [String] = ["# \(record.title)", ""]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        parts.append("\(formatter.string(from: record.createdAt)) · \(MeetingFormat.duration(record.durationSeconds))")
        parts.append(record.scope.disclosure)
        parts.append("")
        if let summary = record.summary, !summary.isEmpty {
            parts.append("## Zusammenfassung")
            parts.append("_\(summary.source.displayName)_")
            parts.append("")
            parts += section("Kurzüberblick", summary.highlights ?? [], record)
            parts += section("Vereinbarungen", summary.agreements, record)
            parts += section("Nächste Schritte", summary.nextSteps, record)
            parts += section("Offene Fragen", summary.openQuestions, record)
        }
        parts.append("## Transkript")
        parts.append("")
        parts.append(transcript(record))
        return parts.joined(separator: "\n")
    }

    /// One line per utterance: `[0:12] Ich: …`.
    static func transcript(_ record: MeetingRecord) -> String {
        record.displayLines
            .map { "[\(MeetingFormat.timestamp($0.start))] \(record.voiceName($0.voice))\($0.needsReview == true && $0.correctedVoice == nil ? " (leise, prüfen)" : ""): \($0.text)" }
            .joined(separator: "\n")
    }

    private static func section(_ title: String, _ items: [MeetingSummaryItem], _ record: MeetingRecord) -> [String] {
        guard !items.isEmpty else { return [] }
        var lines = ["### \(title)"]
        for item in items {
            let reference = [item.time.map { MeetingFormat.timestamp($0) }, record.reference(item)]
                .compactMap { $0 }
                .joined(separator: ", ")
            lines.append("- \(item.text)" + (reference.isEmpty ? "" : " (\(reference))"))
        }
        lines.append("")
        return lines
    }

    /// A file name without characters Finder or other systems reject.
    static func fileName(for record: MeetingRecord, extension ext: String) -> String {
        let cleaned = record.title
            .components(separatedBy: CharacterSet(charactersIn: "/\\:?%*|\"<>"))
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (cleaned.isEmpty ? "Meeting" : cleaned) + "." + ext
    }
}
