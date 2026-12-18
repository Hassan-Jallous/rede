import SwiftUI

extension AppState {
    var hasModelTransfer: Bool {
        if case .downloading = transcriptCleanup.modelState { return true }
        return availableModels.contains { $0.downloadProgress != nil }
    }
}

/// The optional language model is never a prerequisite for recording.
struct MeetingModelDownload: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var coordinator: MeetingCoordinator
    let selected: UUID?
    @AppStorage(MeetingLocalNotes.useQwenKey) private var useQwen = false
    @State private var requested = false
    @State private var failed = false
    private let kind = MeetingLocalNotes.kind

    var body: some View {
        if !coordinator.isRecording, !AppleIntelligenceTextService.isAvailable {
            VStack(alignment: .leading, spacing: 8) {
                if appState.transcriptCleanup.isDownloaded(kind) {
                    Toggle("Qwen verwenden", isOn: $useQwen)
                        .toggleStyle(.switch)
                        .disabled(coordinator.hasPendingJobs)
                        .onChange(of: useQwen) {
                            if let selected, !coordinator.hasPendingJobs { coordinator.refreshNotes(selected) }
                        }
                } else {
                    download
                }
            }
            .controlSize(.small)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(15)
        }
    }

    @ViewBuilder
    private var download: some View {
        Text(failed ? "Laden fehlgeschlagen. Prüfe Verbindung und Speicherplatz." :
             "Kurzüberblick ohne KI aktiv. Qwen ist optional.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        if case .downloading(let model, let progress) = appState.transcriptCleanup.modelState, model == kind {
            ProgressView(value: min(1, max(0, progress)))
            Button("Abbrechen") { requested = false; appState.cancelCleanupDownload() }
        } else {
            Button(failed ? "Erneut laden" : "Qwen laden · 1,12 GB") {
                let meeting = selected
                requested = true
                failed = false
                Task { @MainActor in
                    await appState.downloadAIModel(kind)
                    guard requested else { return }
                    requested = false
                    failed = !appState.transcriptCleanup.isDownloaded(kind)
                    if !failed {
                        useQwen = true
                        if let meeting { coordinator.refreshNotes(meeting) }
                    }
                }
            }
            .disabled(requested || appState.hasModelTransfer || coordinator.hasPendingJobs)
            .help("Lädt nur das Modell von Hugging Face. Das Gespräch bleibt lokal.")
        }
    }
}
