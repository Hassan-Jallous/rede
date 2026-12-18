import Foundation

/// This fork keeps the old local identifier so upgrades preserve the user's
/// settings. Never fall back to the upstream project's release feed.
enum LiveReleaseChannel {
    static let bundleID = "local.vocamac.live"
    static let repository = "Hassan-Jallous/rede"
    static let product = "Rede"
    static let artifact = "Rede"
    static let api = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    static let page = "https://github.com/\(repository)/releases"
    static var isLive: Bool { Bundle.main.bundleIdentifier == bundleID }

    static func components(_ raw: String) -> [Int]? {
        let withoutPrefix = raw.hasPrefix("v") ? String(raw.dropFirst()) : raw
        let fields = withoutPrefix.split(separator: ".", omittingEmptySubsequences: false)
        guard (3...4).contains(fields.count) else { return nil }
        let numbers = fields.compactMap { field -> Int? in
            guard let number = Int(field), number >= 0, String(number) == field else { return nil }
            return number
        }
        return numbers.count == fields.count ? numbers : nil
    }

    static func newer(_ candidate: String, than installed: String) -> Bool {
        func numbers(_ value: String) -> [Int] {
            let parts = value.split(separator: ".").prefix(4).map { Int($0.prefix(while: \.isNumber)) ?? 0 }
            return parts + Array(repeating: 0, count: 4 - parts.count)
        }
        return numbers(installed).lexicographicallyPrecedes(numbers(candidate))
    }

    static func update(_ release: GitHubRelease) -> UpdateInfo? {
        let tag = release.tagName
        guard !release.prerelease, !release.draft, tag.hasPrefix("v"), components(tag) != nil,
              release.htmlURL.absoluteString == "\(page)/tag/\(tag)" else { return nil }
        let version = String(tag.dropFirst())
        let name = "\(artifact)-\(version)-arm64.dmg"
        guard let asset = release.assets.first(where: { $0.name == name }),
              asset.browserDownloadURL.absoluteString == "\(page)/download/\(tag)/\(name)",
              asset.size > 0, asset.size < 2_147_483_648,
              let digest = asset.digest, digest.hasPrefix("sha256:") else { return nil }
        let hash = digest.dropFirst(7)
        guard hash.utf8.count == 64, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return UpdateInfo(version: version, tagName: tag, releaseNotes: release.body,
                          releasePageURL: release.htmlURL, dmgURL: asset.browserDownloadURL,
                          dmgSize: asset.size, sha256: String(hash))
    }
}
