import AppKit

/// Floating playback / image-tools bar plate.
/// Plain `NSView` (not `NSVisualEffectView`) — Tahoe routes `.hudWindow` vibrancy through
/// DesignLibrary/SwiftUI and SIGSEGVs during nested window layout after seek-window attach.
final class RoundedPlaybackBarView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        MusicStylePlaybackBar.applyChrome(to: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        MusicStylePlaybackBar.syncRoundedShape(for: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        MusicStylePlaybackBar.refreshPlateFill(for: self)
    }
}

enum MusicStylePlaybackBar {
    static let maxBarWidth: CGFloat = 560
    static let minBarWidth: CGFloat = 360
    static let compactLayoutBreakpoint: CGFloat = 700
    /// Horizontal inset from window edges on narrow layouts (12pt each side).
    static let horizontalPaddingCompact: CGFloat = 12
    /// Horizontal inset from window edges on regular/wide layouts (24pt each side).
    static let horizontalPaddingRegular: CGFloat = 24
    static let minBarWidthCompact: CGFloat = 280
    /// Medium corner radius for the floating playback bar.
    static let barCornerRadius: CGFloat = 12
    /// Shared hit target for library / transport / mute / subtitle chrome.
    static let controlSize: CGFloat = 28
    static let controlIconPointSize: CGFloat = 13
    /// Play/pause stays in the same hit box; glyph is slightly larger for primacy.
    static let playPauseIconPointSize: CGFloat = 18
    static let accessoryButtonHeight: CGFloat = controlSize
    static let barBottomInsetLow: CGFloat = 24
    static let barBottomInsetHigh: CGFloat = 100
    static let barBottomInsetRampStart: CGFloat = 720
    static let barBottomInsetRampEnd: CGFloat = 1440

    static func preferredBarBottomInset(forContentWidthPoints width: CGFloat) -> CGFloat {
        if width < barBottomInsetRampStart {
            return barBottomInsetLow
        }
        if width >= barBottomInsetRampEnd {
            return barBottomInsetHigh
        }
        let progress = (width - barBottomInsetRampStart) / (barBottomInsetRampEnd - barBottomInsetRampStart)
        return barBottomInsetLow + (barBottomInsetHigh - barBottomInsetLow) * progress
    }

    static func applyChrome(to bar: NSView) {
        bar.wantsLayer = true
        bar.layer?.cornerRadius = barCornerRadius
        bar.layer?.masksToBounds = true
        bar.layer?.borderWidth = 0
        bar.layer?.shadowColor = NSColor.black.cgColor
        bar.layer?.shadowOpacity = 0.22
        bar.layer?.shadowRadius = 14
        bar.layer?.shadowOffset = CGSize(width: 0, height: -3)
        refreshPlateFill(for: bar)
        syncRoundedShape(for: bar)
    }

    /// Opaque plate approximating former `.hudWindow` frosted bar without DesignLibrary vibrancy.
    static func refreshPlateFill(for bar: NSView) {
        var fill = NSColor.controlBackgroundColor.withAlphaComponent(0.92)
        bar.effectiveAppearance.performAsCurrentDrawingAppearance {
            let isDark = bar.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            fill = isDark
                ? NSColor(calibratedWhite: 0.14, alpha: 0.88)
                : NSColor(calibratedWhite: 0.96, alpha: 0.92)
        }
        bar.layer?.backgroundColor = fill.cgColor
    }

    static func syncRoundedShape(for bar: NSView) {
        guard let layer = bar.layer else { return }
        let radius = barCornerRadius
        layer.cornerRadius = radius
        layer.masksToBounds = true
        let rounded = CGPath(
            roundedRect: bar.bounds,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        layer.shadowPath = rounded
    }

    static func iconButton(symbolName: String, accessibilityLabel: String, pointSize: CGFloat = 16) -> ChromeHoverButton {
        let button = ChromeHoverButton()
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.title = ""
        button.toolTip = accessibilityLabel
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel) {
            let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
            button.image = image.withSymbolConfiguration(config)
            button.image?.isTemplate = true
        }
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.idleTintColor = accessoryIconTintColor
        return button
    }

    static func configureSubtitleToggleButton(_ button: PlaybackSubtitleToggleButton) {
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.title = ""
        button.alphaValue = 1
        button.toolTip = "Toggle subtitles"
        button.idleTintColor = accessoryIconTintColor
        pinButtonSize(button, width: controlSize, height: controlSize)
    }

    /// Same grey as other playback-bar accessory symbols (library, etc.).
    static var accessoryIconTintColor: NSColor { .secondaryLabelColor }

    private static func pinButtonSize(_ button: NSButton, width: CGFloat, height: CGFloat) {
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: width),
            button.heightAnchor.constraint(equalToConstant: height)
        ])
    }

    static func playPauseButton(pointSize: CGFloat = 22) -> ChromeHoverButton {
        let button = iconButton(symbolName: "play.fill", accessibilityLabel: "Play", pointSize: pointSize)
        button.setButtonType(.momentaryPushIn)
        return button
    }

    static func preferredBarWidth(forContentWidthPoints width: CGFloat) -> CGFloat {
        if width < compactLayoutBreakpoint {
            let available = width - (horizontalPaddingCompact * 2)
            return max(minBarWidthCompact, available)
        }
        let available = max(minBarWidth, width - (horizontalPaddingRegular * 2))
        if width <= 1200 { return min(480, available) }
        return min(maxBarWidth, available)
    }
}
