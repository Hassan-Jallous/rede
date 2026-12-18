import XCTest
@testable import PlaybackDuck

@MainActor
final class PlaybackDuckerTests: XCTestCase {
    func testRecordingRestoresAndCanRestartDuringFade() async {
        let system = FakeAudioSystem.withKnownApps()
        system.processes = [Fixtures.spotify, Fixtures.idleDaemon]
        let ducker = PlaybackDucker(manager: ProcessTapManager(environment: system.environment))
        ducker.start(percent: 15) { XCTFail($0) }
        ducker.start(percent: 15) { XCTFail($0) }
        XCTAssertEqual(system.liveTaps.count, 1)
        XCTAssertEqual(system.liveTaps.first?.startLevel, 0.15)
        ducker.restore()
        XCTAssertEqual(system.liveTaps.first?.levelUpdates.last, 1)
        ducker.start(percent: 25) { XCTFail($0) }
        XCTAssertEqual(system.liveTaps.first?.levelUpdates.last, 0.25)
        XCTAssertEqual(system.createdTaps.count, 1)
        ducker.restore(immediate: true)
        XCTAssertTrue(system.liveTaps.isEmpty)
    }

    func testNextRecordingUsesNewOutputAfterDisconnect() async {
        let system = FakeAudioSystem.withKnownApps()
        system.processes = [Fixtures.spotify]
        let ducker = PlaybackDucker(manager: ProcessTapManager(environment: system.environment))
        ducker.start(percent: 15) { XCTFail($0) }
        XCTAssertEqual(system.liveTaps.first?.deviceUID, "fake-output-device")
        ducker.restore(immediate: true)
        system.outputDeviceUID = nil
        ducker.start(percent: 15) { _ in }
        XCTAssertTrue(system.liveTaps.isEmpty)
        ducker.restore()
        system.outputDeviceUID = "headphones"
        ducker.start(percent: 15) { XCTFail($0) }
        XCTAssertEqual(system.liveTaps.first?.deviceUID, "headphones")
        ducker.restore(immediate: true)
    }

    func testQuitWhileFadingDoesNotLeaveATapOpen() async {
        let system = FakeAudioSystem.withKnownApps()
        system.processes = [Fixtures.chromeHelper]
        let ducker = PlaybackDucker(manager: ProcessTapManager(environment: system.environment))
        ducker.start(percent: 0) { XCTFail($0) }
        XCTAssertEqual(system.liveTaps.first?.startLevel, 0.01)
        ducker.restore()
        ducker.restore(immediate: true)
        XCTAssertTrue(system.liveTaps.isEmpty)
    }
}
