import Foundation

extension MeetingCoordinator {
    func renameVoice(_ voice: String, in id: UUID, name: String) {
        guard record(id)?.status == .done, Int(voice) != nil else { return }
        let clean = String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(60))
        mutate(id) {
            var names = $0.voiceNames ?? [:]
            names[voice] = clean.isEmpty ? nil : clean
            $0.voiceNames = names
        }
    }

    func correctVoice(_ voice: String?, lineID: String, in id: UUID) {
        guard let record = record(id), record.status == .done,
              let index = record.lines.firstIndex(where: { $0.id == lineID }) else { return }
        mutate(id) { meeting in
            let wasIncluded = meeting.lines[index].includedInNotes
            meeting.lines[index].correctedVoice = voice
            // Changing a name doesn't require another model pass. A changed
            // inclusion decision immediately removes stale tasks, even offline.
            if wasIncluded != meeting.lines[index].includedInNotes {
                meeting.summary = MeetingSummarizer.extract(meeting.displayLines)
            }
        }
    }

    func reanalyzeVoices(_ id: UUID, count: Int?) {
        guard let record = record(id), record.status == .done, !record.remote.segments.isEmpty,
              count.map({ (1...12).contains($0) }) ?? true else { return }
        mutate(id) {
            $0.requestedVoiceCount = count
            $0.voiceAnalysisDone = false
            $0.status = .recorded
        }
        scheduleTranscription(id)
    }

    func refreshNotes(_ id: UUID) {
        guard record(id)?.status == .done else { return }
        mutate(id) { $0.status = .recorded }
        scheduleTranscription(id)
    }

    func analyzeVoices(_ record: MeetingRecord) async {
        let id = record.id
        guard let diarizer, record.voiceAnalysisDone != true,
              !record.remote.segments.isEmpty, record.lines.contains(where: { $0.speaker == .remote }) else { return }
        showVoiceProgress(id)
        do {
            let turns = try await diarizer.analyze(record, store: store, count: record.requestedVoiceCount)
            try Task.checkCancellation()
            guard !turns.isEmpty else { throw MeetingTranscriptionError.modelUnavailable }
            let revised = await Self.resolveTurns(record, turns)
            guard !Task.isCancelled else { return }
            mutate(id) {
                guard $0.lines == record.lines else { return }
                $0.lines = revised.lines
                $0.voiceAnalysisDone = true
                $0.voiceIssue = $0.numberedVoices.isEmpty ? "Keine eindeutigen Stimmen gefunden." : nil
            }
        } catch {
            guard !Task.isCancelled else { return }
            mutate(id) {
                $0.voiceAnalysisDone = true
                $0.voiceIssue = "Die Stimmen konnten nicht getrennt werden. Du kannst sie manuell zuordnen oder die Analyse wiederholen."
            }
            VocaLogger.warning(.general, "Meeting speaker analysis unavailable")
        }
    }

    private nonisolated static func resolveTurns(_ record: MeetingRecord, _ turns: [MeetingVoiceTurn]) async -> MeetingRecord {
        var result = record
        result.applyVoices(turns)
        return result
    }
}
