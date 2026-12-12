import XCTest
@testable import LaughPlayer

final class NativeTextSubtitleExtractSourceTests: XCTestCase {
    private let sourceURL = URL(fileURLWithPath: "/Movies/film.mkv")
    private let packageURL = URL(fileURLWithPath: "/tmp/LaughPlayerFallback/film-abc.mp4")

    private func nativeTrack(_ optionIndex: Int, display: Int) -> SubtitleTrackInfo {
        SubtitleTrackInfo(
            backendID: .avFoundation(optionIndex: optionIndex),
            displayIndex: display,
            language: "English",
            title: nil,
            codec: nil
        )
    }

    func testResolvesSourceIndexFromManifest() {
        let streams = [
            FFmpegSubtitleStream(subtitleIndex: 0, language: "eng", title: "Forced", codec: "subrip"),
            FFmpegSubtitleStream(subtitleIndex: 1, language: "eng", title: "SDH", codec: "subrip"),
            FFmpegSubtitleStream(subtitleIndex: 2, language: "fre", title: nil, codec: "subrip")
        ]
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [1, 2])
        let tracks = [nativeTrack(0, display: 1), nativeTrack(1, display: 2)]

        let resolution = NativeTextSubtitleExtractSource.resolve(
            track: tracks[0],
            nativeTracks: tracks,
            manifest: manifest,
            sourceURL: sourceURL,
            packageURL: packageURL
        )

        XCTAssertEqual(
            resolution,
            .init(url: sourceURL, subtitleIndex: 1, usesPackageLocalTime: false)
        )
    }

    func testFallsBackToPackageLocalIndexWithoutManifest() {
        let tracks = [nativeTrack(0, display: 1), nativeTrack(2, display: 2)]
        let resolution = NativeTextSubtitleExtractSource.resolve(
            track: tracks[1],
            nativeTracks: tracks,
            manifest: nil,
            sourceURL: sourceURL,
            packageURL: packageURL
        )
        XCTAssertEqual(
            resolution,
            .init(url: packageURL, subtitleIndex: 1, usesPackageLocalTime: true)
        )
    }

    func testFallsBackWhenSourceURLMissing() {
        let streams = [
            FFmpegSubtitleStream(subtitleIndex: 0, language: "eng", title: nil, codec: "subrip")
        ]
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [0])
        let tracks = [nativeTrack(0, display: 1)]
        let resolution = NativeTextSubtitleExtractSource.resolve(
            track: tracks[0],
            nativeTracks: tracks,
            manifest: manifest,
            sourceURL: nil,
            packageURL: packageURL
        )
        XCTAssertEqual(
            resolution,
            .init(url: packageURL, subtitleIndex: 0, usesPackageLocalTime: true)
        )
    }

    func testReturnsNilForNonAvFoundationTrack() {
        let companion = SubtitleTrackInfo(
            backendID: .companionSidecar(path: "/tmp/a.srt"),
            displayIndex: 1,
            language: nil,
            title: nil,
            codec: "srt"
        )
        XCTAssertNil(
            NativeTextSubtitleExtractSource.resolve(
                track: companion,
                nativeTracks: [companion],
                manifest: nil,
                sourceURL: sourceURL,
                packageURL: packageURL
            )
        )
    }

    func testDelayControlEnabledWheneverAppearanceEditable() {
        XCTAssertTrue(SubtitleAppearanceControlPolicy.delayEnabled(canEditAppearance: true))
        XCTAssertFalse(SubtitleAppearanceControlPolicy.delayEnabled(canEditAppearance: false))
    }
}
