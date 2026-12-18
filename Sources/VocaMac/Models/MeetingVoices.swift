import Foundation

extension MeetingTranscriptLine {
    var voice: String { correctedVoice ?? automaticVoice ?? (speaker == .local ? "me" : "unknown") }
    var includedInNotes: Bool { voice != "background" && (needsReview != true || correctedVoice != nil) }
}

extension MeetingRecord {
    var numberedVoices: [String] {
        Set(lines.flatMap { [$0.voice, $0.automaticVoice ?? ""] }.compactMap(Int.init)).sorted().map(String.init)
    }

    func voiceName(_ voice: String) -> String {
        if let name = voiceNames?[voice], !name.isEmpty { return name }
        switch voice {
        case "me": return "Ich"
        case "background": return "Hintergrund"
        case "unknown": return "Gegenüber"
        default: return "Person " + voice
        }
    }

    func reference(_ item: MeetingSummaryItem) -> String? {
        if let id = item.lineID, let line = lines.first(where: { $0.id == id }) { return voiceName(line.voice) }
        return item.speaker?.displayName
    }

    /// Only use chronological turns that intersect this utterance. An existing
    /// correction always wins, including when a new count was requested.
    mutating func applyVoices(_ turns: [MeetingVoiceTurn]) {
        let sorted = turns.sorted { $0.start < $1.start }
        var first = 0
        var resolved: [MeetingTranscriptLine] = []
        for line in lines.sorted(by: MeetingTranscriptAssembler.order) {
            guard line.speaker == .remote, line.correctedVoice == nil else {
                resolved.append(line)
                continue
            }
            while first < sorted.count, sorted[first].end <= line.start { first += 1 }
            let active = sorted.dropFirst(first).prefix { $0.start < line.end }.filter { $0.end > line.start }
            resolved += Self.assign(line, turns: active)
        }
        // Cluster numbers may be permuted by a new count. Match the new
        // groups to old time spans instead of silently swapping names.
        let mapping = Self.stableLabels(old: lines, new: resolved)
        for index in resolved.indices where resolved[index].correctedVoice == nil {
            if let voice = resolved[index].automaticVoice { resolved[index].automaticVoice = mapping[voice] ?? voice }
        }
        lines = resolved
    }

    private static func stableLabels(old: [MeetingTranscriptLine], new: [MeetingTranscriptLine]) -> [String: String] {
        let previous = old.filter { $0.speaker == .remote && $0.automaticVoice != nil }.sorted { $0.start < $1.start }
        guard !previous.isEmpty else { return [:] }
        var scores: [String: [String: Double]] = [:]
        var cursor = 0
        for line in new where line.correctedVoice == nil {
            guard let voice = line.automaticVoice else { continue }
            while cursor < previous.count, previous[cursor].end <= line.start { cursor += 1 }
            for prior in previous.dropFirst(cursor).prefix(while: { $0.start < line.end }) {
                guard let label = prior.automaticVoice else { continue }
                let duration = min(prior.end, line.end) - max(prior.start, line.start)
                if duration > 0 { scores[voice, default: [:]][label, default: 0] += duration }
            }
        }
        var mapping: [String: String] = [:]
        var used = Set(old.compactMap(\.correctedVoice))
        let candidates = scores.flatMap { voice, votes in votes.map { (voice, $0.key, $0.value) } }
        for (voice, label, _) in candidates.sorted(by: { $0.2 == $1.2 ? ($0.0, $0.1) < ($1.0, $1.1) : $0.2 > $1.2 }) {
            guard mapping[voice] == nil, !mapping.values.contains(label) else { continue }
            mapping[voice] = label
            used.insert(label)
        }
        used.formUnion(previous.compactMap(\.automaticVoice))
        var next = 1
        for line in new where line.correctedVoice == nil {
            guard let voice = line.automaticVoice, mapping[voice] == nil else { continue }
            while used.contains(String(next)) { next += 1 }
            mapping[voice] = String(next)
            used.insert(String(next))
        }
        return mapping
    }

    private static func assign(_ line: MeetingTranscriptLine, turns: [MeetingVoiceTurn]) -> [MeetingTranscriptLine] {
        var votes: [String: Double] = [:]
        for turn in turns {
            votes[turn.voice, default: 0] += min(turn.end, line.end) - max(turn.start, line.start)
        }
        var single = line
        single.automaticVoice = votes.keys.sorted().max { votes[$0, default: 0] < votes[$1, default: 0] }
        guard votes.count > 1, let times = line.wordTimes, !times.isEmpty else { return [single] }
        let words = line.text.split(whereSeparator: \.isWhitespace)
        guard words.count == times.count else { return [single] }

        var groups: [(start: Int, voice: String)] = []
        for (index, time) in times.enumerated() {
            guard let closest = turns.min(by: {
                max(0, $0.start - time, time - $0.end) < max(0, $1.start - time, time - $1.end)
            }) else { continue }
            if groups.last?.voice != closest.voice { groups.append((index, closest.voice)) }
        }
        guard groups.count > 1 else { return [single] }
        var result: [MeetingTranscriptLine] = []
        for (index, group) in groups.enumerated() {
            let next = index + 1 < groups.count ? groups[index + 1].start : words.count
            let start = index == 0 ? line.start : times[group.start]
            let end = next == words.count ? line.end : times[next]
            guard end > start else { return [single] }
            var part = line
            if index > 0 { part.id += ".w" + String(group.start) }
            part.start = start
            part.end = end
            part.text = words[group.start..<next].joined(separator: " ")
            part.wordTimes = Array(times[group.start..<next])
            part.automaticVoice = group.voice
            result.append(part)
        }
        return result
    }
}
