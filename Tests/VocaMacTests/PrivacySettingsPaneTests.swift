// PrivacySettingsPaneTests.swift

import XCTest
@testable import VocaMac

@MainActor
final class PrivacySettingsPaneTests: XCTestCase {
    func testDeniedButtonsAlwaysOpenTheirOwnSettingsPane() throws {
        let name = "PrivacySettingsPaneTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var opened: [String] = []
        let manager = PermissionManager(
            audioEngine: MockAudioEngine(), hotKeyManager: MockHotKeyManager(), defaults: defaults,
            openPrivacyPane: { pane in
                pane.open { url in
                    opened.append(url.absoluteString)
                    return true
                }
            }
        )
        defer { manager.stopPermissionPolling() }
        manager.accessibilityPermission = .denied
        manager.inputMonitoringPermission = .denied
        manager.micPermission = .denied
        manager.requestAccessibilityPermission()
        manager.requestInputMonitoringPermission()
        manager.requestInputMonitoringPermission()
        manager.requestAccessibilityPermission()
        manager.requestMicrophonePermission()
        let prefix = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_"
        XCTAssertEqual(opened, ["Accessibility", "ListenEvent", "ListenEvent", "Accessibility", "Microphone"].map { prefix + $0 })
        XCTAssertEqual(manager.requestedThisLaunch, [.accessibility, .inputMonitoring])
    }

    func testFirstAccessibilityPromptThenSettingsBeforeStatusRefresh() throws {
        let name = "PrivacySettingsPaneTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var opened: [PrivacySettingsPane] = []
        let manager = PermissionManager(
            audioEngine: MockAudioEngine(), hotKeyManager: MockHotKeyManager(), defaults: defaults,
            openPrivacyPane: { opened.append($0) }
        )
        defer { manager.stopPermissionPolling() }
        manager.requestAccessibilityPermission()
        XCTAssertTrue(opened.isEmpty)
        manager.requestAccessibilityPermission()
        defaults.set(true, forKey: RelaunchablePermission.inputMonitoring.askedKey)
        manager.requestInputMonitoringPermission()
        XCTAssertEqual(opened, [.accessibility, .inputMonitoring])
    }

    func testRejectedLinksRetrySamePaneWithLegacyAddress() {
        for pane in [PrivacySettingsPane.accessibility, .inputMonitoring, .microphone] {
            var attempts: [String] = []
            pane.open { url in
                attempts.append(url.absoluteString)
                return attempts.count == 2
            }
            XCTAssertEqual(attempts, [
                "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane.rawValue)",
                "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)"
            ])
        }
    }
}
