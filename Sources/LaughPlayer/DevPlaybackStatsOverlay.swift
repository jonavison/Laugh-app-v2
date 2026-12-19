import AppKit

/// On-video HUD for DevLaughPlayer: live fps / drops / audio / queues, plus recent errors.
/// Click the header (or View → Playback Stats Overlay) to collapse to a pill.
@MainActor
final class DevPlaybackStatsOverlay: NSView {
    private static let defaultsKey = "DevPlaybackStatsOverlayVisible"

    static var storedVisible: Bool {
        get {
            let defaults = UserDefaults.standard
            if defaults.object(forKey: defaultsKey) == nil { return true }
            return defaults.bool(forKey: defaultsKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    var onToggle: (() -> Void)?

    private let plate = NSView()
    private let header = NSTextField(labelWithString: "STATS")
    private let body = NSTextField(wrappingLabelWithString: "waiting…")
    private let events = NSTextField(wrappingLabelWithString: "")
    private var expanded = true
    private var lastSnapshot: DevPlaybackSnapshot?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true

        plate.wantsLayer = true
        plate.layer?.cornerRadius = 8
        plate.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        plate.layer?.borderWidth = 1
        plate.layer?.borderColor = LaughTheme.chromeActiveFill().cgColor
        plate.translatesAutoresizingMaskIntoConstraints = false
        addSubview(plate)

        configureLabel(header, size: 11, weight: .semibold, color: NSColor.white.withAlphaComponent(0.92))
        configureLabel(body, size: 11, weight: .medium, color: NSColor.white.withAlphaComponent(0.88))
        configureLabel(events, size: 10, weight: .regular, color: NSColor.systemOrange)
        body.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        events.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)

        plate.addSubview(header)
        plate.addSubview(body)
        plate.addSubview(events)

        NSLayoutConstraint.activate([
            plate.leadingAnchor.constraint(equalTo: leadingAnchor),
            plate.trailingAnchor.constraint(equalTo: trailingAnchor),
            plate.topAnchor.constraint(equalTo: topAnchor),
            plate.bottomAnchor.constraint(equalTo: bottomAnchor),
            header.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: 10),
            header.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -10),
            header.topAnchor.constraint(equalTo: plate.topAnchor, constant: 8),
            body.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            body.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
            events.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            events.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            events.topAnchor.constraint(equalTo: body.bottomAnchor, constant: 6),
            events.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -8),
            widthAnchor.constraint(lessThanOrEqualToConstant: 380)
        ])

        let click = NSClickGestureRecognizer(target: self, action: #selector(toggleExpanded))
        addGestureRecognizer(click)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(_ snap: DevPlaybackSnapshot) {
        lastSnapshot = snap
        let fps = snap.fps > 0 ? String(format: "%.1f", snap.fps) : "—"
        let cmBad = snap.cmDropped > 0 || snap.cmLate > 0 || snap.cmEvicted > 0 || snap.cmShortGlass > 0
        let dropTint: NSColor = snap.droppedDelta > 0 || snap.dropped > 8 || cmBad
            ? .systemOrange
            : NSColor.white.withAlphaComponent(0.92)
        header.textColor = dropTint
        let cmBrief = "cm \(snap.cmDropped)/\(snap.cmLate)/\(snap.cmEvicted)"
        header.stringValue = expanded
            ? "\(snap.backend.uppercased())  \(fps) fps   apple \(snap.dropped)  \(cmBrief)  ·  click"
            : "\(fps) fps  apple \(snap.dropped)  \(cmBrief)"

        body.isHidden = !expanded
        events.isHidden = !expanded
        guard expanded else { return }

        let time = snap.timeSec.isFinite ? String(format: "%.1fs", snap.timeSec) : "—"
        var lines = [
            "t \(time)   frames \(snap.frames)   corr \(snap.corrupted)   stalls \(snap.stalls)",
            "apple drop \(snap.dropped) (+\(snap.droppedDelta))   CM drop \(snap.cmDropped)  late \(snap.cmLate)  evict \(snap.cmEvicted)  glass8 \(snap.cmShortGlass)",
            "audio \(snap.audio)   drift \(String(format: "%.1f", snap.audioDriftMs)) ms",
            "queue v \(snap.videoQueue)  a \(snap.audioQueue)   decode \(snap.decodeFailures)  flush \(snap.flushRequests)"
        ]
        if !snap.file.isEmpty {
            lines.append(snap.file)
        }
        body.stringValue = lines.joined(separator: "\n")
        body.textColor = (snap.audio == "failed" || cmBad)
            ? .systemOrange
            : NSColor.white.withAlphaComponent(0.86)

        // Always show 4 log rows — faults in orange, empty slots muted.
        var rows = DevPlaybackStatsJournal.recentEvents.map(\.errorLine)
        while rows.count < 4 { rows.append("—") }
        if rows.count > 4 { rows = Array(rows.suffix(4)) }
        events.stringValue = rows.joined(separator: "\n")
        let hasErr = DevPlaybackStatsJournal.recentEvents.contains { $0.isUnhealthy }
        events.textColor = hasErr ? .systemOrange : NSColor.white.withAlphaComponent(0.45)
    }

    @objc private func toggleExpanded() {
        expanded.toggle()
        if let lastSnapshot { apply(lastSnapshot) }
        onToggle?()
    }

    private func configureLabel(_ field: NSTextField, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        field.translatesAutoresizingMaskIntoConstraints = false
        field.font = .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.drawsBackground = false
        field.isBezeled = false
        field.isEditable = false
        field.isSelectable = false
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }
}
