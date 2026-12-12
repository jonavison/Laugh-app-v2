import XCTest
@testable import LaughPlayer

final class IncompletePlaybackUpgradeTests: XCTestCase {
    func testShouldStartFullRemuxWhenDownloadCompletesDuringTip() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldStartFullRemux(
                refusesExtend: true,
                previewPlaybackActive: true,
                sourceIncomplete: false
            )
        )
    }

    func testShouldNotStartFullRemuxWhileStillDownloading() {
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldStartFullRemux(
                refusesExtend: true,
                previewPlaybackActive: true,
                sourceIncomplete: true
            )
        )
    }

    func testShouldNotStartFullRemuxWhenPreviewCleared() {
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldStartFullRemux(
                refusesExtend: true,
                previewPlaybackActive: false,
                sourceIncomplete: false
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldStartFullRemux(
                refusesExtend: false,
                previewPlaybackActive: true,
                sourceIncomplete: false
            )
        )
    }

    func testSoftLandTipEOSWhileStillDownloading() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldSoftLandTipEndOfStream(
                refusesExtend: true,
                sourceIncomplete: true
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldSoftLandTipEndOfStream(
                refusesExtend: true,
                sourceIncomplete: false
            )
        )
    }

    func testChainSeekWindowAtPackageEOSWhileMoreMovieRemains() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                refusesExtend: true,
                tipOnlySession: true,
                absolutePackageEndSec: 141,
                sourceDurationSec: 3444,
                tipPackageCapSec: 45
            )
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.nextSeekWindowStartSec(windowStartSec: 96.5, playableSec: 45),
            140.5,
            accuracy: 0.01
        )
    }

    func testChainSeekWindowForOversizedTipOnlySession() {
        // 4K / oversized files refuse a retained full twin — EOS must still chain windows.
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                refusesExtend: true,
                tipOnlySession: true,
                absolutePackageEndSec: 45,
                sourceDurationSec: 3286,
                tipPackageCapSec: 45
            )
        )
    }

    func testForceTipPackageBoundaryWhenClockFreewheels() {
        // Force margin (1.5s) is tighter than scrub tipMax (playable−6) so a resume
        // clamped to tipMax does not instantly chain.
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldForceTipPackageBoundary(
                localPlaybackSec: 39.8,
                playableSec: 45
            )
        )
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldForceTipPackageBoundary(
                localPlaybackSec: 44.0,
                playableSec: 45
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldForceTipPackageBoundary(
                localPlaybackSec: 20,
                playableSec: 45
            )
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.effectiveTipPlayableSec(
                reportedPlayableSec: 45,
                itemDurationSec: 45,
                loadedEndSec: 12.1
            ),
            12.1,
            accuracy: 0.01
        )
    }

    func testTipOnlyResumeNeverDefersForever() {
        // Tip-only deep resume (incomplete or oversized) → seek window, never defer forever.
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: true,
                resumeSec: 206,
                tipPlayableSec: 45
            ),
            .openSeekWindow(absoluteSec: 206)
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: false,
                resumeSec: 206,
                tipPlayableSec: 45
            ),
            .openSeekWindow(absoluteSec: 206)
        )
        // Progressive with full twin → defer (existing behavior).
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: false,
                sourceIncomplete: false,
                resumeSec: 206,
                tipPlayableSec: 45
            ),
            .deferUntilFullRemux(resumeSec: 206)
        )
        // Resume already inside tip.
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: true,
                resumeSec: 12,
                tipPlayableSec: 45
            ),
            .attachTip(startSec: 12)
        )
    }

    func testDownloadEdgeWindowCoveredNeedsWholeWindowInHead() {
        // Head hollow at 14% step → ~12% safe; window to 12.9% not covered yet.
        XCTAssertFalse(IncompletePlaybackUpgrade.downloadEdgeWindowCovered(
            sourceComplete: false, contiguousHeadFraction: 0.14, neededFraction: 0.137
        ))
        XCTAssertTrue(IncompletePlaybackUpgrade.downloadEdgeWindowCovered(
            sourceComplete: false, contiguousHeadFraction: 0.16, neededFraction: 0.137
        ))
        XCTAssertTrue(IncompletePlaybackUpgrade.downloadEdgeWindowCovered(
            sourceComplete: true, contiguousHeadFraction: 0.14, neededFraction: 0.5
        ))
        XCTAssertTrue(IncompletePlaybackUpgrade.downloadEdgeWindowCovered(
            sourceComplete: false, contiguousHeadFraction: 1, neededFraction: 0.99
        ))
    }

    func testDeepResumeIntoUndownloadedBytesStartsTipFromZero() {
        // Relaunch with resume at 22:22 while that part of the torrent is still a hole:
        // a seek window would be refused and nothing (or the previous film) would play.
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: true,
                resumeSec: 1342,
                tipPlayableSec: 45,
                resumeLooksMaterialized: false
            ),
            .attachTip(startSec: 0)
        )
        // Downloaded deep resume still opens a seek window.
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: true,
                resumeSec: 1342,
                tipPlayableSec: 45,
                resumeLooksMaterialized: true
            ),
            .openSeekWindow(absoluteSec: 1342)
        )
        // Complete oversized sources ignore the materialization hint.
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipOnlyResumePlan(
                tipOnlySession: true,
                sourceIncomplete: false,
                resumeSec: 1342,
                tipPlayableSec: 45,
                resumeLooksMaterialized: false
            ),
            .openSeekWindow(absoluteSec: 1342)
        )
    }

    func testClampedAbsoluteResumeStopsFreewheelPoison() {
        XCTAssertEqual(
            IncompletePlaybackUpgrade.clampedAbsoluteResumeSec(
                absoluteSec: 207,
                windowStartSec: 0,
                playableSec: 45
            ),
            39,
            accuracy: 0.01
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.clampedAbsoluteResumeSec(
                absoluteSec: 90,
                windowStartSec: 44.8,
                playableSec: 45
            ),
            44.8 + 39,
            accuracy: 0.01
        )
    }

    func testTipPackageStallRecoveryWhenClockFrozen() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldRecoverTipPackageStall(
                rate: 1,
                localSec: 1.17,
                lastLocalSec: 1.17,
                secondsSinceMotion: 3
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldRecoverTipPackageStall(
                rate: 1,
                localSec: 3.0,
                lastLocalSec: 1.17,
                secondsSinceMotion: 3
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldRecoverTipPackageStall(
                rate: 0,
                localSec: 1.17,
                lastLocalSec: 1.17,
                secondsSinceMotion: 3
            )
        )
    }

    func testPrefetchNextSeekWindowNearPackageEnd() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldPrefetchNextSeekWindow(
                refusesExtend: true,
                localSec: 30,
                playableSec: 45
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldPrefetchNextSeekWindow(
                refusesExtend: true,
                localSec: 10,
                playableSec: 45
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldPrefetchNextSeekWindow(
                refusesExtend: false,
                localSec: 30,
                playableSec: 45
            )
        )
    }

    func testDoNotChainSeekWindowNearMovieEndOrWhenNotTipOnly() {
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                refusesExtend: true,
                tipOnlySession: true,
                absolutePackageEndSec: 3410,
                sourceDurationSec: 3444,
                tipPackageCapSec: 45
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                refusesExtend: true,
                tipOnlySession: false,
                absolutePackageEndSec: 141,
                sourceDurationSec: 3444,
                tipPackageCapSec: 45
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldChainSeekWindowAtPackageEndOfStream(
                refusesExtend: false,
                tipOnlySession: true,
                absolutePackageEndSec: 141,
                sourceDurationSec: 3444,
                tipPackageCapSec: 45
            )
        )
    }

    func testUpgradeAtTipEOSWhenDownloadJustFinished() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldUpgradeAtTipEndOfStream(
                refusesExtend: true,
                sourceIncomplete: false
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldUpgradeAtTipEndOfStream(
                refusesExtend: true,
                sourceIncomplete: true
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldUpgradeAtTipEndOfStream(
                refusesExtend: false,
                sourceIncomplete: false
            )
        )
    }

    func testGentleRemuxWaitsWhileBufferUnhealthy() {
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldLaunchBackgroundRemuxNow(
                tipRemainingSec: 40,
                bufferUnhealthy: true
            )
        )
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldLaunchBackgroundRemuxNow(
                tipRemainingSec: 40,
                bufferUnhealthy: false
            )
        )
    }

    func testGentleRemuxForcesNearTipEnd() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldLaunchBackgroundRemuxNow(
                tipRemainingSec: 10,
                bufferUnhealthy: true
            )
        )
    }

    func testClampSeekIntoTipAvoidsEOSEdge() {
        let clamped = IncompletePlaybackUpgrade.clampSeekIntoTipPackage(
            targetSec: 507,
            playableSec: 45,
            refusesExtend: true
        )
        XCTAssertEqual(clamped ?? -1, 39.0, accuracy: 0.01)
        XCTAssertEqual(
            IncompletePlaybackUpgrade.tipSeekBarMaxSec(playableSec: 45),
            39.0,
            accuracy: 0.01
        )
        XCTAssertNil(
            IncompletePlaybackUpgrade.clampSeekIntoTipPackage(
                targetSec: 20,
                playableSec: 45,
                refusesExtend: true
            )
        )
        XCTAssertNil(
            IncompletePlaybackUpgrade.clampSeekIntoTipPackage(
                targetSec: 507,
                playableSec: 45,
                refusesExtend: false
            )
        )
    }

    func testProgressiveDeepSeekPrefersWindowWhileFullRemuxCooks() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldOpenSeekWindowForProgressiveDeepSeek(
                fullRemuxReady: false,
                tipCoversTarget: false
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldOpenSeekWindowForProgressiveDeepSeek(
                fullRemuxReady: true,
                tipCoversTarget: false
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldOpenSeekWindowForProgressiveDeepSeek(
                fullRemuxReady: false,
                tipCoversTarget: true
            )
        )
    }

    func testAbsoluteSeekPrefersFullRemuxWhenSourceComplete() {
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldAttachFullRemuxForAbsoluteSeek(
                sourceIncomplete: false,
                fullRemuxReady: true
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldAttachFullRemuxForAbsoluteSeek(
                sourceIncomplete: true,
                fullRemuxReady: true
            )
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldAttachFullRemuxForAbsoluteSeek(
                sourceIncomplete: false,
                fullRemuxReady: false
            )
        )
        XCTAssertTrue(
            IncompletePlaybackUpgrade.shouldUseAccurateSeekWindowRemux(sourceIncomplete: false)
        )
        XCTAssertFalse(
            IncompletePlaybackUpgrade.shouldUseAccurateSeekWindowRemux(sourceIncomplete: true)
        )
    }

    func testIncompleteTipUsesDeeperForwardBufferThanNormalRemux() {
        XCTAssertEqual(
            IncompletePlaybackUpgrade.preferredForwardBufferDurationSec(
                isGeneratedFallback: true,
                incompleteTipSession: true
            ),
            IncompletePlaybackUpgrade.incompleteTipForwardBufferSec,
            accuracy: 0.01
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.preferredForwardBufferDurationSec(
                isGeneratedFallback: true,
                incompleteTipSession: false
            ),
            IncompletePlaybackUpgrade.remuxForwardBufferSec,
            accuracy: 0.01
        )
        XCTAssertEqual(
            IncompletePlaybackUpgrade.preferredForwardBufferDurationSec(
                isGeneratedFallback: false,
                incompleteTipSession: false
            ),
            IncompletePlaybackUpgrade.localForwardBufferSec,
            accuracy: 0.01
        )
        XCTAssertGreaterThan(
            IncompletePlaybackUpgrade.incompleteTipForwardBufferSec,
            IncompletePlaybackUpgrade.remuxForwardBufferSec
        )
    }
}
