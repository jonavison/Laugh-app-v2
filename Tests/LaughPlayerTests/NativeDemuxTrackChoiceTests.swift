@testable import LaughPlayer
import XCTest

final class NativeDemuxTrackChoiceTests: XCTestCase {
    private func sub(_ id: Int, _ language: String?, _ title: String? = nil) -> SubtitleTrackInfo {
        SubtitleTrackInfo(backendID: .mpv(trackID: id), displayIndex: id, language: language, title: title, codec: "subrip")
    }

    func testPrefersFullDialogueInUserLanguageOverForcedAndFirstTrack() {
        // Arcane S02E01: rus Forced (default) first, English third.
        let tracks = [sub(7, "rus", "Forced"), sub(8, "rus"), sub(9, "eng"), sub(10, "ukr"), sub(11, "ukr", "Forced")]
        XCTAssertEqual(NativeDemuxTrackChoice.preferredSubtitle(in: tracks, preferred: ["eng"])?.backendID, .mpv(trackID: 9))
    }

    func testFallsBackToForcedInLanguageThenNil() {
        let tracks = [sub(1, "rus"), sub(2, "eng", "Forced")]
        XCTAssertEqual(NativeDemuxTrackChoice.preferredSubtitle(in: tracks, preferred: ["eng"])?.backendID, .mpv(trackID: 2))
        XCTAssertNil(NativeDemuxTrackChoice.preferredSubtitle(in: [sub(1, "rus")], preferred: ["eng"]))
    }

    func testMatchesTwoLetterLanguageTags() {
        XCTAssertEqual(NativeDemuxTrackChoice.preferredSubtitle(in: [sub(1, "fr"), sub(2, "en")], preferred: ["eng"])?.backendID, .mpv(trackID: 2))
    }

    func testEsdsCookieWrapsAudioSpecificConfig() {
        let cookie = NativeDemuxFormats.esdsCookie(asc: Data([0x11, 0xB0]))
        XCTAssertEqual(cookie.first, 0x03)
        XCTAssertTrue(cookie.range(of: Data([0x05, 0x80, 0x80, 0x80, 0x02, 0x11, 0xB0])) != nil)
    }

    func testAssPacketTextDropsEventFieldsAndKeepsLineBreaks() {
        let packet = Data("12,0,Default,,0,0,0,,Hello\\Nworld, again".utf8)
        XCTAssertEqual(NativeDemuxSubtitleText.text(from: packet, codec: "ass"), "Hello\nworld, again")
        XCTAssertEqual(NativeDemuxSubtitleText.text(from: Data("Plain line\r\n".utf8), codec: "subrip"), "Plain line")
    }
}
