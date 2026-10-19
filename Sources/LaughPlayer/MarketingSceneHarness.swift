import AppKit
import Foundation

/// Stages one deterministic UI state for website screenshots (no Accessibility needed).
/// Enable with `LAUGH_SCENE="key=value;…"`; driven by `scripts/capture-marketing-scenes.sh`.
///   window=1600x1000      content size before staging
///   seek=2321             absolute playhead (seconds)
///   primary=english       primary subtitle whose language/title contains the text ("off" disables)
///   secondary=french      secondary subtitle, same matching
///   waitsubs=primary|both play until those subtitle lines are on screen, then pause
///   pause                 pause once staged
///   chrome=show|hide      pin playback chrome visible, or hide it
///   settings=subtitles    open the right settings sheet on a tab (video|audio|subtitles)
///   library=/path         open the playback library browsing that folder
///   settle=1.5            extra seconds before signalling ready
/// Writes "ready" to `LAUGH_SCENE_READY_FILE` and emits `[SCENE] ready` when staged.
enum MarketingSceneHarness {
    struct Hooks {
        let isReady: () -> Bool
        let rate: () -> Float
        let time: () -> Double
        let seekBy: (Double) -> Void
        let togglePlayPause: () -> Void
        let subtitleTracks: () -> [SubtitleTrackInfo]
        let selectPrimary: (Int?) async -> Void
        let selectSecondary: (Int?) async -> Void
        let primaryText: () -> String
        let secondaryText: () -> String
        let setChromeVisible: (Bool) -> Void
        let openSettings: (Int) -> Void
        let openLibrary: (URL) -> Void
        let setContentSize: (NSSize) -> Void
    }

    static var spec: String? {
        ProcessInfo.processInfo.environment["LAUGH_SCENE"]
    }

    static var isEnabled: Bool { spec != nil }

    private static var started = false

    @MainActor
    static func startIfNeeded(hooks: Hooks) {
        guard let spec, !started else { return }
        started = true
        Task { @MainActor in await run(parse(spec), hooks) }
    }

    static func parse(_ spec: String) -> [(key: String, value: String)] {
        spec.split(separator: ";").compactMap { part in
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return nil }
            let pieces = trimmed.split(separator: "=", maxSplits: 1).map(String.init)
            return (pieces[0].lowercased(), pieces.count > 1 ? pieces[1] : "")
        }
    }

    static func trackIndex(matching query: String, in tracks: [SubtitleTrackInfo]) -> Int? {
        let needle = query.lowercased()
        let matches = tracks.indices.filter { index in
            let track = tracks[index]
            let haystack = [track.language, track.title].compactMap { $0 }.joined(separator: " ").lowercased()
            return haystack.contains(needle)
        }
        return matches.first { !SubtitleTrackPlayability.isForced(tracks[$0]) } ?? matches.first
    }

    @MainActor
    private static func run(_ steps: [(key: String, value: String)], _ h: Hooks) async {
        let options = Dictionary(steps.map { ($0.key, $0.value) }, uniquingKeysWith: { _, last in last })
        if let size = options["window"].flatMap(parseSize) {
            h.setContentSize(size)
        }
        guard await waitUntil(timeout: 120, { h.isReady() && h.rate() > 0.01 }) else {
            emit("FAIL playback never started")
            return
        }
        if options["primary"] != nil || options["secondary"] != nil {
            _ = await waitUntil(timeout: 60) { !h.subtitleTracks().isEmpty }
        }
        if let seek = options["seek"].flatMap(Double.init) {
            h.seekBy(seek - h.time())
            _ = await waitUntil(timeout: 30) { abs(h.time() - seek) < 3 && h.rate() > 0.01 }
        }
        let tracks = h.subtitleTracks()
        if let primary = options["primary"] {
            await h.selectPrimary(primary == "off" ? nil : trackIndex(matching: primary, in: tracks))
        }
        if let secondary = options["secondary"] {
            await h.selectSecondary(secondary == "off" ? nil : trackIndex(matching: secondary, in: tracks))
        }
        if let wait = options["waitsubs"] {
            let needsSecondary = wait == "both"
            let shown = await waitUntil(timeout: 90) {
                !h.primaryText().isEmpty && (!needsSecondary || !h.secondaryText().isEmpty)
            }
            if !shown { emit("FAIL subtitles never appeared (\(wait))") }
            if h.rate() > 0.01 { h.togglePlayPause() }
        } else if options["pause"] != nil, h.rate() > 0.01 {
            h.togglePlayPause()
        }
        if let tab = options["settings"] {
            h.openSettings(["video": 0, "audio": 1, "subtitles": 2][tab.lowercased()] ?? 0)
        }
        if let folder = options["library"], !folder.isEmpty {
            h.openLibrary(URL(fileURLWithPath: folder, isDirectory: true))
        }
        if let chrome = options["chrome"] {
            h.setChromeVisible(chrome != "hide")
        }
        let settle = options["settle"].flatMap(Double.init) ?? 1.5
        try? await Task.sleep(nanoseconds: UInt64(max(0, settle) * 1_000_000_000))
        emit(String(format: "ready t=%.1f primary=%@ secondary=%@", h.time(), h.primaryText(), h.secondaryText()))
        if let path = ProcessInfo.processInfo.environment["LAUGH_SCENE_READY_FILE"] {
            try? "ready\n".write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    private static func parseSize(_ value: String) -> NSSize? {
        let parts = value.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2 else { return nil }
        return NSSize(width: parts[0], height: parts[1])
    }

    @MainActor
    private static func waitUntil(timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[SCENE] \(message)")
    }
}
