// PrivacySettingsPane.swift
// VocaMac

import AppKit

enum PrivacySettingsPane: String {
    case accessibility = "Privacy_Accessibility"
    case inputMonitoring = "Privacy_ListenEvent"
    case microphone = "Privacy_Microphone"

    private var title: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "Input Monitoring"
        case .microphone: return "Microphone"
        }
    }

    @MainActor
    func open(using openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        for pane in ["com.apple.settings.PrivacySecurity.extension", "com.apple.preference.security"] {
            if let url = URL(string: "x-apple.systempreferences:\(pane)?\(rawValue)"), openURL(url) {
                VocaLogger.info(.appState, "Opened System Settings link for \(title)")
                return
            }
        }
        VocaLogger.warning(.appState, "System Settings rejected both links for \(title)")
        let alert = NSAlert()
        alert.messageText = "Couldn’t open \(title)"
        alert.informativeText = "Open System Settings → Privacy & Security → \(title) and select VocaMac Live."
        alert.runModal()
    }
}
