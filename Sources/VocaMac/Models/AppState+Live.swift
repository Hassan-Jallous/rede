import AppKit

extension AppState {
    func cancelLiveField() {
        liveField?.cancel()
        liveField = nil
    }

    func startPlaybackDucking() {
        guard !skipSystemIntegration, !MeetingActivity.isRecording else { return }
        VocaLogger.info(.audioDucker, "duck id=\(recordingGeneration) enabled=\(lowersPlayback) percent=\(playbackPercent) mute=\(duckOtherAudioEnabled) pause=\(pauseSpotifyEnabled)")
        guard lowersPlayback && !duckOtherAudioEnabled else { return }
        playbackIssue = nil
        playbackDucker.start(percent: playbackPercent) { [weak self] message in
            Task { @MainActor [weak self] in
                VocaLogger.warning(.audioDucker, "Could not start playback attenuation")
                self?.playbackIssue = "Systemaudio prüfen. " + message
            }
        }
        VocaLogger.info(.audioDucker, "duck_started id=\(recordingGeneration) active_taps=\(playbackDucker.activeTapCount)")
    }

    /// Finalize an owned draft or use VocaMac's ordinary single insertion.
    func deliverDictation(
        _ output: inout DictationOutputResult, spoken: String, current: RunningAppSnapshot?,
        resolved: ResolvedWritingStyle, leadingSpace: Bool, field: LiveDictationField?
    ) -> Bool {
        var delivery = Self.textDelivery(
            spoken: spoken, text: output.text, app: current,
            isCodeOrTerminal: Self.isCodeOrTerminal(current, resolved: resolved),
            method: insertionMethod, typingApps: typedInsertionApps,
            autoSendMode: autoSendMode, autoSendApps: autoSendApps
        )
        if delivery.text != output.text {
            // "Send it" asked for Return; it isn't part of the text.
            output = DictationOutputResult(original: output.original, text: delivery.text, summary: output.summary)
            lastOutput = output
            // Paste Last prefers the unsaved copy: it must match
            // what was delivered, without the cue.
            if lastUnsavedDictation != nil { lastUnsavedDictation = output.text }
        }
        let deliveredText = output.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "" : (leadingSpace ? " " : "") + output.text
        let electron = !skipSystemIntegration && NSWorkspace.shared.frontmostApplication.map {
            AccessibilityTextReader.isElectron($0)
        } == true
        if field?.pasteAtEnd == true || TextDeliveryPlan.prefersClipboard(bundleID: current?.bundleIdentifier, electron: electron) {
            delivery.options.prefersClipboard = true
            // A synthetic line break may submit a chat message.
            if deliveredText.contains(where: \.isNewline) {
                delivery.options.typesText = false
                delivery.options.typesWhenPasteFails = false
            }
        }
        let deliveryResult = field?.finish(deliveredText) ?? .normal
        liveField = nil
        switch deliveryResult {
        case .normal:
            if !skipSystemIntegration { delivery.options.diagnosticID = recordingGeneration }
            let route = delivery.options.typesText ? "type" : delivery.options.prefersClipboard ? "paste" : "automatic"
            VocaLogger.info(.textInjector, "inject id=\(recordingGeneration) route=\(tag: route) multiline=\(deliveredText.contains(where: \.isNewline))")
            textInjector.inject(text: deliveredText, preserveClipboard: preserveClipboard, options: delivery.options)
        case .delivered:
            VocaLogger.info(.textInjector, "delivered id=\(recordingGeneration) route=inline")
        case .held:
            heldOutput = output.text
            cursorOverlay.hide()
            VocaLogger.warning(.textInjector, "held id=\(recordingGeneration) reason=\(tag: field?.holdReason ?? "unknown") (preview only: \(field?.pasteAtEnd == true))")
            showTemporaryError("Eingabe nicht sicher bestätigt. Prüfe das Textfeld. Das vollständige Diktat liegt in der Menüleiste bereit.")
            return false
        }
        return true
    }
}
