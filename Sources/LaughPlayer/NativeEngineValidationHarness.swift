import AppKit
import CoreVideo
import Foundation

/// Controller entry points the harness drives: the same paths as the transport, keys and menus.
@available(macOS 14.4, *)
@MainActor
struct NativeEngineValidationHooks {
    var load: (URL) -> Void
    var sourcePath: () -> String?
    var backend: () -> String
    var started: () -> Bool
    var time: () -> Double
    var duration: () -> Double
    var isPlaying: () -> Bool
    var seekBy: (Double) -> Void
    var seekTo: (Double) -> Void
    var togglePlayPause: () -> Void
    var setSpeed: (Float) -> Void
    var audioTracks: () -> [AudioTrackInfo]
    /// Index into `audioTracks()`, applied through the audio track pop-up action.
    var selectAudio: (Int) -> Bool
    var subtitleTracks: () -> [SubtitleTrackInfo]
    /// Index into `subtitleTracks()` (nil = Off), applied through the primary subtitle pop-up action.
    var selectSubtitle: (Int?) -> Bool
    var endedCount: () -> Int
    /// The native engine, only while it is the active backend.
    var native: () -> NativeDemuxPlayer?
}

/// End-to-end check of every playback route on real files, in the running app.
/// Off unless `LAUGH_NATIVE_VALIDATE=<list file>`; list lines are `native|other<TAB>/path`.
/// Results go to `[DEBUG-validate]` trace lines and, with `LAUGH_NATIVE_VALIDATE_OUT`, a TSV.
/// `LAUGH_NATIVE_VALIDATE_QUIT=1` quits the app when done. It rewrites resume positions of the
/// files it plays: back up the app's defaults domain before running it.
@available(macOS 14.4, *)
@MainActor
enum NativeEngineValidationHarness {
    static var isEnabled: Bool { ProcessInfo.processInfo.environment["LAUGH_NATIVE_VALIDATE"] != nil }
    private static var hasRun = false

    private struct Entry {
        let expectNative: Bool
        let url: URL
    }

    private final class FileReport {
        let name: String
        var backend = "-"
        var openMs = -1
        var seekMs: [Int] = []
        var passes = 0
        var failures: [String] = []
        var notes: [String] = []
        init(name: String) { self.name = name }
    }

    static func run(hooks: NativeEngineValidationHooks) async {
        guard isEnabled, !hasRun else { return }
        hasRun = true
        let env = ProcessInfo.processInfo.environment
        guard let listPath = env["LAUGH_NATIVE_VALIDATE"],
              let list = try? String(contentsOfFile: listPath, encoding: .utf8) else {
            emit("FAIL cannot read list \(env["LAUGH_NATIVE_VALIDATE"] ?? "")")
            return
        }
        let entries: [Entry] = list.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, !line.hasPrefix("#") else { return nil }
            return Entry(expectNative: parts[0] == "native", url: URL(fileURLWithPath: parts[1]))
        }
        emit("start \(entries.count) files")
        let speedBefore = SettingsStore.shared.playbackSpeed
        var reports: [FileReport] = []
        var resumeTested = false
        for entry in entries {
            let report = FileReport(name: entry.url.lastPathComponent)
            reports.append(report)
            let testResume = entry.expectNative && !resumeTested
            if await validate(entry, resumeTest: testResume, hooks: hooks, report: report) { resumeTested = true }
            emit(String(
                format: "RESULT %@ backend=%@ open=%dms pass=%d fail=%d%@",
                report.name, report.backend, report.openMs, report.passes, report.failures.count,
                report.failures.isEmpty ? "" : " → " + report.failures.joined(separator: " | ")
            ))
        }
        hooks.setSpeed(speedBefore)
        if hooks.isPlaying() { hooks.togglePlayPause() }

        let failed = reports.filter { !$0.failures.isEmpty }.count
        emit("DONE files=\(reports.count) failedFiles=\(failed) checks=\(reports.map(\.passes).reduce(0, +)) failures=\(reports.map(\.failures.count).reduce(0, +))")
        if let out = env["LAUGH_NATIVE_VALIDATE_OUT"] {
            var tsv = "file\tbackend\topen_ms\tseek_ms\tpass\tfail\tfailures\tnotes\n"
            for r in reports {
                tsv += [r.name, r.backend, "\(r.openMs)", r.seekMs.map(String.init).joined(separator: ","),
                        "\(r.passes)", "\(r.failures.count)", r.failures.joined(separator: " | "),
                        r.notes.joined(separator: " | ")].joined(separator: "\t") + "\n"
            }
            try? tsv.write(toFile: out, atomically: true, encoding: .utf8)
        }
        if env["LAUGH_NATIVE_VALIDATE_QUIT"] == "1" {
            try? await Task.sleep(nanoseconds: 500_000_000)
            NSApp.terminate(nil)
        }
    }

    // MARK: One file

    /// Returns whether a resume position was set and checked for this file.
    @discardableResult
    private static func validate(_ entry: Entry, resumeTest: Bool, hooks h: NativeEngineValidationHooks, report r: FileReport) async -> Bool {
        func pass(_ msg: String) { r.passes += 1; emit("OK   \(r.name): \(msg)") }
        func fail(_ msg: String) { r.failures.append(msg); emit("FAIL \(r.name): \(msg)") }
        func note(_ msg: String) { r.notes.append(msg); emit("NOTE \(r.name): \(msg)") }

        emit("== \(r.name) expect=\(entry.expectNative ? "native" : "fallback")")
        let path = entry.url.standardizedFileURL.path
        PlaybackResumeStore.clear(for: entry.url)
        var resumeAt: Double?
        if resumeTest, let demux = try? NativeDemuxer(path: path), demux.durationSec > 120 {
            let at = (demux.durationSec * 0.4).rounded()
            PlaybackResumeStore.save(seconds: at, duration: demux.durationSec, for: entry.url)
            resumeAt = at
        }

        // Open → playing (first clock advance on this file).
        let endedBefore = h.endedCount()
        let opened = CFAbsoluteTimeGetCurrent()
        h.load(entry.url)
        var firstSample: Double?
        var openedOK = false
        while CFAbsoluteTimeGetCurrent() - opened < 40 {
            try? await Task.sleep(nanoseconds: 30_000_000)
            guard h.sourcePath() == path, h.started(), h.isPlaying() else { continue }
            let t = h.time()
            if let first = firstSample, t > first + 0.02 { openedOK = true; break }
            if firstSample == nil { firstSample = t }
        }
        r.backend = h.backend()
        guard openedOK else {
            fail("did not start playing within 40s (backend=\(r.backend) source=\(h.sourcePath() ?? "nil"))")
            return resumeAt != nil
        }
        r.openMs = Int((CFAbsoluteTimeGetCurrent() - opened) * 1000)
        let isNative = r.backend == "native"
        if isNative == entry.expectNative {
            pass("route \(r.backend), playing \(r.openMs) ms after open")
        } else {
            fail("route \(r.backend), expected \(entry.expectNative ? "native" : "not native")")
        }

        let start = firstSample ?? 0
        if let resumeAt {
            abs(start - resumeAt) < 2.5
                ? pass(String(format: "resumed at %.1fs (saved %.0fs)", start, resumeAt))
                : fail(String(format: "resume started at %.1fs, saved %.0fs", start, resumeAt))
        } else {
            start < 3 ? pass(String(format: "starts at %.2fs", start)) : fail(String(format: "fresh open started at %.1fs", start))
        }
        let duration = h.duration()
        duration > 1 ? pass(String(format: "duration %.1fs", duration)) : fail("duration \(duration)")

        if await advances(h, seconds: 2, rate: 1) { pass("clock advances 1.0×") } else { fail("clock does not advance at 1.0×") }
        let native = isNative ? h.native() : nil
        // The display layer outlives files: its frame counters are cumulative, so diff from here.
        let metricsAtOpen = await native?.validationFrameMetrics()
        if let native { await checkFrames(native, label: "after open", pass: pass, fail: fail, note: note, describe: true) }

        // Seeks: arrow keys, then absolute positions forward and backward.
        if duration > 60 {
            for step in [("arrow +10s", Double?.none, 10.0), ("arrow -10s", nil, -10.0),
                         ("seek 25%", duration * 0.25, 0), ("seek 50%", duration * 0.5, 0),
                         ("seek back 10%", duration * 0.1, 0), ("seek 85%", duration * 0.85, 0)] {
                let target = step.1 ?? h.time() + step.2
                if step.1 == nil { h.seekBy(step.2) } else { h.seekTo(target) }
                if let ms = await landsAndPlays(h, target: target) {
                    r.seekMs.append(ms)
                    pass(String(format: "%@ → %.1fs playing in %d ms", step.0, target, ms))
                    if let native { await checkFrames(native, label: step.0, pass: pass, fail: fail, note: note, describe: false) }
                } else {
                    fail(String(format: "%@ to %.1fs did not land and play (t=%.1f playing=%@)", step.0, target, h.time(), h.isPlaying() ? "yes" : "no"))
                }
            }
            // Scrub burst: 12 seeks 80 ms apart, must settle on the last one.
            var last = 0.0
            for k in 0..<12 {
                last = duration * (0.15 + 0.06 * Double((k * 7) % 12))
                h.seekTo(last)
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            if let ms = await landsAndPlays(h, target: last) {
                pass(String(format: "scrub burst settles at %.1fs in %d ms", last, ms))
            } else {
                fail(String(format: "scrub burst did not settle at %.1fs (t=%.1f)", last, h.time()))
            }
        }

        // Pause / resume.
        h.togglePlayPause()
        try? await Task.sleep(nanoseconds: 400_000_000)
        let pausedAt = h.time()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        if !h.isPlaying(), abs(h.time() - pausedAt) < 0.05 { pass("pause holds the clock") } else { fail(String(format: "pause: playing=%@ drift %.2fs", h.isPlaying() ? "yes" : "no", h.time() - pausedAt)) }
        h.togglePlayPause()
        if await advances(h, seconds: 1.5, rate: 1) { pass("resume after pause") } else { fail("does not resume after pause") }

        // Speed.
        h.setSpeed(1.5)
        if await advances(h, seconds: 2, rate: 1.5) { pass("speed 1.5×") } else { fail("speed 1.5× not applied") }
        h.setSpeed(1.0)
        if await advances(h, seconds: 1.5, rate: 1) { pass("back to 1.0×") } else { fail("speed 1.0× not restored") }

        if let native {
            await checkAudioTracks(h, native, pass: pass, fail: fail, note: note)
            await checkSubtitles(h, native, pass: pass, fail: fail, note: note)
            if var m = await native.validationFrameMetrics() {
                if let base = metricsAtOpen {
                    m = (m.total - base.total, m.dropped - base.dropped, m.corrupted - base.corrupted)
                }
                let ratio = m.total > 0 ? Double(m.dropped) / Double(m.total) : 0
                let msg = "renderer frames=\(m.total) dropped=\(m.dropped) corrupted=\(m.corrupted)"
                if m.corrupted > 0 { fail(msg) } else if ratio > 0.02 { note("WARN " + msg) } else { pass(msg) }
            }
            let probe = native.validationProbe()
            probe.videoDecodeFailures == 0 && probe.flushRequests == 0
                ? pass("no decode failures")
                : fail("decode failures=\(probe.videoDecodeFailures) flush requests=\(probe.flushRequests)")
        }

        // End of file.
        if duration > 20 {
            let eofStart = CFAbsoluteTimeGetCurrent()
            h.seekTo(duration - 6)
            var ended = false
            while CFAbsoluteTimeGetCurrent() - eofStart < 20 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if h.endedCount() > endedBefore { ended = true; break }
            }
            ended
                ? pass(String(format: "end of file reported %.1fs after seeking to end-6s", CFAbsoluteTimeGetCurrent() - eofStart))
                : fail(String(format: "no end of file within 20s (t=%.1f of %.1f, playing=%@)", h.time(), duration, h.isPlaying() ? "yes" : "no"))
        }
        return resumeAt != nil
    }

    // MARK: Checks

    private static func advances(_ h: NativeEngineValidationHooks, seconds: Double, rate: Double) async -> Bool {
        let a = h.time()
        let wall = CFAbsoluteTimeGetCurrent()
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
        let elapsed = CFAbsoluteTimeGetCurrent() - wall
        let moved = h.time() - a
        let ok = abs(moved - elapsed * rate) < 0.25 * rate * elapsed
        if !ok { emit(String(format: "     clock moved %.2fs in %.2fs wall at %.1f×", moved, elapsed, rate)) }
        return ok
    }

    /// Wall ms from now until the clock is within 1.5 s of `target` and advancing; nil after 10 s.
    private static func landsAndPlays(_ h: NativeEngineValidationHooks, target: Double) async -> Int? {
        let start = CFAbsoluteTimeGetCurrent()
        var landed: Double?
        while CFAbsoluteTimeGetCurrent() - start < 10 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let t = h.time()
            guard abs(t - target) < 1.5, h.isPlaying() else { landed = nil; continue }
            if let first = landed, t > first + 0.02 {
                return Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            }
            if landed == nil { landed = t }
        }
        return nil
    }

    /// Video is on screen and moving: at least two distinct decoded frames over 4 samples 100 ms apart.
    private static func checkFrames(
        _ native: NativeDemuxPlayer, label: String,
        pass: (String) -> Void, fail: (String) -> Void, note: (String) -> Void, describe: Bool
    ) async {
        var frames: [CVPixelBuffer] = []
        for k in 0..<4 {
            if k > 0 { try? await Task.sleep(nanoseconds: 100_000_000) }
            if let f = native.validationProbe().displayedFrame { frames.append(f) }
        }
        guard let last = frames.last else { fail("\(label): no frame on screen"); return }
        let distinct = frames.indices.filter { i in !frames[..<i].contains { $0 === frames[i] } }.count
        if describe {
            let fourcc = CVPixelBufferGetPixelFormatType(last)
            let chars = [24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((fourcc >> $0) & 0xFF))) }
            let transfer = CVBufferCopyAttachment(last, kCVImageBufferTransferFunctionKey, nil) as? String ?? "-"
            let dv = CVBufferCopyAttachment(last, "DolbyVisionRPUData" as CFString, nil) != nil
            note("frame \(CVPixelBufferGetWidth(last))x\(CVPixelBufferGetHeight(last)) \(String(chars)) transfer=\(transfer)\(dv ? " DolbyVisionRPU" : "")")
        }
        distinct >= 2 ? pass("\(label): video moving") : fail("\(label): video frozen (\(frames.count) samples, 1 distinct frame)")
    }

    private static func checkAudioTracks(
        _ h: NativeEngineValidationHooks, _ native: NativeDemuxPlayer,
        pass: (String) -> Void, fail: (String) -> Void, note: (String) -> Void
    ) async {
        let tracks = h.audioTracks()
        let probe = native.validationProbe()
        guard !tracks.isEmpty else {
            probe.audioStatus == "detached" ? note("no audio track") : fail("audio \(probe.audioStatus) with an empty track menu")
            return
        }
        probe.audioStatus == "rendering"
            ? pass("audio rendering (stream #\(probe.audioStreamIndex.map(String.init) ?? "-"))")
            : fail("audio \(probe.audioStatus) \(probe.audioError ?? "")")
        guard tracks.count > 1 else { return }
        let initial = probe.audioStreamIndex
        var order = Array(tracks.indices)
        if let at = tracks.firstIndex(where: { $0.backendID == .mpv(trackID: initial ?? -1) }) {
            order.removeAll { $0 == at }
            order.append(at)   // end on the track playback started with
        }
        for index in order {
            let track = tracks[index]
            guard case .mpv(let id) = track.backendID else { continue }
            guard h.selectAudio(index) else { fail("audio menu has no item for track #\(id)"); continue }
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            let p = native.validationProbe()
            let moving = await advances(h, seconds: 1.2, rate: 1)
            let label = "audio track #\(id) \(track.language ?? "") \(track.codec ?? "")"
            if p.audioStreamIndex == id, p.audioStatus == "rendering", moving {
                pass("\(label) switched and playing")
            } else {
                fail("\(label): engine stream=\(p.audioStreamIndex.map(String.init) ?? "nil") status=\(p.audioStatus) clock=\(moving ? "moving" : "stuck")")
            }
        }
    }

    private static func checkSubtitles(
        _ h: NativeEngineValidationHooks, _ native: NativeDemuxPlayer,
        pass: (String) -> Void, fail: (String) -> Void, note: (String) -> Void
    ) async {
        let tracks = h.subtitleTracks()
        guard !tracks.isEmpty else { note("no subtitle tracks"); return }
        let embedded = tracks.enumerated().filter { if case .mpv = $0.element.backendID { return true }; return false }
        guard let choice = NativeDemuxTrackChoice.preferredSubtitle(in: embedded.map(\.element)) ?? embedded.first?.element,
              let index = tracks.firstIndex(of: choice), case .mpv(let id) = choice.backendID else {
            note("no embedded text subtitle track")
            return
        }
        guard h.selectSubtitle(index) else { fail("subtitle menu has no item for track #\(id)"); return }
        try? await Task.sleep(nanoseconds: 800_000_000)
        guard native.validationProbe().primarySubtitleID == id else {
            fail("subtitle #\(id) selected in menu, engine shows \(native.validationProbe().primarySubtitleID.map(String.init) ?? "none")")
            return
        }
        // Find a cue the demuxer has read ahead, jump to it, and expect it on screen.
        var cueStart: Double?
        let waitStart = CFAbsoluteTimeGetCurrent()
        while cueStart == nil, CFAbsoluteTimeGetCurrent() - waitStart < 8 {
            cueStart = native.validationNextCueStart(after: h.time() + 0.5)
            if cueStart == nil { try? await Task.sleep(nanoseconds: 250_000_000) }
        }
        guard let cueStart else { note("subtitle #\(id): no cue in the next ~10s of read-ahead"); return }
        h.seekTo(cueStart + 0.3)
        _ = await landsAndPlays(h, target: cueStart + 0.3)
        var shown = ""
        for _ in 0..<20 where shown.isEmpty {
            try? await Task.sleep(nanoseconds: 100_000_000)
            shown = native.validationProbe().primaryText
        }
        shown.isEmpty
            ? fail(String(format: "subtitle #%d: cue at %.1fs not shown", id, cueStart))
            : pass(String(format: "subtitle #%d %@ shows \"%@\" at %.1fs", id, choice.language ?? "", String(shown.prefix(40)).replacingOccurrences(of: "\n", with: " / "), cueStart))
        _ = h.selectSubtitle(nil)
        try? await Task.sleep(nanoseconds: 600_000_000)
        native.validationProbe().primaryText.isEmpty ? pass("subtitles off clears text") : fail("subtitles off still shows text")
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[DEBUG-validate] \(message)")
    }
}
