import AppKit
import AVFoundation
import CoreMedia

/// NativeDemuxEngine (ADR 0007, docs/plans/native-playback-engine.md): libavformat demux,
/// compressed samples into AVSampleBufferDisplayLayer / AVSampleBufferAudioRenderer, one
/// AVSampleBufferRenderSynchronizer clock. Opens and seeks any size of Matroska in
/// milliseconds with the original video and audio bitstreams; no remux, no temp files.
@available(macOS 14.4, *)
final class NativeDemuxPlayer: AlternatePlaybackBackend, @unchecked Sendable {
    var onTimeUpdate: ((Double, Double) -> Void)?
    var onPauseChanged: ((Bool) -> Void)?
    var onPlaybackEnded: (() -> Void)?
    var onReady: (() -> Void)?
    /// When true, sample Apple frame metrics ~4 Hz for the DevLaughPlayer HUD.
    var liveStatsEnabled = false
    private(set) var latestLiveSnapshot: DevPlaybackSnapshot?

    let backendName = "native"
    let supportsPlaybackEQ = false

    // MARK: Route check

    enum Verdict: Equatable {
        case playable
        case unsupported(String)
    }

    /// Fast open (~30 ms) deciding whether this engine can play `url` with original audio.
    static func verdict(for url: URL) -> Verdict {
        guard NativeDemuxRuntime.isAvailable else { return .unsupported("libav unavailable") }
        let demux: NativeDemuxer
        do { demux = try NativeDemuxer(path: url.path) } catch { return .unsupported("open: \(error.localizedDescription)") }
        guard let video = demux.streams.first(where: \.isVideo) else { return .unsupported("no video") }
        guard video.isPlayableVideo else { return .unsupported("video \(video.codec)") }
        if let audio = NativeDemuxTrackChoice.audio(demux.streams), !audio.isPassthroughAudio {
            return .unsupported("audio \(audio.codec) needs decode")
        }
        // No bitmap subtitle renderer yet: keep PGS/VobSub/DVB files on the route that shows them.
        if let bitmap = demux.streams.first(where: { $0.isSubtitle && !$0.isTextSubtitle }) {
            return .unsupported("bitmap subtitles \(bitmap.codec)")
        }
        return .playable
    }

    // MARK: State (guarded by `lock` unless noted)

    private let lock = NSLock()
    private var demux: NativeDemuxer?
    private var pump: NativePacketPump?
    private var videoStream: NativeDemuxStream?
    private var videoFormat: CMVideoFormatDescription?
    private var audioStream: NativeDemuxStream?
    private var audioFormat: CMAudioFormatDescription?
    private var durationValue = 0.0
    private var terminated = false

    private var wantsPlay = false
    private var rate: Float = 1
    private var positioned = false
    private var pendingStart = false
    private var ended = false
    private var target = 0.0
    private var audioEnqueuedEnd = -Double.infinity
    private var displayableEnqueued = false
    private var lastVideoEnd = 0.0
    private var seekWall = 0.0
    /// feedQueue-only continuous AAC PTS (N×1024/sampleRate). Container 1 ms tb gaps crackle.
    /// Video stays on container PTS — shifting picture by audio drift caused visible judder
    /// (CoreMedia on-glass 8.3 ms instead of 41.7 ms) even when Apple's dropped= looked flat.
    private var audioOutputPTS: CMTime?
    private var audioOutputTimescale: CMTimeScale = 48_000
    private var audioOutputFramesPerPacket: CMTimeValue = 1024
    /// samplePTS − containerPTS (seconds). Logged only; not applied to video.
    private var audioClockDriftSec = 0.0
    private var audioPacketsEnqueued = 0

    private var embeddedCues: [Int: [SidecarSubtitleCue]] = [:]
    private var embeddedCueKeys: [Int: Set<Int64>] = [:]
    private var cueVersion = 0
    private var externalSubs: [(id: Int, url: URL, cues: [SidecarSubtitleCue])] = []
    private var primarySubID: Int?
    private var secondarySubID: Int?

    // MARK: Main-thread objects

    private let displayView = NSView()
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var video: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }
    private let audio = AVSampleBufferAudioRenderer()
    private let sync = AVSampleBufferRenderSynchronizer()
    private var audioAttached = false
    private var primaryOverlay: NativeSubtitleOverlay?
    private var secondaryOverlay: NativeSubtitleOverlay?
    private var appliedCueVersion = (primary: -1, secondary: -1)
    private var tickTimer: Timer?
    private var tickCount = 0
    private var reportedAudioFailure = false
    private var videoDecodeFailures = 0
    private var flushRequests = 0
    private var observers: [NSObjectProtocol] = []
    private var mediaName = ""
    private var lastMetricFrames = 0
    private var lastMetricDropped = 0
    private var lastMetricCorrupted = 0
    private var lastMetricWall = 0.0
    private var lastFPS = 0.0

    private let feedQueue = DispatchQueue(label: "laugh.native.feed", qos: .userInteractive)
    /// Serial cue parse off the demux thread — Fallout ships ~37 text tracks; sync storeCue
    /// there stalled HEVC reads and showed up as climbing dropped frames.
    private let subtitleQueue = DispatchQueue(label: "laugh.native.subs", qos: .utility)

    init() {
        audio.audioTimePitchAlgorithm = .spectral
        // Plain downmix, like other players. With head-tracked spatial audio on 5.1, every
        // renderer start/flush flips AirPods' "spatial video" latency mode; on 2026-12-12 that
        // put bluetoothd into a timestamp-wrap loop (crackling) that lasted while we played.
        // The decoded samples are unchanged — this only skips the HRTF/head-tracking render.
        audio.allowedAudioSpatializationFormats = []
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    private func onMain(_ body: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }

    // MARK: Lifecycle

    var isRunning: Bool { locked { demux != nil && !terminated } }
    var isPaused: Bool { locked { !wantsPlay } }

    func load(url: URL, hostView: MpvRenderHostView, completion: @escaping @MainActor (MpvPlaybackController.LoadResult) -> Void) {
        let started = CFAbsoluteTimeGetCurrent()
        locked {
            terminated = false
            mediaName = url.lastPathComponent
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let result: Result<(NativeDemuxer, NativeDemuxStream, CMVideoFormatDescription), Error> = Result {
                let demux = try NativeDemuxer(path: url.path)
                guard let video = demux.streams.first(where: \.isPlayableVideo),
                      let format = NativeDemuxFormats.video(video) else {
                    throw NSError(domain: "NativeDemux", code: 3, userInfo: [NSLocalizedDescriptionKey: "unsupported video"])
                }
                return (demux, video, format)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .failure(let error):
                        completion(.failed(error.localizedDescription))
                    case .success(let (demux, videoInfo, format)):
                        guard !self.locked({ self.terminated }) else { return }
                        self.start(demux: demux, videoInfo: videoInfo, format: format, hostView: hostView)
                        PlaybackTrace.emit(String(
                            format: "[DEBUG-native] opened in %.0f ms: %@ | audio %@ | duration %.1fs",
                            (CFAbsoluteTimeGetCurrent() - started) * 1000,
                            videoInfo.summary,
                            self.locked { self.audioStream?.summary } ?? "none",
                            demux.durationSec
                        ))
                        completion(.success)
                        self.onReady?()
                    }
                }
            }
        }
    }

    @MainActor
    private func start(demux: NativeDemuxer, videoInfo: NativeDemuxStream, format: CMVideoFormatDescription, hostView: NSView) {
        let audioChoice = NativeDemuxTrackChoice.audio(demux.streams).flatMap { $0.isPassthroughAudio ? $0 : nil }
        let audioFmt = audioChoice.flatMap(NativeDemuxFormats.audio)
        let textSubs = demux.streams.filter(\.isTextSubtitle)
        let forced = textSubs.first { $0.isForced && $0.language == audioChoice?.language }
        // Only demux selected/forced text tracks. Fallout ships ~37 SRTs; parsing all of them
        // on the demux path correlated with a drop drip after ~10 min of clean playback.
        let preferredCodes = NativeDemuxTrackChoice.preferredLanguageCodes
        let preferredSub = textSubs.first(where: { preferredCodes.contains($0.language) && !$0.isForced })
            ?? textSubs.first(where: { preferredCodes.contains($0.language) })
        var initialSubIndices = Set<Int>()
        if let forced { initialSubIndices.insert(forced.index) }
        if let preferredSub { initialSubIndices.insert(preferredSub.index) }
        let pump = NativePacketPump(
            demux: demux,
            videoIndex: videoInfo.index,
            audioIndex: audioFmt == nil ? nil : audioChoice?.index,
            subtitleIndices: initialSubIndices
        )
        locked {
            self.demux = demux
            self.pump = pump
            videoStream = videoInfo
            videoFormat = format
            audioStream = audioFmt == nil ? nil : audioChoice
            audioFormat = audioFmt
            durationValue = demux.durationSec
            wantsPlay = false
            positioned = false
            pendingStart = false
            ended = false
            embeddedCues = [:]
            embeddedCueKeys = [:]
            externalSubs = []
            primarySubID = forced?.index ?? preferredSub?.index
            secondarySubID = nil
            cueVersion += 1
        }
        if let audioChoice {
            audioOutputTimescale = CMTimeScale(max(1, audioChoice.raw.sample_rate))
            audioOutputFramesPerPacket = CMTimeValue(NativeDemuxFormats.audioFramesPerPacket(audioChoice))
        }
        audioOutputPTS = nil
        locked {
            audioClockDriftSec = 0
            audioPacketsEnqueued = 0
        }

        displayView.wantsLayer = true
        displayView.layer?.backgroundColor = NSColor.black.cgColor
        displayView.frame = hostView.bounds
        displayView.autoresizingMask = [.width, .height]
        displayLayer.frame = displayView.bounds
        displayLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        displayLayer.videoGravity = .resizeAspect
        if #available(macOS 26.0, *) { displayLayer.preferredDynamicRange = .high }
        if displayLayer.superlayer !== displayView.layer { displayView.layer?.addSublayer(displayLayer) }
        hostView.addSubview(displayView, positioned: .above, relativeTo: nil)

        let primary = NativeSubtitleOverlay()
        let secondary = NativeSubtitleOverlay(anchorsToTop: true)
        primary.install(in: hostView)
        secondary.install(in: hostView)
        primaryOverlay = primary
        secondaryOverlay = secondary
        appliedCueVersion = (-1, -1)

        videoDecodeFailures = 0
        flushRequests = 0
        lastMetricFrames = 0
        lastMetricDropped = 0
        lastMetricCorrupted = 0
        lastMetricWall = 0
        lastFPS = 0
        latestLiveSnapshot = nil
        sync.setRate(0, time: .zero)
        sync.addRenderer(video)
        audioAttached = audioFmt != nil
        if audioAttached { sync.addRenderer(audio) }

        observers.append(NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: video, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.videoDecodeFailures += 1
                let error = note.userInfo?[AVSampleBufferVideoRenderer.didFailToDecodeNotificationErrorKey]
                PlaybackTrace.emit("[DEBUG-native] video decode failed: \(String(describing: error))")
                self.logPerformance(note: "decode failed: \(String(describing: error))", forcePersist: true)
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification, object: video, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.video.requiresFlushToResumeDecoding else { return }
                self.flushRequests += 1
                PlaybackTrace.emit("[DEBUG-native] decoder requires flush; re-seeking")
                self.logPerformance(note: "decoder flush", forcePersist: true)
                self.startSeek(self.currentTimeSec())
            }
        })

        pump.onData = { [weak self] in self?.feedQueue.async { self?.feed() } }
        pump.onSubtitle = { [weak self] packet in
            guard let self else { return }
            self.subtitleQueue.async { self.storeCue(packet) }
        }
        video.requestMediaDataWhenReady(on: feedQueue) { [weak self] in self?.feed() }
        audio.requestMediaDataWhenReady(on: feedQueue) { [weak self] in self?.feed() }
        pump.start()

        tickTimer?.invalidate()
        let timer = Timer(timeInterval: 0.015, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    func terminate() {
        let pump: NativePacketPump? = locked {
            terminated = true
            let p = self.pump
            self.pump = nil
            demux = nil
            wantsPlay = false
            return p
        }
        pump?.stop()
        onMain { [self] in
            tickTimer?.invalidate()
            tickTimer = nil
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            sync.rate = 0
            video.stopRequestingMediaData()
            audio.stopRequestingMediaData()
            video.flush(removingDisplayedImage: true, completionHandler: nil)
            audio.flush()
            for renderer in sync.renderers {
                sync.removeRenderer(renderer, at: .zero, completionHandler: nil)
            }
            audioAttached = false
            reportedAudioFailure = false
            primaryOverlay?.detach()
            secondaryOverlay?.detach()
            primaryOverlay = nil
            secondaryOverlay = nil
            displayView.removeFromSuperview()
        }
    }

    // MARK: Feeding (feedQueue)

    private func feed() {
        guard let pump = locked({ self.pump }) else { return }
        let (vs, vfd, target) = locked { (videoStream, videoFormat, self.target) }
        guard let vs, let vfd else { return }

        // Video first — keep the HEVC queue fed; audio is budget-capped below.
        while video.isReadyForMoreMediaData, let p = pump.popVideo() {
            guard let pts = p.pts else { continue }
            let start = vs.seconds(pts)
            let half = vs.seconds(max(p.duration, 1)) / 2
            let hidden = start + half < target
            guard let sb = NativeDemuxFormats.videoSample(p, vs, vfd, hidden: hidden) else { continue }
            video.enqueue(sb)
            let end = start + vs.seconds(max(p.duration, 0))
            locked {
                if !hidden { displayableEnqueued = true }
                lastVideoEnd = max(lastVideoEnd, end)
            }
        }

        let (aStream, afd) = locked { (audioStream, audioFormat) }
        guard let aStream, let afd else { return }
        var audioBudget = 32
        while audioBudget > 0, audio.isReadyForMoreMediaData, let p = pump.popAudio() {
            audioBudget -= 1
            guard let containerPTS = p.pts, p.stream == aStream.index else { continue }
            let containerEnd = aStream.seconds(containerPTS + max(p.duration, 0))
            if containerEnd <= target { continue }
            let containerSec = aStream.seconds(containerPTS)
            if audioOutputPTS == nil {
                let containerSamples = Int64((containerSec * Double(audioOutputTimescale)).rounded())
                audioOutputPTS = CMTime(value: max(0, containerSamples), timescale: audioOutputTimescale)
            }
            guard var pts = audioOutputPTS else { continue }
            guard let sb = NativeDemuxFormats.audioSample(p, afd, presentationTime: pts) else { continue }
            audio.enqueue(sb)
            let drift = CMTimeGetSeconds(pts) - containerSec
            pts = pts + CMTime(value: audioOutputFramesPerPacket, timescale: audioOutputTimescale)
            audioOutputPTS = pts
            locked {
                audioClockDriftSec = drift
                audioPacketsEnqueued += 1
                audioEnqueuedEnd = max(audioEnqueuedEnd, CMTimeGetSeconds(pts))
            }
        }
    }

    /// Pump thread: keep every text cue read so track switches show cues immediately.
    private func storeCue(_ p: NativeDemuxPacket) {
        guard let pts = p.pts else { return }
        lock.lock(); defer { lock.unlock() }
        guard let stream = demux?.streams.first(where: { $0.index == p.stream }) else { return }
        if embeddedCueKeys[p.stream, default: []].contains(pts) { return }
        let text = NativeDemuxSubtitleText.text(from: p.data, codec: stream.codec)
        guard !text.isEmpty else { return }
        let start = stream.seconds(pts)
        let end = start + (p.duration > 0 ? stream.seconds(p.duration) : 4)
        embeddedCueKeys[p.stream, default: []].insert(pts)
        var cues = embeddedCues[p.stream, default: []]
        let cue = SidecarSubtitleCue(startSec: start, endSec: end, text: text)
        if let last = cues.last, last.startSec > start {
            let at = cues.firstIndex { $0.startSec > start } ?? cues.count
            cues.insert(cue, at: at)
        } else {
            cues.append(cue)
        }
        embeddedCues[p.stream] = cues
        cueVersion += 1
    }

    // MARK: Transport

    func play() {
        onMain { [self] in
            let (needsSeek, wasEnded, pending) = locked { () -> (Bool, Bool, Bool) in
                wantsPlay = true
                return (!positioned, ended, pendingStart)
            }
            if needsSeek || wasEnded {
                // A new file starts at 0 unless the controller seeked first (resume).
                startSeek(wasEnded ? 0 : (needsSeek ? 0 : currentTimeSec()))
            } else if !pending {
                sync.setRate(locked { rate }, time: sync.currentTime())
            }
            onPauseChanged?(false)
        }
    }

    func pause() {
        onMain { [self] in
            locked { wantsPlay = false }
            sync.rate = 0
            onPauseChanged?(true)
        }
    }

    func seek(to seconds: Double, exact: Bool) {
        onMain { [self] in startSeek(seconds) }
    }

    @MainActor
    private func startSeek(_ seconds: Double) {
        guard let pump = locked({ self.pump }) else { return }
        let duration = locked { durationValue }
        let t = max(0, min(seconds.isFinite ? seconds : 0, duration > 1 ? duration - 0.25 : seconds))
        locked {
            positioned = true
            ended = false
            pendingStart = true
            target = t
            seekWall = CFAbsoluteTimeGetCurrent()
        }
        sync.setRate(0, time: CMTime(seconds: t, preferredTimescale: 90_000))
        feedQueue.sync {
            pump.seek(t)
            video.flush()
            audio.flush()
            audioOutputPTS = nil
            locked {
                audioClockDriftSec = 0
                audioPacketsEnqueued = 0
                audioEnqueuedEnd = -.infinity
                displayableEnqueued = false
                lastVideoEnd = t
            }
        }
    }

    func setSpeed(_ rate: Float) {
        onMain { [self] in
            let playing = locked { () -> Bool in
                self.rate = rate
                return wantsPlay && !pendingStart
            }
            if playing { sync.rate = rate }
        }
    }

    func setVolume(_ linear0to1: Float) {
        onMain { [self] in
            audio.volume = max(0, min(1, linear0to1))
            audio.isMuted = linear0to1 < 0.01
        }
    }

    func currentTimeSec() -> Double {
        let (pending, target, duration, positioned) = locked { (pendingStart, self.target, durationValue, self.positioned) }
        // The synchronizer outlives files; until this file is positioned its clock is the previous file's.
        if !positioned { return 0 }
        if pending { return target }
        let t = CMTimeGetSeconds(sync.currentTime())
        guard t.isFinite else { return target }
        return max(0, duration > 0 ? min(t, duration) : t)
    }

    func durationSec() -> Double { locked { durationValue } }

    func videoCodecTag() -> String? {
        locked { videoStream.map { $0.codec == "hevc" ? "hvc1" : "avc1" } }
    }

    func requestRenderRefresh() {}

    // MARK: Validation probe (read-only; used by NativeEngineValidationHarness)

    struct Probe {
        var audioStreamIndex: Int?
        var audioStatus: String
        var audioError: String?
        var videoDecodeFailures: Int
        var flushRequests: Int
        var displayedFrame: CVPixelBuffer?
        var primarySubtitleID: Int?
        var primaryText: String
    }

    @MainActor
    func validationProbe() -> Probe {
        let status: String
        switch audio.status {
        case .rendering: status = "rendering"
        case .failed: status = "failed"
        default: status = "unknown"
        }
        return Probe(
            audioStreamIndex: locked { audioStream?.index },
            audioStatus: audioAttached ? status : "detached",
            audioError: audio.error.map { String(describing: $0) },
            videoDecodeFailures: videoDecodeFailures,
            flushRequests: flushRequests,
            displayedFrame: video.displayedPixelBuffer(),
            primarySubtitleID: locked { primarySubID },
            primaryText: primaryOverlay?.displayedText ?? ""
        )
    }

    /// First primary-track cue starting after `t` among the cues read so far.
    func validationNextCueStart(after t: Double) -> Double? {
        locked {
            guard let id = primarySubID, let cues = cuesLocked(id) else { return nil }
            return cues.first { $0.startSec > t }?.startSec
        }
    }

    @MainActor
    func validationFrameMetrics() async -> (total: Int, dropped: Int, corrupted: Int)? {
        await withCheckedContinuation { continuation in
            video.loadVideoPerformanceMetrics { metrics in
                continuation.resume(returning: metrics.map {
                    ($0.totalNumberOfFrames, $0.numberOfDroppedFrames, $0.numberOfCorruptedFrames)
                })
            }
        }
    }

    // MARK: Main tick: start after seek, end of file, subtitles, time updates

    @MainActor
    private func tick() {
        tickCount += 1
        let state = locked {
            (self.pendingStart, self.displayableEnqueued, self.audioEnqueuedEnd, self.target, self.wantsPlay,
             self.rate, self.audioFormat != nil, self.seekWall, self.ended, self.lastVideoEnd)
        }
        let (pending, displayable, audioEnd, target, playWanted, rate, hasAudio, seekWall, isEnded, videoEnd) = state
        let pumpEOF = locked { pump }?.isDrained ?? false
        if pending {
            let audioReady = !hasAudio || audioEnd >= target + 0.2 || pumpEOF
            let waited = CFAbsoluteTimeGetCurrent() - seekWall
            if (displayable && audioReady) || waited > 3 {
                locked { pendingStart = false }
                sync.setRate(playWanted ? rate : 0, time: CMTime(seconds: target, preferredTimescale: 90_000))
                PlaybackTrace.emit(String(
                    format: "[DEBUG-native] ready at %.2fs in %.0f ms%@",
                    target, waited * 1000, waited > 3 ? " (timeout)" : ""
                ))
            }
        } else if pumpEOF, !isEnded, playWanted, currentTimeSec() >= videoEnd - 0.08 {
            locked {
                ended = true
                wantsPlay = false
            }
            sync.rate = 0
            PlaybackTrace.emit("[DEBUG-native] end of file")
            onPauseChanged?(true)
            onPlaybackEnded?()
        }
        if tickCount % 4 == 0 { updateSubtitles() }
        if tickCount % 16 == 0 { onTimeUpdate?(currentTimeSec(), durationSec()) }
        // Default ~30s (2000×15ms). HUD ~4 Hz. LAUGH_NATIVE_AV_TRACE=1 → ~2s.
        let trace = ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_TRACE"] == "1"
        let perfEvery = liveStatsEnabled ? 16 : (trace ? 133 : 2000)
        if tickCount % perfEvery == 0 { logPerformance() }
        if tickCount % 64 == 0, audio.status == .failed, !reportedAudioFailure {
            reportedAudioFailure = true
            PlaybackTrace.emit("[DEBUG-native] audio renderer failed: \(String(describing: audio.error))")
            logPerformance(note: "audio renderer failed", forcePersist: true)
        }
    }

    @MainActor
    private func logPerformance(note: String? = nil, forcePersist: Bool = false) {
        let (driftMs, audioPackets, name) = locked {
            (audioClockDriftSec * 1000, audioPacketsEnqueued, mediaName)
        }
        let depths = locked { pump?.queueDepths() } ?? (video: -1, audio: -1)
        let audioStatus: String
        switch audio.status {
        case .rendering: audioStatus = "rendering"
        case .failed: audioStatus = "failed"
        default: audioStatus = "unknown"
        }
        let time = currentTimeSec()
        let decodeFailures = videoDecodeFailures
        let flushes = flushRequests
        let trace = ProcessInfo.processInfo.environment["LAUGH_NATIVE_AV_TRACE"] == "1"
        video.loadVideoPerformanceMetrics { [weak self] metrics in
            guard let self else { return }
            let frames = metrics?.totalNumberOfFrames ?? self.lastMetricFrames
            let dropped = metrics?.numberOfDroppedFrames ?? self.lastMetricDropped
            let corrupted = metrics?.numberOfCorruptedFrames ?? self.lastMetricCorrupted
            let wall = CFAbsoluteTimeGetCurrent()
            if self.lastMetricWall > 0, frames >= self.lastMetricFrames {
                let dt = wall - self.lastMetricWall
                let df = frames - self.lastMetricFrames
                if dt > 0.05, df >= 0 {
                    self.lastFPS = Double(df) / dt
                }
            }
            let droppedDelta = max(0, dropped - self.lastMetricDropped)
            self.lastMetricFrames = frames
            self.lastMetricDropped = dropped
            self.lastMetricCorrupted = corrupted
            self.lastMetricWall = wall
            let iso = ISO8601DateFormatter().string(from: Date())
            var snap = DevPlaybackSnapshot(
                wallISO: iso,
                backend: self.backendName,
                file: name,
                timeSec: time,
                fps: self.lastFPS,
                frames: frames,
                dropped: dropped,
                droppedDelta: droppedDelta,
                corrupted: corrupted,
                audio: audioStatus,
                audioDriftMs: driftMs,
                videoQueue: depths.video,
                audioQueue: depths.audio,
                decodeFailures: decodeFailures,
                flushRequests: flushes,
                stalls: 0,
                note: note
            )
            if LaughDevRuntime.isDevApp {
                snap.applyCoreMedia(DevCoreMediaSampler.latest)
            }
            self.latestLiveSnapshot = snap
            let shouldTrace = trace || note != nil || droppedDelta > 0 || audioStatus == "failed" || snap.cmDropped > 0 || snap.cmLate > 0
            if shouldTrace {
                PlaybackTrace.emit(
                    "[DEBUG-native] frames=\(frames) dropped=\(dropped) corrupted=\(corrupted) audioDriftMs=\(String(format: "%.1f", driftMs)) audioPkts=\(audioPackets) vQ=\(depths.video) aQ=\(depths.audio) audio=\(audioStatus)"
                )
            }
            if LaughDevRuntime.isDevApp {
                DevPlaybackStatsJournal.record(snap, forcePersist: forcePersist)
            }
            if audioStatus == "failed", !self.reportedAudioFailure {
                self.reportedAudioFailure = true
                PlaybackTrace.emit("[DEBUG-native] audio renderer failed: \(String(describing: self.audio.error))")
            }
        }
    }

    @MainActor
    private func updateSubtitles() {
        let now = currentTimeSec()
        let store = SettingsStore.shared
        for secondary in [false, true] {
            guard let overlay = secondary ? secondaryOverlay : primaryOverlay else { continue }
            let (cues, version) = locked { () -> ([SidecarSubtitleCue]?, Int) in
                let id = secondary ? secondarySubID : primarySubID
                return (id.map(cuesLocked) ?? nil, cueVersion)
            }
            let applied = secondary ? appliedCueVersion.secondary : appliedCueVersion.primary
            if version != applied {
                overlay.setCues(cues ?? [])
                if secondary { appliedCueVersion.secondary = version } else { appliedCueVersion.primary = version }
            }
            overlay.updateSidecar(at: now, enabled: cues != nil, store: store)
        }
    }

    private func cuesLocked(_ id: Int) -> [SidecarSubtitleCue]? {
        if let external = externalSubs.first(where: { $0.id == id }) { return external.cues }
        return embeddedCues[id] ?? (demux?.streams.contains { $0.index == id && $0.isTextSubtitle } == true ? [] : nil)
    }

    // MARK: Audio tracks

    func audioTracks() -> [AudioTrackInfo] {
        let streams = locked { demux?.streams ?? [] }
        return streams.filter { $0.isAudio && $0.isPassthroughAudio }.enumerated().map { offset, s in
            AudioTrackInfo(
                backendID: .mpv(trackID: s.index),
                displayIndex: offset + 1,
                language: s.language.isEmpty ? nil : s.language,
                channelCount: Int(s.raw.channels),
                codec: s.codec,
                bitrateKbps: s.raw.bit_rate > 0 ? Int(s.raw.bit_rate / 1000) : nil
            )
        }
    }

    func selectedAudioTrackID() -> Int? { locked { audioStream?.index } }

    func setAudioTrackID(_ trackID: Int) -> Bool {
        guard let stream = locked({ demux?.streams.first { $0.index == trackID && $0.isPassthroughAudio } }),
              let format = NativeDemuxFormats.audio(stream) else { return false }
        onMain { [self] in switchAudio(to: (stream, format)) }
        return true
    }

    func disableAudioTrack() -> Bool {
        onMain { [self] in switchAudio(to: nil) }
        return true
    }

    func isAudioTrackDisabled() -> Bool { locked { audioFormat == nil } }

    @MainActor
    private func switchAudio(to choice: (NativeDemuxStream, CMAudioFormatDescription)?) {
        let resumeAt = currentTimeSec()
        locked {
            audioStream = choice?.0
            audioFormat = choice?.1
        }
        locked { pump }?.setAudioIndex(choice?.0.index)
        if choice == nil, audioAttached {
            sync.removeRenderer(audio, at: sync.currentTime(), completionHandler: nil)
            audioAttached = false
        } else if choice != nil, !audioAttached {
            sync.addRenderer(audio)
            audioAttached = true
        }
        PlaybackTrace.emit("[DEBUG-native] audio → \(choice?.0.summary ?? "off")")
        startSeek(resumeAt)
    }

    func applyPlaybackEQ(gains: [Float]) {}
    func clearPlaybackEQ() {}

    // MARK: Subtitle tracks

    private static let externalIDBase = 100_000

    func subtitleTracks() -> [SubtitleTrackInfo] {
        let (streams, externals) = locked { (demux?.streams ?? [], externalSubs) }
        var tracks = streams.filter(\.isTextSubtitle).map { s in
            SubtitleTrackInfo(
                backendID: .mpv(trackID: s.index),
                displayIndex: 0,
                language: s.language.isEmpty ? nil : s.language,
                title: s.title.isEmpty ? (s.isForced ? "Forced" : nil) : s.title,
                codec: s.codec
            )
        }
        tracks += externals.map { sub in
            SubtitleTrackInfo(
                backendID: .externalMpv(trackID: sub.id, path: sub.url.path),
                displayIndex: 0,
                language: nil,
                title: sub.url.deletingPathExtension().lastPathComponent,
                codec: sub.url.pathExtension.lowercased()
            )
        }
        return tracks.enumerated().map { offset, t in
            SubtitleTrackInfo(backendID: t.backendID, displayIndex: offset + 1, language: t.language, title: t.title, codec: t.codec)
        }
    }

    func selectedSubtitleTrackID(secondary: Bool) -> Int? {
        locked { secondary ? secondarySubID : primarySubID }
    }

    func setSubtitleTrackID(_ trackID: Int, secondary: Bool) -> Bool {
        let (ok, needsSeek) = locked { () -> (Bool, Bool) in
            let embedded = trackID < Self.externalIDBase
            if embedded {
                // Enable demux for this track if it was skipped at open (we only preload preferred).
                var indices = Set<Int>()
                if let p = primarySubID, p < Self.externalIDBase { indices.insert(p) }
                if let s = secondarySubID, s < Self.externalIDBase { indices.insert(s) }
                indices.insert(trackID)
                pump?.setSubtitleIndices(indices)
            }
            let hasCues = cuesLocked(trackID) != nil
            if !hasCues, !embedded { return (false, false) }
            if secondary { secondarySubID = trackID } else { primarySubID = trackID }
            cueVersion += 1
            return (true, embedded && !hasCues)
        }
        if needsSeek {
            onMain { [self] in startSeek(currentTimeSec()) }
        }
        return ok
    }

    func disableSubtitleTrack(secondary: Bool) -> Bool {
        locked {
            if secondary { secondarySubID = nil } else { primarySubID = nil }
            cueVersion += 1
        }
        return true
    }

    func isSubtitleTrackDisabled(secondary: Bool) -> Bool {
        locked { (secondary ? secondarySubID : primarySubID) == nil }
    }

    func addExternalSubtitle(url: URL, select: Bool) -> Bool {
        let cues = SidecarSubtitleLoader.load(from: url)
        guard !cues.isEmpty else { return false }
        locked {
            let id: Int
            if let existing = externalSubs.firstIndex(where: { $0.url == url }) {
                id = externalSubs[existing].id
            } else {
                id = Self.externalIDBase + externalSubs.count
                externalSubs.append((id, url, cues))
            }
            if select { primarySubID = id }
            cueVersion += 1
        }
        return true
    }

    func prepareSubtitleTracks(companionURLs: [URL]) {
        for (offset, url) in companionURLs.enumerated() {
            _ = addExternalSubtitle(url: url, select: offset == 0)
        }
    }

    func applySubtitleAppearance(from store: SettingsStore, refreshTrack: Bool) async {
        await MainActor.run {
            primaryOverlay?.refreshAppearance(from: store)
            secondaryOverlay?.refreshAppearance(from: store)
        }
    }
}

/// Demux thread: fills bounded video/audio queues ahead of the renderers and hands text
/// subtitle packets straight to the cue store. A generation guards against stale packets
/// read across a seek.
final class NativePacketPump: @unchecked Sendable {
    private let demux: NativeDemuxer
    private let cond = NSCondition()
    private var videoQ: [NativeDemuxPacket] = []
    private var audioQ: [NativeDemuxPacket] = []
    private var eof = false
    private var generation = 0
    private var pendingSeek: Double?
    private var stopped = false
    private let videoIndex: Int
    private var audioIndex: Int?
    private var subtitleIndices: Set<Int>
    private let maxVideo = 240
    /// Keep audio shallow vs video so a continuously-fed AAC renderer cannot freeze demux.
    private let maxAudio = 240

    var onData: (() -> Void)?
    var onSubtitle: ((NativeDemuxPacket) -> Void)?

    init(demux: NativeDemuxer, videoIndex: Int, audioIndex: Int?, subtitleIndices: Set<Int>) {
        self.demux = demux
        self.videoIndex = videoIndex
        self.audioIndex = audioIndex
        self.subtitleIndices = subtitleIndices
    }

    func setSubtitleIndices(_ indices: Set<Int>) {
        cond.lock(); subtitleIndices = indices; cond.signal(); cond.unlock()
    }

    func start() {
        let thread = Thread { [self] in loop() }
        thread.name = "laugh.native.demux"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func stop() {
        cond.lock(); stopped = true; cond.signal(); cond.unlock()
    }

    /// End of file reached and every queued packet handed to the renderers.
    var isDrained: Bool {
        cond.lock(); defer { cond.unlock() }
        return eof && videoQ.isEmpty && audioQ.isEmpty
    }

    private func loop() {
        while true {
            cond.lock()
            // Stall only when every active queue is full — never block HEVC on a full AAC queue.
            while !stopped, pendingSeek == nil,
                  eof || (videoQ.count >= maxVideo && (audioIndex == nil || audioQ.count >= maxAudio)) {
                cond.wait()
            }
            if stopped { cond.unlock(); return }
            if let seconds = pendingSeek {
                pendingSeek = nil
                eof = false
                cond.unlock()
                demux.seek(seconds)
                continue
            }
            let readGeneration = generation
            cond.unlock()
            let packet = demux.read()
            cond.lock()
            var subtitle: NativeDemuxPacket?
            var enqueuedAV = false
            if readGeneration == generation {
                if let packet {
                    if packet.stream == videoIndex {
                        while !stopped, pendingSeek == nil, generation == readGeneration,
                              videoQ.count >= maxVideo {
                            cond.wait()
                        }
                        if !stopped, pendingSeek == nil, generation == readGeneration {
                            videoQ.append(packet)
                            enqueuedAV = true
                        }
                    } else if packet.stream == audioIndex {
                        while !stopped, pendingSeek == nil, generation == readGeneration,
                              audioQ.count >= maxAudio {
                            cond.wait()
                        }
                        if !stopped, pendingSeek == nil, generation == readGeneration {
                            audioQ.append(packet)
                            enqueuedAV = true
                        }
                    } else if subtitleIndices.contains(packet.stream) {
                        subtitle = packet
                    }
                } else {
                    eof = true
                }
            }
            cond.unlock()
            if let subtitle { onSubtitle?(subtitle) }
            // Subtitle-only reads must not flood feedQueue (dozens of SRT tracks per cluster).
            if enqueuedAV { onData?() }
        }
    }

    func seek(_ seconds: Double) {
        cond.lock()
        generation += 1
        pendingSeek = seconds
        videoQ.removeAll()
        audioQ.removeAll()
        cond.signal()
        cond.unlock()
    }

    func setAudioIndex(_ index: Int?) {
        cond.lock(); audioIndex = index; audioQ.removeAll(); cond.signal(); cond.unlock()
    }

    func popVideo() -> NativeDemuxPacket? { pop(&videoQ) }
    func popAudio() -> NativeDemuxPacket? { pop(&audioQ) }

    /// Snapshot for TRACE — empty videoQ while playing is an underrun risk.
    func queueDepths() -> (video: Int, audio: Int) {
        cond.lock(); defer { cond.unlock() }
        return (videoQ.count, audioQ.count)
    }

    private func pop(_ queue: inout [NativeDemuxPacket]) -> NativeDemuxPacket? {
        cond.lock(); defer { cond.unlock() }
        guard !queue.isEmpty else { return nil }
        let packet = queue.removeFirst()
        cond.signal()
        return packet
    }
}
