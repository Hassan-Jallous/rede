import XCTest
@testable import VocaMac

final class MeetingReviewTests: XCTestCase {
    private func line(_ text: String, side: MeetingSpeaker = .remote, quiet: Bool = false) -> MeetingTranscriptLine {
        MeetingTranscriptLine(id: side.rawValue, speaker: side, start: 1, end: 3, text: text, needsReview: quiet)
    }

    func testBackgroundVoiceRemainsInTranscriptButCannotCommitAnyone() async {
        let quiet = line("Ich schicke morgen das Angebot.", quiet: true)
        var record = MeetingRecord(title: "Dialog", scope: .systemWide, microphoneName: nil)
        record.lines = [quiet]
        let model = ScriptedSummaryModel(responses: ["S: Ich schicke morgen das Angebot."])
        let summary = await MeetingSummarizer(model: model).summarize(record.lines)
        XCTAssertTrue(summary.isEmpty)
        XCTAssertTrue(MeetingExport.transcript(record).contains("leise"))
        XCTAssertTrue(MeetingExport.transcript(record).contains("Angebot"))
    }

    func testDoNotConfuseOppositeSentencesWithEchoOrAgreement() {
        let offered = line("Wir haben den Start vereinbart.")
        let declined = line("Wir haben den Start nicht vereinbart.", side: .local)
        XCTAssertEqual(MeetingTranscriptAssembler.assemble([offered, declined]).count, 2)
        XCTAssertTrue(MeetingSummarizer.extract([declined]).agreements.isEmpty)
        XCTAssertNil(MeetingSummarizer.grounding(of: offered.text, in: [declined]))
    }

    func testPriceCannotComeFromAnotherSentence() {
        let call = line("Die Kampagne kostet 2.000 Euro. Die Fotos kosten 500 Euro.")
        XCTAssertNil(MeetingSummarizer.grounding(of: "Die Kampagne kostet 500 Euro.", in: [call]))
        XCTAssertNotNil(MeetingSummarizer.grounding(of: "Die Kampagne kostet 2.000 Euro.", in: [call]))
    }

    func testSharedWebKitHelperIsNotCapturedAsSafari() {
        let helper = MeetingAudioProcess(objectID: 1, pid: 1, bundleID: "com.apple.WebKit.GPU", isRunningInput: true, isRunningOutput: true)
        XCTAssertTrue(MeetingCallDetector.processObjects(for: "com.apple.Safari", among: [helper]).isEmpty)
    }
}
