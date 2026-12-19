import XCTest
@testable import LaughPlayer

final class SidecarSubtitleTimingTests: XCTestCase {
    private let cues = [
        SidecarSubtitleCue(startSec: 10.0, endSec: 12.0, text: "Hello"),
        SidecarSubtitleCue(startSec: 20.0, endSec: 22.5, text: "World")
    ]

    func testActiveCueAtExactStartInclusive() {
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 10.0, in: cues), "Hello")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 11.9, in: cues), "Hello")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 12.0, in: cues), "")
    }

    func testPositiveDelayShiftsLookupLaterInFile() {
        // Overlay uses timeSec + subtitleDelaySec (same sign as mpv sub-delay store value).
        let delay = 1.0
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 10.5 + delay, in: cues), "Hello")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 11.5 + delay, in: cues), "")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 19.5 + delay, in: cues), "World")
    }

    func testNegativeDelayShiftsLookupEarlierInFile() {
        let delay = -1.0
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 10.5 + delay, in: cues), "")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 11.5 + delay, in: cues), "Hello")
        XCTAssertEqual(SidecarSubtitleLoader.text(at: 21.0 + delay, in: cues), "World")
    }

    func testParseSRTTimestamps() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("sample.srt")
        let body = """
        1
        00:00:01,500 --> 00:00:03,000
        First line

        2
        00:01:00,000 --> 00:01:02,250
        Second line
        """
        try body.write(to: url, atomically: true, encoding: .utf8)
        let parsed = SidecarSubtitleLoader.load(from: url)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].startSec, 1.5, accuracy: 0.001)
        XCTAssertEqual(parsed[0].endSec, 3.0, accuracy: 0.001)
        XCTAssertEqual(parsed[0].text, "First line")
        XCTAssertEqual(parsed[1].startSec, 60.0, accuracy: 0.001)
        XCTAssertEqual(parsed[1].endSec, 62.25, accuracy: 0.001)
    }
}
