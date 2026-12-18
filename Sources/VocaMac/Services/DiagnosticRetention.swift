// Keep only complete, timestamped lines of the local diagnostic journal.
import Foundation

enum DiagnosticRetention {
    static let lifetime: TimeInterval = 3600

    static func files(in directory: URL, rotated: Int) -> [URL] {
        (0...rotated).map { index in
            directory.appendingPathComponent(index == 0 ? "vocamac.log" : "vocamac.\(index).log")
        }
    }

    // The caller holds LogFileStore's cross-process lock for the entire operation.
    // App logs use fixed-width UTC ISO 8601 stamps, so byte order is time order.
    @discardableResult
    static func purge(in directory: URL, rotated: Int, now: Date, formatter: ISO8601DateFormatter) throws -> Date? {
        let cutoff = Array(formatter.string(from: now.addingTimeInterval(-lifetime)).utf8)
        let latest = Array(formatter.string(from: now.addingTimeInterval(1)).utf8)
        var oldest: [UInt8]?
        let files = files(in: directory, rotated: rotated)
        for (index, url) in files.enumerated() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadUnknown)
            }
            let data = try Data(contentsOf: url)
            var kept = Data()
            var start = data.startIndex
            var validStart = start
            while start < data.endIndex {
                guard let end = data[start...].firstIndex(of: 10) else { break }
                let next = end + 1
                var keep = false
                if end - start > 26, data[start] == 91, data[start + 25] == 93, data[start + 24] == 90 {
                    let stamp = data[(start + 1)..<(start + 25)]
                    keep = cutoff.lexicographicallyPrecedes(stamp) && !latest.lexicographicallyPrecedes(stamp)
                    if keep, oldest == nil || stamp.lexicographicallyPrecedes(oldest ?? []) {
                        oldest = Array(stamp)
                    }
                }
                if !keep {
                    if validStart < start { kept.append(data[validStart..<start]) }
                    validStart = next
                }
                start = next
            }
            let changed = validStart != data.startIndex || start != data.endIndex
            if changed {
                if validStart < start { kept.append(data[validStart..<start]) }
                if kept.isEmpty && index != 0 {
                    try FileManager.default.removeItem(at: url)
                    continue
                }
                try kept.write(to: url, options: .atomic)
            }
            if changed || attributes[.posixPermissions] as? Int != 0o600 {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        guard let oldest else { return nil }
        return formatter.date(from: String(decoding: oldest, as: UTF8.self))?.addingTimeInterval(lifetime)
    }
}

/// Only literals and technical counters are kept. Ordinary strings, file paths,
/// editor contents and error descriptions are private even at debug level.
struct DiagnosticMessage: ExpressibleByStringInterpolation {
    struct StringInterpolation: StringInterpolationProtocol {
        var text = ""
        init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity)
        }
        mutating func appendLiteral(_ value: String) { text += value }
        mutating func appendInterpolation<T: BinaryInteger>(_ value: T) { text += String(value) }
        mutating func appendInterpolation(_ value: Bool) { text += String(value) }
        mutating func appendInterpolation(_ value: UUID) { text += value.uuidString }
        mutating func appendInterpolation<T>(_ value: T) { text += "<private>" }
        mutating func appendInterpolation(tag value: String) {
            let valid = !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
            text += valid ? value : "unknown"
        }
    }

    let text: String
    init(stringLiteral value: String) { text = value }
    init(stringInterpolation value: StringInterpolation) { text = value.text }
}
