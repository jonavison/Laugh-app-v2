import XCTest
@testable import LaughPlayer

final class ProgressiveHLSStreamTests: XCTestCase {
    // MARK: Playlist

    func testPlaylistProgressSumsSegmentsAndDetectsEnd() {
        let growing = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:4
        #EXT-X-PLAYLIST-TYPE:EVENT
        #EXT-X-MAP:URI="init.mp4"
        #EXTINF:4.004000,
        seg00000.m4s
        #EXTINF:3.503000,
        seg00001.m4s
        """
        let progress = HLSPlaylistProgress.parse(growing)
        XCTAssertEqual(progress.segmentCount, 2)
        XCTAssertEqual(progress.segmentedDurationSec, 7.507, accuracy: 0.001)
        XCTAssertFalse(progress.ended)
        XCTAssertTrue(HLSPlaylistProgress.parse(growing + "\n#EXT-X-ENDLIST\n").ended)
    }

    func testPlaylistStartIsPinnedToBeginningOnce() {
        let injected = HLSPlaylistProgress.injectingStartAtBeginning("#EXTM3U\n#EXT-X-VERSION:7\n")
        XCTAssertTrue(injected.hasPrefix("#EXTM3U\n#EXT-X-START:TIME-OFFSET=0,PRECISE=YES\n"))
        XCTAssertEqual(HLSPlaylistProgress.injectingStartAtBeginning(injected), injected)
    }

    // MARK: Byte gate

    private func usable(_ bytes: [UInt8]) -> Int {
        bytes.withUnsafeBytes { DownloadedByteGate.usableLength($0, count: bytes.count) }
    }

    func testUsableLengthStopsAtUnalignedTorrentBlockOfZeros() {
        // Multi-file torrent: a missing 16 KiB block lands at an arbitrary file offset and is
        // surrounded by real data (the half-written piece that froze Fallout S01E02 at 25:00).
        let run = DownloadedByteGate.zeroRunBytes
        var bytes = [UInt8](repeating: 7, count: 256 * 1024)
        let start = 40_003
        for i in start..<(start + run) { bytes[i] = 0 }
        XCTAssertEqual(usable(bytes), start)
    }

    func testUsableLengthStopsAtRunStartingMidWord() {
        let run = DownloadedByteGate.zeroRunBytes
        for start in 8_000..<8_016 {
            var bytes = [UInt8](repeating: 0xAB, count: 64 * 1024)
            for i in start..<(start + run + 3) { bytes[i] = 0 }
            XCTAssertEqual(usable(bytes), start, "run at \(start)")
        }
    }

    func testUsableLengthTrustsShortZeroRuns() {
        var bytes = [UInt8](repeating: 7, count: 128 * 1024)
        // EBML Void padding / short zero runs inside real data are real data.
        for i in 100..<4196 { bytes[i] = 0 }
        let justShort = 50_001
        for i in justShort..<(justShort + DownloadedByteGate.zeroRunBytes - 1) { bytes[i] = 0 }
        XCTAssertEqual(usable(bytes), bytes.count)
    }

    func testUsableLengthDefersZeroRunTouchingTheEnd() {
        // The run may continue in the next read; stop before it so the next read sees it whole.
        var bytes = [UInt8](repeating: 7, count: 100_005)
        for i in 99_000..<bytes.count { bytes[i] = 0 }
        XCTAssertEqual(usable(bytes), 99_000)
        XCTAssertEqual(usable([UInt8](repeating: 0, count: 300)), 0)
    }

    func testReadAvailableStopsAtSparseHole() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hls-gate-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: url) }
        let head = [UInt8](repeating: 9, count: 1 << 20)
        FileManager.default.createFile(atPath: url.path, contents: Data(head))
        // Extend to 64 MB without writing: APFS leaves a sparse hole after the head.
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: 64 << 20)
        try handle.close()

        let fd = open(url.path, O_RDONLY)
        defer { close(fd) }
        var buffer = [UInt8](repeating: 0, count: 4 << 20)
        let first = DownloadedByteGate.readAvailable(fd: fd, offset: 0, buffer: &buffer, checkZeroBlocks: true)
        XCTAssertEqual(first, head.count)
        let inHole = DownloadedByteGate.readAvailable(
            fd: fd, offset: off_t(head.count), buffer: &buffer, checkZeroBlocks: true
        )
        XCTAssertEqual(inHole, 0)
    }

    // MARK: HTTP ranges

    func testByteRangeParsing() {
        XCTAssertEqual(LocalHLSServer.byteRange("Range: bytes=0-99", total: 1000), 0..<100)
        XCTAssertEqual(LocalHLSServer.byteRange("Range: bytes=900-", total: 1000), 900..<1000)
        XCTAssertEqual(LocalHLSServer.byteRange("Range: bytes=-10", total: 1000), 990..<1000)
        XCTAssertEqual(LocalHLSServer.byteRange("Range: bytes=0-5000", total: 1000), 0..<1000)
        XCTAssertNil(LocalHLSServer.byteRange("Range: bytes=2000-", total: 1000))
    }

    // MARK: Policy

    func testStreamsOnlyIncompleteMatroska() {
        XCTAssertTrue(ProgressiveHLSPolicy.shouldStream(sourceIncomplete: true, pathExtension: "MKV"))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldStream(sourceIncomplete: false, pathExtension: "mkv"))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldStream(sourceIncomplete: true, pathExtension: "mp4"))
    }

    func testReadyToAttach() {
        let p = { (sec: Double, n: Int, ended: Bool) in
            HLSPlaylistProgress(segmentedDurationSec: sec, segmentCount: n, ended: ended)
        }
        XCTAssertFalse(ProgressiveHLSPolicy.readyToAttach(progress: p(0, 0, false), resumeSec: 0, feederWaiting: true, stalledSec: 9))
        XCTAssertTrue(ProgressiveHLSPolicy.readyToAttach(progress: p(8, 2, false), resumeSec: 0, feederWaiting: false, stalledSec: 0))
        XCTAssertFalse(ProgressiveHLSPolicy.readyToAttach(progress: p(100, 25, false), resumeSec: 300, feederWaiting: false, stalledSec: 0))
        XCTAssertTrue(ProgressiveHLSPolicy.readyToAttach(progress: p(308, 77, false), resumeSec: 300, feederWaiting: false, stalledSec: 0))
        // Parked at the download edge before reaching the resume point.
        XCTAssertTrue(ProgressiveHLSPolicy.readyToAttach(progress: p(100, 25, false), resumeSec: 300, feederWaiting: true, stalledSec: 2.5))
        XCTAssertTrue(ProgressiveHLSPolicy.readyToAttach(progress: p(4, 1, true), resumeSec: 300, feederWaiting: false, stalledSec: 0))
    }

    func testStartSec() {
        XCTAssertEqual(ProgressiveHLSPolicy.startSec(resumeSec: 1, segmentedSec: 500, ended: false), 0)
        XCTAssertEqual(ProgressiveHLSPolicy.startSec(resumeSec: 300, segmentedSec: 500, ended: false), 300)
        // Just past the edge → shortly before it.
        XCTAssertEqual(ProgressiveHLSPolicy.startSec(resumeSec: 520, segmentedSec: 500, ended: false), 490)
        // Far past the edge (22:22 vs 8:20) → start over.
        XCTAssertEqual(ProgressiveHLSPolicy.startSec(resumeSec: 1342, segmentedSec: 500, ended: false), 0)
        XCTAssertEqual(ProgressiveHLSPolicy.startSec(resumeSec: 1342, segmentedSec: 4068, ended: true), 1342)
    }

    func testSeekClampAndEdgeWait() {
        XCTAssertEqual(ProgressiveHLSPolicy.clampedSeekSec(targetSec: -5, segmentedSec: 500, ended: false), 0)
        XCTAssertEqual(ProgressiveHLSPolicy.clampedSeekSec(targetSec: 200, segmentedSec: 500, ended: false), 200)
        XCTAssertEqual(ProgressiveHLSPolicy.clampedSeekSec(targetSec: 900, segmentedSec: 500, ended: false), 497)
        XCTAssertTrue(ProgressiveHLSPolicy.isWaitingAtDownloadEdge(playbackSec: 499, segmentedSec: 500, ended: false, feederWaiting: true))
        XCTAssertFalse(ProgressiveHLSPolicy.isWaitingAtDownloadEdge(playbackSec: 300, segmentedSec: 500, ended: false, feederWaiting: true))
        XCTAssertFalse(ProgressiveHLSPolicy.isWaitingAtDownloadEdge(playbackSec: 499, segmentedSec: 500, ended: true, feederWaiting: true))
    }
}

final class ProgressiveHLSEdgeHoldTests: XCTestCase {
    func testEdgeActionHoldsReloadsOrIgnores() {
        typealias P = ProgressiveHLSPolicy
        // Mid-stream: nothing to do.
        XCTAssertEqual(P.edgeAction(playbackSec: 90, segmentedSec: 100, servedEndSec: nil, ended: false, feederWaiting: true), .none)
        // At the download edge, feeder parked: hold.
        XCTAssertEqual(P.edgeAction(playbackSec: 98.6, segmentedSec: 100, servedEndSec: nil, ended: false, feederWaiting: true), .hold)
        // ffmpeg merely catching up (feeder busy): let AVPlayer buffer.
        XCTAssertEqual(P.edgeAction(playbackSec: 98.6, segmentedSec: 100, servedEndSec: nil, ended: false, feederWaiting: false), .none)
        // Item saw ENDLIST at 100 but 140s now exist: reload onto the newer media.
        XCTAssertEqual(P.edgeAction(playbackSec: 98.6, segmentedSec: 140, servedEndSec: 100, ended: false, feederWaiting: false), .reload)
        // Item saw ENDLIST at 100 and barely more exists: hold.
        XCTAssertEqual(P.edgeAction(playbackSec: 98.6, segmentedSec: 102, servedEndSec: 100, ended: false, feederWaiting: false), .hold)
        // Real end of movie: let it end.
        XCTAssertEqual(P.edgeAction(playbackSec: 99.5, segmentedSec: 100, servedEndSec: nil, ended: true, feederWaiting: false), .none)
    }

    func testEndlistServedOnlyWhenStalledAndQuiet() {
        XCTAssertTrue(ProgressiveHLSPolicy.shouldServeEndlist(ended: false, feederWaiting: true, playlistQuietSec: 16, segmentedSec: 100))
        // Short pauses of a slow download must not close the playlist (each close = a reload later).
        XCTAssertFalse(ProgressiveHLSPolicy.shouldServeEndlist(ended: false, feederWaiting: true, playlistQuietSec: 4, segmentedSec: 100))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldServeEndlist(ended: false, feederWaiting: false, playlistQuietSec: 30, segmentedSec: 100))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldServeEndlist(ended: true, feederWaiting: true, playlistQuietSec: 30, segmentedSec: 100))
    }

    func testResumesFromHoldOnlyWithCushion() {
        XCTAssertFalse(ProgressiveHLSPolicy.canResumeFromEdgeHold(holdSec: 98, segmentedSec: 104, ended: false))
        XCTAssertTrue(ProgressiveHLSPolicy.canResumeFromEdgeHold(holdSec: 98, segmentedSec: 106, ended: false))
        XCTAssertTrue(ProgressiveHLSPolicy.canResumeFromEdgeHold(holdSec: 98, segmentedSec: 99, ended: true))
    }

    func testSpontaneousJumpIgnoresNormalTicksAndBackwardMoves() {
        XCTAssertFalse(ProgressiveHLSPolicy.isSpontaneousJump(fromSec: 50, toSec: 51.2, wallElapsedSec: 1))
        XCTAssertFalse(ProgressiveHLSPolicy.isSpontaneousJump(fromSec: 50, toSec: 40, wallElapsedSec: 1))
        XCTAssertTrue(ProgressiveHLSPolicy.isSpontaneousJump(fromSec: 50, toSec: 60, wallElapsedSec: 1))
        // Timer delayed 8s (menu open): 8s of normal playback is not a jump.
        XCTAssertFalse(ProgressiveHLSPolicy.isSpontaneousJump(fromSec: 108.6, toSec: 116.6, wallElapsedSec: 8.1))
    }
}

final class ProgressiveHLSAudioPolicyTests: XCTestCase {
    func testCopiesOnlyNonAtmosCapableAudioAndConvertsTheRestToStereoAC3() {
        let copy = ["-c:a", "copy"]
        let ac3 = ["-c:a", "ac3", "-ac", "2", "-b:a", "256k"]
        XCTAssertEqual(ProgressiveHLSPolicy.audioArguments(sourceCodec: "aac"), copy)
        XCTAssertEqual(ProgressiveHLSPolicy.audioArguments(sourceCodec: "ac3"), copy)
        // E-AC-3 may be Atmos (JOC) — Apple's Atmos decoder crashed on stream reloads.
        for codec in ["eac3", "E-AC-3", "dts", "truehd", "flac", "opus"] {
            XCTAssertEqual(ProgressiveHLSPolicy.audioArguments(sourceCodec: codec), ac3, codec)
        }
        XCTAssertEqual(ProgressiveHLSPolicy.audioArguments(sourceCodec: nil), ac3)
    }

    // MARK: Dead converter (disk full, 2026-12-11)

    func testDeadConverterPlaylistIsServedFinishedEvenWhileFeederIsNotWaiting() {
        XCTAssertTrue(ProgressiveHLSPolicy.shouldServeEndlist(ended: false, feederWaiting: false, playlistQuietSec: 0, segmentedSec: 1424, converterStopped: true))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldServeEndlist(ended: true, feederWaiting: false, playlistQuietSec: 0, segmentedSec: 1424, converterStopped: true))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldServeEndlist(ended: false, feederWaiting: false, playlistQuietSec: 0, segmentedSec: 0, converterStopped: true))
    }

    func testRestartsConverterOnlyNearTheEndOfWhatItProduced() {
        XCTAssertFalse(ProgressiveHLSPolicy.shouldRestartConverter(converterStopped: true, ended: false, playbackSec: 736, segmentedSec: 1424))
        XCTAssertTrue(ProgressiveHLSPolicy.shouldRestartConverter(converterStopped: true, ended: false, playbackSec: 1414, segmentedSec: 1424))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldRestartConverter(converterStopped: false, ended: false, playbackSec: 1414, segmentedSec: 1424))
        XCTAssertFalse(ProgressiveHLSPolicy.shouldRestartConverter(converterStopped: true, ended: true, playbackSec: 1414, segmentedSec: 1424))
    }
}
