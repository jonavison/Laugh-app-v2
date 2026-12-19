import Foundation

/// One live A/V sample — Apple metrics plus CoreMedia IQ (the signal that matches visible judder).
struct DevPlaybackSnapshot: Codable, Equatable {
    var wallISO: String
    var backend: String
    var file: String
    var timeSec: Double
    var fps: Double
    var frames: Int
    var dropped: Int
    var droppedDelta: Int
    var corrupted: Int
    var audio: String
    var audioDriftMs: Double
    var videoQueue: Int
    var audioQueue: Int
    var decodeFailures: Int
    var flushRequests: Int
    var stalls: Int
    /// CoreMedia window (last ~6s of IQ dumps).
    var cmDropped: Int = 0
    var cmLate: Int = 0
    var cmEvicted: Int = 0
    var cmShortGlass: Int = 0
    var note: String?

    var isUnhealthy: Bool {
        droppedDelta > 0
            || corrupted > 0
            || decodeFailures > 0
            || flushRequests > 0
            || audio == "failed"
            || stalls > 0
            || cmDropped > 0
            || cmLate > 0
            || cmEvicted > 0
            || cmShortGlass > 0
            || (note != nil && !(note?.isEmpty ?? true))
    }

    var cmSignature: String {
        "\(cmDropped)/\(cmLate)/\(cmEvicted)/\(cmShortGlass)"
    }

    /// Short line for the HUD’s 4-slot error list.
    var errorLine: String {
        let t = timeSec.isFinite ? String(format: "%.0fs", timeSec) : "?"
        var parts: [String] = ["ERR t=\(t)"]
        if droppedDelta > 0 || dropped > 0 { parts.append("apple drop \(dropped)(+\(droppedDelta))") }
        if cmDropped > 0 || cmLate > 0 || cmEvicted > 0 || cmShortGlass > 0 {
            parts.append("CM d\(cmDropped) L\(cmLate) e\(cmEvicted) g8=\(cmShortGlass)")
        }
        if corrupted > 0 { parts.append("corr \(corrupted)") }
        if stalls > 0 { parts.append("stalls \(stalls)") }
        if decodeFailures > 0 { parts.append("decode \(decodeFailures)") }
        if flushRequests > 0 { parts.append("flush \(flushRequests)") }
        if audio == "failed" { parts.append("audio FAILED") }
        if let note, !note.isEmpty, !parts.contains(where: { note.contains($0) }) {
            parts.append(note)
        }
        return parts.joined(separator: "  ")
    }

    var compactLine: String {
        let fpsText = fps > 0 ? String(format: "%.1f", fps) : "—"
        return "\(backend)  \(fpsText) fps  drop \(dropped) (+\(droppedDelta))  cm \(cmDropped)/\(cmLate)/\(cmEvicted) g8 \(cmShortGlass)  audio \(audio)  drift \(String(format: "%.1f", audioDriftMs))ms  vQ \(videoQueue) aQ \(audioQueue)"
    }

    mutating func applyCoreMedia(_ w: DevCoreMediaSampler.Window) {
        cmDropped = w.dropped
        cmLate = w.late
        cmEvicted = w.evicted
        cmShortGlass = w.shortGlass
        if w.isBad, note == nil || note?.isEmpty == true {
            note = w.compact
        }
    }
}

/// Rolling in-memory samples plus a JSONL log that survives relaunch.
/// Error slots (last 4) update on every distinct fault signature — not only the first edge.
enum DevPlaybackStatsJournal {
    private static let lock = NSLock()
    private static var samples: [DevPlaybackSnapshot] = []
    private static var events: [DevPlaybackSnapshot] = []
    private static var lastHeartbeat: CFAbsoluteTime = 0
    private static var lastPersistBad: CFAbsoluteTime = 0
    private static var lastDropped = 0
    private static var lastDecode = 0
    private static var lastFlush = 0
    private static var lastCorrupted = 0
    private static var lastAudio = ""
    private static var lastCMSignature = "0/0/0/0"
    private static var didLoadDisk = false

    static var logURL: URL {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Logs/LaughPlayer", isDirectory: true)
            ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LaughPlayer")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        return logs.appendingPathComponent("dev-av.jsonl")
    }

    /// Last 4 distinct faults for the on-video error strip.
    static var recentEvents: [DevPlaybackSnapshot] {
        lock.lock()
        loadDiskEventsIfNeededLocked()
        let out = Array(events.suffix(4))
        lock.unlock()
        return out
    }

    static func record(_ snap: DevPlaybackSnapshot, forcePersist: Bool = false) {
        // DevLaughPlayer only — never write HUD/journal from shipped `com.laughplayer.app`.
        guard LaughDevRuntime.isDevApp else { return }
        lock.lock()
        loadDiskEventsIfNeededLocked()
        samples.append(snap)
        if samples.count > 240 { samples.removeFirst(samples.count - 240) }

        let climbed = snap.dropped > lastDropped
        let decodeGrew = snap.decodeFailures > lastDecode
        let flushGrew = snap.flushRequests > lastFlush
        let corrGrew = snap.corrupted > lastCorrupted
        let audioFlipped = snap.audio == "failed" && lastAudio != "failed"
        let cmSig = snap.cmSignature
        let cmBad = cmSig != "0/0/0/0"
        let cmChanged = cmBad && cmSig != lastCMSignature
        lastDropped = snap.dropped
        lastDecode = snap.decodeFailures
        lastFlush = snap.flushRequests
        lastCorrupted = snap.corrupted
        lastAudio = snap.audio
        if cmBad { lastCMSignature = cmSig }
        else { lastCMSignature = "0/0/0/0" }

        let now = CFAbsoluteTimeGetCurrent()
        let heartbeat = now - lastHeartbeat >= 30
        // While CM stays bad with the same signature, don't flood disk every 250ms.
        let badPersistDue = snap.isUnhealthy && (cmChanged || climbed || decodeGrew || flushGrew
            || corrGrew || audioFlipped || forcePersist || now - lastPersistBad >= 5)
        let persist = forcePersist || heartbeat || badPersistDue || (!snap.isUnhealthy && heartbeat)
        if persist { lastHeartbeat = now }
        if snap.isUnhealthy && badPersistDue { lastPersistBad = now }

        let asError = climbed || decodeGrew || flushGrew || corrGrew || audioFlipped || cmChanged || forcePersist
        if asError, snap.isUnhealthy || forcePersist {
            pushEventLocked(snap)
        }
        let copy = persist ? snap : nil
        lock.unlock()

        guard let copy else { return }
        append(copy)
        if copy.isUnhealthy || forcePersist {
            PlaybackTrace.emit("[DEBUG-native-hud] \(copy.errorLine)")
        }
    }

    private static func pushEventLocked(_ snap: DevPlaybackSnapshot) {
        if let last = events.last,
           last.cmSignature == snap.cmSignature,
           last.dropped == snap.dropped,
           abs(last.timeSec - snap.timeSec) < 2 {
            // Replace near-duplicate so the 4 slots stay distinct bursts.
            events[events.count - 1] = snap
        } else {
            events.append(snap)
        }
        if events.count > 40 { events.removeFirst(events.count - 40) }
    }

    private static func loadDiskEventsIfNeededLocked() {
        guard !didLoadDisk else { return }
        didLoadDisk = true
        guard let data = try? Data(contentsOf: logURL),
              let text = String(data: data, encoding: .utf8) else { return }
        let decoder = JSONDecoder()
        var loaded: [DevPlaybackSnapshot] = []
        for line in text.split(separator: "\n").reversed() {
            guard let row = line.data(using: .utf8),
                  let snap = try? decoder.decode(DevPlaybackSnapshot.self, from: row),
                  snap.isUnhealthy else { continue }
            loaded.append(snap)
            if loaded.count >= 4 { break }
        }
        if !loaded.isEmpty {
            events = loaded.reversed() + events
            if events.count > 40 { events = Array(events.suffix(40)) }
        }
    }

    private static func append(_ snap: DevPlaybackSnapshot) {
        guard let data = try? JSONEncoder().encode(snap),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        let url = logURL
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            }
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }
}
