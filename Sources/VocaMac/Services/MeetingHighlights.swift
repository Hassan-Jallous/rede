import Foundation

/// Select up to three complete source sentences. Prefer decisions, costs,
/// constraints and commitments. The full transcript remains the authority.
enum MeetingHighlights {
    private struct Candidate {
        var item: MeetingSummaryItem
        var position: Int
        var tokens: Set<String>
        var score: Int
    }

    static func select(_ lines: [MeetingTranscriptLine]) -> [MeetingSummaryItem] {
        var choices: [Candidate] = []
        var seen: Set<String> = []
        for line in lines where line.includedInNotes {
            for text in MeetingSummarizer.sentences(line.text) {
                let words = MeetingTranscriptAssembler.words(text)
                guard words.count >= 4, !text.hasSuffix("?"), seen.insert(words.joined(separator: " ")).inserted else { continue }
                let tokens = Set(words.filter { $0.count >= 4 })
                let score = rank(text.lowercased(), words: Set(words))
                guard score > 0 else { continue }
                let item = MeetingSummaryItem(text: text, speaker: line.speaker, time: line.start, lineID: line.id)
                choices.append(Candidate(item: item, position: choices.count, tokens: tokens, score: score))
            }
        }
        var selected: [Candidate] = []
        for choice in choices.sorted(by: { $0.score == $1.score ? $0.position < $1.position : $0.score > $1.score }) {
            if selected.contains(where: { prior in
                let common = prior.tokens.intersection(choice.tokens).count
                return common >= 2 && common * 4 >= min(prior.tokens.count, choice.tokens.count) * 3
            }) { continue }
            selected.append(choice)
            if selected.count == 3 { break }
        }
        return selected.sorted { $0.position < $1.position }.map(\.item)
    }

    private static func rank(_ text: String, words: Set<String>) -> Int {
        if ["früher", "damals", "ursprünglich", "letztes jahr", "bisher waren", "ursprünglicher"]
            .contains(where: text.contains) { return 0 }
        var points = 0
        switch MeetingSummarizer.classify(text) {
        case .agreement: points += 9
        case .nextStep: points += 6
        case .openQuestion: points += 2
        case nil: break
        }
        if !words.isDisjoint(with: ["budget", "kosten", "euro", "preis", "angebot", "frist", "deadline", "liefertermin"]) { points += 5 }
        if !words.isDisjoint(with: ["benötigen", "brauchen", "wichtig", "ziel", "voraussetzung", "freigabe", "priorität",
                                   "begrenzen", "bestätigt", "fix", "verbindlich", "entscheiden", "starten", "verschieben"]) { points += 4 }
        if !words.isDisjoint(with: ["montag", "dienstag", "mittwoch", "donnerstag", "freitag", "morgen", "heute", "spätestens"]) { points += 2 }
        if points > 0, text.contains(where: \.isNumber) { points += 2 }
        return points
    }
}
