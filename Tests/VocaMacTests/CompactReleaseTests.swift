import Foundation
import XCTest
@testable import VocaMac

final class CompactReleaseTests: XCTestCase {
    func testHighlightsAreVerbatimAndNeverIncludePrivateBackgroundOrGuesses() {
        let important = "Das Budget beträgt 4.500 Euro."
        let entries: [MeetingTranscriptLine] = [
            .init(id: "a", speaker: .local, start: 1, end: 2, text: "Hallo, hört ihr mich alle?"),
            .init(id: "b", speaker: .remote, start: 2, end: 3, text: "Ich schicke das Angebot bis Freitag.", correctedVoice: "background"),
            .init(id: "c", speaker: .remote, start: 3, end: 4, text: important),
            .init(id: "d", speaker: .local, start: 4, end: 5, text: "Wir liefern erst am Mittwoch.", needsReview: true)
        ]
        let summary = MeetingSummarizer.extract(entries)
        XCTAssertEqual(summary.highlights?.map(\.text), [important])
        XCTAssertEqual(summary.highlights?.first?.lineID, "c")
    }

    func testLightInstallDoesNotRequireAnLLMOrSpeechWeights() throws {
        let root = MeetingSignal.temporaryDirectory()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            try? FileManager.default.removeItem(at: root)
            defaults.removePersistentDomain(forName: suite)
        }
        let source = root.appendingPathComponent("Source")
        let destination = root.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("silero-vad"), withIntermediateDirectories: true)
        try Data().write(to: source.appendingPathComponent("LiteInstall"))
        try PilotSetup.seed(from: source, support: destination, defaults: defaults, microphone: nil)
        XCTAssertTrue(defaults.bool(forKey: PilotSetup.installed))
        XCTAssertEqual(defaults.string(forKey: PreferenceKey.selectedModelSize), ModelSize.parakeetV3.rawValue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("VocaMac Live/models/cleanup/" + PilotSetup.weights).path))
    }

    func testInvalidImportCannotReplaceAnExistingCacheOrLeavePartialData() throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Source")
        let file = source.appendingPathComponent("weights")
        let destination = root.appendingPathComponent("Destination")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("abc".utf8).write(to: file)
        XCTAssertThrowsError(try LegacySpeechCache.copyChecked(source: source, destination: destination, files: ["weights": "bad"]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        let valid = ["weights": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"]
        try LegacySpeechCache.copyChecked(source: source, destination: destination, files: valid)
        try Data("changed".utf8).write(to: file)
        XCTAssertThrowsError(try LegacySpeechCache.copyChecked(source: source, destination: destination, files: valid))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("weights")), Data("abc".utf8))
    }
}
