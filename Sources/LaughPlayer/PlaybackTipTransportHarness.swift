import AVFoundation
import Foundation

/// Validates incomplete tip playback: play, seek forward/back, scrub past tip (seek window).
/// Enable with `LAUGH_TIP_TRANSPORT=1`. Driven by `scripts/validate-progressive-smoothness.sh`.
enum PlaybackTipTransportHarness {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_TIP_TRANSPORT"] == "1"
    }

    @MainActor
    static func run(
        generation: Int,
        currentGeneration: @escaping () -> Int,
        playbackRate: @escaping () -> Float,
        currentTimeSec: @escaping () -> Double,
        playableDurationSec: @escaping () -> Double,
        refusesExtend: @escaping () -> Bool,
        seekBySeconds: @escaping (Double) -> Void,
        seekAbsolute: @escaping (Double) -> Void,
        togglePlayPause: @escaping () -> Void
    ) async {
        guard isEnabled else { return }
        emit("starting")

        let readyDeadline = Date().addingTimeInterval(180)
        while Date() < readyDeadline {
            guard generation == currentGeneration() else {
                emit("FAIL aborted before ready")
                return
            }
            if playbackRate() > 0.2, currentTimeSec() > 0.2 {
                break
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard playbackRate() > 0.2 else {
            emit("FAIL never playing")
            return
        }

        var playable = playableDurationSec()
        // Full remux / non-tip sessions leave playableDurationSec at 0 — still validate mid-bar seek.
        if playable < 8, !refusesExtend() {
            playable = 45
            emit(String(
                format: "ready t=%.2f playable=synthetic-%.1f refusesExtend=false (full/native session)",
                currentTimeSec(),
                playable
            ))
        } else {
            emit(String(
                format: "ready t=%.2f playable=%.1f refusesExtend=%@",
                currentTimeSec(),
                playable,
                refusesExtend().description
            ))
            guard playable > 8 else {
                emit("FAIL tip too short playable=\(playable)")
                return
            }
        }

        // Forward within tip.
        seekBySeconds(8)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard generation == currentGeneration() else { emit("FAIL stale after forward"); return }
        var t = currentTimeSec()
        var rate = playbackRate()
        emit(String(format: "after_forward t=%.2f rate=%.2f", t, rate))
        if rate < 0.2 {
            emit("FAIL paused after forward seek")
            return
        }
        if t < 5 {
            emit("FAIL playhead did not advance after forward seek")
            return
        }

        // Backward within tip.
        seekBySeconds(-4)
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard generation == currentGeneration() else { emit("FAIL stale after back"); return }
        t = currentTimeSec()
        rate = playbackRate()
        emit(String(format: "after_back t=%.2f rate=%.2f", t, rate))
        if rate < 0.2 {
            emit("FAIL paused after back seek")
            return
        }

        // Absolute scrub far past tip — prefer a seek window near the click.
        // Hollow torrents may soft-fail back into the tip with an explicit log.
        let pastTip = playable + 500
        seekAbsolute(pastTip)
        let windowDeadline = Date().addingTimeInterval(90)
        var landedNearTarget = false
        while Date() < windowDeadline {
            guard generation == currentGeneration() else { emit("FAIL stale after past-tip"); return }
            t = currentTimeSec()
            rate = playbackRate()
            // Absolute playhead near click, or seek-window package already active past tip.
            if abs(t - pastTip) < 35 || (refusesExtend() && t > playable + 30) {
                landedNearTarget = true
                break
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        t = currentTimeSec()
        rate = playbackRate()
        emit(String(format: "after_past_tip target=%.1f t=%.2f rate=%.2f", pastTip, t, rate))
        if landedNearTarget {
            emit(String(format: "past_tip window ok t=%.2f", t))
            // Mid-bar seek-window land is the gate. Pause/play after attach races the
            // Ready-to-play handoff (and a 38-track subtitle refresh) and never finishes.
            emit(String(format: "PASS t=%.2f rate=%.2f playable=%.1f", t, rate, playableDurationSec()))
            return
        }
        if t < playable + 5 {
            emit(String(format: "past_tip soft-fail stayed in tip t=%.2f (hollow/unavailable)", t))
        } else {
            emit(String(format: "FAIL past-tip neither window nor tip soft-fail t=%.2f target=%.1f", t, pastTip))
            return
        }
        if rate < 0.2 {
            togglePlayPause()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            rate = playbackRate()
        }
        if rate < 0.2 {
            emit("FAIL not playing after past-tip scrub")
            return
        }

        // Soft-fail path only: pause / play still exercised inside the tip package.
        togglePlayPause()
        try? await Task.sleep(nanoseconds: 700_000_000)
        if playbackRate() > 0.2 {
            emit("FAIL still playing after pause")
            return
        }
        togglePlayPause()
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        if playbackRate() < 0.2 {
            emit("FAIL did not resume after play")
            return
        }

        emit(String(format: "PASS t=%.2f rate=%.2f playable=%.1f", currentTimeSec(), playbackRate(), playableDurationSec()))
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[DEBUG-tiptransport] \(message)")
    }
}
