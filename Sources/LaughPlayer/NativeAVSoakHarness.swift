import Foundation

/// Live A/V soak for NativeDemuxEngine while DevLaughPlayer is open.
/// Enable with `LAUGH_NATIVE_AV_TEST=1`.
/// Optional: `LAUGH_NATIVE_AV_SECONDS` (default 300), `LAUGH_NATIVE_AV_MAX_CLIMB` (5),
/// `LAUGH_NATIVE_AV_MAX_WINDOW` (3 = max drop rise in any ~30s window).
/// Driven by `scripts/watch-native-av.sh`. Emits `[DEBUG-native-av] …` then PASS or FAIL.
@available(macOS 14.4, *)
enum NativeAVSoakHarness {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_TEST"] == "1"
    }

    private static var sampleSeconds: Double {
        Double(ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_SECONDS"] ?? "") ?? 300
    }

    /// Max total dropped-frame climb after warmup.
    private static var maxClimb: Int {
        Int(ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_MAX_CLIMB"] ?? "") ?? 5
    }

    /// Max climb over any ~30s rolling window (catches late-onset drip).
    private static var maxWindow: Int {
        Int(ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_MAX_WINDOW"] ?? "") ?? 3
    }

    @MainActor
    static func run(
        generation: Int,
        currentGeneration: @escaping () -> Int,
        native: @escaping () -> NativeDemuxPlayer?,
        backendName: @escaping () -> String,
        isPlaying: @escaping () -> Bool,
        currentTimeSec: @escaping () -> Double
    ) async {
        guard isEnabled else { return }
        emit("starting sampleSec=\(Int(sampleSeconds)) maxClimb=\(maxClimb) maxWindow30s=\(maxWindow)")

        let readyDeadline = Date().addingTimeInterval(120)
        while Date() < readyDeadline {
            guard generation == currentGeneration() else {
                emit("FAIL aborted stale generation before ready")
                return
            }
            if backendName() == "native", isPlaying(), currentTimeSec() > 0.5 {
                break
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        guard generation == currentGeneration() else {
            emit("FAIL aborted stale generation")
            return
        }
        guard backendName() == "native" else {
            emit("FAIL backend=\(backendName()) — open a native-routed file (complete MKV AAC/HEVC)")
            return
        }
        guard let player = native() else {
            emit("FAIL native player missing")
            return
        }

        // Warmup: let seek flush settle, then lock baseline.
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        guard generation == currentGeneration(), let baseline = await player.validationFrameMetrics() else {
            emit("FAIL no frame metrics after warmup")
            return
        }
        emit(
            "warmup frames=\(baseline.total) dropped=\(baseline.dropped) corrupted=\(baseline.corrupted) t=\(String(format: "%.1f", currentTimeSec()))"
        )

        var peakDropped = baseline.dropped
        // (wall, dropped) for rolling 30s window — ~6 samples at 5s.
        var window: [(wall: CFAbsoluteTime, dropped: Int)] = [
            (CFAbsoluteTimeGetCurrent(), baseline.dropped)
        ]
        let samples = max(12, Int(sampleSeconds / 5.0))
        for _ in 0..<samples {
            guard generation == currentGeneration() else {
                emit("FAIL aborted stale generation mid-sample")
                return
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let m = await player.validationFrameMetrics() else { continue }
            let now = CFAbsoluteTimeGetCurrent()
            let climb = m.dropped - baseline.dropped
            if m.dropped > peakDropped { peakDropped = m.dropped }
            window.append((now, m.dropped))
            window.removeAll { now - $0.wall > 40 }
            let windowClimb = window
                .filter { now - $0.wall >= 25 }
                .map { m.dropped - $0.dropped }
                .max() ?? 0

            let probe = player.validationProbe()
            emit(
                "sample frames=\(m.total) dropped=\(m.dropped) climb=\(climb) win30s=\(windowClimb) corrupted=\(m.corrupted) audio=\(probe.audioStatus) t=\(String(format: "%.1f", currentTimeSec()))"
            )
            if probe.audioStatus == "failed" {
                emit("FAIL audio renderer failed \(probe.audioError ?? "")")
                return
            }
            if m.corrupted > baseline.corrupted {
                emit("FAIL corrupted frames \(baseline.corrupted)→\(m.corrupted)")
                return
            }
            if climb > maxClimb {
                emit("FAIL dropped climbed \(baseline.dropped)→\(m.dropped) (Δ\(climb) > \(maxClimb))")
                return
            }
            if windowClimb > maxWindow {
                emit("FAIL 30s window climb \(windowClimb) > \(maxWindow) (late-onset drip)")
                return
            }
        }

        let finalClimb = peakDropped - baseline.dropped
        emit(
            "PASS dropped \(baseline.dropped)→\(peakDropped) (Δ\(finalClimb)≤\(maxClimb), window≤\(maxWindow)) audio ok over \(Int(sampleSeconds))s"
        )
    }

    private static func emit(_ message: String) {
        PlaybackTrace.emit("[DEBUG-native-av] \(message)")
    }
}
