import XCTest
@testable import LaughPlayer

final class RemuxSubtitleManifestTests: XCTestCase {
    private let streams = [
        FFmpegSubtitleStream(subtitleIndex: 0, language: "eng", title: "English Forced", codec: "subrip"),
        FFmpegSubtitleStream(subtitleIndex: 1, language: "eng", title: "English (United States)", codec: "subrip"),
        FFmpegSubtitleStream(subtitleIndex: 2, language: "eng", title: "SDH", codec: "subrip"),
        FFmpegSubtitleStream(subtitleIndex: 3, language: "fre", title: nil, codec: "subrip")
    ]

    private func nativeTrack(_ optionIndex: Int, display: Int, title: String? = nil) -> SubtitleTrackInfo {
        SubtitleTrackInfo(
            backendID: .avFoundation(optionIndex: optionIndex),
            displayIndex: display,
            language: "English",
            title: title,
            codec: nil
        )
    }

    func testEntriesFollowMappedOrderNotSourceOrder() {
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [2, 0, 3])
        XCTAssertEqual(manifest.entries.map(\.sourceSubtitleIndex), [2, 0, 3])
        XCTAssertEqual(manifest.entries.map(\.title), ["SDH", "English Forced", nil])
        XCTAssertEqual(manifest.entries.map(\.language), ["eng", "eng", "fre"])
    }

    func testRestoresTitlesOnNativeTracksInPackageOrder() {
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [0, 1])
        let tracks = [nativeTrack(0, display: 1), nativeTrack(2, display: 2)]
        let restored = SubtitleTrackCatalog.applyingRemuxManifest(tracks, manifest: manifest)
        XCTAssertEqual(restored.map(\.title), ["English Forced", "English (United States)"])
        XCTAssertEqual(restored.map(\.backendID), tracks.map(\.backendID))
    }

    func testKeepsExistingTitleWhenSourceHasNone() {
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [3])
        let tracks = [nativeTrack(0, display: 1, title: "Forced")]
        XCTAssertEqual(SubtitleTrackCatalog.applyingRemuxManifest(tracks, manifest: manifest).first?.title, "Forced")
    }

    func testCountMismatchLeavesTracksUntouched() {
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [0, 1, 2])
        let tracks = [nativeTrack(0, display: 1), nativeTrack(2, display: 2)]
        XCTAssertEqual(SubtitleTrackCatalog.applyingRemuxManifest(tracks, manifest: manifest), tracks)
    }

    func testCompanionTracksAreSkippedWhenMapping() {
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [2])
        let companion = SubtitleTrackInfo(
            backendID: .companionSidecar(path: "/tmp/movie.srt"),
            displayIndex: 1,
            language: nil,
            title: nil,
            codec: "srt"
        )
        let tracks = [companion, nativeTrack(0, display: 2)]
        let restored = SubtitleTrackCatalog.applyingRemuxManifest(tracks, manifest: manifest)
        XCTAssertNil(restored[0].title)
        XCTAssertEqual(restored[1].title, "SDH")
        XCTAssertEqual(
            SubtitleTrackCatalog.manifestEntry(for: tracks[1], in: tracks, manifest: manifest)?.sourceSubtitleIndex,
            2
        )
    }

    func testManifestRoundTripsBesidePackage() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let package = dir.appendingPathComponent("movie-abc.mp4")
        let manifest = RemuxSubtitleManifest(sourceStreams: streams, mappedIndices: [1, 2])
        manifest.write(forPackage: package)
        XCTAssertEqual(RemuxSubtitleManifest.load(forPackage: package), manifest)
        RemuxSubtitleManifest.removeIfPresent(forPackage: package)
        XCTAssertNil(RemuxSubtitleManifest.load(forPackage: package))
    }
}
