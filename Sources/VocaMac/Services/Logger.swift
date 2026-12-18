// Logger.swift
// VocaMac
//
// System-wide logging framework with os.Logger integration,
// a one-hour local diagnostic window and bounded file sizes.

import Foundation
import os
import Darwin

/// Bounded, cross-process-safe storage for VocaMac's rolling text logs.
enum LogFileStore {
    static let activeName = "vocamac.log"
    static let lockName = ".vocamac.lock"

    static func withExclusiveLock<T>(in directory: URL, _ body: () throws -> T) rethrows -> T {
        let lockURL = directory.appendingPathComponent(lockName)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return try body() }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        flock(descriptor, LOCK_EX)
        return try body()
    }

    static func rotate(
        in directory: URL,
        maxRotatedFiles: Int,
        maximumFileSize: Int? = nil,
        fileManager: FileManager = .default
    ) throws {
        guard maxRotatedFiles > 0 else { return }
        let oldest = directory.appendingPathComponent("vocamac.\(maxRotatedFiles).log")
        if fileManager.fileExists(atPath: oldest.path) {
            try fileManager.removeItem(at: oldest)
        }
        if maxRotatedFiles > 1 {
            for index in stride(from: maxRotatedFiles - 1, through: 1, by: -1) {
                let source = directory.appendingPathComponent("vocamac.\(index).log")
                let destination = directory.appendingPathComponent("vocamac.\(index + 1).log")
                if fileManager.fileExists(atPath: source.path) {
                    try fileManager.moveItem(at: source, to: destination)
                }
            }
        }
        let active = directory.appendingPathComponent(activeName)
        if fileManager.fileExists(atPath: active.path) {
            let rotated = directory.appendingPathComponent("vocamac.1.log")
            try fileManager.moveItem(at: active, to: rotated)
            if let maximumFileSize {
                try trimToTail(at: rotated, maximumBytes: maximumFileSize)
            }
        }
    }

    /// Keep a legacy oversized log bounded while preserving its newest entries.
    static func trimToTail(at url: URL, maximumBytes: Int) throws {
        guard maximumBytes > 0 else {
            try Data().write(to: url, options: .atomic)
            return
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        guard size > maximumBytes else { return }

        // Inspect the preceding byte so a cutoff at a complete line does not
        // discard that line. Only drop a partial leading entry.
        try handle.seek(toOffset: size - UInt64(maximumBytes) - 1)
        let precedingByte = try handle.read(upToCount: 1)?.first
        var tail = try handle.readToEnd() ?? Data()
        if precedingByte != 0x0A, let newline = tail.firstIndex(of: 0x0A) {
            tail.removeSubrange(tail.startIndex...newline)
        } else if precedingByte != 0x0A {
            // No complete entry fits; avoid writing a partial UTF-8 sequence.
            tail.removeAll()
        }
        try tail.write(to: url, options: .atomic)
    }

    /// Read only enough of a file's tail to satisfy `count` complete lines.
    static func tailLines(at url: URL, count: Int, chunkSize: Int = 64 * 1024) -> [String] {
        guard count > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }

        var offset = size
        var data = Data()
        while offset > 0 {
            let bytes = min(UInt64(chunkSize), offset)
            offset -= bytes
            do {
                try handle.seek(toOffset: offset)
                if let chunk = try handle.read(upToCount: Int(bytes)) {
                    data.insert(contentsOf: chunk, at: 0)
                }
            } catch {
                return []
            }
            if data.reduce(into: 0, { $0 += $1 == 0x0A ? 1 : 0 }) > count {
                break
            }
        }

        // If the read began mid-file, discard the partial leading line.
        if offset > 0, let newline = data.firstIndex(of: 0x0A) {
            data.removeSubrange(data.startIndex...newline)
        }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(count)
            .map(String.init)
    }

    static func lineCount(at url: URL, chunkSize: Int = 64 * 1024) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return 0 }
        defer { try? handle.close() }
        var count = 0
        while true {
            guard let data = try? handle.read(upToCount: chunkSize), !data.isEmpty else { break }
            count += data.reduce(into: 0) { $0 += $1 == 0x0A ? 1 : 0 }
        }
        return count
    }
}

/// Log categories for different services and components
enum LogCategory: String {
    case appState = "AppState"
    case audioEngine = "AudioEngine"
    case whisperService = "WhisperService"
    case parakeetService = "ParakeetService"
    case appleSpeechService = "AppleSpeechService"
    case sherpaService = "SherpaService"
    case hotKeyManager = "HotKeyManager"
    case modelManager = "ModelManager"
    case soundManager = "SoundManager"
    case audioDucker = "AudioDucker"
    case spotifyPauser = "SpotifyPauser"
    case textInjector = "TextInjector"
    case cursorOverlay = "CursorOverlay"
    case updateChecker = "UpdateChecker"
    case onboarding = "Onboarding"
    case transcriptCleanup = "TranscriptCleanup"
    case customEndpointService = "CustomEndpointService"
    case history = "History"
    case dictionary = "Dictionary"
    case general = "General"
}

/// Log levels for filtering and categorization
enum LogLevel: String {
    case debug = "DEBUG"
    case info = "INFO"
    case warning = "WARNING"
    case error = "ERROR"
}

/// Unified logging framework for VocaMac
/// Diagnostic lines stay in the local window. Only storage errors use Console.
/// Unchecked: the log level is behind a lock, file writes and the rotation
/// counter belong to `fileQueue`, and `ISO8601DateFormatter` and `os.Logger`
/// are thread-safe.
final class VocaLogger: @unchecked Sendable {
    // MARK: - Singleton

    static let shared = VocaLogger()

    // MARK: - Properties

    private let logDirectory: URL
    private let logFileURL: URL
    private let fileQueue = DispatchQueue(label: "com.vocamac.logger.file", attributes: .initiallyInactive)
    private let osLogger: os.Logger
    private let logMaxSize = 1_000_000
    private let maxRotatedFiles = 3
    private var expiryTimer: DispatchSourceTimer?
    private var nextExpiry: Date?
    private static var privateFile: [FileAttributeKey: Any] { [.posixPermissions: 0o600] }
    /// Read by every log call, on any thread; set from the main actor.
    private let logLevel = OSAllocatedUnfairLock(initialState: LogLevel.info)
    private var currentLogLevel: LogLevel {
        get { logLevel.withLock { $0 } }
        set { logLevel.withLock { $0 = newValue } }
    }
    private var bytesWrittenSinceLastCheck: Int = 0
    private let rotationCheckInterval = 10_000
    private let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    // MARK: - Initialization

    private init() {
        self.logDirectory = Self.defaultLogDirectory(isRunningTests: Self.isRunningTests)
        self.logFileURL = logDirectory.appendingPathComponent(LogFileStore.activeName)
        self.osLogger = os.Logger(subsystem: "com.vocamac", category: "general")

        let access: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true, attributes: access)
        try? FileManager.default.setAttributes(access, ofItemAtPath: logDirectory.path)

        fileQueue.activate()

        fileQueue.async { [self] in
            self.cleanupOrphanedRotatedFiles()
            self.setupLogFile()
            let timer = DispatchSource.makeTimerSource(queue: self.fileQueue)
            timer.setEventHandler { [weak self] in self?.expire() }
            self.expiryTimer = timer
            timer.activate()
            self.expire()
        }
    }

    /// Where log files live. Test runs get their own folder: they share this
    /// singleton with the app, and writing to the real folder filled the
    /// user's diagnostic logs with fake dictations and rotated real ones out.
    static func defaultLogDirectory(isRunningTests: Bool) -> URL {
        if isRunningTests {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("VocaMac-tests/logs", isDirectory: true)
        }
        let appSupportURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupportURL.appendingPathComponent(AppDistribution.storageFolderName + "/logs", isDirectory: true)
    }

    /// XCTest is only loaded into a test runner, never into the app or CLI.
    private static var isRunningTests: Bool {
        NSClassFromString("XCTestCase") != nil
    }

    // MARK: - Public API

    /// Set the global log level for local diagnostics
    static func setLogLevel(_ level: LogLevel) {
        VocaLogger.shared.currentLogLevel = level
    }

    /// Log a debug message
    static func debug(_ category: LogCategory, privateMessage _: String, file: StaticString = #fileID, line: Int = #line) {
        // Dynamic messages can contain arbitrary text from external applications.
        shared.log("Private detail omitted (\(file):\(line))", level: .debug, category: category)
    }

    static func debug(_ category: LogCategory, _ message: DiagnosticMessage) {
        VocaLogger.shared.log(message.text, level: .debug, category: category)
    }

    /// Log an info message
    static func info(_ category: LogCategory, privateMessage _: String, file: StaticString = #fileID, line: Int = #line) {
        // Dynamic messages can contain arbitrary text from external applications.
        shared.log("Private detail omitted (\(file):\(line))", level: .info, category: category)
    }

    static func info(_ category: LogCategory, _ message: DiagnosticMessage) {
        VocaLogger.shared.log(message.text, level: .info, category: category)
    }

    /// Log a warning message
    static func warning(_ category: LogCategory, privateMessage _: String, file: StaticString = #fileID, line: Int = #line) {
        // Dynamic messages can contain arbitrary text from external applications.
        shared.log("Private detail omitted (\(file):\(line))", level: .warning, category: category)
    }

    static func warning(_ category: LogCategory, _ message: DiagnosticMessage) {
        VocaLogger.shared.log(message.text, level: .warning, category: category)
    }

    /// Log an error message
    static func error(_ category: LogCategory, privateMessage _: String, file: StaticString = #fileID, line: Int = #line) {
        // Dynamic messages can contain arbitrary text from external applications.
        shared.log("Private detail omitted (\(file):\(line))", level: .error, category: category)
    }

    static func error(_ category: LogCategory, _ message: DiagnosticMessage) {
        VocaLogger.shared.log(message.text, level: .error, category: category)
    }

    /// Get the URL of the active log file
    static func logFileURL() -> URL {
        VocaLogger.shared.logFileURL
    }

    /// Get the log directory URL
    static func logDirectory() -> URL {
        VocaLogger.shared.logDirectory
    }

    /// Number of entries across all files within the live window
    static var logEntryCount: Int {
        let logger = VocaLogger.shared
        return logger.fileQueue.sync {
            guard logger.expire() else { return 0 }
            return LogFileStore.withExclusiveLock(in: logger.logDirectory) {
                DiagnosticRetention.files(in: logger.logDirectory, rotated: logger.maxRotatedFiles)
                    .reduce(0) { $0 + LogFileStore.lineCount(at: $1) }
            }
        }
    }

    /// Clear current and rotated logs.
    static func clearLogs() {
        let logger = VocaLogger.shared
        logger.fileQueue.sync {
            LogFileStore.withExclusiveLock(in: logger.logDirectory) {
                try? Data().write(to: logger.logFileURL)
                for index in 1...logger.maxRotatedFiles {
                    try? FileManager.default.removeItem(
                        at: logger.logDirectory.appendingPathComponent("vocamac.\(index).log")
                    )
                }
            }
            logger.bytesWrittenSinceLastCheck = 0
        }
    }

    /// Read the last N lines from the log file
    static func readLastLines(_ count: Int = 500) -> [String] {
        let logger = VocaLogger.shared
        return logger.fileQueue.sync {
            guard logger.expire() else { return [] }
            return logger.getLastLines(count)
        }
    }

    /// Export logs as a formatted string with system info header
    static func exportLogs(lastLines: Int = 500) -> String {
        VocaLogger.shared.formatExportedLogs(lastLines: lastLines)
    }

    // MARK: - Private Methods

    private func log(_ message: String, level: LogLevel, category: LogCategory) {
        guard shouldLog(level: level) else { return }

        let timestamp = dateFormatter.string(from: Date())
        let formattedMessage = "[\(timestamp)] [\(level.rawValue)] [\(category.rawValue)] \(message)"

        let line = formattedMessage.components(separatedBy: .newlines).joined(separator: " ")
        let data = Data((String(line.prefix(2048)) + "\n").utf8)
        fileQueue.async {
            self.writeToFile(data)
        }
    }

    private func shouldLog(level: LogLevel) -> Bool {
        switch (currentLogLevel, level) {
        case (.debug, _):
            return true
        case (.info, .debug):
            return false
        case (.info, _):
            return true
        case (.warning, .debug), (.warning, .info):
            return false
        case (.warning, _):
            return true
        case (.error, .error):
            return true
        case (.error, _):
            return false
        }
    }

    // Wall time includes sleep. A heartbeat also picks up writes by short-lived
    // CLI processes and retries after clock changes or temporary I/O failures.
    @discardableResult
    private func expire() -> Bool {
        let now = Date()
        var success = true
        do {
            nextExpiry = try LogFileStore.withExclusiveLock(in: logDirectory) {
                try DiagnosticRetention.purge(
                    in: logDirectory, rotated: maxRotatedFiles, now: now, formatter: dateFormatter
                )
            }
        } catch {
            success = false
            nextExpiry = now.addingTimeInterval(5)
            osLogger.error("Diagnostic cleanup failed")
        }
        let delay = min(60, max(0.01, nextExpiry?.timeIntervalSinceNow ?? 60))
        expiryTimer?.schedule(wallDeadline: .now() + delay, leeway: .milliseconds(25))
        return success
    }

    static func pruneNow() -> Bool {
        let logger = shared
        return logger.fileQueue.sync { logger.expire() }
    }

    private func setupLogFile() {
        LogFileStore.withExclusiveLock(in: logDirectory) {
            if !FileManager.default.fileExists(atPath: logFileURL.path) {
                FileManager.default.createFile(atPath: logFileURL.path, contents: nil, attributes: Self.privateFile)
            }
            checkAndRotateIfNeeded()
        }
    }

    private func writeToFile(_ data: Data?) {
        guard let data else { return }
        if let nextExpiry, nextExpiry <= Date() { expire() }
        LogFileStore.withExclusiveLock(in: logDirectory) {
            if !FileManager.default.fileExists(atPath: logFileURL.path) {
                FileManager.default.createFile(atPath: logFileURL.path, contents: nil, attributes: Self.privateFile)
            }
            guard let handle = FileHandle(forWritingAtPath: logFileURL.path) else { return }
            defer { try? handle.close() }
            do {
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                bytesWrittenSinceLastCheck += data.count
                if bytesWrittenSinceLastCheck >= rotationCheckInterval {
                    bytesWrittenSinceLastCheck = 0
                    checkAndRotateIfNeeded()
                }
            } catch {
                osLogger.error("Diagnostic write failed")
            }
        }
    }

    private func checkAndRotateIfNeeded() {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: logFileURL.path),
              let size = attributes[.size] as? Int else {
            return
        }

        if size > logMaxSize {
            performRotation()
        }
    }

    private func performRotation() {
        do {
            try LogFileStore.rotate(
                in: logDirectory,
                maxRotatedFiles: maxRotatedFiles,
                maximumFileSize: logMaxSize
            )
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil, attributes: Self.privateFile)
        } catch {
            osLogger.error("Diagnostic rotation failed")
            return
        }
        bytesWrittenSinceLastCheck = 0
    }

    private func cleanupOrphanedRotatedFiles() {
        LogFileStore.withExclusiveLock(in: logDirectory) {
            let fileManager = FileManager.default
            let files = (try? fileManager.contentsOfDirectory(
                at: logDirectory,
                includingPropertiesForKeys: nil
            )) ?? []
            for file in files {
                let name = file.deletingPathExtension().lastPathComponent
                guard file.pathExtension == "log", name.hasPrefix("vocamac."),
                      let index = Int(name.dropFirst("vocamac.".count)),
                      index > maxRotatedFiles else {
                    continue
                }
                try? fileManager.removeItem(at: file)
            }
        }
    }

    private func getLastLines(_ count: Int) -> [String] {
        guard count > 0 else { return [] }
        return LogFileStore.withExclusiveLock(in: logDirectory) {
            var result = LogFileStore.tailLines(at: logFileURL, count: count)
            for index in 1...maxRotatedFiles where result.count < count {
                let older = LogFileStore.tailLines(
                    at: logDirectory.appendingPathComponent("vocamac.\(index).log"),
                    count: count - result.count
                )
                result.insert(contentsOf: older, at: 0)
            }
            return Array(result.suffix(count))
        }
    }

    private func formatExportedLogs(lastLines: Int = 500) -> String {
        var result = ""

        result += "=== VocaMac Debug Log Export ===\n"
        result += "Generated: \(dateFormatter.string(from: Date()))\n"

        let capabilities = SystemInfo.detect()
        result += "Device: \(capabilities.processorName)\n"
        result += "Architecture: \(capabilities.isAppleSilicon ? "Apple Silicon (ARM64)" : "Intel (x86_64)")\n"
        result += "RAM: \(capabilities.physicalMemoryGB) GB\n"
        result += "CPU Cores: \(capabilities.coreCount)\n"

        if let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            result += "App Version: \(appVersion)\n"
        }

        result += "================================\n\n"

        let lines = Self.readLastLines(lastLines)
        for line in lines {
            if !line.isEmpty {
                result += line + "\n"
            }
        }

        return result
    }
}
