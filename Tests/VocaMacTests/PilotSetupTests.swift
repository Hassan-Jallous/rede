import XCTest
@testable import VocaMac

final class PilotSetupTests: XCTestCase {
    func testFreshPilotUsesLocalDefaultsAndPreservesLaterChoices() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let support = root.appendingPathComponent("Support")
        let files = root.appendingPathComponent("Models")
        let suite = "test.pilot." + UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        for model in PilotSetup.assets {
            try FileManager.default.createDirectory(at: files.appendingPathComponent(model), withIntermediateDirectories: true)
        }
        let mic = AudioDevice(id: "local-mic", name: "Built-in", isDefault: false, sampleRate: 48_000, channelCount: 1, isBuiltIn: true)
        XCTAssertThrowsError(try PilotSetup.seed(from: files, support: support, defaults: prefs, microphone: mic))
        XCTAssertFalse(prefs.bool(forKey: PilotSetup.installed))
        try Data([0]).write(to: files.appendingPathComponent(PilotSetup.weights))
        try PilotSetup.seed(from: files, support: support, defaults: prefs, microphone: mic)
        XCTAssertTrue(prefs.bool(forKey: PilotSetup.installed))
        XCTAssertEqual(prefs.integer(forKey: "live.playbackPercent"), 30)
        XCTAssertEqual(prefs.string(forKey: "vocamac.selectedAudioDeviceID"), mic.id)
        XCTAssertEqual(prefs.string(forKey: PreferenceKey.selectedModelSize), ModelSize.parakeetV3.rawValue)
        XCTAssertEqual(prefs.string(forKey: PreferenceKey.selectedLanguage), "de")
        XCTAssertEqual(prefs.integer(forKey: "vocamac.hotKeyCode"), 61)
        XCTAssertTrue(prefs.bool(forKey: PreferenceKey.processWhileSpeaking))
        XCTAssertFalse(prefs.bool(forKey: PreferenceKey.onboardingCompleted))
        XCTAssertNil(prefs.object(forKey: "vocamac.customVocabulary"))
        XCTAssertNil(prefs.object(forKey: "vocamac.dictionary.replacements"))
        prefs.set("en", forKey: PreferenceKey.selectedLanguage)
        try PilotSetup.seed(from: files, support: support, defaults: prefs, microphone: nil)
        XCTAssertEqual(prefs.string(forKey: PreferenceKey.selectedLanguage), "en")
    }
}
