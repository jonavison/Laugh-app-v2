import Foundation

/// Source subtitle streams carried into a remux package, in package track order.
/// AVFoundation drops `mov_text` track names, so titles ("English Forced", "SDH") and
/// source indices live beside the `.mp4` instead.
struct RemuxSubtitleManifest: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// 0-based index among the source file's subtitle streams (`-map 0:s:N`).
        let sourceSubtitleIndex: Int
        let language: String?
        let title: String?
    }

    let entries: [Entry]

    static func url(forPackage packageURL: URL) -> URL {
        URL(fileURLWithPath: packageURL.path + ".subtitles.json")
    }

    static func load(forPackage packageURL: URL) -> RemuxSubtitleManifest? {
        guard let data = try? Data(contentsOf: url(forPackage: packageURL)) else { return nil }
        return try? JSONDecoder().decode(RemuxSubtitleManifest.self, from: data)
    }

    func write(forPackage packageURL: URL) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try? data.write(to: Self.url(forPackage: packageURL), options: .atomic)
    }

    static func removeIfPresent(forPackage packageURL: URL, fileManager: FileManager = .default) {
        try? fileManager.removeItem(at: url(forPackage: packageURL))
    }

    /// Entries for `-map 0:s:N` in `mappedIndices` order.
    init(sourceStreams: [FFmpegSubtitleStream], mappedIndices: [Int]) {
        let byIndex = Dictionary(sourceStreams.map { ($0.subtitleIndex, $0) }, uniquingKeysWith: { first, _ in first })
        entries = mappedIndices.map { index in
            let stream = byIndex[index]
            return Entry(sourceSubtitleIndex: index, language: stream?.language, title: stream?.title)
        }
    }

    init(entries: [Entry]) {
        self.entries = entries
    }
}

extension SubtitleTrackCatalog {
    /// Restores source titles on AVFoundation tracks read from a remux package.
    /// Leaves tracks untouched when the counts disagree (unknown mapping).
    static func applyingRemuxManifest(
        _ tracks: [SubtitleTrackInfo],
        manifest: RemuxSubtitleManifest
    ) -> [SubtitleTrackInfo] {
        let nativeCount = tracks.filter {
            if case .avFoundation = $0.backendID { return true }
            return false
        }.count
        guard nativeCount == manifest.entries.count, nativeCount > 0 else { return tracks }
        var nativePosition = 0
        return tracks.map { track in
            guard case .avFoundation = track.backendID else { return track }
            let entry = manifest.entries[nativePosition]
            nativePosition += 1
            let sourceTitle = entry.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let sourceTitle, !sourceTitle.isEmpty else { return track }
            return SubtitleTrackInfo(
                backendID: track.backendID,
                displayIndex: track.displayIndex,
                language: track.language,
                title: sourceTitle,
                codec: track.codec
            )
        }
    }

    /// Manifest entry for an AVFoundation track (by position among native tracks).
    static func manifestEntry(
        for track: SubtitleTrackInfo,
        in tracks: [SubtitleTrackInfo],
        manifest: RemuxSubtitleManifest
    ) -> RemuxSubtitleManifest.Entry? {
        let native = tracks.filter {
            if case .avFoundation = $0.backendID { return true }
            return false
        }
        guard native.count == manifest.entries.count,
              let position = native.firstIndex(of: track) else { return nil }
        return manifest.entries[position]
    }
}

/// Where to demux an embedded text subtitle for the native SRT overlay path.
enum NativeTextSubtitleExtractSource {
    struct Resolution: Equatable {
        let url: URL
        /// 0-based subtitle stream index for `-map 0:s:N`.
        let subtitleIndex: Int
        /// True when cue times are relative to the playing package (tip remux), not absolute source media.
        let usesPackageLocalTime: Bool
    }

    /// Prefers the original source + remux manifest index so cue times match IINA/mpv.
    /// Falls back to the remux package (package-local cue times) when the source mapping is unknown.
    static func resolve(
        track: SubtitleTrackInfo,
        nativeTracks: [SubtitleTrackInfo],
        manifest: RemuxSubtitleManifest?,
        sourceURL: URL?,
        packageURL: URL?
    ) -> Resolution? {
        guard case .avFoundation = track.backendID else { return nil }
        guard let position = nativeTracks.firstIndex(where: { $0.backendID == track.backendID }) else {
            return nil
        }
        if let manifest,
           let sourceURL,
           let entry = SubtitleTrackCatalog.manifestEntry(
            for: nativeTracks[position],
            in: nativeTracks,
            manifest: manifest
           ) {
            return Resolution(
                url: sourceURL,
                subtitleIndex: entry.sourceSubtitleIndex,
                usesPackageLocalTime: false
            )
        }
        guard let packageURL, packageURL.isFileURL else { return nil }
        return Resolution(
            url: packageURL,
            subtitleIndex: position,
            usesPackageLocalTime: true
        )
    }
}
