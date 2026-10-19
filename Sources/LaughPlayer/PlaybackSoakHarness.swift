import Darwin
import Foundation

/// Long-run series soak. Enable with `LAUGH_SOAK=1`; driven by `scripts/soak-series.sh`.
///   LAUGH_SOAK_PLAYLIST      file with one media path per line (episode order)
///   LAUGH_SOAK_START_INDEX   playlist index the app was launched with (default 0)
///   LAUGH_SOAK_PLAY_MINUTES  continuous playback per episode (default 40)
/// Per episode: subtitle track sweep → subtitle on/off → pause/play hammer → seek bursts →
/// speed steps → continuous playback with heartbeats, then loads the next playlist entry.
/// Emits `[SOAK]` trace lines; `[SOAK] FAIL` marks a failed check.
enum PlaybackSoakHarness {
    struct Hooks {
        let currentMediaPath: () -> String?
        let isReady: () -> Bool
        let rate: () -> Float
        let time: () -> Double
        let duration: () -> Double
        let loadVideo: (URL) -> Void
        let seekBy: (Double) -> Void
        let togglePlayPause: () -> Void
        let stepSpeed: (Int) -> Void
        let resetSpeed: () -> Void
        let subtitleTracks: () -> [SubtitleTrackInfo]
        let selectSubtitle: (Int) async -> Void
        let setSubtitlesEnabled: (Bool) async -> Void
        let subtitlesEnabled: () -> Bool
        let displayedSubtitle: () -> String
    }

    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_SOAK"] == "1"
    }

    private static var started = false
    private static var failures = 0
    private static var mainEnglishIndex: Int?

    @MainActor
    static func startIfNeeded(hooks: Hooks) {
        guard isEnabled, !started else { return }
        started = true
        Task { @MainActor in await run(hooks) }
    }

    // MARK: - Driver

    @MainActor
    private static func run(_ h: Hooks) async {
        let env = ProcessInfo.processInfo.environment
        guard let listPath = env["LAUGH_SOAK_PLAYLIST"],
              let raw = try? String(contentsOfFile: listPath, encoding: .utf8) else {
            emit("FAIL missing LAUGH_SOAK_PLAYLIST")
            return
        }
        let playlist = raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        let startIndex = Int(env["LAUGH_SOAK_START_INDEX"] ?? "") ?? 0
        let playMinutes = Double(env["LAUGH_SOAK_PLAY_MINUTES"] ?? "") ?? 40
        emit("starting episodes=\(playlist.count) start=\(startIndex) playMinutes=\(playMinutes)")

        for index in startIndex..<playlist.count {
            let url = URL(fileURLWithPath: playlist[index])
            let name = url.deletingPathExtension().lastPathComponent
            let failuresBefore = failures
            mainEnglishIndex = nil
            emit("EPISODE \(index) BEGIN \(name)")
            if index != startIndex {
                h.loadVideo(url)
            }
            guard await waitUntilPlaying(h, path: url.path, timeout: 240) else {
                fail("episode \(index) never reached playing")
                emit("EPISODE \(index) END result=FAIL")
                continue
            }
            emit(String(format: "episode ready duration=%.0fs t=%.1f", h.duration(), h.time()))

            await subtitleSweep(h)
            await subtitleToggleHammer(h)
            await pausePlayHammer(h)
            await seekBursts(h)
            await speedSteps(h)
            await continuousPlayback(h, minutes: playMinutes, episode: index)

            let result = failures == failuresBefore ? "PASS" : "FAIL"
            emit("EPISODE \(index) END result=\(result) failures=\(failures - failuresBefore)")
        }
        emit("ALL DONE totalFailures=\(failures)")
    }

    // MARK: - Phases

    @MainActor
    private static func subtitleSweep(_ h: Hooks) async {
        let listDeadline = Date().addingTimeInterval(60)
        while h.subtitleTracks().isEmpty, Date() < listDeadline {
            await sleep(0.5)
        }
        let tracks = h.subtitleTracks()
        emit("subtitles tracks=\(tracks.count): " + tracks.map(\.menuTitle).prefix(12).joined(separator: " | "))
        guard !tracks.isEmpty else {
            fail("no subtitle tracks listed")
            return
        }
        jump(h, to: 600)
        await sleep(3)

        // Remuxed tracks often lose "Forced" / "SDH" titles, so every English track is sampled
        // and the one with the most dialogue becomes the main track for continuous playback.
        let english = tracks.indices.filter { isEnglish(tracks[$0]) }
        var bestEnglish: (index: Int, lines: Int)?
        for index in english {
            await h.selectSubtitle(index)
            await ensurePlaying(h)
            let lines = await distinctSubtitleLines(h, seconds: 45)
            if let sample = lines.first {
                emit("SUB OK eng track=\(tracks[index].menuTitle) lines=\(lines.count) sample=\"\(sample)\"")
            } else {
                emit("SUB WARN eng track=\(tracks[index].menuTitle) no text in 45s (forced or sparse track)")
            }
            if lines.count > (bestEnglish?.lines ?? 0) {
                bestEnglish = (index, lines.count)
            }
        }
        if english.isEmpty {
            fail("no English subtitle track")
        } else if let bestEnglish {
            mainEnglishIndex = bestEnglish.index
            emit("main English subtitle = \(tracks[bestEnglish.index].menuTitle)")
        } else {
            fail("no English subtitle track showed text")
        }

        for lang in ["fr", "ge", "sp", "it", "ja"] {
            guard let i = tracks.firstIndex(where: { ($0.language ?? "").lowercased().hasPrefix(lang) }) else { continue }
            await switchAndCheckStale(h, to: i, label: lang)
            if let sample = await waitForSubtitleText(h, timeout: 40) {
                emit("SUB OK \(lang) track=\(tracks[i].menuTitle) sample=\"\(sample)\"")
            } else {
                emit("SUB WARN \(lang) track=\(tracks[i].menuTitle) no text within 40s")
            }
        }

        if let main = mainEnglishIndex {
            await switchAndCheckStale(h, to: main, label: "eng-again")
            if let sample = await waitForSubtitleText(h, timeout: 90) {
                emit("SUB OK eng-again sample=\"\(sample)\"")
            } else {
                fail("main English subtitle showed no text after switching back")
            }
        }
    }

    /// After a track switch the previous language's line must not linger on screen.
    @MainActor
    private static func switchAndCheckStale(_ h: Hooks, to index: Int, label: String) async {
        let before = h.displayedSubtitle()
        let start = Date()
        await h.selectSubtitle(index)
        await ensurePlaying(h)
        guard !before.isEmpty else { return }
        while h.displayedSubtitle() == before, Date().timeIntervalSince(start) < 12 {
            await sleep(0.1)
        }
        let staleSec = Date().timeIntervalSince(start)
        let shown = String(before.replacingOccurrences(of: "\n", with: " / ").prefix(50))
        if h.displayedSubtitle() == before {
            fail(String(format: "switch to %@: previous line \"%@\" still on screen after %.0fs", label, shown, staleSec))
        } else if staleSec > 1.5 {
            emit(String(format: "SUB STALE %@: previous line \"%@\" stayed %.1fs after switching", label, shown, staleSec))
        } else {
            emit(String(format: "SUB OK switch %@ replaced previous line in %.1fs", label, staleSec))
        }
    }

    @MainActor
    private static func distinctSubtitleLines(_ h: Hooks, seconds: Double) async -> [String] {
        var lines: [String] = []
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            let text = h.displayedSubtitle()
            if !text.isEmpty {
                let line = String(text.replacingOccurrences(of: "\n", with: " / ").prefix(70))
                if !lines.contains(line) { lines.append(line) }
            }
            await sleep(0.5)
        }
        return lines
    }

    @MainActor
    private static func subtitleToggleHammer(_ h: Hooks) async {
        emit("phase subtitle_toggle x12")
        for i in 0..<12 {
            await h.setSubtitlesEnabled(i % 2 == 1)
            await sleep(Double.random(in: 0.2...0.9))
        }
        await sleep(2)
        await h.setSubtitlesEnabled(false)
        await sleep(2)
        if !h.displayedSubtitle().isEmpty || h.subtitlesEnabled() {
            fail("subtitles still visible after turning them off")
        } else {
            emit("SUB OK off clears text")
        }
        await h.setSubtitlesEnabled(true)
        await ensurePlaying(h)
        if let sample = await waitForSubtitleText(h, timeout: 90) {
            emit("SUB OK back on sample=\"\(sample)\"")
        } else {
            fail("subtitles did not come back after toggle hammer")
        }
    }

    @MainActor
    private static func pausePlayHammer(_ h: Hooks) async {
        emit("phase pause_play x40")
        for _ in 0..<40 {
            h.togglePlayPause()
            await sleep(Double.random(in: 0.12...1.2))
        }
        await sleep(1.5)
        if h.rate() < 0.01 {
            emit("paused after even toggles — expected playing; resuming")
            h.togglePlayPause()
        }
        h.togglePlayPause()
        await sleep(2)
        let pausedT = h.time()
        await sleep(2)
        if h.rate() > 0.01 || abs(h.time() - pausedT) > 0.5 {
            fail("pause did not hold (rate=\(h.rate()))")
        }
        h.togglePlayPause()
        await checkAdvancing(h, label: "pause_play")
    }

    @MainActor
    private static func seekBursts(_ h: Hooks) async {
        func burst(_ label: String, delta: Double, count: Int, gap: Double) async {
            for _ in 0..<count {
                h.seekBy(delta)
                await sleep(gap)
            }
            await sleep(2)
            await checkAdvancing(h, label: label)
        }
        emit("phase seeks")
        await burst("forward_x20", delta: 10, count: 20, gap: 0.15)
        await burst("back_x20", delta: -10, count: 20, gap: 0.15)
        for _ in 0..<40 {
            h.seekBy(10)
            await sleep(0.1)
            h.seekBy(-10)
            await sleep(0.1)
        }
        await sleep(2.5)
        await checkAdvancing(h, label: "alternating_x40")
        await burst("rapid_forward_x50", delta: 10, count: 50, gap: 0.05)
        await burst("rapid_back_x50", delta: -10, count: 50, gap: 0.05)
        await burst("big_forward_x6", delta: 300, count: 6, gap: 0.6)
        await burst("big_back_x6", delta: -300, count: 6, gap: 0.6)

        let maxT = max(h.duration() - 120, 300)
        for _ in 0..<30 {
            jump(h, to: Double.random(in: 30...maxT))
            await sleep(0.25)
        }
        await sleep(2.5)
        await checkAdvancing(h, label: "seekbar_abs_x30")
    }

    @MainActor
    private static func speedSteps(_ h: Hooks) async {
        emit("phase speed")
        for _ in 0..<3 {
            h.stepSpeed(1)
            await sleep(2)
        }
        emit(String(format: "speed up rate=%.2f", h.rate()))
        if h.rate() <= 1.01 { fail("speed up did not raise rate (rate=\(h.rate()))") }
        for _ in 0..<6 {
            h.stepSpeed(-1)
            await sleep(2)
        }
        emit(String(format: "speed down rate=%.2f", h.rate()))
        if h.rate() >= 0.99 || h.rate() < 0.01 { fail("speed down rate unexpected (rate=\(h.rate()))") }
        h.resetSpeed()
        await sleep(2)
        if abs(h.rate() - 1) > 0.02 { fail("reset speed did not return to 1.0 (rate=\(h.rate()))") }
        await checkAdvancing(h, label: "speed_reset")
    }

    @MainActor
    private static func continuousPlayback(_ h: Hooks, minutes: Double, episode: Int) async {
        jump(h, to: 90)
        await sleep(2)
        if let eng = mainEnglishIndex {
            await h.selectSubtitle(eng)
        }
        await ensurePlaying(h)
        let startRSS = residentMB()
        emit(String(format: "phase continuous minutes=%.0f t=%.1f rssMB=%.0f", minutes, h.time(), startRSS))

        let deadline = Date().addingTimeInterval(minutes * 60)
        var lastT = h.time()
        var stalls = 0
        var subtitleLines = Set<String>()
        var windowLines = Set<String>()
        var tick = 0
        while Date() < deadline {
            for _ in 0..<15 {
                await sleep(2)
                let text = h.displayedSubtitle()
                if !text.isEmpty {
                    subtitleLines.insert(text)
                    windowLines.insert(text)
                }
            }
            tick += 1
            let t = h.time()
            let rate = h.rate()
            if t >= h.duration() - 3 {
                emit(String(format: "episode reached end at t=%.0f — stopping continuous phase early", t))
                break
            }
            if t - lastT < 10 {
                stalls += 1
                emit(String(format: "STALL? t=%.1f lastT=%.1f rate=%.2f (%d)", t, lastT, rate, stalls))
                if stalls >= 2 {
                    fail(String(format: "playback stalled at t=%.1f rate=%.2f", t, rate))
                    await ensurePlaying(h)
                    stalls = 0
                }
            } else {
                stalls = 0
            }
            lastT = t
            if tick % 10 == 0 {
                let minute = Double(tick) / 2
                emit(String(
                    format: "heartbeat ep=%d min=%.0f t=%.0f rate=%.2f rssMB=%.0f subLines=%d window=%d",
                    episode, minute, t, rate, residentMB(), subtitleLines.count, windowLines.count
                ))
                if windowLines.isEmpty {
                    emit("SUB WARN no subtitle text in the last 5 minutes")
                }
                windowLines.removeAll()
            }
        }
        let endRSS = residentMB()
        emit(String(
            format: "continuous done t=%.0f subLines=%d rssMB start=%.0f end=%.0f",
            h.time(), subtitleLines.count, startRSS, endRSS
        ))
        if subtitleLines.count < Int(minutes * 0.5) {
            fail("only \(subtitleLines.count) distinct subtitle lines during continuous playback")
        }
        if endRSS - startRSS > 600 {
            fail(String(format: "memory grew %.0f MB during continuous playback", endRSS - startRSS))
        }
    }

    // MARK: - Helpers

    @MainActor
    private static func waitUntilPlaying(_ h: Hooks, path: String, timeout: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var nudged = false
        while Date() < deadline {
            if h.currentMediaPath() == path, h.isReady() {
                if h.rate() > 0.01 { return true }
                if !nudged {
                    await sleep(3)
                    if h.rate() < 0.01 {
                        h.togglePlayPause()
                        nudged = true
                    }
                }
            }
            await sleep(1)
        }
        return false
    }

    @MainActor
    private static func ensurePlaying(_ h: Hooks) async {
        if h.rate() < 0.01 {
            h.togglePlayPause()
            await sleep(1.5)
        }
    }

    @MainActor
    private static func checkAdvancing(_ h: Hooks, label: String) async {
        let t1 = h.time()
        await sleep(2)
        let t2 = h.time()
        let rate = h.rate()
        if rate < 0.01 || t2 - t1 < 0.5 {
            fail(String(format: "%@ not advancing t1=%.2f t2=%.2f rate=%.2f", label, t1, t2, rate))
            await ensurePlaying(h)
        } else {
            emit(String(format: "OK %@ t=%.1f rate=%.2f", label, t2, rate))
        }
    }

    @MainActor
    private static func waitForSubtitleText(_ h: Hooks, timeout: Double) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let text = h.displayedSubtitle()
            if !text.isEmpty {
                return String(text.replacingOccurrences(of: "\n", with: " / ").prefix(70))
            }
            await sleep(0.5)
        }
        return nil
    }

    @MainActor
    private static func jump(_ h: Hooks, to target: Double) {
        h.seekBy(target - h.time())
    }

    private static func isEnglish(_ track: SubtitleTrackInfo) -> Bool {
        let lang = (track.language ?? "").lowercased()
        return lang.hasPrefix("en")
    }

    private static func residentMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.resident_size) / 1_048_576
    }

    private static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[SOAK] \(message)")
    }

    private static func fail(_ message: String) {
        failures += 1
        emit("FAIL \(message)")
    }
}
