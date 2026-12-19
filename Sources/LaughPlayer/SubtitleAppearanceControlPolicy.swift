import Foundation

/// Pure gating for SubtitlesSettings appearance controls (testable without AppKit).
enum SubtitleAppearanceControlPolicy {
    /// Delay applies on DirectMpv / bitmap overlay and native sidecar cue lookup.
    static func delayEnabled(canEditAppearance: Bool) -> Bool {
        canEditAppearance
    }
}
