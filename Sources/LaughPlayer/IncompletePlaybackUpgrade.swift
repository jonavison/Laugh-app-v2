import Foundation

/// Pure policy for incomplete tip-package → full remux when a download materializes.
enum IncompletePlaybackUpgrade {
    /// Seconds of tip left when we force-start background remux even if the buffer is thin.
    static let forceRemuxRemainingSec: Double = 18

    /// Start background full remux + preview→full swap when the capped tip is playing
    /// and the source is no longer sparse/hollow.
    static func shouldStartFullRemux(
        refusesExtend: Bool,
        previewPlaybackActive: Bool,
        sourceIncomplete: Bool
    ) -> Bool {
        refusesExtend && previewPlaybackActive && !sourceIncomplete
    }

    /// Tip package hit EOS while the source is still downloading — soft-land instead of
    /// treating the short package as the end of the movie.
    static func shouldSoftLandTipEndOfStream(
        refusesExtend: Bool,
        sourceIncomplete: Bool
    ) -> Bool {
        refusesExtend && sourceIncomplete
    }

    /// Tip package hit EOS but the source just finished — upgrade instead of EOS cleanup.
    static func shouldUpgradeAtTipEndOfStream(
        refusesExtend: Bool,
        sourceIncomplete: Bool
    ) -> Bool {
        refusesExtend && !sourceIncomplete
    }

    /// Launch the heavy full remux only when tip playback can spare the disk — or when the
    /// tip is almost over and we must start before soft-land wait.
    static func shouldLaunchBackgroundRemuxNow(
        tipRemainingSec: Double?,
        bufferUnhealthy: Bool
    ) -> Bool {
        if let tipRemainingSec, tipRemainingSec.isFinite, tipRemainingSec <= forceRemuxRemainingSec {
            return true
        }
        return !bufferUnhealthy
    }

    /// Headroom before tip EOS. Scrubs / seeks must leave enough runway that a short
    /// continue-play (and seek tolerance) cannot immediately fire DidPlayToEndTime.
    static let tipSeekSafetyMarginSec: Double = 6.0

    /// Seek targets past the tip must land *inside* the package — never near the last frame,
    /// which fires EOS and soft-land-pauses so Play instantly re-pauses.
    static func clampSeekIntoTipPackage(
        targetSec: Double,
        playableSec: Double,
        refusesExtend: Bool
    ) -> Double? {
        guard refusesExtend, playableSec.isFinite, playableSec > 3 else { return nil }
        guard targetSec.isFinite else { return nil }
        let safeTip = max(0, playableSec - tipSeekSafetyMarginSec)
        if targetSec <= safeTip { return nil }
        return safeTip
    }

    /// Safe scrub / soft-land landing time inside an incomplete tip package
    /// (`playable − tipSeekSafetyMarginSec`). The UI seek bar still scales to full source duration.
    static func tipSeekBarMaxSec(playableSec: Double) -> Double {
        guard playableSec.isFinite, playableSec > 3 else { return max(0, playableSec) }
        return max(1, playableSec - tipSeekSafetyMarginSec)
    }

    /// Progressive tip (full remux cooking): deep mid-bar scrub should remux a seek
    /// window immediately — never soft-land the tip and wait (broken UX + Tahoe layout crash).
    static func shouldOpenSeekWindowForProgressiveDeepSeek(
        fullRemuxReady: Bool,
        tipCoversTarget: Bool
    ) -> Bool {
        if tipCoversTarget { return false }
        return !fullRemuxReady
    }
}
