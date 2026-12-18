import Foundation

extension AppState {
    /// Apps whose dictations are never saved to History (password managers,
    /// banking, health). Same entry type and matching as the auto-pause list.
    var historyExcludedApps: [AutoPauseAppEntry] {
        get { AppListCoding.decode(userDefaultsStore.string(forKey: PreferenceKey.historyExcludedApps)) }
        set {
            userDefaultsStore.set(AppListCoding.encode(newValue), forKey: PreferenceKey.historyExcludedApps)
            objectWillChange.send()
        }
    }

    func addHistoryExcludedApp(_ entry: AutoPauseAppEntry) {
        var apps = historyExcludedApps
        guard !apps.contains(where: { $0.id == entry.id }) else { return }
        apps.append(entry)
        historyExcludedApps = apps
    }

    func removeHistoryExcludedApp(_ entry: AutoPauseAppEntry) {
        historyExcludedApps.removeAll { $0.id == entry.id }
    }

    /// Whether a dictation into `app` may be saved to History.
    func historyRecords(_ app: RunningAppSnapshot?) -> Bool {
        guard historyEnabled else { return false }
        return !HistoryExclusion.isExcluded(app, by: historyExcludedApps)
    }
}
