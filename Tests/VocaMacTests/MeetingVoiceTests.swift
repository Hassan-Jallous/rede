import XCTest
@testable import VocaMac

final class MeetingVoiceTests: XCTestCase {
    private func record() -> MeetingRecord {
        var result = MeetingRecord(title: "Probe", scope: .systemWide, microphoneName: nil)
        result.lines = [
            .init(id: "local-1-0", speaker: .local, start: 0, end: 1, text: "Guten Tag."),
            .init(id: "remote-1-0", speaker: .remote, start: 2, end: 6,
                  text: "Wir liefern morgen. Ich antworte heute.", wordTimes: [2.1, 2.5, 3, 4.1, 4.5, 5.1])
        ]
        result.status = .done
        return result
    }

    private let turns: [MeetingVoiceTurn] = [
        .init(start: 2, end: 3.5, voice: "1"), .init(start: 4, end: 6, voice: "2")
    ]

    func testWordBoundaryAndChronologicalIdentity() {
        var meeting = record()
        meeting.applyVoices(turns)
        XCTAssertEqual(meeting.displayLines.map(\.voice), ["me", "1", "2"])
        XCTAssertEqual(meeting.lines.map(\.text), ["Guten Tag.", "Wir liefern morgen.", "Ich antworte heute."])
        let original = meeting.lines
        meeting.applyVoices([.init(start: 2, end: 3.5, voice: "2"), .init(start: 4, end: 6, voice: "1")])
        XCTAssertEqual(meeting.lines, original)
    }

    func testOldTranscriptWithoutWordTimesStaysIntact() throws {
        var meeting = record()
        meeting.lines[1].wordTimes = nil
        let data = try JSONEncoder().encode(meeting)
        let legacy = try JSONDecoder().decode(MeetingRecord.self, from: data)
        meeting.applyVoices(turns)
        XCTAssertEqual(meeting.lines.map(\.text), legacy.lines.map(\.text))
        XCTAssertEqual(meeting.lines.last?.voice, "2")
    }

    @MainActor
    func testRenameCorrectionReanalysisRestoreAndExport() async throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var meeting = record()
        _ = try store.createDirectory(for: meeting.id)
        meeting.applyVoices(turns)
        meeting.summary = MeetingSummarizer.extract(meeting.displayLines)
        let coordinator = MeetingCoordinator(store: store, backend: FakeMeetingBackend(), defaults: TestDefaults.store)
        coordinator.finishLoading([meeting])
        let id = meeting.id
        let line = meeting.lines[1].id
        coordinator.renameVoice("1", in: id, name: "  Maria\nKlein ")
        XCTAssertTrue(MeetingExport.markdown(try XCTUnwrap(store.load(id))).contains("Maria Klein"))
        coordinator.correctVoice("background", lineID: line, in: id)
        var saved = try XCTUnwrap(store.load(id))
        XCTAssertEqual(saved.lines[1].voice, "background")
        XCTAssertTrue(saved.summary?.nextSteps.isEmpty == true)
        saved.applyVoices([.init(start: 0, end: 8, voice: "1")])
        XCTAssertEqual(saved.lines[1].voice, "background")
        coordinator.correctVoice(nil, lineID: line, in: id)
        let restored = try XCTUnwrap(store.load(id))
        XCTAssertEqual(restored.lines[1].voice, "1")
        let item = try XCTUnwrap(restored.summary?.nextSteps.first)
        XCTAssertEqual(restored.reference(item), "Maria Klein")
        XCTAssertTrue(MeetingExport.markdown(restored).contains("Maria Klein: Wir liefern morgen."))
    }

    func testLocalHighlightsMustComeFromTheOriginal() {
        let items = (1...4).map { MeetingSummaryItem(text: "Satz \($0)") }
        XCTAssertEqual(MeetingLocalNotes.select("3, 2, 3", from: items), [items[1], items[2]])
        XCTAssertTrue(MeetingLocalNotes.select("4,9", from: items).isEmpty)
        XCTAssertTrue(MeetingLocalNotes.select("Neue Zusage 2", from: items).isEmpty)
    }

    func testPCMReaderCrossesFileBoundariesAndPadsTail() throws {
        let root = MeetingSignal.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MeetingStore(root: root)
        var meeting = record()
        let folder = try store.createDirectory(for: meeting.id)
        let writer = MeetingTrackWriter(directory: folder, prefix: "remote")
        _ = try writer.append([0.1, 0.2])
        _ = try writer.finish()
        _ = try writer.append([-0.2, -0.1])
        _ = try writer.finish()
        meeting.remote.segments = writer.segments
        let source = try MeetingTrackSource(record: meeting, store: store)
        var output = [Float](repeating: 1, count: 4)
        try source.copySamples(into: &output, offset: 1, count: 4)
        for (a, b) in zip(output, [Float(0.2), -0.2, -0.1, 0]) { XCTAssertEqual(a, b, accuracy: 0.0001) }
    }
}
