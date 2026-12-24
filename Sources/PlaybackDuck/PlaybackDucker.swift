import Foundation

/// Taps are scoped to a recording, so no separate microphone monitor is needed.
@MainActor
public final class PlaybackDucker {
    private let manager: ProcessTapManager

    public var activeTapCount: Int { manager.activeTapCount }

    public convenience init() {
        self.init(manager: ProcessTapManager())
    }

    init(manager: ProcessTapManager) {
        self.manager = manager
    }

    public func start(percent: Int, report: @escaping (String) -> Void) {
        guard !manager.isSessionActive else { return }
        manager.setErrorHandler(report)
        manager.startProcessListMonitoring()
        manager.duck(bundleIDs: [], duckAll: true, duckLevel: Float(min(100, max(0, percent))) / 100)
    }

    public func restore(immediate: Bool = false) {
        manager.stopProcessListMonitoring()
        if immediate {
            manager.restoreAll()
        } else if manager.isSessionActive {
            manager.restoreAllWithFade()
        }
    }
}
