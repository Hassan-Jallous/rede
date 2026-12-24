// MeetingChoiceTests.swift
// VocaMacTests

import XCTest
@testable import VocaMac

final class MeetingChoiceTests: XCTestCase {
    func testListOpensDownWhenThereIsRoomAndUpOtherwise() {
        let high = MeetingChoicePlacement(field: CGRect(x: 26, y: 170, width: 416, height: 48), container: 500, rows: 4)
        XCTAssertFalse(high.opensUp)
        XCTAssertEqual(high.y, 224)
        XCTAssertEqual(high.height, 180)
        let low = MeetingChoicePlacement(field: CGRect(x: 26, y: 290, width: 416, height: 48), container: 500, rows: 5)
        XCTAssertTrue(low.opensUp)
        XCTAssertEqual(low.y + low.height, 284)
    }

    func testLongListStaysInsideTheSheet() {
        for y in stride(from: CGFloat(100), through: 400, by: 50) {
            let place = MeetingChoicePlacement(field: CGRect(x: 26, y: y, width: 416, height: 48), container: 500, rows: 30)
            XCTAssertGreaterThanOrEqual(place.y, MeetingChoicePlacement.margin)
            XCTAssertLessThanOrEqual(place.y + place.height, 500 - MeetingChoicePlacement.margin)
        }
    }

    func testEveryHeightBelongsToExactlyOneRow() {
        XCTAssertNil(MeetingChoiceList.row(at: -1, of: 4))
        XCTAssertEqual(MeetingChoiceList.row(at: 0, of: 4), 0)
        XCTAssertEqual(MeetingChoiceList.row(at: 41.9, of: 4), 0)
        XCTAssertEqual(MeetingChoiceList.row(at: 42, of: 4), 1)
        XCTAssertEqual(MeetingChoiceList.row(at: 167.9, of: 4), 3)
        XCTAssertNil(MeetingChoiceList.row(at: 168, of: 4))
    }

    func testMicrophoneSymbols() {
        func symbol(_ name: String, builtIn: Bool = false) -> String {
            MeetingChoiceIcon.symbol(for: AudioDevice(
                id: name, name: name, isDefault: false, sampleRate: 48_000, channelCount: 1, isBuiltIn: builtIn
            ))
        }
        XCTAssertEqual(symbol("AirPods Pro Hassan"), "airpodspro")
        XCTAssertEqual(symbol("AirPods Max"), "airpodsmax")
        XCTAssertEqual(symbol("iPhone cola Microphone"), "iphone")
        XCTAssertEqual(symbol("MacBook Pro Microphone", builtIn: true), "laptopcomputer")
        XCTAssertEqual(symbol("Shure MV7"), "mic.fill")
        for name in ["airpodspro", "airpodsmax", "airpods", "iphone", "headphones", "laptopcomputer", "mic.fill", "mic.slash", "speaker.wave.2.fill"] {
            XCTAssertNotNil(NSImage(systemSymbolName: name, accessibilityDescription: nil), name)
        }
    }
}
