import Foundation

/// Dev-only scrape of CoreMedia IQ dumps — Apple `dropped=` can stay flat while
/// picture judders (CM drop/evict/late + on-glass 8.3 ms).
enum DevCoreMediaSampler {
    struct Window: Equatable {
        var dropped = 0
        var late = 0
        var evicted = 0
        var shortGlass = 0
        var sampledAt: CFAbsoluteTime = 0

        var isBad: Bool { dropped > 0 || late > 0 || evicted > 0 || shortGlass > 0 }

        var compact: String {
            "cmD \(dropped) cmL \(late) cmE \(evicted) glass8 \(shortGlass)"
        }
    }

    private static let lock = NSLock()
    private static var cached = Window()
    private static var sampling = false
    private static var lastKick: CFAbsoluteTime = 0

    static var latest: Window {
        lock.lock(); defer { lock.unlock() }
        return cached
    }

    /// Kick a background scrape ~1 Hz while the HUD is visible.
    static func refreshIfNeeded() {
        // `log show` scrape is DevLaughPlayer-only (never in notarized production).
        guard LaughDevRuntime.isDevApp else { return }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        let busy = sampling
        let due = now - lastKick >= 0.9
        if due { lastKick = now }
        lock.unlock()
        guard due, !busy else { return }
        sampleAsync()
    }

    private static func sampleAsync() {
        lock.lock(); sampling = true; lock.unlock()
        DispatchQueue.global(qos: .utility).async {
            let window = scrape(lastSeconds: 6)
            lock.lock()
            cached = window
            sampling = false
            lock.unlock()
        }
    }

    private static func scrape(lastSeconds: Int) -> Window {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "show",
            "--last", "\(lastSeconds)s",
            "--predicate",
            "process == \"LaughPlayer\" AND (eventMessage CONTAINS \"piqca_gmstats_dump\" OR eventMessage CONTAINS \"on glass for\")",
            "--style", "compact"
        ]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do { try proc.run() } catch {
            return Window(sampledAt: CFAbsoluteTimeGetCurrent())
        }
        proc.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        return parse(text)
    }

    static func parse(_ text: String) -> Window {
        var w = Window(sampledAt: CFAbsoluteTimeGetCurrent())
        // Sum each "recent frames:" dump in the window (same approach as watch-native-av).
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let s = String(line)
            if s.contains("recent frames:") {
                w.dropped += firstInt(after: "dropped: ", in: s) ?? 0
                w.late += firstInt(after: ">16ms late: ", in: s) ?? 0
                w.evicted += firstInt(after: "evicted: ", in: s) ?? 0
            }
            if let ms = firstDouble(after: "on glass for: ", in: s), ms < 15 {
                w.shortGlass += 1
            }
        }
        return w
    }

    private static func firstInt(after marker: String, in line: String) -> Int? {
        guard let r = line.range(of: marker) else { return nil }
        let tail = line[r.upperBound...]
        var digits = ""
        for ch in tail {
            if ch.isNumber { digits.append(ch) } else { break }
        }
        return Int(digits)
    }

    private static func firstDouble(after marker: String, in line: String) -> Double? {
        guard let r = line.range(of: marker) else { return nil }
        let tail = line[r.upperBound...]
        var token = ""
        for ch in tail {
            if ch.isNumber || ch == "." { token.append(ch) } else { break }
        }
        return Double(token)
    }
}
