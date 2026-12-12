import AppKit
import AVFoundation
import CoreMedia

struct PlayOptions {
    var start = 0.0
    var audioIndex: Int?
    var lang = "eng"
    var runFor = 20.0
    var seeks = 0
    var seekInterval = 1.5
    var video = VideoFormatOptions()
    var useDts = false
    var volume: Float = 0.08
    var hdrHigh = false
    var snapshotAt: Double?
}

/// Video and audio packet queues filled by one demux thread; generation guards against stale packets after a seek.
final class PacketPump {
    let demux: Demuxer
    let videoIndex: Int
    let audioIndex: Int?
    let cond = NSCondition()
    var videoQ: [Packet] = [], audioQ: [Packet] = []
    var eof = false
    var gen = 0
    var pendingSeek: Double?
    let maxV = 240, maxA = 400
    var onData: (() -> Void)?

    init(demux: Demuxer, videoIndex: Int, audioIndex: Int?) {
        self.demux = demux; self.videoIndex = videoIndex; self.audioIndex = audioIndex
    }

    func start() { Thread { self.loop() }.start() }

    private func loop() {
        while true {
            cond.lock()
            while pendingSeek == nil && (eof || videoQ.count >= maxV || audioQ.count >= maxA) { cond.wait() }
            if let s = pendingSeek {
                pendingSeek = nil; eof = false
                cond.unlock()
                demux.seek(s)
                continue
            }
            let myGen = gen
            cond.unlock()
            let p = demux.read()
            cond.lock()
            if myGen == gen {
                if let p {
                    if p.stream == videoIndex { videoQ.append(p) } else if p.stream == audioIndex { audioQ.append(p) }
                } else { eof = true }
            }
            cond.unlock()
            onData?()
        }
    }

    func seek(_ sec: Double) {
        cond.lock(); gen += 1; pendingSeek = sec; videoQ.removeAll(); audioQ.removeAll(); cond.signal(); cond.unlock()
    }

    func popVideo() -> Packet? { pop(&videoQ) }
    func popAudio() -> Packet? { pop(&audioQ) }
    private func pop(_ q: inout [Packet]) -> Packet? {
        cond.lock(); defer { cond.unlock() }
        guard !q.isEmpty else { return nil }
        let p = q.removeFirst(); cond.signal(); return p
    }
}

final class Engine {
    let opts: PlayOptions
    let demux: Demuxer
    let vs: StreamInfo
    let aStream: StreamInfo?
    let vfd: CMVideoFormatDescription
    let afd: CMAudioFormatDescription?
    let layer = AVSampleBufferDisplayLayer()
    var video: AVSampleBufferVideoRenderer { layer.sampleBufferRenderer }
    let audio = AVSampleBufferAudioRenderer()
    let sync = AVSampleBufferRenderSynchronizer()
    let pump: PacketPump
    let feedQ = DispatchQueue(label: "feed")

    // feedQ state
    var target = 0.0
    var audioEnqueuedEnd = -Double.infinity
    var displayableEnqueued = false
    var hiddenFrames = 0
    var marks: [String: Double] = [:]   // feedQ: first-event wall times relative to seek start
    var seekWallForFeed = 0.0
    func mark(_ k: String) { if marks[k] == nil { marks[k] = (now() - seekWallForFeed) * 1000 } }

    // main-thread state
    var seekStartWall = 0.0
    var awaitingFrame = false, awaitingStart = false
    var frameMs: [Double] = [], startMs: [Double] = []
    var failures: [String] = []
    var describedPixelBuffer = false
    var playingSince: (wall: Double, media: Double)?
    var seeksDone = 0
    var clockWatch: (wall: Double, media: Double)?
    var lastSeekWall = 0.0
    let openMs: Double

    init(path: String, opts: PlayOptions) throws {
        self.opts = opts
        let a = now()
        demux = try Demuxer(path: path)
        openMs = (now() - a) * 1000
        guard let v = demux.streams.first(where: \.isVideo) else { throw NSError(domain: "spike", code: 2) }
        vs = v
        let audios = demux.streams.filter(\.isAudio)
        aStream = opts.audioIndex.flatMap { i in audios.first { $0.index == i } }
            ?? audios.first { $0.language == opts.lang } ?? audios.first { $0.raw.is_default != 0 } ?? audios.first
        guard let fd = makeVideoFormat(v, opts.video) else { throw NSError(domain: "spike", code: 3) }
        vfd = fd
        afd = aStream.flatMap(makeAudioFormat)?.0
        pump = PacketPump(demux: demux, videoIndex: v.index, audioIndex: afd == nil ? nil : aStream?.index)
        log("video: \(v.summary)")
        log("audio: \(aStream?.summary ?? "none") passthrough=\(afd != nil)")
        log("format: \(CMFormatDescriptionGetMediaSubType(vfd).fourcc) ext=\(CMFormatDescriptionGetExtensions(vfd).map { ($0 as NSDictionary).allKeys.map { "\($0)" }.sorted().joined(separator: ",") } ?? "")")
    }

    func attach(to view: NSView) {
        layer.frame = view.bounds
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        if opts.hdrHigh { layer.preferredDynamicRange = .high }
        view.layer?.addSublayer(layer)
        audio.volume = opts.volume
        sync.addRenderer(video)
        if afd != nil { sync.addRenderer(audio) }
        NotificationCenter.default.addObserver(forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: video, queue: .main) { [weak self] n in
            let e = n.userInfo?[AVSampleBufferVideoRenderer.didFailToDecodeNotificationErrorKey]
            self?.fail("video decode failed: \(String(describing: e))")
        }
        NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererOutputConfigurationDidChange, object: audio, queue: .main) { _ in
            log("audio output configuration changed")
        }
        pump.onData = { [weak self] in self?.feedQ.async { self?.feed() } }
        video.requestMediaDataWhenReady(on: feedQ) { [weak self] in self?.feed() }
        if afd != nil { audio.requestMediaDataWhenReady(on: feedQ) { [weak self] in self?.feed() } }
        pump.start()
        seek(to: opts.start)
        Timer.scheduledTimer(withTimeInterval: 0.002, repeats: true) { [weak self] _ in self?.tick() }
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.report() }
    }

    // MARK: feeding (feedQ)

    private func feed() {
        while video.isReadyForMoreMediaData, let p = pump.popVideo() {
            guard let pts = p.pts else { continue }
            let t = vs.seconds(pts)
            let hide = t + vs.seconds(max(p.duration, 1)) / 2 < target
            if let sb = videoSample(p, vs, vfd, useDts: opts.useDts, hide: hide) {
                video.enqueue(sb)
                mark("v.first")
                if hide { hiddenFrames += 1 } else { mark("v.displayable"); displayableEnqueued = true }
            }
        }
        guard let aStream, let afd else { return }
        while audio.isReadyForMoreMediaData, let p = pump.popAudio() {
            guard let pts = p.pts else { continue }
            let end = aStream.seconds(pts + p.duration)
            if end <= target { continue }
            if let sb = audioSample(p, aStream, afd) {
                audio.enqueue(sb); mark("a.first"); audioEnqueuedEnd = max(audioEnqueuedEnd, end)
                if audioEnqueuedEnd >= target + 0.25 { mark("a.enough") }
            }
        }
    }

    // MARK: control (main)

    func seek(to sec: Double) {
        let t = max(0, min(sec, demux.durationSec - 1))
        seekStartWall = now(); lastSeekWall = seekStartWall
        awaitingFrame = true; awaitingStart = true; playingSince = nil
        sync.setRate(0, time: CMTime(seconds: t, preferredTimescale: 90000))
        feedQ.sync {
            pump.seek(t)
            video.flush(removingDisplayedImage: true, completionHandler: nil)
            audio.flush()
            marks = [:]; seekWallForFeed = seekStartWall
            target = t; audioEnqueuedEnd = -.infinity; displayableEnqueued = false; hiddenFrames = 0
        }
    }

    private func tick() {
        if awaitingFrame, video.displayedPixelBuffer() != nil {
            awaitingFrame = false
            frameMs.append((now() - seekStartWall) * 1000)
            if !describedPixelBuffer, let pb = video.displayedPixelBuffer() { describedPixelBuffer = true; describe(pb) }
        }
        if let c = clockWatch, sync.currentTime().seconds > c.media + 0.001 {
            clockWatch = nil
            let m = feedQ.sync { marks }.sorted { $0.value < $1.value }.map { String(format: "%@=%.0f", $0.key, $0.value) }.joined(separator: " ")
            if seeksDone <= 1 || seeksDone % 25 == 0 {
                log(String(format: "clock moved %.0f ms after setRate; marks: %@ frame=%.0f", (now() - c.wall) * 1000, m, frameMs.last ?? -1))
            }
        }
        if awaitingStart {
            let (ready, hidden) = feedQ.sync { (displayableEnqueued && (afd == nil || audioEnqueuedEnd >= target + 0.25), hiddenFrames) }
            if ready {
                awaitingStart = false
                sync.setRate(1, time: CMTime(seconds: feedQ.sync { target }, preferredTimescale: 90000))
                startMs.append((now() - seekStartWall) * 1000)
                playingSince = (now(), feedQ.sync { target })
                clockWatch = (now(), sync.currentTime().seconds)
                if seeksDone == 0 || opts.seeks > 0 && seeksDone % 25 == 0 {
                    log(String(format: "playing at %.2f s: start %.1f ms (decoded-hidden %d)", target, startMs.last!, hidden))
                }
            }
        }
        if (awaitingFrame || awaitingStart), now() - seekStartWall > 3 {
            fail(String(format: "seek to %.1f stalled (frame=%@ start=%@) video=%d audio=%d err=%@", target,
                        awaitingFrame ? "no" : "yes", awaitingStart ? "no" : "yes",
                        video.status.rawValue, audio.status.rawValue, String(describing: audio.error ?? nil)))
            awaitingFrame = false; awaitingStart = false
        }
        if audio.status == .failed { fail("audio renderer failed: \(String(describing: audio.error))"); audio.flush() }
        if opts.seeks > seeksDone, !awaitingFrame, !awaitingStart, now() - lastSeekWall > opts.seekInterval {
            seeksDone += 1
            seek(to: Double.random(in: 0...(demux.durationSec - 30)))
        }
        if now() - t0 > opts.runFor + openMs / 1000 { finish() }
    }

    private func fail(_ s: String) { failures.append(s); log("FAIL " + s) }

    private func report() {
        guard let p = playingSince else { return }
        let media = sync.currentTime().seconds
        let drift = (media - p.media) - (now() - p.wall)
        video.loadVideoPerformanceMetrics { m in
            guard let m else { return }
            log(String(format: "t=%.2f clockVsWall=%+.1f ms frames=%d dropped=%d corrupted=%d optimized=%d audio=%d",
                       media, drift * 1000, m.totalNumberOfFrames, m.numberOfDroppedFrames, m.numberOfCorruptedFrames,
                       m.numberOfFramesDisplayedUsingOptimizedCompositing, self.audio.status.rawValue))
        }
    }

    private func describe(_ pb: CVPixelBuffer) {
        let att = (CVBufferCopyAttachments(pb, .shouldPropagate) as NSDictionary?)?
            .map { k, v in "\(k)=\(v is Data ? "<\((v as! Data).count)B>" : "\(v)")" }.sorted().joined(separator: "\n      ") ?? ""
        log("displayed pixel buffer \(CVPixelBufferGetPixelFormatType(pb).fourcc) \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))\n      \(att)")
    }

    private func finish() {
        func stats(_ a: [Double]) -> String {
            guard !a.isEmpty else { return "n/a" }
            let s = a.sorted()
            return String(format: "n=%d p50=%.0f p95=%.0f max=%.0f ms", s.count, s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!)
        }
        log(String(format: "SUMMARY open=%.1f ms first-frame=%.0f ms first-start=%.0f ms", openMs, frameMs.first ?? -1, startMs.first ?? -1))
        log("SUMMARY seek→frame " + stats(Array(frameMs.dropFirst())))
        log("SUMMARY seek→playing " + stats(Array(startMs.dropFirst())))
        log("SUMMARY failures=\(failures.count) audioStatus=\(audio.status.rawValue) videoStatus=\(video.status.rawValue)")
        exit(failures.isEmpty ? 0 : 1)
    }
}

extension FourCharCode {
    var fourcc: String {
        let b = [24, 16, 8, 0].map { UInt8((self >> $0) & 0xff) }
        return b.allSatisfy { $0 >= 32 && $0 < 127 } ? String(bytes: b, encoding: .ascii)! : String(self)
    }
}

func runPlay(_ path: String, _ args: [String]) throws {
    var o = PlayOptions()
    var it = args.makeIterator()
    while let a = it.next() {
        switch a {
        case "--start": o.start = Double(it.next()!)!
        case "--audio": o.audioIndex = Int(it.next()!)!
        case "--lang": o.lang = it.next()!
        case "--for": o.runFor = Double(it.next()!)!
        case "--seeks": o.seeks = Int(it.next()!)!
        case "--interval": o.seekInterval = Double(it.next()!)!
        case "--dvh1": o.video.dolbyVisionCodecType = true
        case "--nodovi": o.video.includeDoviBox = false
        case "--dts": o.useDts = true
        case "--volume": o.volume = Float(it.next()!)!
        case "--hdr-high": o.hdrHigh = true
        default: print("unknown option \(a)"); exit(2)
        }
    }
    let engine = try Engine(path: path, opts: o)
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let win = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 960, height: 540), styleMask: [.titled, .resizable],
                       backing: .buffered, defer: false)
    win.title = "NativeDemuxSpike — " + (path as NSString).lastPathComponent
    win.contentView!.wantsLayer = true
    win.orderFrontRegardless()
    engine.attach(to: win.contentView!)
    withExtendedLifetime(engine) { app.run() }
}
