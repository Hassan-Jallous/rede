// MeetingDetailView.swift
// VocaMac
//
// One meeting: status, summary, transcript, playback, copy, export, retry
// and delete.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MeetingDetailView: View {
    @ObservedObject var coordinator: MeetingCoordinator
    @ObservedObject private var player = MeetingPlayer.shared
    let record: MeetingRecord
    @State private var confirmsDelete = false
    @State private var notice: String?

    enum Tab: String, CaseIterable {
        case notes = "Notizen"
        case transcript = "Transkript"
        case people = "Personen"
    }
    @State private var tab: Tab
    @State private var renaming = false
    @State private var titleDraft = ""

    init(coordinator: MeetingCoordinator, record: MeetingRecord, initialTab: Tab = .notes) {
        self.coordinator = coordinator
        self.record = record
        _tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if record.status == .done {
                HStack(spacing: 22) {
                    ForEach(Tab.allCases, id: \.self) { option in
                        Button { tab = option } label: {
                            Text(option.rawValue).font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(tab == option ? Color.primary : Color.secondary)
                                .padding(.vertical, 9)
                                .overlay(alignment: .bottom) {
                                    if tab == option { Capsule().fill(VocaDesign.accent).frame(height: 2) }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(tab == option ? .isSelected : [])
                    }
                    Spacer()
                }
                .overlay(alignment: .bottom) { Divider() }
            }
            if let notice {
                Text(notice).font(.callout).foregroundStyle(.secondary)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { self.notice = nil }
                    }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    infoNotes
                    if record.status != .done || tab == .transcript {
                        transcript
                    } else if tab == .people {
                        MeetingSpeakerControls(coordinator: coordinator, record: record)
                    } else if let summary = record.summary {
                        MeetingSummaryView(summary: summary, record: record, canPlay: !coordinator.isRecording) { time in
                            player.play(record, from: max(0, time - 0.3), store: coordinator.store)
                        }
                    } else {
                        Text("Für dieses Meeting gibt es noch keine Notizen.").foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(.vertical, 4)
            }
            .id(tab)
        }
        .padding(.horizontal, 25).padding(.top, 22).padding(.bottom, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .alert("Meeting umbenennen", isPresented: $renaming) {
            TextField("Titel", text: $titleDraft)
            Button("Abbrechen", role: .cancel) {}
            Button("Speichern") { coordinator.rename(record.id, to: titleDraft) }
                .disabled(titleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .confirmationDialog(
            "Meeting löschen?", isPresented: $confirmsDelete, titleVisibility: .visible
        ) {
            Button("Audio, Transkript und Zusammenfassung löschen", role: .destructive) {
                if player.playingMeeting == record.id { player.stop() }
                coordinator.delete(record.id)
            }
        } message: {
            Text("Das lässt sich nicht widerrufen.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .bottom, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(record.title).font(VocaDesign.display(24)).lineLimit(2)
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.white.opacity(0.86))
                }
                Spacer(minLength: 0)
                actions.padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
                    .overlay(Capsule().strokeBorder(.white.opacity(0.18)))
            }
            .foregroundStyle(.white)
            .tint(.white)
            .environment(\.colorScheme, .dark)
            .padding(17)
            .frame(maxWidth: .infinity, minHeight: 108, alignment: .bottomLeading)
            .background { MeetingArtwork() }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            if let progress = coordinator.progress[record.id], progress.phase == .transcribing, progress.total > 0 {
                ProgressView(value: progress.fraction)
                    .frame(maxWidth: 260)
            } else if coordinator.progress[record.id]?.phase == .summarizing || coordinator.progress[record.id]?.phase == .voices {
                ProgressView().controlSize(.small)
            }
            if let error = record.lastError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(VocaDesign.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var subtitle: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return [
            formatter.string(from: record.createdAt),
            record.status == .recording ? nil : MeetingFormat.duration(record.durationSeconds),
            record.status == .done ? nil : MeetingStatusText.text(record, progress: coordinator.progress[record.id]),
            sourceName,
        ].compactMap { $0 }.joined(separator: "   ·   ")
    }

    private var sourceName: String {
        if case .app(let name, _) = record.scope { return name }
        return "Systemton"

    }

    private var actions: some View {
        HStack(spacing: 10) {
            if record.status == .failed {
                Button("Erneut versuchen") { coordinator.retry(record.id) }
            }
            if record.status != .recording {
                let playing = player.playingMeeting == record.id
                Button {
                    if playing { player.stop() } else { player.play(record, from: 0, store: coordinator.store) }
                } label: {
                    Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 18, height: 22)
                }
                .help(playing ? "Wiedergabe stoppen" : "Abspielen")
                .accessibilityLabel(playing ? "Wiedergabe stoppen" : "Abspielen")
                .disabled(!playing && (record.allSegments.isEmpty || coordinator.isRecording))
            }
            if !record.lines.isEmpty {
                Button(action: copy) {
                    Image(systemName: "doc.on.doc").frame(width: 18, height: 22)
                }.help("Meeting kopieren").accessibilityLabel("Meeting kopieren")
            }
            Menu {
                Button("Umbenennen …", systemImage: "pencil") {
                    titleDraft = record.title
                    renaming = true
                }
                Button("Exportieren …", systemImage: "square.and.arrow.up") { export() }
                    .disabled(record.lines.isEmpty)
                Button("Notizen aktualisieren", systemImage: "arrow.clockwise") { coordinator.refreshNotes(record.id) }
                    .disabled(record.status != .done)
                Divider()
                Button("Meeting löschen …", systemImage: "trash", role: .destructive) { confirmsDelete = true }
                    .disabled(record.status == .recording)
            } label: {
                Image(systemName: "ellipsis").frame(width: 22, height: 22)
            }
            .menuIndicator(.hidden).menuStyle(.borderlessButton)
            .frame(width: 26).help("Weitere Aktionen").accessibilityLabel("Weitere Aktionen")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.white)
        .fixedSize()
    }

    @ViewBuilder
    private var infoNotes: some View {
        let notes = [record.local.issue, record.remote.issue, record.voiceIssue].compactMap { $0 } + record.notes
            + droppedNotes
        if !notes.isEmpty {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var droppedNotes: [String] {
        let dropped = record.local.droppedSeconds + record.remote.droppedSeconds
        guard dropped > 0 else { return [] }
        let duration = dropped < 0.5 ? "Unter einer Sekunde" : MeetingFormat.duration(dropped)
        return ["Lücken durch Überlastung (\(duration)). Diese Stellen sind als Stille gespeichert."]
    }

    @ViewBuilder
    private var transcript: some View {
        let lines = record.displayLines
        let choices = record.numberedVoices
        // Lazy: a long meeting has thousands of lines.
        LazyVStack(alignment: .leading, spacing: 18) {
            if record.status != .done {
                Text(record.status == .recording && coordinator.transcribesWhileRecording ? "Live-Transkript" : "Transkript").font(.headline)
            }
            if lines.contains(where: { $0.needsReview == true && $0.correctedVoice == nil }) {
                Text("Sehr leise Stellen sind markiert und bleiben aus der Zusammenfassung. Klicke zum Prüfen auf die Zeit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if lines.isEmpty {
                Text(emptyHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(lines) { line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Button {
                        player.play(record, from: max(0, line.start - 0.3), store: coordinator.store)
                    } label: {
                        Text(MeetingFormat.timestamp(line.start))
                            .font(.caption.monospacedDigit())
                    }
                    .buttonStyle(.link)
                    .disabled(coordinator.isRecording)
                    .help("Ab hier abspielen")
                    MeetingVoiceMenu(coordinator: coordinator, record: record, line: line, choices: choices)
                    Text(line.text)
                        .font(.system(size: 14)).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var emptyHint: String {
        if record.status == .done { return "Es wurde keine Sprache erkannt." }
        if record.status == .recording {
            return coordinator.transcribesWhileRecording
                ? "Die ersten Sätze erscheinen nach etwa 15 bis 30 Sekunden."
                : "Um Speicher zu sparen, beginnt die Transkription nach der Aufnahme."
        }
        return "Die erkannten Sätze erscheinen hier."
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(MeetingExport.markdown(record), forType: .string)
        notice = "In die Zwischenablage kopiert."
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "Meeting exportieren"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText]
        panel.nameFieldStringValue = MeetingExport.fileName(for: record, extension: "md")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try MeetingExport.markdown(record).write(to: url, atomically: true, encoding: .utf8)
            notice = "Exportiert."
        } catch {
            notice = "Export fehlgeschlagen: \(error.localizedDescription)"
        }
    }
}

struct MeetingSummaryView: View {
    let summary: MeetingSummary
    let record: MeetingRecord
    let canPlay: Bool
    let play: (Double) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            if summary.isEmpty {
                Label("Keine konkreten Vereinbarungen oder Aufgaben erkannt.", systemImage: "text.alignleft")
                    .font(.callout).foregroundStyle(.secondary)
            }
            section("Kurzüberblick", "text.alignleft", summary.highlights ?? [])
            section("Vereinbarungen", "checkmark.seal", summary.agreements)
            section("Nächste Schritte", "checklist", summary.nextSteps)
            section("Offene Fragen", "questionmark.bubble", summary.openQuestions)
            Label(summary.source.displayName, systemImage: "lock").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func section(_ title: String, _ icon: String, _ items: [MeetingSummaryItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 9) {
                    Image(systemName: icon).foregroundStyle(VocaDesign.accent).frame(width: 18)
                    Text(title)
                }.font(.system(size: 15, weight: .semibold))
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.text).font(.system(size: 14)).lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 7) {
                            if let name = record.reference(item) { Text(name).fontWeight(.medium) }
                            if let time = item.time {
                                Button { play(time) } label: {
                                    Text(MeetingFormat.timestamp(time)).monospacedDigit()
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(VocaDesign.accent)
                                .help("Ausschnitt anhören")
                                .disabled(!canPlay)
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                    }.padding(.leading, 27)
                }
            }
        }
    }
}
