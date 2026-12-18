import SwiftUI

struct MeetingSpeakerControls: View {
    @ObservedObject var coordinator: MeetingCoordinator
    let record: MeetingRecord
    @State private var count = 0
    @State private var editing = false
    @State private var draft: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Stimmen im Gespräch").font(.system(size: 16, weight: .semibold))
                Spacer()
                if !record.numberedVoices.isEmpty {
                    Button("Namen bearbeiten") {
                        draft = record.voiceNames ?? [:]
                        editing = true
                    }
                }
            }
            ForEach(["me"] + record.numberedVoices, id: \.self) { voice in
                HStack(spacing: 10) {
                    Image(systemName: voice == "me" ? "mic.fill" : "person.fill")
                        .foregroundStyle(VocaDesign.accent)
                        .frame(width: 32, height: 32)
                        .background(VocaDesign.accent.opacity(0.11), in: Circle())
                    Text(record.voiceName(voice)).fontWeight(.medium)
                    Spacer()
                    Text(voice == "me" ? "Mikrofon" : "Gegenseite").font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            if !record.remote.segments.isEmpty {
                HStack {
                    Picker("Gegenseite", selection: $count) {
                        Text("Automatisch").tag(0)
                        ForEach(1...12, id: \.self) { n in
                            Text(n == 1 ? "1 Person" : "\(n) Personen").tag(n)
                        }
                    }
                    Button("Neu zuordnen") {
                        coordinator.reanalyzeVoices(record.id, count: count == 0 ? nil : count)
                    }
                }
            }
            Text("Zähle dich selbst nicht mit. Klicke im Transkript auf einen Namen, um eine einzelne Zeile zu korrigieren. Manuelle Zuordnungen bleiben erhalten.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

        }
        .controlSize(.small)
        .padding(.horizontal, 2)
        .onAppear { count = record.requestedVoiceCount ?? 0 }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Namen für dieses Meeting").font(.headline)
                ScrollView {
                    ForEach(record.numberedVoices, id: \.self) { voice in
                        LabeledContent("Person " + voice) {
                            TextField("Name", text: Binding(
                                get: { draft[voice] ?? "" },
                                set: { draft[voice] = $0 }
                            )).textFieldStyle(.roundedBorder)
                        }
                    }
                }.frame(height: min(350, CGFloat(record.numberedVoices.count * 40)))
                HStack {
                    Spacer()
                    Button("Abbrechen") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Speichern") {
                        for voice in record.numberedVoices {
                            coordinator.renameVoice(voice, in: record.id, name: draft[voice] ?? "")
                        }
                        editing = false
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(20).frame(width: 400)
        }
    }
}

struct MeetingVoiceMenu: View {
    let coordinator: MeetingCoordinator
    let record: MeetingRecord
    let line: MeetingTranscriptLine
    let choices: [String]

    var body: some View {
        Menu {
            ForEach(["me"] + choices + ["unknown", "background"], id: \.self) { voice in
                Button(record.voiceName(voice)) { set(voice) }
            }
            Button("Neue Person") { set(String((choices.compactMap(Int.init).max() ?? 0) + 1)) }
            Divider()
            Button("Automatische Zuordnung wiederherstellen") { set(nil) }
                .disabled(line.correctedVoice == nil)
        } label: {
            Text(record.voiceName(line.voice) + (line.needsReview == true && line.correctedVoice == nil ? " · leise" : ""))
                .font(.caption.weight(.semibold)).lineLimit(2)
        }
        .menuStyle(.borderlessButton)
        .frame(width: 105, alignment: .leading)
        .disabled(record.status != .done)
        .help("Diese Zeile zuordnen. Hintergrund bleibt aus den Notizen.")
    }

    private func set(_ voice: String?) {
        coordinator.correctVoice(voice, lineID: line.id, in: record.id)
    }
}
