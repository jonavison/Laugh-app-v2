import AVFoundation
import Foundation

/// Measures progressive / remux tip picture smoothness via AVPlayer access-log dropped frames.
/// Enable with `LAUGH_SMOOTH_TEST=1`. Driven by `scripts/validate-progressive-smoothness.sh`.
///
/// Emits `[DEBUG-smooth] …` lines. Ends with `[DEBUG-smooth] PASS` or `[DEBUG-smooth] FAIL …`.
enum PlaybackSmoothnessHarness {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_SMOOTH_TEST"] == "1"
    }

    /// Wall seconds to sample after playback is advancing.
    private static var sampleSeconds: Double {
        Double(ProcessInfo.processInfo.environment["LAUGH_SMOOTH_SECONDS"] ?? "") ?? 40
    }

    /// Max dropped-frame delta allowed over the sample window.
    private static var maxDroppedDelta: Int {
        Int(ProcessInfo.processInfo.environment["LAUGH_SMOOTH_MAX_DROPPED"] ?? "") ?? 24
    }

    /// Max starving/buffering samples while rate > 0.
    private static var maxUnhealthySamples: Int {
        Int(ProcessInfo.processInfo.environment["LAUGH_SMOOTH_MAX_UNHEALTHY"] ?? "") ?? 4
    }

    @MainActor
    static func run(
        generation: Int,
        currentGeneration: @escaping () -> Int,
        player: @escaping () -> AVPlayer,
        playbackRate: @escaping () -> Float,
        currentTimeSec: @escaping () -> Double,
        sourcePath: @escaping () -> String?,
        playablePath: @escaping () -> String?,
        isPreview: @escaping () -> Bool,
        refusesExtend: @escaping () -> Bool,
        isMpv: @escaping () -> Bool = { false }
    ) async {
        guard isEnabled else { return }
        emit("starting sampleSec=\(sampleSeconds) maxDropped=\(maxDroppedDelta) maxUnhealthy=\(maxUnhealthySamples)")

        let readyDeadline = Date().addingTimeInterval(180)
        while Date() < readyDeadline {
            guard generation == currentGeneration() else {
                emit("FAIL aborted stale generation before ready")
                return
            }
            let rate = playbackRate()
            let t = currentTimeSec()
            if rate > 0.2, t.isFinite, t > 0.3 {
                break
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        guard generation == currentGeneration() else {
            emit("FAIL aborted stale generation")
            return
        }
        guard playbackRate() > 0.2 else {
            emit("FAIL never reached advancing playback within 180s")
            return
        }

        let source = sourcePath() ?? "?"
        let playable = playablePath() ?? "?"
        let incomplete = sourcePath().map { IncompleteMediaProbe.looksLikeIncompleteDownload(at: URL(fileURLWithPath: $0)) } ?? false
        let usingMpv = isMpv()
        emit(
            "ready source=\((source as NSString).lastPathComponent) playable=\((playable as NSString).lastPathComponent) incomplete=\(incomplete) preview=\(isPreview()) refusesExtend=\(refusesExtend()) mpv=\(usingMpv) t=\(String(format: "%.2f", currentTimeSec()))"
        )

        // Soft DirectMpv blit is the laggy-picture path for oversized AC-3 MKVs. Incomplete /
        // progressive watch must use remux tip + AVPlayer instead.
        if usingMpv, incomplete {
            emit("FAIL soft DirectMpv on incomplete source — expected remux tip + AVPlayer")
            return
        }

        let startDropped = droppedFrames(of: player())
        let startTime = currentTimeSec()
        let startWall = CFAbsoluteTimeGetCurrent()
        var unhealthy = 0
        var freezeStreak = 0
        var lastTime = startTime
        var peakDropped = startDropped

        let samples = max(8, Int(sampleSeconds / 2.0))
        for i in 0..<samples {
            guard generation == currentGeneration() else {
                emit("FAIL aborted stale generation mid-sample")
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)

            let rate = playbackRate()
            let t = currentTimeSec()
            let dropped = droppedFrames(of: player())
            peakDropped = max(peakDropped, dropped)
            let item = player().currentItem
            let health: PlaybackBufferHealth = {
                guard let item else { return .starving }
                return PlaybackBufferHealth.classify(
                    keepUp: item.isPlaybackLikelyToKeepUp,
                    empty: item.isPlaybackBufferEmpty,
                    full: item.isPlaybackBufferFull
                )
            }()

            if rate > 0.2, health == .starving || health == .buffering {
                unhealthy += 1
            }
            if rate > 0.2, t.isFinite, lastTime.isFinite, abs(t - lastTime) < 0.15 {
                freezeStreak += 1
            } else {
                freezeStreak = 0
            }
            lastTime = t

            emit(String(
                format: "sample i=%d t=%.2f rate=%.2f buffer=%@ dropped=%ld delta=%ld",
                i,
                t,
                rate,
                health.logLabel,
                dropped,
                dropped - startDropped
            ))

            if freezeStreak >= 3 {
                emit("FAIL picture/clock freeze streak=\(freezeStreak) at t=\(String(format: "%.2f", t))")
                return
            }
        }

        let endDropped = droppedFrames(of: player())
        let delta = max(0, endDropped - startDropped)
        let endTime = currentTimeSec()
        let wall = CFAbsoluteTimeGetCurrent() - startWall
        let advanced = max(0, endTime - startTime)

        emit(String(
            format: "summary wall=%.1fs advanced=%.1fs droppedDelta=%ld unhealthySamples=%d",
            wall,
            advanced,
            delta,
            unhealthy
        ))

        if advanced < sampleSeconds * 0.55 {
            emit(String(format: "FAIL playhead advanced only %.1fs over %.1fs wall", advanced, wall))
            return
        }
        if unhealthy > maxUnhealthySamples {
            emit("FAIL unhealthy buffer samples=\(unhealthy) max=\(maxUnhealthySamples)")
            return
        }
        if delta > maxDroppedDelta {
            emit("FAIL droppedFrames delta=\(delta) max=\(maxDroppedDelta)")
            return
        }
        emit("PASS droppedDelta=\(delta) unhealthy=\(unhealthy) advanced=\(String(format: "%.1f", advanced))")
    }

    private static func droppedFrames(of player: AVPlayer) -> Int {
        guard let event = player.currentItem?.accessLog()?.events.last else { return 0 }
        return event.numberOfDroppedVideoFrames
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[DEBUG-smooth] \(message)")
    }
}
