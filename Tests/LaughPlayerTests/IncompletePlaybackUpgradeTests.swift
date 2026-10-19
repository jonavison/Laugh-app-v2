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
}
