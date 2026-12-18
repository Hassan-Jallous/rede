import AppKit
import Foundation

/// Only present in a self-contained tester build. Never copy the developer's
/// preferences, history, login items, identifiers, dictionary, or permissions.
enum PilotSetup {
    static let installed = "live.pilot.initialized.v1"
    static let weights = "qwen2.5-1.5b-instruct-q4_k_m.gguf"
    static let assets = ["parakeet-ctc-110m-coreml", "silero-vad", "parakeet-ultra"]
    static let folder = "PilotModels"

    static func presets(microphone: AudioDevice?) -> [String: Any] {
        var settings: [String: Any] = [
            PreferenceKey.selectedLanguage: "de",
            PreferenceKey.selectedModelSize: ModelSize.parakeetV3.rawValue,
            PreferenceKey.speechModelChosen: true,
            PreferenceKey.processWhileSpeaking: true,
            PreferenceKey.automaticWritingStyles: true,
            PreferenceKey.externalMicWhenLidClosed: true,
            PreferenceKey.learnCorrectionsMode: LearnCorrectionsMode.automatic.rawValue,
            PreferenceKey.typedInsertionApps: #"[{"id":"com.openai.codex","displayName":"Codex","bundleIdentifier":"com.openai.codex"}]"#,
            "vocamac.overlayStyle": OverlayStyle.minimal.rawValue,
            "vocamac.hotKeyCode": 61,
            "live.playbackPercent": 30,
            "live.lowerPlayback": true,
            "live.inline": true,
        ]
        if let mic = microphone, mic.isBuiltIn {
            settings["vocamac.selectedAudioDeviceID"] = mic.id
            settings["vocamac.selectedAudioDeviceName"] = mic.name
            settings["vocamac.selectedAudioChannelDeviceID"] = mic.id
            settings["vocamac.selectedAudioChannel"] = 0
            settings["vocamac.selectedAudioChannelCount"] = mic.channelCount
        }
        return settings
    }

    static func seed(from source: URL, support: URL, defaults: UserDefaults, microphone: AudioDevice?) throws {
        let manager = FileManager.default
        guard !defaults.bool(forKey: installed) else { return }
        let fluid = support.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let cleanup = support.appendingPathComponent("VocaMac Live/models/cleanup", isDirectory: true)
        // The public first install omits optional Ultra. Small updates omit
        // weights already seeded outside the bundle on earlier launches.
        let web = manager.fileExists(atPath: source.appendingPathComponent("WebInstall").path)
        let lite = manager.fileExists(atPath: source.appendingPathComponent("LiteInstall").path)
        let compact = lite || manager.fileExists(atPath: source.appendingPathComponent("CompactUpdate").path)
        let supplemental = lite ? ["silero-vad"] : (web || compact ? assets.filter { $0 != "parakeet-ultra" } : assets)
        for name in supplemental + (compact ? [] : [weights]) {
            let root = name == weights ? cleanup : fluid
            let target = root.appendingPathComponent(name)
            guard !manager.fileExists(atPath: target.path) else { continue }
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let draft = root.appendingPathComponent(".vocamac-" + UUID().uuidString)
            defer { try? manager.removeItem(at: draft) }
            try manager.copyItem(at: source.appendingPathComponent(name), to: draft)
            try manager.moveItem(at: draft, to: target)
        }
        if !defaults.bool(forKey: PreferenceKey.onboardingCompleted) {
            let mic = defaults.object(forKey: "vocamac.selectedAudioDeviceID") == nil ? microphone : nil
            for (key, value) in presets(microphone: mic) where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: installed)
    }

    @MainActor
    static func prepareIfBundled() {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent(folder),
              FileManager.default.fileExists(atPath: source.path),
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let migrated = "rede.migration.bundledSpeech.v1"
        if !UserDefaults.standard.bool(forKey: migrated),
           FileManager.default.fileExists(atPath: source.appendingPathComponent("LiteInstall").path) {
            LegacySpeechCache.reuseIfAvailable(support: support)
            UserDefaults.standard.set(true, forKey: migrated)
        }
        guard !UserDefaults.standard.bool(forKey: installed) else { return }
        do {
            try seed(from: source, support: support, defaults: .standard,
                     microphone: AudioEngine.availableInputDevices().first(where: \.isBuiltIn))
        } catch {
            _ = NSApplication.shared
            let alert = NSAlert()
            alert.messageText = "Die lokalen Modelle konnten nicht eingerichtet werden."
            alert.informativeText = "Kopiere die App in Programme. Prüfe den freien Speicher und die Schreibrechte. Beim nächsten Öffnen versucht Rede die Einrichtung erneut."
            alert.runModal()
        }
    }

    /// A packaging check runs the same installer in a throwaway container.
    /// It neither opens input devices nor touches the real app preferences.
    static func verifyPackage() throws {
        let manager = FileManager.default
        let suite = "local.vocamac.verify." + UUID().uuidString
        guard let resources = Bundle.main.resourceURL, let defaults = UserDefaults(suiteName: suite) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let root = manager.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? manager.removeItem(at: root)
        }
        let mic = AudioDevice(id: "pilot-mic", name: "Pilot Mic", isDefault: false, sampleRate: 48_000, channelCount: 1, isBuiltIn: true)
        let source = resources.appendingPathComponent(folder)
        try seed(from: source, support: root, defaults: defaults, microphone: mic)
        var files = [
            "FluidAudio/Models/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc",
        ]
        let lite = manager.fileExists(atPath: source.appendingPathComponent("LiteInstall").path)
        if !lite { files.append("FluidAudio/Models/parakeet-ctc-110m-coreml/AudioEncoder.mlmodelc") }
        if !lite, !manager.fileExists(atPath: source.appendingPathComponent("CompactUpdate").path) {
            files.append("VocaMac Live/models/cleanup/" + weights)
            if !manager.fileExists(atPath: source.appendingPathComponent("WebInstall").path) {
                files.append("FluidAudio/Models/parakeet-ultra/Encoder.mlmodelc")
            }
        }
        guard files.allSatisfy({ manager.fileExists(atPath: root.appendingPathComponent($0).path) }),
              defaults.integer(forKey: "live.playbackPercent") == 30,
              defaults.string(forKey: PreferenceKey.selectedLanguage) == "de",
              defaults.string(forKey: "vocamac.selectedAudioDeviceID") == mic.id,
              !defaults.bool(forKey: PreferenceKey.onboardingCompleted),
              defaults.string(forKey: "vocamac.customVocabulary") == nil else { throw CocoaError(.fileReadCorruptFile) }
        defaults.set(45, forKey: "live.playbackPercent")
        try seed(from: source, support: root, defaults: defaults, microphone: nil)
        guard defaults.integer(forKey: "live.playbackPercent") == 45 else { throw CocoaError(.fileReadCorruptFile) }
    }
}
