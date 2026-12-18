import XCTest
@testable import VocaMac

final class DiagnosticRetentionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_798_100_034)
    private let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func temporaryLogs() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    private func entry(age: Double) -> String {
        "[\(formatter.string(from: now.addingTimeInterval(-age)))] [INFO] [General] Maße \(age)\n"
    }

    func testCutoffIsPerEntryEvenInMixedAndRotatedFiles() throws {
        let directory = try temporaryLogs()
        let files = DiagnosticRetention.files(in: directory, rotated: 3)
        try Data((entry(age: 3) + entry(age: 3600) + entry(age: 3599.999)).utf8).write(to: files[0])
        try Data((entry(age: 4600) + entry(age: 3400)).utf8).write(to: files[1])
        try Data(entry(age: 7200).utf8).write(to: files[2])
        let other = directory.appendingPathComponent("other.log")
        try Data("unrelated".utf8).write(to: other)
        let next = try DiagnosticRetention.purge(in: directory, rotated: 3, now: now, formatter: formatter)
        XCTAssertEqual(try Data(contentsOf: files[0]), Data((entry(age: 3) + entry(age: 3599.999)).utf8))
        XCTAssertEqual(try Data(contentsOf: files[1]), Data(entry(age: 3400).utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[2].path))
        XCTAssertEqual(try Data(contentsOf: other), Data("unrelated".utf8))
        XCTAssertEqual(try XCTUnwrap(next).timeIntervalSince(now), 0.001, accuracy: 0.0005)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int, 0o600)
    }

    func testClockJumpSleepAndTruncatedWrite() throws {
        let directory = try temporaryLogs()
        let active = directory.appendingPathComponent("vocamac.log")
        try Data(("not timestamped\n" + entry(age: -7200) + entry(age: 5) + "unfinished").utf8).write(to: active)
        try DiagnosticRetention.purge(in: directory, rotated: 3, now: now, formatter: formatter)
        XCTAssertEqual(try Data(contentsOf: active), Data(entry(age: 5).utf8))
        let next = try DiagnosticRetention.purge(in: directory, rotated: 3, now: now.addingTimeInterval(7200), formatter: formatter)
        XCTAssertNil(next)
        XCTAssertTrue(try Data(contentsOf: active).isEmpty)
    }

    func testDiagnosticInterpolationAndExportKeepOnlyMetadata() {
        let detail = "Geheimes Diktat\nprivate@example.invalid"
        let marker = UUID()
        VocaLogger.info(.appState, "trace=\(marker) target=\(tag: "com.example.editor") chars=\(42) content=\(detail)")
        VocaLogger.warning(.dictionary, privateMessage: detail)
        VocaLogger.info(.textInjector, "invalid_tag=\(tag: detail)")
        let logs = VocaLogger.exportLogs(lastLines: Int.max)
        XCTAssertTrue(logs.contains("trace=\(marker) target=com.example.editor chars=42 content=<private>"))
        XCTAssertTrue(logs.contains("invalid_tag=unknown"))
        XCTAssertFalse(logs.contains("Geheimes Diktat"))
        XCTAssertFalse(logs.contains("private@example.invalid"))
    }
}
