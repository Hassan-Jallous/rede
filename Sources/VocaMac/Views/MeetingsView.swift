// MeetingsView.swift
// VocaMac
//
// The Meetings window: start after consent, a visible timer and Stop, and
// the local history with transcript, summary, playback and export.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A start the window should offer, prefilled (from a call prompt).
struct MeetingStartRequest: Equatable, Identifiable {
    var id = UUID()
    var suggestedApp: MeetingCallCandidate?
}

@MainActor
final class MeetingsWindowManager: NSObject, ObservableObject {
    static let shared = MeetingsWindowManager()

    @Published var startRequest: MeetingStartRequest?
    private var window: NSWindow?
    private var promptPanel: NSPanel?
    private var closeObserver: NSObjectProtocol?

    func open(appState: AppState, startRequest: MeetingStartRequest? = nil) {
        if let startRequest { self.startRequest = startRequest }
        if let window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 910, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.title = "Meetings"
        window.contentView = NSHostingView(
            rootView: MeetingsView(coordinator: .shared, manager: self).environmentObject(appState)
        )
        window.center()
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        self.window = window
        DockVisibilityCoordinator.shared.windowDidOpen()
        NSApp.activate(ignoringOtherApps: true)
        // Closing the window never stops a recording or a transcription:
        // both continue in the background, visible in the menu.
        closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.window = nil
                if let closeObserver = self.closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
                self.closeObserver = nil
                DockVisibilityCoordinator.shared.windowDidClose()
            }
        }
    }

    // MARK: - Call prompt

    /// Offers to record a likely call. Recording starts only after the
    /// consent dialog in the Meetings window.
    func showCallPrompt(_ candidate: MeetingCallCandidate, appState: AppState) {
        promptPanel?.close()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 156),
            styleMask: [.titled, .nonactivatingPanel, .utilityWindow, .closable],
            backing: .buffered, defer: false
        )
        panel.title = "Meeting erkannt"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: MeetingCallPromptView(
            candidate: candidate,
            record: { [weak self] in
                self?.promptPanel?.close()
                self?.promptPanel = nil
                self?.open(appState: appState, startRequest: MeetingStartRequest(suggestedApp: candidate))
            },
            dismiss: { [weak self] in
                self?.promptPanel?.close()
                self?.promptPanel = nil
            }
        ))
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.maxX - 360, y: frame.maxY - 160))
        }
        panel.orderFrontRegardless()
        promptPanel = panel
    }
}

struct MeetingCallPromptView: View {
    let candidate: MeetingCallCandidate
    let record: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(
                candidate.isBrowser ? "Möglicher Anruf in \(candidate.appName)" : "Anruf in \(candidate.appName)",
                systemImage: "waveform"
            )
            .font(.headline)
            Text("Aufnehmen? Die Aufnahme beginnt erst, nachdem du die Einwilligung bestätigt hast.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Ignorieren", action: dismiss)
                Button("Aufnehmen …", action: record)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 340)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Window

struct MeetingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var coordinator: MeetingCoordinator
    @ObservedObject var manager: MeetingsWindowManager
    @State private var selection: UUID?
    @State private var startSheet: MeetingStartRequest?

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 9) {
                    BrandLogoView(size: 31)
                    Text("Rede").font(VocaDesign.display(23))
                    Spacer()
                }
                .padding(20)
                Button {
                    startSheet = MeetingStartRequest()
                } label: {
                    Label("Neues Meeting", systemImage: "plus")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.white)
                .background(Color(nsColor: VocaPalette.teal), in: Capsule())
                .disabled(appState.isRecording || coordinator.isRecording || appState.isTranscribing)
                .opacity(appState.isRecording || coordinator.isRecording || appState.isTranscribing ? 0.45 : 1)
                .padding(.horizontal, 15)
                .keyboardShortcut("n", modifiers: .command)
                MeetingListView(coordinator: coordinator, selection: $selection)
                MeetingModelDownload(coordinator: coordinator, selected: selection)
                Divider()
                Toggle("Anrufe erkennen", isOn: $coordinator.promptsForLikelyCalls)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12, weight: .medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("Bei möglichen Anrufen nachfragen. Die Aufnahme startet nie automatisch.")
                    .padding(16)
            }
            .frame(width: 222)
            .background(VocaDesign.canvas)
            Divider()
            VStack(spacing: 0) {
                if let active = coordinator.active {
                    HStack {
                        MeetingRecordingStatus(active: active)
                        Spacer()
                        Button { coordinator.stop() } label: {
                            Label("Beenden", systemImage: "stop.fill").fontWeight(.semibold)
                        }
                        .keyboardShortcut(".", modifiers: .command)
                        .buttonStyle(.borderedProminent).tint(.red).fixedSize()
                    }
                    .padding(16)
                    .background(VocaDesign.canvas)
                    Divider()
                }
                if !appState.meetingModelIsLocal {
                    banner("Wähle für Meetings unter Einstellungen → Modelle ein lokales Sprachmodell.")
                }
                if let message = coordinator.lastError { banner(message) }
                if let id = selection, let record = coordinator.record(id) {
                    MeetingDetailView(coordinator: coordinator, record: record).id(id)
                } else {
                    MeetingWelcome(disabled: appState.isRecording || appState.isTranscribing || coordinator.isRecording) {
                        startSheet = MeetingStartRequest()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(VocaDesign.surface)
        .tint(VocaDesign.accent)
        .sheet(item: $startSheet) { request in
            MeetingStartSheet(request: request, coordinator: coordinator) { id in selection = id }
                .environmentObject(appState)
        }
        .onAppear {
            selection = selection ?? coordinator.active?.id ?? coordinator.records.first?.id
            consumeStartRequest()
        }
        .onChange(of: coordinator.records.map(\.id)) {
            if !coordinator.records.contains(where: { $0.id == selection }) {
                selection = coordinator.active?.id ?? coordinator.records.first?.id
            }
        }
        .onChange(of: manager.startRequest) { consumeStartRequest() }
    }

    private func banner(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(VocaDesign.warning).font(.callout).padding(12)
    }

    private func consumeStartRequest() {
        guard let request = manager.startRequest else { return }
        manager.startRequest = nil
        guard !coordinator.isRecording else { return }
        startSheet = request
    }
}

struct MeetingRecordingStatus: View {
    let active: ActiveMeeting

    var body: some View {
        HStack(spacing: 12) {
            MeetingSignalPill(level: max(active.localLevel, active.remoteLevel))
            VStack(alignment: .leading, spacing: 3) {
                TimelineView(.periodic(from: active.startedAt, by: 1)) { context in
                    Text("Aufnahme läuft · \(MeetingFormat.timestamp(context.date.timeIntervalSince(active.startedAt)))")
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                }
                Text(active.scope.disclosure)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    MeetingLevel(title: active.microphoneName.map { "Ich (\($0))" } ?? "Ich", level: active.localLevel)
                    MeetingLevel(title: "Gegenüber", level: active.remoteLevel)
                }
                ForEach(active.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(VocaDesign.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct MeetingLevel: View {
    let title: String
    let level: Float

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Capsule()
                .fill(.quaternary)
                .frame(width: 60, height: 5)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(VocaDesign.accent)
                        .frame(width: 60 * CGFloat(min(1, max(0, level.squareRoot()))), height: 5)
                }
                .accessibilityLabel("\(title) Pegel")
        }
    }
}

// MARK: - Start

struct MeetingStartSheet: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let request: MeetingStartRequest
    @ObservedObject var coordinator: MeetingCoordinator
    let didStart: (UUID) -> Void

    @State private var consent = false
    @State private var sourceID = MeetingStartSheet.systemWideID
    @State private var apps: [MeetingCallCandidate] = []
    /// Nil follows the system default.
    @State private var pickedMicrophoneID: String?
    @State private var devices: [AudioDevice] = []
    @State private var error: String?

    static let systemWideID = "system-wide"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                BrandLogoView(size: 31)
                Text("Meeting aufnehmen").font(VocaDesign.display(23))
            }
            Text("Audio und Notizen bleiben auf diesem Mac. Das Mikrofon kann auch leise Stimmen aufnehmen, selbst wenn du im Anruf stummgeschaltet bist.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            LabeledContent("Gegenseite") {
                Picker("Gegenseite", selection: $sourceID) {
                    ForEach(apps, id: \.bundleID) { app in
                        Text("Nur \(app.appName)").tag(app.bundleID)
                    }
                    Text("Gesamter Systemton").tag(Self.systemWideID)
                }.labelsHidden()
            }
            Text(sourceID == Self.systemWideID
                 ? "Nimmt alles auf, was dieser Mac abspielt, auch Musik und Hinweistöne. Rede selbst ist ausgenommen."
                 : "Nimmt den Ton dieser App auf, bei Browsern auch andere hörbare Tabs.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Mikrofon") {
                if devices.isEmpty {
                    Text("Kein Mikrofon gefunden").foregroundStyle(.secondary)
                } else {
                    Picker("Mikrofon", selection: $pickedMicrophoneID) {
                        Text(automaticMicrophone.map { "Automatisch (\($0.name))" } ?? "Automatisch").tag(String?.none)
                        Divider()
                        ForEach(devices) { device in
                            Text(device.name).tag(Optional(device.id))
                        }
                    }.labelsHidden()
                }
            }
            if pickedMicrophoneID == nil, !devices.isEmpty {
                Text("Nutzt das Mikrofon, das dein Mac gerade verwendet, zum Beispiel deine AirPods. Wechselt auch während der Aufnahme mit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Toggle("Alle Beteiligten haben der Aufnahme zugestimmt", isOn: $consent)
                .toggleStyle(.checkbox)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(VocaDesign.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Abbrechen") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Aufnahme starten") { start() }
                    .buttonStyle(.borderedProminent).tint(VocaDesign.accent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!consent || appState.isRecording || appState.isTranscribing)
            }
        }
        .padding(20)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: .vocaAudioDevicesChanged)) { _ in loadDevices() }
    }

    private var automaticMicrophone: AudioDevice? {
        MeetingMicrophone.choose(among: devices, pickedID: nil, lidClosed: LidStateReader.isClosed())
    }

    private func loadDevices() {
        devices = appState.availableInputDevices()
        if let pickedMicrophoneID, !devices.contains(where: { $0.id == pickedMicrophoneID }) { self.pickedMicrophoneID = nil }
    }

    private func load() {
        AudioDeviceMonitor.shared.start()
        let processes = MeetingCallDetector.audioProcesses()
        apps = MeetingCallDetector.recordableApps(among: processes)
        let detected = MeetingCallDetector.likelyCall(among: processes, ownBundleID: Bundle.main.bundleIdentifier)
        if let suggested = request.suggestedApp ?? detected {
            if !apps.contains(where: { $0.bundleID == suggested.bundleID }) { apps.insert(suggested, at: 0) }
            sourceID = suggested.bundleID
        }
        loadDevices()
    }

    private func start() {
        guard consent else { return }
        guard !appState.isRecording, !appState.isTranscribing else {
            error = MeetingCaptureStartError.dictationActive.errorDescription
            return
        }
        let scope: MeetingCaptureScope
        if sourceID == Self.systemWideID {
            scope = .systemWide
        } else if let app = apps.first(where: { $0.bundleID == sourceID }) {
            scope = .app(name: app.appName, bundleID: app.bundleID)
        } else {
            error = "Bitte wähle die Tonquelle erneut."
            return
        }
        do {
            loadDevices()
            let microphone = MeetingMicrophone.choose(
                among: devices, pickedID: pickedMicrophoneID, lidClosed: LidStateReader.isClosed()
            )
            try coordinator.start(scope: scope, microphone: microphone, pickedMicrophoneID: pickedMicrophoneID)
            if let id = coordinator.active?.id { didStart(id) }
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - List

struct MeetingListView: View {
    @ObservedObject var coordinator: MeetingCoordinator
    @Binding var selection: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MEETINGS").tracking(1.1).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.secondary)
                .padding(.horizontal, 18)
            ScrollView {
                LazyVStack(spacing: 4) {
                    if coordinator.records.isEmpty {
                        Text("Noch keine Aufnahmen").font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9)
                    }
                    ForEach(coordinator.records) { record in
                        let current = selection == record.id
                        Button { selection = record.id } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(record.title).font(.system(size: 13, weight: .medium))
                                    .lineLimit(2).multilineTextAlignment(.leading)
                                Text(statusLine(record)).font(.system(size: 11.5))
                                    .foregroundStyle(record.status == .recording ? Color.red : Color.secondary)
                                    .lineLimit(1)
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(current ? VocaDesign.accent.opacity(0.13) : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(current ? .isSelected : [])
                    }
                }.padding(.horizontal, 8)
            }
        }
        .padding(.top, 24)
    }

    private func statusLine(_ record: MeetingRecord) -> String {
        if record.status != .done { return MeetingStatusText.text(record, progress: coordinator.progress[record.id]) }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "de_DE")
        fmt.dateFormat = "d. MMM"
        return fmt.string(from: record.createdAt) + "   ·   " + MeetingFormat.duration(record.durationSeconds)
    }
}

enum MeetingStatusText {
    static func text(_ record: MeetingRecord, progress: MeetingJobProgress?) -> String {
        switch record.status {
        case .recording: return "Aufnahme läuft"
        case .recorded: return progress == nil ? "Wartet auf Transkription" : "In der Warteschlange"
        case .transcribing:
            if progress?.phase == .voices { return "Stimmen werden zugeordnet" }
            guard let progress, progress.total > 0 else { return "Wird transkribiert" }
            return "Wird transkribiert · \(Int(progress.fraction * 100)) %"
        case .summarizing: return "Wird zusammengefasst"
        case .done: return "Fertig"
        case .failed: return "Fehlgeschlagen"
        }
    }
}
