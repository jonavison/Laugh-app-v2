import AppKit
import Foundation

/// A player that draws into the surface's host view instead of AVPlayerLayer: DirectMpv or
/// NativeDemuxEngine (ADR 0007). `PlayerViewController` drives whichever is active through
/// this protocol on its "alternate backend" paths (`mpvBackendActive`).
protocol AlternatePlaybackBackend: AnyObject, Sendable {
    var onTimeUpdate: ((Double, Double) -> Void)? { get set }
    var onPauseChanged: ((Bool) -> Void)? { get set }
    var onPlaybackEnded: (() -> Void)? { get set }
    var onReady: (() -> Void)? { get set }

    /// Short label for traces and the debug panel.
    var backendName: String { get }
    var supportsPlaybackEQ: Bool { get }
    var isRunning: Bool { get }
    var isPaused: Bool { get }

    func load(url: URL, hostView: MpvRenderHostView, completion: @escaping @MainActor (MpvPlaybackController.LoadResult) -> Void)
    func terminate()

    func play()
    func pause()
    func seek(to seconds: Double, exact: Bool)
    func setSpeed(_ rate: Float)
    func setVolume(_ linear0to1: Float)
    func currentTimeSec() -> Double
    func durationSec() -> Double
    func videoCodecTag() -> String?
    func requestRenderRefresh()

    func audioTracks() -> [AudioTrackInfo]
    func selectedAudioTrackID() -> Int?
    func setAudioTrackID(_ trackID: Int) -> Bool
    func disableAudioTrack() -> Bool
    func isAudioTrackDisabled() -> Bool
    func applyPlaybackEQ(gains: [Float])
    func clearPlaybackEQ()

    func subtitleTracks() -> [SubtitleTrackInfo]
    func selectedSubtitleTrackID(secondary: Bool) -> Int?
    func setSubtitleTrackID(_ trackID: Int, secondary: Bool) -> Bool
    func disableSubtitleTrack(secondary: Bool) -> Bool
    func isSubtitleTrackDisabled(secondary: Bool) -> Bool
    func addExternalSubtitle(url: URL, select: Bool) -> Bool
    func prepareSubtitleTracks(companionURLs: [URL])
    func applySubtitleAppearance(from store: SettingsStore, refreshTrack: Bool) async
}

extension MpvPlaybackController: AlternatePlaybackBackend {
    var backendName: String { "mpv" }
    var supportsPlaybackEQ: Bool { true }
}
