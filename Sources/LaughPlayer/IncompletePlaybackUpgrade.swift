import Foundation

/// Pure policy for incomplete tip-package → full remux when a download materializes.
enum IncompletePlaybackUpgrade {
    /// Seconds of tip left when we force-start background remux even if the buffer is thin.
    static let forceRemuxRemainingSec: Double = 18

    /// AVPlayer forward cushion for finished remux packages on a complete source.
    static let remuxForwardBufferSec: Double = 12
    /// Deeper cushion while the source is still downloading — tip / seek-window packages
    /// share the disk with the torrent writer; a thin buffer reads as frame-by-frame picture.
    static let incompleteTipForwardBufferSec: Double = 24
    /// Default AVPlayer cushion for non-remux local files.
    static let localForwardBufferSec: Double = 4

    /// Preferred `AVPlayerItem.preferredForwardBufferDuration` for the current playable.
    static func preferredForwardBufferDurationSec(
        isGeneratedFallback: Bool,
        incompleteTipSession: Bool
    ) -> Double {
        if incompleteTipSession { return incompleteTipForwardBufferSec }
        if isGeneratedFallback { return remuxForwardBufferSec }
        return localForwardBufferSec
    }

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

    /// Prefer chaining the next ~45s seek window over soft-landing when more of the
    /// movie remains past the finished tip/window package.
    /// Tip-only sessions = still downloading *or* oversized (no retained full twin).
    /// Remux refuse (hollow frontier) still soft-lands via the seek-window failure path.
    static func shouldChainSeekWindowAtPackageEndOfStream(
        refusesExtend: Bool,
        tipOnlySession: Bool,
        absolutePackageEndSec: Double,
        sourceDurationSec: Double?,
        tipPackageCapSec: Double = 45
    ) -> Bool {
        guard refusesExtend, tipOnlySession else { return false }
        guard absolutePackageEndSec.isFinite, absolutePackageEndSec >= 1 else { return false }
        guard let sourceDurationSec, sourceDurationSec.isFinite, sourceDurationSec > 10 else {
            return true
        }
        return absolutePackageEndSec + tipPackageCapSec < sourceDurationSec
    }

    /// Absolute start for the next chained window (1s overlap so the cut isn't abrupt).
    static func nextSeekWindowStartSec(
        windowStartSec: Double,
        playableSec: Double
    ) -> Double {
        let end = max(0, windowStartSec) + max(0, playableSec)
        return max(0, end - 1)
    }

    /// Force EOS/chain only near true package end — must stay *tighter* than
    /// `tipSeekSafetyMarginSec` so resume/scrub to `tipSeekBarMaxSec` does not
    /// instantly re-enter the boundary path.
    static let tipForceBoundaryMarginSec: Double = 1.5

    /// AVPlayer on short/HEVC tip packages often freewheels the clock past real media
    /// without firing DidPlayToEndTime (frozen frame, advancing time). Force the tip
    /// EOS / chain path when local time reaches the package end margin.
    static func shouldForceTipPackageBoundary(
        localPlaybackSec: Double,
        playableSec: Double,
        safetyMarginSec: Double = tipForceBoundaryMarginSec
    ) -> Bool {
        guard localPlaybackSec.isFinite, playableSec.isFinite, playableSec > 3 else { return false }
        return localPlaybackSec >= max(1, playableSec - safetyMarginSec)
    }

    /// Prefer loaded media end over moov duration when the container over-reports
    /// (common for truncated progressive remuxes).
    static func effectiveTipPlayableSec(
        reportedPlayableSec: Double,
        itemDurationSec: Double,
        loadedEndSec: Double?
    ) -> Double {
        var playable = reportedPlayableSec
        if itemDurationSec.isFinite, itemDurationSec > 1 {
            playable = playable > 3 ? min(playable, itemDurationSec) : itemDurationSec
        }
        if let loadedEndSec, loadedEndSec.isFinite, loadedEndSec > 3 {
            playable = playable > 3 ? min(playable, loadedEndSec) : loadedEndSec
        }
        return playable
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

    /// Mid-bar scrub while tip/seek-window is active: prefer the finished full remux once
    /// the source has materialized — seek windows are keyframe-snapped and feel like buffering.
    static func shouldAttachFullRemuxForAbsoluteSeek(
        sourceIncomplete: Bool,
        fullRemuxReady: Bool
    ) -> Bool {
        !sourceIncomplete && fullRemuxReady
    }

    /// When the download is done, place `-ss` after `-i` so the window lands nearer the click
    /// (input `-ss` is fast but keyframe-only and feels imprecise).
    static func shouldUseAccurateSeekWindowRemux(sourceIncomplete: Bool) -> Bool {
        !sourceIncomplete
    }

    /// How to honor a saved resume position when opening a progressive / tip-only package.
    enum TipOnlyResumePlan: Equatable {
        /// Attach the tip package and seek to `startSec` (already inside the tip).
        case attachTip(startSec: Double)
        /// Full remux twin is coming — tip from 0, upgrade seeks to resume later.
        case deferUntilFullRemux(resumeSec: Double)
        /// Tip-only with no twin: open a seek window at the absolute resume time.
        case openSeekWindow(absoluteSec: Double)
    }

    /// Tip-only sessions must never "defer resume until full remux" — that twin never arrives
    /// (oversized) or arrives too late (incomplete). Deep resumes past the tip open a seek
    /// window; a resume inside undownloaded bytes starts the tip from 0 instead.
    static func tipOnlyResumePlan(
        tipOnlySession: Bool,
        sourceIncomplete: Bool,
        resumeSec: Double,
        tipPlayableSec: Double,
        resumeLooksMaterialized: Bool = true
    ) -> TipOnlyResumePlan {
        let tipMax = tipSeekBarMaxSec(
            playableSec: tipPlayableSec.isFinite && tipPlayableSec > 3
                ? tipPlayableSec
                : tipPackageCapDefaultSec
        )
        guard resumeSec.isFinite, resumeSec > 2 else {
            let start = resumeSec.isFinite ? max(0, resumeSec) : 0
            return .attachTip(startSec: start)
        }
        if !tipOnlySession {
            return .deferUntilFullRemux(resumeSec: resumeSec)
        }
        if resumeSec <= tipMax {
            return .attachTip(startSec: resumeSec)
        }
        // Saved position sits in undownloaded bytes: a seek window would be refused and the
        // tip was never attached, leaving the previous item (or nothing) in AVPlayer.
        // Start from the tip instead.
        if sourceIncomplete, !resumeLooksMaterialized {
            return .attachTip(startSec: 0)
        }
        // Incomplete or complete oversized — continue via seek window (don't wipe progress
        // back to the tip).
        return .openSeekWindow(absoluteSec: resumeSec)
    }

    /// Download-edge wait: true once the whole next window lies inside the contiguous head.
    /// `contiguousHeadFraction` is the first hollow 2% probe step, so back off one step.
    static func downloadEdgeWindowCovered(
        sourceComplete: Bool,
        contiguousHeadFraction: Double,
        neededFraction: Double
    ) -> Bool {
        if sourceComplete || contiguousHeadFraction >= 1 { return true }
        return contiguousHeadFraction - 0.02 >= neededFraction
    }

    /// Default tip cap used when playable isn't known yet (matches FFmpeg tip package).
    static let tipPackageCapDefaultSec: Double = 45

    /// Absolute resume ceiling for tip / seek-window packages — stops freewheel from
    /// poisoning `PlaybackResumeStore` past real media.
    static func clampedAbsoluteResumeSec(
        absoluteSec: Double,
        windowStartSec: Double,
        playableSec: Double
    ) -> Double {
        let scrubMax = tipSeekBarMaxSec(playableSec: playableSec)
        let localCap = min(max(0, absoluteSec - max(0, windowStartSec)), scrubMax)
        return max(0, windowStartSec) + localCap
    }

    /// Stuck-clock while rate>0 — AVPlayer periodic observers go silent when time stops.
    static func shouldRecoverTipPackageStall(
        rate: Float,
        localSec: Double,
        lastLocalSec: Double,
        secondsSinceMotion: Double,
        stallThresholdSec: Double = 2.5
    ) -> Bool {
        guard rate > 0.01, localSec.isFinite, lastLocalSec.isFinite else { return false }
        guard abs(localSec - lastLocalSec) <= 0.2 else { return false }
        return secondsSinceMotion >= stallThresholdSec
    }

    /// Start remuxing the next ~45s window this many seconds before package EOS so chain
    /// attach hits cache instead of a 1–3s ffmpeg hitch.
    static let tipPrefetchRemainingSec: Double = 18

    static func shouldPrefetchNextSeekWindow(
        refusesExtend: Bool,
        localSec: Double,
        playableSec: Double,
        prefetchRemainingSec: Double = tipPrefetchRemainingSec
    ) -> Bool {
        guard refusesExtend else { return false }
        guard localSec.isFinite, playableSec.isFinite, playableSec > 10 else { return false }
        let remaining = playableSec - localSec
        return remaining > 2 && remaining <= prefetchRemainingSec
    }
}
