// MeetingSummaryTests.swift
// VocaMacTests
//
// The German summary: word-for-word extraction, and a model whose every
// point must be backed by the transcript.

import XCTest
@testable import VocaMac

final class MeetingSummaryTests: XCTestCase {

    private func line(_ text: String, _ speaker: MeetingSpeaker = .local, at start: Double = 0) -> MeetingTranscriptLine {
        MeetingTranscriptLine(id: "\(speaker.rawValue)-\(Int(start * 10))-0", speaker: speaker, start: start, end: start + 3, text: text)
    }

    private var transcript: [MeetingTranscriptLine] {
        [
            line("Guten Morgen, schön dass ihr da seid.", .local, at: 0),
            line("Wir haben vereinbart, dass der Launch im März stattfindet.", .remote, at: 10),
            line("Ich schicke das Angebot bis Freitag an Petra.", .local, at: 20),
            line("Wer übernimmt eigentlich die Kommunikation mit der Presse?", .remote, at: 30),
            line("Das Budget ist noch offen.", .local, at: 40),
            line("Okay. Super. Ja?", .remote, at: 50),
        ]
    }

    func testExtractionQuotesSentencesIntoTheThreeSections() {
        let summary = MeetingSummarizer.extract(transcript)
        XCTAssertEqual(summary.source, .extractive)
        XCTAssertEqual(summary.agreements.map(\.text), ["Wir haben vereinbart, dass der Launch im März stattfindet."])
        XCTAssertEqual(summary.nextSteps.map(\.text), ["Ich schicke das Angebot bis Freitag an Petra."])
        XCTAssertEqual(summary.openQuestions.map(\.text), [
            "Wer übernimmt eigentlich die Kommunikation mit der Presse?",
            "Das Budget ist noch offen.",
        ])
        XCTAssertEqual(summary.nextSteps.first?.speaker, .local)
        XCTAssertEqual(summary.nextSteps.first?.time, 20)
        let quoted = (summary.agreements + summary.nextSteps + summary.openQuestions).map(\.text)
        let source = transcript.map(\.text).joined(separator: " ")
        XCTAssertTrue(quoted.allSatisfy(source.contains), "Every point is a verbatim quote")
    }

    func testSmallTalkAndEmptyTranscriptsProduceNothing() async {
        XCTAssertTrue(MeetingSummarizer.extract([line("Hallo. Okay. Ja?")]).isEmpty)
        let empty = await MeetingSummarizer(model: nil).summarize([])
        XCTAssertTrue(empty.isEmpty)
    }

    func testExtractionIsDeduplicatedAndCapped() {
        let repeated = (0..<40).map { line("Ich schicke dir Version \($0) bis Freitag.", at: Double($0)) }
            + [line("Ich schicke dir Version 1 bis Freitag.", at: 99)]
        let summary = MeetingSummarizer.extract(repeated, limit: 5)
        XCTAssertEqual(summary.nextSteps.count, 5)
        XCTAssertEqual(Set(summary.nextSteps.map(\.text)).count, 5)
    }

    func testModelPointsMustBeBackedByTheTranscript() async {
        let model = ScriptedSummaryModel(responses: ["""
        V: Der Launch findet im März statt.
        V: Das Team hat sich auf ein Budget von 50000 Euro geeinigt.
        S: Ich schicke das Angebot bis Freitag an Petra.
        S: Thomas bucht die Flüge nach Berlin.
        F: Wer übernimmt die Kommunikation mit der Presse?
        Unformatierte Zeile ohne Präfix
        """])
        let summary = await MeetingSummarizer(model: model).summarize(transcript)
        XCTAssertEqual(summary.source, .appleIntelligence)
        XCTAssertEqual(summary.agreements.map(\.text), ["Der Launch findet im März statt."])
        XCTAssertEqual(summary.nextSteps.map(\.text), ["Ich schicke das Angebot bis Freitag an Petra."])
        XCTAssertEqual(summary.openQuestions.map(\.text), ["Wer übernimmt die Kommunikation mit der Presse?"])
        XCTAssertEqual(summary.agreements.first?.time, 10, "Points point back to the line they came from")
    }

    func testInventedNumbersAreRejectedEvenWhenTheWordsMatch() {
        let chunk = [line("Ich schicke das Angebot bis Freitag an Petra.")]
        XCTAssertNotNil(MeetingSummarizer.grounding(of: "Angebot bis Freitag an Petra schicken", in: chunk))
        XCTAssertNil(MeetingSummarizer.grounding(of: "Angebot bis Freitag, den 13., an Petra schicken", in: chunk))
        XCTAssertNil(MeetingSummarizer.grounding(of: "Und", in: chunk))
    }

    func testFailingUnavailableOrUselessModelFallsBackToExtraction() async {
        let failing = ScriptedSummaryModel(responses: [], error: MeetingTranscriptionError.modelUnavailable)
        let failed = await MeetingSummarizer(model: failing).summarize(transcript)
        XCTAssertEqual(failed.source, .extractive)
        XCTAssertFalse(failed.isEmpty)

        let unavailable = ScriptedSummaryModel(responses: ["V: Der Launch findet im März statt."], unavailableReason: "aus")
        let skipped = await MeetingSummarizer(model: unavailable).summarize(transcript)
        XCTAssertEqual(skipped.source, .extractive)
        XCTAssertTrue(unavailable.prompts.isEmpty, "An unavailable model is never asked")

        let hallucinating = ScriptedSummaryModel(responses: ["S: Maria fliegt nach Tokio."])
        let rejected = await MeetingSummarizer(model: hallucinating).summarize(transcript)
        XCTAssertEqual(rejected.source, .extractive)
    }

    func testLongTranscriptsAreSentInChunks() async {
        let long = (0..<400).map { line("Satz Nummer \($0) über das Projekt und den aktuellen Stand der Planung.", at: Double($0 * 5)) }
        let chunks = MeetingSummarizer.chunks(long, maximumCharacters: 2_000)
        XCTAssertGreaterThan(chunks.count, 10)
        XCTAssertEqual(chunks.flatMap { $0 }.map(\.id), long.map(\.id), "Nothing lost or reordered")
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.map { MeetingSummarizer.promptLine($0).count + 1 }.reduce(0, +), 2_000)
        }
        let model = ScriptedSummaryModel(responses: [])
        _ = await MeetingSummarizer(model: model, chunkCharacters: 2_000).summarize(long)
        XCTAssertEqual(model.prompts.count, chunks.count)
    }

    func testParserAcceptsBulletsAndIgnoresNoise() {
        let parsed = MeetingSummarizer.parse("- V: Eins zwei drei\n• s: Vier fünf\nF:\n-\nText")
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed.first?.1, "Eins zwei drei")
    }
}
