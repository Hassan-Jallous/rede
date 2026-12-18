import XCTest
@testable import VocaMac

final class LiveReleaseTests: XCTestCase {
    private func sample(
        tag: String = "v1.4.1", draft: Bool = false, preview: Bool = false,
        base: String = LiveReleaseChannel.page, digest: String? = "sha256:" + String(repeating: "a", count: 64)
    ) throws -> GitHubRelease {
        let name = LiveReleaseChannel.artifact + "-" + tag.dropFirst() + "-arm64.dmg"
        return GitHubRelease(tagName: tag, name: tag, body: "Test",
            htmlURL: try XCTUnwrap(URL(string: "\(base)/tag/\(tag)")), prerelease: preview, draft: draft, publishedAt: "",
            assets: [GitHubAsset(name: name, size: 128, browserDownloadURL: try XCTUnwrap(URL(string: "\(base)/download/\(tag)/\(name)")),
                                 contentType: "application/octet-stream", digest: digest)])
    }

    func testOnlyPublishedReleasesWithMatchingDigestAndOrigin() throws {
        XCTAssertEqual(LiveReleaseChannel.update(try sample())?.version, "1.4.1")
        XCTAssertNil(LiveReleaseChannel.update(try sample(draft: true)))
        XCTAssertNil(LiveReleaseChannel.update(try sample(preview: true)))
        XCTAssertNil(LiveReleaseChannel.update(try sample(base: "https://github.com/VocaHQ/vocamac/releases")))
        XCTAssertNil(LiveReleaseChannel.update(try sample(digest: nil)))
        XCTAssertNil(LiveReleaseChannel.update(try sample(digest: "sha256:123")))
        XCTAssertNil(LiveReleaseChannel.update(try sample(tag: "v1.4.1-preview")))
    }

    @MainActor
    func testFourPartBuildsAgreeBetweenCheckAndInstall() {
        let checker = UpdateChecker()
        XCTAssertEqual(checker.normalizeVersion("v1.3.3.4"), "1.3.3.4")
        for (next, current, expected) in [
            ("1.3.3.4", "1.3.3.3", true), ("1.4.0", "1.3.3.99", true),
            ("1.4.0", "1.4.0.0", false), ("1.4.0.1", "1.4.1", false)
        ] {
            XCTAssertEqual(checker.isNewerVersion(remote: next, current: current), expected)
            XCTAssertEqual(UpdateInstaller.isNewer(next, than: current), expected)
        }
    }

    func testDownloadDigestUsesEntireFile() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("abc".utf8).write(to: file)
        let digest = try await UpdateChecker.fileDigest(file)
        XCTAssertEqual(digest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }
}
