import Foundation

/// Hammer immersive title-bar show/hide (+ optional fullscreen). `LAUGH_CHROME_STRESS=1`.
/// Repro for Tahoe DesignLibrary SIGSEGV when system title chrome mutates during layout.
enum PlaybackChromeStressHarness {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_CHROME_STRESS"] == "1"
    }

    /// Also toggle Spaces fullscreen (`LAUGH_CHROME_STRESS_FULLSCREEN=1`).
    static var fullscreenStressEnabled: Bool {
        ProcessInfo.processInfo.environment["LAUGH_CHROME_STRESS_FULLSCREEN"] == "1"
    }

    @MainActor
    static func run(
        generation: Int,
        currentGeneration: @escaping () -> Int,
        setChromeVisible: @escaping (Bool) -> Void,
        prepareFullscreen: @escaping () -> Void = {},
        toggleFullscreen: @escaping () -> Void = {}
    ) async {
        guard isEnabled else { return }
        PlaybackTrace.emit("[DEBUG-chromestress] starting immersive chrome harness")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        guard generation == currentGeneration() else {
            PlaybackTrace.emit("[DEBUG-chromestress] aborted stale generation")
            return
        }

        for i in 0..<80 {
            guard generation == currentGeneration() else { return }
            setChromeVisible(i % 2 == 0)
            try? await Task.sleep(nanoseconds: 40_000_000)
        }

        setChromeVisible(true)
        try? await Task.sleep(nanoseconds: 500_000_000)

        if fullscreenStressEnabled {
            PlaybackTrace.emit("[DEBUG-chromestress] fullscreen enter/exit x4")
            for _ in 0..<4 {
                guard generation == currentGeneration() else { return }
                prepareFullscreen()
                toggleFullscreen()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                prepareFullscreen()
                toggleFullscreen()
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }

        PlaybackTrace.emit("[DEBUG-chromestress] DONE toggles=80")
    }
}
