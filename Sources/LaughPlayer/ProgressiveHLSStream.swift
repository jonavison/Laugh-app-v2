import Darwin
import Foundation
import Network

// MARK: - Downloaded-byte gate

/// Which bytes of a still-downloading file are safe to read.
///
/// Torrent clients leave undownloaded pieces as sparse holes (or zero-filled when they
/// preallocate). Feeding those zeros to a demuxer makes it resync and jump ahead, so the
/// stream feeder only forwards bytes this gate approves and waits at the first gap.
enum DownloadedByteGate {
    /// Zero run that counts as "not downloaded": one BitTorrent block. Clients write 16 KiB
    /// blocks as they arrive, so a half-written piece mixes real and zero blocks, and in a
    /// multi-file torrent those blocks are not aligned to file offsets. Seen 2026-12-10: an
    /// aligned 64 KiB check let such zeros through and the stream got corrupt HEVC (freezes).
    static let zeroRunBytes = 16 * 1024

    /// Bytes readable from `offset`, capped at `buffer.count`, stopping before the first hole
    /// or (when `checkZeroBlocks`) the first zero run of `zeroRunBytes` or more. Fills `buffer`.
    static func readAvailable(
        fd: Int32,
        offset: off_t,
        buffer: inout [UInt8],
        checkZeroBlocks: Bool
    ) -> Int {
        var limit = buffer.count
        // SEEK_HOLE: start of the next hole at/after offset (EOF counts as a hole).
        let holeStart = lseek(fd, offset, SEEK_HOLE)
        if holeStart >= 0 {
            if holeStart <= offset { return 0 }
            limit = min(limit, Int(holeStart - offset))
        }
        guard limit > 0 else { return 0 }
        let readCount = buffer.withUnsafeMutableBytes { raw in
            pread(fd, raw.baseAddress, limit, offset)
        }
        guard readCount > 0 else { return 0 }
        guard checkZeroBlocks else { return readCount }
        return buffer.withUnsafeBytes { raw in
            usableLength(raw, count: readCount)
        }
    }

    /// Length before the first run of `zeroRunBytes` or more zero bytes, at any alignment.
    /// A zero run touching the end is also excluded: it may continue past this read, so the
    /// next read starts at the run and judges it whole. Shorter runs inside the data
    /// (EBML Void padding) are real.
    static func usableLength(_ bytes: UnsafeRawBufferPointer, count: Int) -> Int {
        var runStart: Int?
        var i = 0
        // Word at a time: compressed media is almost never zero, so this stays fast in debug builds.
        while i + 8 <= count {
            let w = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self))
            if w == 0 {
                if runStart == nil { runStart = i }
            } else {
                if let start = runStart {
                    let runEnd = i + w.trailingZeroBitCount / 8
                    if runEnd - start >= zeroRunBytes { return start }
                    runStart = nil
                }
                let trailingZeroBytes = w.leadingZeroBitCount / 8
                if trailingZeroBytes > 0 { runStart = i + 8 - trailingZeroBytes }
            }
            i += 8
        }
        while i < count {
            if bytes[i] == 0 {
                if runStart == nil { runStart = i }
            } else {
                if let start = runStart, i - start >= zeroRunBytes { return start }
                runStart = nil
            }
            i += 1
        }
        return runStart ?? count
    }
}

// MARK: - HLS playlist progress

struct HLSPlaylistProgress: Equatable {
    /// Seconds of media available as finished segments.
    var segmentedDurationSec: Double
    var segmentCount: Int
    /// `#EXT-X-ENDLIST` present: the whole source has been segmented.
    var ended: Bool

    static let empty = HLSPlaylistProgress(segmentedDurationSec: 0, segmentCount: 0, ended: false)

    static func parse(_ playlist: String) -> HLSPlaylistProgress {
        var total = 0.0
        var count = 0
        var ended = false
        for line in playlist.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                if let sec = Double(value) {
                    total += sec
                    count += 1
                }
            } else if line.hasPrefix("#EXT-X-ENDLIST") {
                ended = true
            }
        }
        return HLSPlaylistProgress(segmentedDurationSec: total, segmentCount: count, ended: ended)
    }

    /// AVPlayer starts EVENT playlists at the live edge; pin the start to the beginning so
    /// the app's own resume seek decides where playback lands.
    static func injectingStartAtBeginning(_ playlist: String) -> String {
        guard !playlist.contains("#EXT-X-START") else { return playlist }
        guard let range = playlist.range(of: "#EXTM3U") else { return playlist }
        var result = playlist
        result.insert(contentsOf: "\n#EXT-X-START:TIME-OFFSET=0,PRECISE=YES", at: range.upperBound)
        return result
    }
}

// MARK: - Local HTTP server

/// Minimal static-file HTTP server on 127.0.0.1. AVPlayer refuses HLS from `file://`, so the
/// session's playlist + fMP4 segments are served over loopback.
final class LocalHLSServer {
    /// URL path prefix. Contains `/LaughPlayerFallback/` so existing generated-package rules apply.
    let pathPrefix: String
    private let root: URL
    private let queue = DispatchQueue(label: "laugh.hls.server", qos: .userInitiated)
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    /// Rewrites the playlist as served (start pin, ENDLIST while the download is stalled).
    var playlistTransform: ((String) -> String)?

    init(root: URL, sessionName: String) {
        self.root = root
        self.pathPrefix = "/LaughPlayerFallback/\(sessionName)/"
    }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                ready.signal()
            case .failed(let error):
                failure = error
                ready.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        if let failure { throw failure }
        guard let port = listener.port?.rawValue, port > 0 else {
            listener.cancel()
            throw NSError(domain: "LocalHLSServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "no port"])
        }
        self.port = port
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    func url(forFile name: String) -> URL? {
        URL(string: "http://127.0.0.1:\(port)\(pathPrefix)\(name)")
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveRequest(on: connection, accumulated: Data())
    }

    private func receiveRequest(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
                self.respond(to: header, on: connection)
                return
            }
            if error != nil || isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
                return
            }
            self.receiveRequest(on: connection, accumulated: buffer)
        }
    }

    private func respond(to header: String, on connection: NWConnection) {
        let lines = header.components(separatedBy: "\r\n")
        let requestParts = (lines.first ?? "").split(separator: " ")
        guard requestParts.count >= 2 else {
            send(status: "400 Bad Request", headers: [:], body: Data(), on: connection)
            return
        }
        let method = String(requestParts[0])
        var path = String(requestParts[1])
        if let query = path.firstIndex(of: "?") { path = String(path[..<query]) }
        guard method == "GET" || method == "HEAD",
              path.hasPrefix(pathPrefix) else {
            send(status: "404 Not Found", headers: [:], body: Data(), on: connection)
            return
        }
        let name = String(path.dropFirst(pathPrefix.count)).removingPercentEncoding ?? ""
        guard !name.isEmpty, !name.contains("/"), !name.contains("..") else {
            send(status: "404 Not Found", headers: [:], body: Data(), on: connection)
            return
        }
        let fileURL = root.appendingPathComponent(name)
        guard var body = try? Data(contentsOf: fileURL) else {
            send(status: "404 Not Found", headers: [:], body: Data(), on: connection)
            return
        }
        let contentType: String
        switch fileURL.pathExtension.lowercased() {
        case "m3u8":
            contentType = "application/vnd.apple.mpegurl"
            let text = String(decoding: body, as: UTF8.self)
            let served = playlistTransform?(text) ?? HLSPlaylistProgress.injectingStartAtBeginning(text)
            body = Data(served.utf8)
        case "m4s":
            contentType = "video/iso.segment"
        case "mp4":
            contentType = "video/mp4"
        default:
            contentType = "application/octet-stream"
        }

        var status = "200 OK"
        var headers = [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Cache-Control": "no-cache"
        ]
        let rangeLine = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
        if let rangeLine, let range = Self.byteRange(rangeLine, total: body.count) {
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(body.count)"
            body = body.subdata(in: range)
            status = "206 Partial Content"
        }
        send(status: status, headers: headers, body: method == "HEAD" ? nil : body, contentLength: body.count, on: connection)
    }

    /// Parses `Range: bytes=a-b` / `bytes=a-` / `bytes=-n` into a half-open range.
    static func byteRange(_ line: String, total: Int) -> Range<Int>? {
        guard let eq = line.firstIndex(of: "=") else { return nil }
        let spec = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, total > 0 else { return nil }
        let startText = parts[0].trimmingCharacters(in: .whitespaces)
        let endText = parts[1].trimmingCharacters(in: .whitespaces)
        if startText.isEmpty {
            guard let suffix = Int(endText), suffix > 0 else { return nil }
            return max(0, total - suffix)..<total
        }
        guard let start = Int(startText), start < total else { return nil }
        let end = Int(endText).map { min($0, total - 1) } ?? (total - 1)
        guard end >= start else { return nil }
        return start..<(end + 1)
    }

    private func send(
        status: String,
        headers: [String: String],
        body: Data?,
        contentLength: Int? = nil,
        on connection: NWConnection
    ) {
        var head = "HTTP/1.1 \(status)\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "Content-Length: \(contentLength ?? body?.count ?? 0)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if let body { payload.append(body) }
        // Send with FIN (final message) and let the client close first: cancelling right after
        // `contentProcessed` can drop still-buffered bytes of a multi-MB segment, which AVPlayer
        // reports as "The network connection was lost".
        connection.send(
            content: payload,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                if error != nil {
                    connection.cancel()
                    return
                }
                self?.drainUntilClosed(connection)
            }
        )
    }

    /// Waits for the client's FIN (or a timeout) before releasing the connection.
    private func drainUntilClosed(_ connection: NWConnection) {
        queue.asyncAfter(deadline: .now() + 30) {
            connection.cancel()
        }
        func receiveMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, isComplete, error in
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    receiveMore()
                }
            }
        }
        receiveMore()
    }
}

// MARK: - Session

/// One continuous HLS stream of a still-downloading source.
///
/// A single ffmpeg reads the MKV from a pipe that is fed only downloaded bytes: at the download
/// edge the feeder waits, ffmpeg waits, the playlist stops growing and AVPlayer buffers on the
/// last frame — then everything resumes as bytes arrive. No package swaps, no re-remux on seek.
final class ProgressiveHLSSession {
    struct SubtitleOutput: Equatable {
        let stream: FFmpegSubtitleStream
        let fileURL: URL
    }

    let sourceURL: URL
    let directory: URL
    let sessionName: String
    let subtitleOutputs: [SubtitleOutput]
    private let server: LocalHLSServer
    /// Video + audio → HLS.
    private let process = Process()
    /// Text subtitles → SRT. Separate on purpose: sharing one ffmpeg with dozens of sparse
    /// subtitle outputs starves the HLS audio (segments come out with ~0 KiB of AAC and
    /// AVPlayer never becomes ready).
    private let subtitleProcess = Process()
    private let lock = NSLock()
    private var cancelled = false
    private var _waitingForDownload = false
    private var _fedBytes: Int64 = 0
    private var _ffmpegExited = false
    private var _servedEndlistAtSec: Double?

    // MARK: Session folders on disk

    /// Session folders of live sessions in this process. Anything else named `hls-*` in the
    /// cache is left over from a crash or kill: `stop()` never ran, so nothing deleted it.
    /// RemuxCacheEviction only budgets top-level .mp4 files, so those folders grew without
    /// limit (29 GB by 2026-12-11) until the disk filled and ffmpeg died mid-segment.
    private static let liveLock = NSLock()
    private static var liveSessionNames: Set<String> = []

    /// Deletes `hls-*` session folders that no live session owns. Safe at launch (none live).
    static let orphanIdleSec: TimeInterval = 5 * 60

    @discardableResult
    static func removeOrphanedSessionFolders(fileManager: FileManager = .default) -> Int {
        let root = RemuxCacheEviction.cacheDirectory(fileManager: fileManager)
        guard let names = try? fileManager.contentsOfDirectory(atPath: root.path) else { return 0 }
        let live = liveLock.withLock { liveSessionNames }
        var removed = 0
        for name in names where name.hasPrefix("hls-") && !live.contains(name) {
            let folder = root.appendingPathComponent(name)
            // Another LaughPlayer process (release next to dev) shares this temp folder:
            // only take folders idle for a while.
            let touched = [folder, folder.appendingPathComponent("index.m3u8")].compactMap {
                (try? fileManager.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
            }.max() ?? .distantPast
            guard Date().timeIntervalSince(touched) > orphanIdleSec else { continue }
            if (try? fileManager.removeItem(at: folder)) != nil { removed += 1 }
        }
        if removed > 0 { PlaybackTrace.emit("[DEBUG-hls] removed \(removed) orphaned session folder(s)") }
        return removed
    }

    /// Free space on the cache volume (what the OS would give a new file), nil if unknown.
    static func freeCacheBytes() -> Int64? {
        let values = try? RemuxCacheEviction.cacheDirectory().deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    var playlistURL: URL? { server.url(forFile: "index.m3u8") }

    var waitingForDownload: Bool { lock.withLock { _waitingForDownload } }
    var fedBytes: Int64 { lock.withLock { _fedBytes } }
    var ffmpegExited: Bool { lock.withLock { _ffmpegExited } }
    /// Set while the player was last handed a playlist closed with ENDLIST (download stalled):
    /// the item believes the media ends here and will not refresh. Nil while it is growing.
    var servedEndlistAtSec: Double? { lock.withLock { _servedEndlistAtSec } }

    /// AVPlayer ends an EVENT stream whose playlist stops changing (~45s+), even mid-playback.
    /// While the feeder is parked at the download edge and ffmpeg has gone quiet, serve the
    /// playlist as finished instead; the app reloads the item once more media exists.
    fileprivate func servedPlaylist(_ text: String) -> String {
        let pinned = HLSPlaylistProgress.injectingStartAtBeginning(text)
        let progress = HLSPlaylistProgress.parse(text)
        let playlistPath = directory.appendingPathComponent("index.m3u8").path
        let modified = (try? FileManager.default.attributesOfItem(atPath: playlistPath))?[.modificationDate] as? Date
        let quietSec = modified.map { Date().timeIntervalSince($0) } ?? 0
        let close = ProgressiveHLSPolicy.shouldServeEndlist(
            ended: progress.ended,
            feederWaiting: waitingForDownload,
            playlistQuietSec: quietSec,
            segmentedSec: progress.segmentedDurationSec,
            converterStopped: ffmpegExited
        )
        lock.withLock { _servedEndlistAtSec = close ? progress.segmentedDurationSec : nil }
        return close ? pinned + (pinned.hasSuffix("\n") ? "" : "\n") + "#EXT-X-ENDLIST\n" : pinned
    }

    var progress: HLSPlaylistProgress {
        let playlist = directory.appendingPathComponent("index.m3u8")
        guard let text = try? String(contentsOf: playlist, encoding: .utf8) else { return .empty }
        return HLSPlaylistProgress.parse(text)
    }

    init(sourceURL: URL, subtitleStreams: [FFmpegSubtitleStream]) {
        self.sourceURL = sourceURL
        let name = "hls-\(UUID().uuidString.prefix(8).lowercased())"
        self.sessionName = name
        Self.liveLock.withLock { _ = Self.liveSessionNames.insert(name) }
        let directory = RemuxCacheEviction.cacheDirectory().appendingPathComponent(name, isDirectory: true)
        self.directory = directory
        self.server = LocalHLSServer(root: directory, sessionName: name)
        defer {
            server.playlistTransform = { [weak self] text in
                self?.servedPlaylist(text) ?? HLSPlaylistProgress.injectingStartAtBeginning(text)
            }
        }
        self.subtitleOutputs = subtitleStreams
            .filter { FFmpegProbeParser.isTextSubtitleCodec($0.codec) }
            .map { stream in
                SubtitleOutput(
                    stream: stream,
                    fileURL: directory.appendingPathComponent(Self.subtitleFileName(for: stream))
                )
            }
    }

    /// Readable, menu-friendly sidecar name (shown in the subtitle picker).
    static func subtitleFileName(for stream: FFmpegSubtitleStream) -> String {
        var parts = [String(format: "%02d", stream.subtitleIndex + 1)]
        if let title = stream.title, !title.isEmpty { parts.append(title) }
        let raw = parts.joined(separator: " ")
        let safe = raw.map { ch -> Character in
            ch.isLetter || ch.isNumber || ch == " " || ch == "-" ? ch : "_"
        }
        return String(safe) + ".srt"
    }

    func start(ffmpegPath: String, videoArgs: [String], sourceAudioCodec: String?) throws {
        DispatchQueue.global(qos: .utility).async { Self.removeOrphanedSessionFolders() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try server.start()

        var args = [
            "-hide_banner", "-loglevel", "error",
            "-threads", "2",
            "-f", "matroska", "-i", "pipe:0",
            "-map", "0:v:0", "-map", "0:a:0?",
            "-map_chapters", "-1"
        ]
        args += videoArgs
        let audioArgs = ProgressiveHLSPolicy.audioArguments(sourceCodec: sourceAudioCodec)
        args += audioArgs
        PlaybackTrace.emit("[DEBUG-hls] audio \(sourceAudioCodec ?? "none") → \(audioArgs.joined(separator: " "))")
        args += [
            "-f", "hls",
            "-hls_time", "4",
            "-hls_list_size", "0",
            "-hls_playlist_type", "event",
            "-hls_segment_type", "fmp4",
            "-hls_flags", "independent_segments+temp_file",
            "-hls_fmp4_init_filename", "init.mp4",
            "-hls_segment_filename", directory.appendingPathComponent("seg%05d.m4s").path,
            directory.appendingPathComponent("index.m3u8").path
        ]
        process.executableURL = URL(fileURLWithPath: ffmpegPath)
        process.arguments = args
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        let sourceName = sourceURL.lastPathComponent
        process.terminationHandler = { [weak self] finished in
            let errText = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            self?.lock.withLock { self?._ffmpegExited = true }
            let tail = errText.split(separator: "\n").suffix(3).joined(separator: " | ")
            PlaybackTrace.emit(
                "[DEBUG-hls] ffmpeg exit=\(finished.terminationStatus) path=\(sourceName) err=\(tail)"
            )
        }
        try process.run()

        var subtitleWriter: FileHandle?
        if !subtitleOutputs.isEmpty {
            var subArgs = [
                "-hide_banner", "-loglevel", "error",
                "-f", "matroska", "-i", "pipe:0"
            ]
            for output in subtitleOutputs {
                subArgs += [
                    "-map", "0:s:\(output.stream.subtitleIndex)",
                    "-c:s", "srt",
                    "-flush_packets", "1",
                    "-f", "srt",
                    output.fileURL.path
                ]
            }
            subtitleProcess.executableURL = URL(fileURLWithPath: ffmpegPath)
            subtitleProcess.arguments = subArgs
            let subStdin = Pipe()
            subtitleProcess.standardInput = subStdin
            subtitleProcess.standardOutput = FileHandle.nullDevice
            subtitleProcess.standardError = FileHandle.nullDevice
            do {
                try subtitleProcess.run()
                subtitleWriter = subStdin.fileHandleForWriting
            } catch {
                PlaybackTrace.emit("[DEBUG-hls] subtitle extractor failed to start: \(error)")
            }
        }
        PlaybackTrace.emit(
            "[DEBUG-hls] session start port=\(server.port) subs=\(subtitleOutputs.count) path=\(sourceName)"
        )

        let writer = stdinPipe.fileHandleForWriting
        let thread = Thread { [weak self] in
            self?.feed(into: writer, subtitleWriter: subtitleWriter)
        }
        thread.name = "laugh.hls.feeder"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        lock.withLock { cancelled = true }
        if process.isRunning { process.terminate() }
        if subtitleProcess.isRunning { subtitleProcess.terminate() }
        server.stop()
        let directory = self.directory
        let name = sessionName
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
            try? FileManager.default.removeItem(at: directory)
            Self.liveLock.withLock { _ = Self.liveSessionNames.remove(name) }
        }
    }

    private var isCancelled: Bool { lock.withLock { cancelled } }

    private func setWaiting(_ waiting: Bool, offset: off_t) {
        let changed: Bool = lock.withLock {
            defer { _waitingForDownload = waiting }
            return _waitingForDownload != waiting
        }
        if changed {
            PlaybackTrace.emit(String(
                format: "[DEBUG-hls] %@ at byte %.1f MB",
                waiting ? "download edge — feeder waiting" : "download edge — bytes arrived, feeding",
                Double(offset) / 1_000_000
            ))
        }
    }

    private func feed(into writer: FileHandle, subtitleWriter: FileHandle?) {
        // Closing stdin lets ffmpeg finish the playlist with ENDLIST.
        defer { try? writer.close() }
        var subtitleWriter = subtitleWriter
        defer { try? subtitleWriter?.close() }
        // A dead reader must not SIGPIPE the app.
        signal(SIGPIPE, SIG_IGN)
        let fd = open(sourceURL.path, O_RDONLY)
        guard fd >= 0 else {
            PlaybackTrace.emit("[DEBUG-hls] feeder open failed path=\(sourceURL.lastPathComponent)")
            return
        }
        defer { close(fd) }

        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        var offset: off_t = 0
        var sourceComplete = !IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL)
        var lastCompletenessCheck = CFAbsoluteTimeGetCurrent()

        while !isCancelled, !ffmpegExited {
            var info = stat()
            let size: off_t = fstat(fd, &info) == 0 ? info.st_size : 0
            if offset >= size {
                if sourceComplete { break }
                setWaiting(true, offset: offset)
                Thread.sleep(forTimeInterval: 1)
                continue
            }
            let count = DownloadedByteGate.readAvailable(
                fd: fd,
                offset: offset,
                buffer: &buffer,
                checkZeroBlocks: !sourceComplete
            )
            if count <= 0 {
                setWaiting(true, offset: offset)
                Thread.sleep(forTimeInterval: 1)
                let now = CFAbsoluteTimeGetCurrent()
                if now - lastCompletenessCheck > 15 {
                    lastCompletenessCheck = now
                    sourceComplete = !IncompleteMediaProbe.looksLikeIncompleteDownload(at: sourceURL)
                }
                continue
            }
            setWaiting(false, offset: offset)
            let ok: Bool = buffer.withUnsafeBytes { raw in
                var written = 0
                while written < count {
                    let n = Darwin.write(writer.fileDescriptor, raw.baseAddress! + written, count - written)
                    if n <= 0 { return false }
                    written += n
                }
                return true
            }
            guard ok else {
                PlaybackTrace.emit(String(
                    format: "[DEBUG-hls] feeder: ffmpeg stopped reading at byte %.1f MB (errno %d)",
                    Double(offset) / 1_000_000, errno
                ))
                break
            }
            // Best effort: a dead subtitle extractor must never stall playback.
            if let subWriter = subtitleWriter {
                let subOK: Bool = buffer.withUnsafeBytes { raw in
                    var written = 0
                    while written < count {
                        let n = Darwin.write(subWriter.fileDescriptor, raw.baseAddress! + written, count - written)
                        if n <= 0 { return false }
                        written += n
                    }
                    return true
                }
                if !subOK {
                    try? subWriter.close()
                    subtitleWriter = nil
                }
            }
            offset += off_t(count)
            lock.withLock { _fedBytes = Int64(offset) }
        }
        PlaybackTrace.emit(String(
            format: "[DEBUG-hls] feeder done fed=%.1f MB complete=%@",
            Double(offset) / 1_000_000,
            sourceComplete.description
        ))
    }
}

// MARK: - Policy

/// Pure decisions for the progressive HLS stream (unit-tested).
enum ProgressiveHLSPolicy {
    /// Matroska streams from a pipe; MP4 needs its index (often at the end), so it keeps
    /// the clip pipeline.
    static func shouldStream(sourceIncomplete: Bool, pathExtension: String) -> Bool {
        sourceIncomplete && ["mkv", "webm", "mk3d"].contains(pathExtension.lowercased())
    }

    /// Attach once the resume point (+ cushion) is segmented, the stream ended, or the feeder
    /// is parked at the download edge with segments that stopped growing.
    static func readyToAttach(
        progress: HLSPlaylistProgress,
        resumeSec: Double,
        feederWaiting: Bool,
        stalledSec: Double
    ) -> Bool {
        guard progress.segmentCount > 0 else { return false }
        if progress.ended { return true }
        if progress.segmentedDurationSec >= max(8, resumeSec + 8) { return true }
        return feederWaiting && stalledSec >= 2
    }

    /// Where playback starts. A resume far past the download edge starts over; just past the
    /// edge starts a little before it so the stream can keep growing.
    static func startSec(resumeSec: Double, segmentedSec: Double, ended: Bool) -> Double {
        guard resumeSec.isFinite, resumeSec >= 3, segmentedSec > 0 else { return 0 }
        if ended { return max(0, min(resumeSec, segmentedSec - 1)) }
        if resumeSec <= segmentedSec - 6 { return resumeSec }
        if resumeSec > segmentedSec + 60 { return 0 }
        return max(0, segmentedSec - 10)
    }

    /// Seeks stay inside segmented media (a hair before the live edge while still growing).
    static func clampedSeekSec(targetSec: Double, segmentedSec: Double, ended: Bool) -> Double {
        let safeTarget = targetSec.isFinite ? targetSec : 0
        let ceiling = ended ? max(0, segmentedSec - 0.5) : max(0, segmentedSec - 3)
        return min(max(0, safeTarget), ceiling)
    }

    /// Audio for the stream. Time-to-resume scales with ffmpeg throughput, so avoid the slow
    /// native AAC encoder (~120x realtime):
    /// - AAC / AC-3: copy (~490x). Neither can carry Atmos.
    /// - Everything else → stereo AC-3 256k (~450x).
    /// E-AC-3 is never copied: E-AC-3 JOC (Atmos) makes AVPlayer build Apple's Atmos decoder,
    /// which crashed the app (ACDDPAtmosDecoder::InternalConstructor) when the stream reloaded.
    static func audioArguments(sourceCodec: String?) -> [String] {
        let normalized = (sourceCodec ?? "").lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        if normalized == "aac" || normalized == "ac3" { return ["-c:a", "copy"] }
        return ["-c:a", "ac3", "-ac", "2", "-b:a", "256k"]
    }

    /// AVPlayer gives up on an unchanged EVENT playlist after roughly 40s+. Close it well
    /// before that, but not on the short pauses of a slow/bursty download: each close means a
    /// reload (visible pause) when playback reaches that point.
    static let endlistQuietSec: Double = 15

    /// `converterStopped`: ffmpeg died before ENDLIST (e.g. disk full). The playlist can never
    /// grow again; left open, AVPlayer polls it, decides the live stream is dead and starves
    /// even with minutes of segments ahead (Fallout S01E05, 2026-12-11).
    static func shouldServeEndlist(
        ended: Bool,
        feederWaiting: Bool,
        playlistQuietSec: Double,
        segmentedSec: Double,
        converterStopped: Bool = false
    ) -> Bool {
        guard !ended, segmentedSec > 0 else { return false }
        return converterStopped || (feederWaiting && playlistQuietSec >= endlistQuietSec)
    }

    /// A dead converter leaves a finite playlist; start a fresh session shortly before
    /// playback reaches its end so the rest of the (still downloading) file keeps coming.
    static func shouldRestartConverter(
        converterStopped: Bool,
        ended: Bool,
        playbackSec: Double,
        segmentedSec: Double
    ) -> Bool {
        converterStopped && !ended && playbackSec >= segmentedSec - 12
    }

    /// Below this much free space a restarted converter would fail again the same way.
    static let minimumFreeBytesForRestart: Int64 = 3 * 1024 * 1024 * 1024

    enum EdgeAction: Equatable { case none, hold, reload }

    /// What to do as playback nears the end of what the player can currently see.
    /// `servedEndSec`: the item was handed an ENDLIST playlist ending there.
    static func edgeAction(
        playbackSec: Double,
        segmentedSec: Double,
        servedEndSec: Double?,
        ended: Bool,
        feederWaiting: Bool
    ) -> EdgeAction {
        guard !ended, segmentedSec > 0 else { return .none }
        let playerEnd = servedEndSec.map { min($0, segmentedSec) } ?? segmentedSec
        guard playbackSec >= playerEnd - 1.5 else { return .none }
        if servedEndSec != nil, segmentedSec >= playbackSec + resumeCushionSec { return .reload }
        if servedEndSec != nil || feederWaiting { return .hold }
        return .none
    }

    /// New media needed past an edge hold before resuming (avoids hold/resume flapping).
    static let resumeCushionSec: Double = 8

    static func canResumeFromEdgeHold(holdSec: Double, segmentedSec: Double, ended: Bool) -> Bool {
        ended || segmentedSec >= holdSec + resumeCushionSec
    }

    /// Media clock moved far more than wall time allows without a seek. Compares against
    /// real elapsed time: the sampling timer can be delayed (menus, busy main thread) and
    /// normal playback over that gap is not a jump.
    static func isSpontaneousJump(fromSec: Double, toSec: Double, wallElapsedSec: Double) -> Bool {
        (toSec - fromSec) - max(0, wallElapsedSec) > 6
    }

    /// Playback caught up with the segmented edge while the feeder waits for the torrent.
    static func isWaitingAtDownloadEdge(
        playbackSec: Double,
        segmentedSec: Double,
        ended: Bool,
        feederWaiting: Bool
    ) -> Bool {
        !ended && feederWaiting && playbackSec >= segmentedSec - 2
    }
}
