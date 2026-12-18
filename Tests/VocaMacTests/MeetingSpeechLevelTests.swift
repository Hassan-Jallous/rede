import XCTest
@testable import VocaMac

final class MeetingSpeechLevelTests: XCTestCase {
    func testRaisesFarVoiceAfterLoudVoiceAndKeepsTiming() {
        let loud = tone(0.2)
        let quiet = tone(0.0015)
        let input = loud + [Float](repeating: 0, count: 16_000) + quiet + [0]
        let result = MeetingSpeechLevel.prepare(input)
        XCTAssertEqual(input.count, result.count)
        XCTAssertEqual(Array(result.prefix(loud.count)), loud)
        XCTAssertEqual(result[24_000], 0)
        XCTAssertGreaterThan(result.suffix(8_000).max() ?? 0, 0.015)
        XCTAssertEqual(input.suffix(8_000).max() ?? 0, 0.0015, accuracy: 0.00001)
    }

    func testDoesNotAmplifyStationaryNoiseOrClipSuddenLoudPeaks() {
        let noise = (0..<16_000).map { Float(($0 * 173) % 997 - 498) / 500_000 }
        XCTAssertEqual(MeetingSpeechLevel.prepare(noise), noise)
        var input = tone(0.002)
        input[13_124] = -0.99
        let result = MeetingSpeechLevel.prepare(input)
        XCTAssertTrue(result.allSatisfy { abs($0) <= 1 })
        XCTAssertEqual(result[13_124], input[13_124])
    }

    func testHandlesEmptyShortAndZeroSamples() {
        for count in [0, 1, 31, 319, 320, 321, 1234] {
            let silence = [Float](repeating: 0, count: count)
            XCTAssertEqual(MeetingSpeechLevel.prepare(silence), silence)
        }
    }

    private func tone(_ amplitude: Float) -> [Float] {
        (0..<16_000).map { amplitude * sin(Float($0) * 0.17) }
    }
}
