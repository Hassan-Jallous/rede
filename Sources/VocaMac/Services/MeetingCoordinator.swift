// MeetingCoordinator.swift
// VocaMac
//
// Runs meetings: recording after explicit consent, transcription on this
// Mac in a serial background queue, summary, and the local history.

import AppKit
import CoreAudio
import Foundation

/// The live state of the meeting being recorded.
struct ActiveMeeting: Equatable {
    var id: UUID
    var startedAt: Date
    var scope: MeetingCaptureScope
    var microphoneName: String?
    var localLevel: Float = 0
    var remoteLevel: Float = 0
    var warnings: [String] = []
}

/// Progress of the job working on a meeting.
struct MeetingJobProgress: Equatable {
    enum Phase: Equatable { case waiting, transcribing, voices, summarizing }
    var phase: Phase
    var done = 0
    var total = 0

    var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
}

/// What a recording captures; see `MeetingCaptureBackend`.
struct MeetingCaptureStreams {
    struct Stream {
        var ring: MeetingAudioRing
        var sampleRate: Double
    }
    var local: Stream?
    var remote: Stream?
    var microphoneName: String?
    var localIssue: String?
    var remoteIssue: String?
}

/// Starts and stops the audio sources. Tests substitute rings they fill.
@MainActor
protocol MeetingCaptureBackend: AnyObject {
    func start(scope: MeetingCaptureScope, microphone: AudioDevice?) throws -> MeetingCaptureStreams
    /// Records from another microphone. Nil, and nothing changed, when it
    /// does not start.
    func switchMicrophone(to device: AudioDevice) -> MeetingCaptureStreams.Stream?
    /// The running sources at the rates their devices have now.
    func currentStreams() -> [MeetingSpeaker: MeetingCaptureStreams.Stream]
    func stop()
}

@MainActor
final class MeetingCoordinator: ObservableObject {
    static let shared = MeetingCoordinator(store: MeetingStore(root: MeetingStore.defaultRoot), backend: CoreAudioMeetingBackend())

    @Published private(set) var records: [MeetingRecord] = []
    @Published private(set) var active: ActiveMeeting?
    @Published private(set) var progress: [UUID: MeetingJobProgress] = [:]
    @Published private(set) var lastError: String?
    /// Opt-in: offer to record when a call seems to start. Off by default.
    @Published var promptsForLikelyCalls: Bool {
        didSet {
            defaults.set(promptsForLikelyCalls, forKey: Self.promptKey)
            updateCallMonitor()
        }
    }

    static let promptKey = "vocamac.meetings.promptForLikelyCalls"

    let store: MeetingStore
    let backend: MeetingCaptureBackend
    private let defaults: UserDefaults
    var diarizer: MeetingDiarizing?
    var engine: MeetingSpeechEngine?
    var summarizer = MeetingSummarizer(model: nil)
    /// Transcribe closed segments while recording. Off on Macs with little
    /// memory, where the model and the recording would compete.
    var transcribesWhileRecording = MeetingResources.supportsLiveTranscript()
    let callMonitor: MeetingCallMonitor
    var onLikelyCall: ((MeetingCallCandidate) -> Void)?

    private var session: MeetingRecordingSession?
    private var startHostTime: UInt64 = 0
    private var lastReceived: [MeetingSpeaker: (frames: Int64, at: Date)] = [:]
    private var lastHeard: [MeetingSpeaker: Date] = [:]
    private var offsetsKnown: Set<MeetingSpeaker> = []
    private var didBootstrap = false
    private var terminationObserver: NSObjectProtocol?

    // Job queue: one meeting at a time.
    private var jobQueue: [UUID] = []
    private var runningJob: Task<Void, Never>?
    private var runningJobID: UUID?
    private var rerunAfterJob: Set<UUID> = []
    private var liveTranscriptBlocked: Set<UUID> = []

    // The microphone of the running recording.
    var inputDevices: () -> [AudioDevice] = { AudioEngine.availableInputDevices() }
    var isLidClosed: () -> Bool = { LidStateReader.isClosed() }
    private var pickedMicrophoneID: String?
    private var microphoneID: String?
    private var rates: [MeetingSpeaker: Double] = [:]
    private var lastRateCheck = Date.distantPast
    private var deviceObserver: NSObjectProtocol?
    private var microphoneRetry: Task<Void, Never>?

    init(
        store: MeetingStore, backend: MeetingCaptureBackend,
        callMonitor: MeetingCallMonitor = MeetingCallMonitor(), defaults: UserDefaults = .standard
    ) {
        self.store = store
        self.backend = backend
        self.callMonitor = callMonitor
        self.defaults = defaults
        promptsForLikelyCalls = defaults.bool(forKey: Self.promptKey)
        callMonitor.isRecording = { [weak self] in self?.active != nil }
        callMonitor.onLikelyCall = { [weak self] candidate in self?.onLikelyCall?(candidate) }
    }

    var isRecording: Bool { active != nil }

    func record(_ id: UUID) -> MeetingRecord? {
        records.first { $0.id == id }
    }

    // MARK: - Startup

    /// Loads the history, repairs a meeting the app stopped in the middle
    /// of, and resumes unfinished transcriptions. Safe to call repeatedly.
    func bootstrap(engine: MeetingSpeechEngine?, summaryModel: MeetingLanguageModel?) {
        guard !didBootstrap else { return }
        didBootstrap = true
        self.engine = engine
        summarizer = MeetingSummarizer(model: summaryModel)
        let store = store
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> [MeetingRecord] in
                store.loadAll().map { record in
                    var record = store.recoverInterrupted(record)
                    if record.status == .transcribing || record.status == .summarizing { record.status = .recorded }
                    if record != store.load(record.id) { try? store.save(record) }
                    return record
                }
            }.value
            self?.finishLoading(loaded)
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopForTermination() }
        }
        updateCallMonitor()
    }

    /// Internal so tests can load without the detached task.
    func finishLoading(_ loaded: [MeetingRecord]) {
        let current = records
        records = (current + loaded.filter { record in !current.contains { $0.id == record.id } })
            .sorted { $0.createdAt > $1.createdAt }
        for record in loaded where record.status == .recorded {
            scheduleTranscription(record.id)
        }
        VocaLogger.info(.general, "Meetings loaded: \(loaded.count)")
    }

    private func updateCallMonitor() {
        if promptsForLikelyCalls && didBootstrap { callMonitor.start() } else { callMonitor.stop() }
    }

    // MARK: - Recording

    /// Starts a recording. The caller has shown the consent dialog; this is
    /// never called automatically.
    /// - Parameter pickedMicrophoneID: The microphone the user picked by hand.
    ///   Nil follows the system default for the whole recording.
    func start(scope: MeetingCaptureScope, microphone: AudioDevice?, pickedMicrophoneID: String? = nil, title: String? = nil, now: Date = Date()) throws {
        guard active == nil else { return }
        lastError = nil
        let id = UUID()
        let folder = try store.createDirectory(for: id)
        MeetingPlayer.shared.stop()
        startHostTime = mach_absolute_time()
        let streams: MeetingCaptureStreams
        do {
            streams = try backend.start(scope: scope, microphone: microphone)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        var record = MeetingRecord(
            id: id, createdAt: now, title: title ?? Self.defaultTitle(scope: scope, date: now),
            scope: scope, microphoneName: streams.microphoneName
        )
        record.local.issue = streams.localIssue
        record.remote.issue = streams.remoteIssue
        var pipelines: [MeetingTrackPipeline] = []
        if let local = streams.local {
            pipelines.append(MeetingTrackPipeline(
                speaker: .local, ring: local.ring, sourceRate: local.sampleRate,
                writer: MeetingTrackWriter(directory: folder, prefix: MeetingSpeaker.local.filePrefix)
            ))
        }
        if let remote = streams.remote {
            pipelines.append(MeetingTrackPipeline(
                speaker: .remote, ring: remote.ring, sourceRate: remote.sampleRate,
                writer: MeetingTrackWriter(directory: folder, prefix: MeetingSpeaker.remote.filePrefix)
            ))
        }
        let session = MeetingRecordingSession(pipelines: pipelines)
        self.session = session
        lastReceived = [:]
        lastHeard = [:]
        offsetsKnown = []
        do {
            try store.save(record)
        } catch {
            backend.stop()
            self.session = nil
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        records.insert(record, at: 0)
        active = ActiveMeeting(id: id, startedAt: now, scope: scope, microphoneName: streams.microphoneName)
        MeetingActivity.isRecording = true
        rates = [.local: streams.local?.sampleRate, .remote: streams.remote?.sampleRate].compactMapValues { $0 }
        followMicrophone(from: microphone, pickedID: pickedMicrophoneID, hasTrack: streams.local != nil)
        session.start { [weak self] update in
            Task { @MainActor [weak self] in self?.apply(update, to: id) }
        }
        VocaLogger.info(.audioEngine, "Meeting recording started local=\(streams.local != nil) remote=\(streams.remote != nil) appScope=\(scope != .systemWide)")
    }

    // MARK: - Microphone changes while recording

    private func followMicrophone(from device: AudioDevice?, pickedID: String?, hasTrack: Bool) {
        stopFollowingMicrophone()
        guard hasTrack else { return }
        pickedMicrophoneID = pickedID
        microphoneID = device?.id
        deviceObserver = NotificationCenter.default.addObserver(
            forName: .vocaAudioDevicesChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateMicrophone() }
        }
    }

    private func stopFollowingMicrophone() {
        microphoneRetry?.cancel()
        microphoneRetry = nil
        if let deviceObserver { NotificationCenter.default.removeObserver(deviceObserver) }
        deviceObserver = nil
        pickedMicrophoneID = nil
        microphoneID = nil
    }

    /// AirPods were put in or taken out: carry on with the microphone that
    /// is right now. A Bluetooth device may need a moment before it starts.
    func updateMicrophone(retriesLeft: Int = 3) {
        microphoneRetry?.cancel()
        microphoneRetry = nil
        guard let id = active?.id, let session, let microphoneID,
              let device = MeetingMicrophone.choose(among: inputDevices(), pickedID: pickedMicrophoneID, lidClosed: isLidClosed()),
              device.id != microphoneID else { return }
        guard let stream = backend.switchMicrophone(to: device) else {
            VocaLogger.warning(.audioEngine, "Meeting microphone switch failed retries=\(retriesLeft)")
            guard retriesLeft > 0 else { return }
            microphoneRetry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.updateMicrophone(retriesLeft: retriesLeft - 1)
            }
            return
        }
        self.microphoneID = device.id
        rates[.local] = stream.sampleRate
        let update = session.replaceSource(of: .local, ring: stream.ring, sourceRate: stream.sampleRate)
        active?.microphoneName = device.name
        mutate(id) { $0.microphoneName = device.name }
        VocaLogger.info(.audioEngine, "Meeting microphone switched built_in=\(device.isBuiltIn) rate=\(Int(stream.sampleRate))")
        apply(update, to: id)
    }

    /// Headphones change their rate as a call opens or closes their
    /// microphone. Without this the track would play too fast or too slow.
    private func updateRates(now: Date) {
        guard let id = active?.id, let session, now.timeIntervalSince(lastRateCheck) >= 1 else { return }
        lastRateCheck = now
        for (speaker, stream) in backend.currentStreams() where rates[speaker] != nil && rates[speaker] != stream.sampleRate {
            rates[speaker] = stream.sampleRate
            VocaLogger.info(.audioEngine, "Meeting device rate changed local=\(speaker == .local) rate=\(Int(stream.sampleRate))")
            apply(session.replaceSource(of: speaker, ring: stream.ring, sourceRate: stream.sampleRate), to: id, now: now)
        }
    }

    /// Stops the recording, keeps every segment and queues transcription.
    func stop() {
        guard let active else { return }
        stopFollowingMicrophone()
        backend.stop()
        let update = session?.finish()
        session = nil
        self.active = nil
        MeetingActivity.isRecording = false
        if let update { apply(update, to: active.id) }
        mutate(active.id) { record in
            record.status = .recorded
            record.endedAt = Date()
        }
        VocaLogger.info(.audioEngine, "Meeting recording stopped segments=\(record(active.id)?.allSegments.count ?? 0)")
        scheduleTranscription(active.id)
    }

    /// The app is quitting: save what was recorded. Transcription continues
    /// at the next launch from the last finished segment.
    func stopForTermination() {
        if let active {
            stopFollowingMicrophone()
            backend.stop()
            let update = session?.finish()
            session = nil
            self.active = nil
            MeetingActivity.isRecording = false
            if let update { apply(update, to: active.id) }
            mutate(active.id) { record in
                record.status = .recorded
                record.endedAt = Date()
            }
        }
        runningJob?.cancel()
    }

    /// Applies one drain report from the writer queue.
    func apply(_ update: MeetingDrainUpdate, to id: UUID, now: Date = Date()) {
        var changed = false
        var record = self.record(id)
        // A drain posted just before Stop can arrive after the final one:
        // keep segments unique and in order whatever the arrival order.
        for closed in update.closed {
            record?.updateTrack(closed.speaker) { track in
                guard !track.segments.contains(where: { $0.index == closed.segment.index }) else { return }
                track.segments.append(closed.segment)
                track.segments.sort { $0.index < $1.index }
            }
            changed = true
        }
        for (speaker, seconds) in update.droppedSeconds where seconds > 0 {
            record?.updateTrack(speaker) { $0.droppedSeconds += seconds }
            changed = true
            VocaLogger.warning(.audioEngine, "Meeting audio buffer overflowed; gap filled with silence")
        }
        for (speaker, host) in update.firstHostTimes where host != 0 && !offsetsKnown.contains(speaker) {
            offsetsKnown.insert(speaker)
            let offset = Self.seconds(fromHostTicks: host > startHostTime ? host - startHostTime : 0)
            record?.updateTrack(speaker) { $0.startOffset = min(offset, 30) }
            changed = true
        }
        if !update.closed.isEmpty { record?.voiceAnalysisDone = false }
        if changed, let record { persist(record) }
        if active?.id == id { updateLevels(update, now: now) }
        updateRates(now: now)
        if let error = update.error {
            lastError = error
            if active?.id == id { stop() }
            mutate(id) { $0.notes.append(error) }
        }
        if !update.closed.isEmpty, active?.id == id, transcribesWhileRecording, !liveTranscriptBlocked.contains(id) {
            scheduleTranscription(id)
        } else if !update.closed.isEmpty, active?.id != id, let status = self.record(id)?.status, status == .done || status == .recorded || status == .summarizing {
            // A late segment of a stopped meeting still needs its transcript.
            if status == .done || status == .summarizing { mutate(id) { $0.status = .recorded } }
            scheduleTranscription(id)
        }
    }

    private func updateLevels(_ update: MeetingDrainUpdate, now: Date) {
        guard var active else { return }
        for (speaker, peak) in update.peaks {
            if speaker == .local { active.localLevel = peak } else { active.remoteLevel = peak }
            if peak >= 0.001 { lastHeard[speaker] = now }
        }
        for (speaker, frames) in update.received where lastReceived[speaker]?.frames != frames {
            lastReceived[speaker] = (frames, now)
        }
        active.warnings = Self.warnings(
            elapsed: now.timeIntervalSince(active.startedAt),
            tracks: Set(update.received.keys),
            lastHeard: lastHeard,
            lastReceived: lastReceived.mapValues(\.at),
            now: now
        )
        if let record = record(active.id) {
            active.warnings += [record.local.issue, record.remote.issue].compactMap { $0 }
            if record.local.droppedSeconds + record.remote.droppedSeconds > 0 {
                active.warnings.append("Die Aufnahme hat Lücken durch Überlastung.")
            }
        }
        if active != self.active { self.active = active }
    }

    /// Hints about a track that delivers nothing or only silence.
    static func warnings(
        elapsed: TimeInterval, tracks: Set<MeetingSpeaker>, lastHeard: [MeetingSpeaker: Date],
        lastReceived: [MeetingSpeaker: Date], now: Date
    ) -> [String] {
        var warnings: [String] = []
        for speaker in MeetingSpeaker.allCases where tracks.contains(speaker) {
            if let received = lastReceived[speaker], now.timeIntervalSince(received) > 5 {
                warnings.append(speaker == .local
                    ? "Das Mikrofon liefert keinen Ton mehr. Ist es noch verbunden?"
                    : "Der Systemton liefert keine Daten mehr.")
                continue
            }
            let silentFor = lastHeard[speaker].map { now.timeIntervalSince($0) } ?? elapsed
            guard silentFor > 60 else { continue }
            warnings.append(speaker == .local
                ? "Vom Mikrofon kommt seit über einer Minute nur Stille."
                : "Vom Gegenüber kommt seit über einer Minute nur Stille. Falls das nicht stimmt, erlaube VocaMac unter Systemeinstellungen → Datenschutz & Sicherheit → Bildschirm- & Systemaudioaufnahme.")
        }
        return warnings
    }

    nonisolated static func seconds(fromHostTicks ticks: UInt64) -> Double {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom != 0 else { return 0 }
        return Double(ticks) * Double(info.numer) / Double(info.denom) / 1_000_000_000
    }

    static func defaultTitle(scope: MeetingCaptureScope, date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateFormat = "d. MMMM yyyy, HH:mm"
        switch scope {
        case .app(let name, _): return "\(name) · \(formatter.string(from: date))"
        case .systemWide: return "Meeting · \(formatter.string(from: date))"
        }
    }

    // MARK: - History

    func delete(_ id: UUID) {
        guard active?.id != id else { return }
        if runningJobID == id { runningJob?.cancel() }
        jobQueue.removeAll { $0 == id }
        rerunAfterJob.remove(id)
        progress[id] = nil
        do {
            try store.delete(id)
            records.removeAll { $0.id == id }
            liveTranscriptBlocked.remove(id)
        } catch {
            lastError = "Das Meeting konnte nicht gelöscht werden."
            VocaLogger.error(.general, "Meeting folder could not be deleted")
        }
    }

    func retry(_ id: UUID) {
        guard active?.id != id, let record = record(id), record.status == .failed || record.status == .recorded else { return }
        mutate(id) { record in
            record.status = .recorded
            record.lastError = nil
        }
        scheduleTranscription(id)
    }

    func rename(_ id: UUID, to title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mutate(id) { $0.title = String(trimmed.prefix(120)) }
    }

    /// Changes a saved meeting and writes it. Does nothing for a meeting
    /// that was deleted meanwhile, so a late job can't bring it back.
    func mutate(_ id: UUID, _ change: (inout MeetingRecord) -> Void) {
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        var record = records[index]
        change(&record)
        records[index] = record
        persist(record)
    }

    private func persist(_ record: MeetingRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }), records[index] != record {
            records[index] = record
        }
        do {
            try store.save(record)
        } catch {
            lastError = "Der Meeting-Verlauf konnte nicht gespeichert werden. Prüfe den freien Speicher."
            VocaLogger.error(.general, "Meeting manifest could not be saved")
        }
    }

    // MARK: - Transcription jobs

    func showVoiceProgress(_ id: UUID) {
        progress[id] = MeetingJobProgress(phase: .voices)
    }

    /// Queues a meeting for transcription. Jobs run one at a time.
    func scheduleTranscription(_ id: UUID) {
        if runningJobID == id {
            rerunAfterJob.insert(id)
        } else if !jobQueue.contains(id) {
            jobQueue.append(id)
            if record(id)?.status != .recording { progress[id] = MeetingJobProgress(phase: .waiting) }
        }
        pumpJobs()
    }

    /// Whether any job is queued or running; for tests and the menu.
    var hasPendingJobs: Bool { runningJob != nil || !jobQueue.isEmpty }

    /// Waits until the queue is empty. For tests.
    func waitForJobs() async {
        while let job = runningJob {
            await job.value
        }
    }

    private func pumpJobs() {
        guard runningJob == nil, !jobQueue.isEmpty else { return }
        let id = jobQueue.removeFirst()
        runningJobID = id
        runningJob = Task { [weak self] in
            await self?.process(id)
            self?.jobFinished(id)
        }
    }

    private func jobFinished(_ id: UUID) {
        runningJob = nil
        runningJobID = nil
        if rerunAfterJob.remove(id) != nil, record(id) != nil { jobQueue.append(id) }
        pumpJobs()
    }

    private func process(_ id: UUID) async {
        guard let record = record(id) else { return }
        let isLive = record.status == .recording
        guard let engine else {
            if !isLive { fail(id, "Das Sprachmodell ist noch nicht bereit.") }
            return
        }
        if !isLive {
            mutate(id) { $0.status = .transcribing; $0.lastError = nil }
            progress[id] = MeetingJobProgress(phase: .transcribing, done: 0, total: record.allSegments.count)
        }
        let job = MeetingTranscriptionJob(store: store, engine: engine)
        do {
            try await job.run(record) { [weak self] result, done, total in
                await self?.applySegment(id, result: result, done: done, total: total, isLive: isLive)
            }
        } catch is CancellationError {
            progress[id] = nil
            return
        } catch {
            progress[id] = nil
            if isLive {
                // Try again after the recording; it may be a model switch.
                liveTranscriptBlocked.insert(id)
                VocaLogger.warning(.general, "Live meeting transcript paused after an error")
            } else {
                fail(id, error.localizedDescription)
            }
            return
        }
        guard !Task.isCancelled, !isLive, let finished = self.record(id), finished.status == .transcribing else {
            if isLive { progress[id] = nil }
            return
        }
        if finished.pendingSegmentCount > 0 {
            // Segments arrived after the job read the record (a stop raced
            // with a live job); run again for them.
            rerunAfterJob.insert(id)
            mutate(id) { $0.status = .recorded }
            return
        }
        await analyzeVoices(finished)
        guard !Task.isCancelled, let analyzed = self.record(id), analyzed.status == .transcribing else { return }
        guard analyzed.pendingSegmentCount == 0 else {
            rerunAfterJob.insert(id)
            mutate(id) { $0.status = .recorded; $0.voiceAnalysisDone = false }
            return
        }
        mutate(id) { $0.status = .summarizing }
        progress[id] = MeetingJobProgress(phase: .summarizing, done: 0, total: 0)
        let summary = await summarizer.summarize(analyzed.displayLines)
        guard !Task.isCancelled, self.record(id)?.status == .summarizing else { progress[id] = nil; return }
        mutate(id) { record in
            record.summary = summary
            record.status = .done
        }
        progress[id] = nil
        VocaLogger.info(.general, "Meeting transcribed lines=\(finished.displayLines.count) summaryItems=\(summary.agreements.count + summary.nextSteps.count + summary.openQuestions.count)")
    }

    private func applySegment(_ id: UUID, result: MeetingTranscriptionJob.SegmentResult, done: Int, total: Int, isLive: Bool) {
        mutate(id) { $0.apply(result) }
        if !isLive { progress[id] = MeetingJobProgress(phase: .transcribing, done: done, total: total) }
    }

    private func fail(_ id: UUID, _ message: String) {
        mutate(id) { record in
            record.status = .failed
            record.lastError = message
        }
        progress[id] = nil
        VocaLogger.warning(.general, "Meeting transcription failed; Retry continues where it stopped")
    }
}

/// Decides what the Mac can afford.
enum MeetingResources {
    /// Live transcript during a recording only with 16 GB or more: on an
    /// 8 GB Mac the speech model, the call app and the browser compete.
    static func supportsLiveTranscript(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory >= 16 * 1_024 * 1_024 * 1_024
    }
}
