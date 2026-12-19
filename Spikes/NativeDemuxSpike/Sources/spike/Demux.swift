import CLav
import Foundation

let t0 = CFAbsoluteTimeGetCurrent()
func now() -> Double { CFAbsoluteTimeGetCurrent() }
func log(_ s: String) { print(String(format: "[%7.3f] ", now() - t0) + s); fflush(stdout) }

func tupleString<T>(_ t: T) -> String {
    withUnsafeBytes(of: t) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
}
func tupleData<T>(_ t: T, count: Int) -> Data {
    withUnsafeBytes(of: t) { Data($0.prefix(count)) }
}

struct StreamInfo {
    let raw: LavStreamInfo
    let codec: String
    let language: String
    let title: String
    let extradata: Data
    var index: Int { Int(raw.index) }
    var isVideo: Bool { raw.media == Int32(LAV_VIDEO) }
    var isAudio: Bool { raw.media == Int32(LAV_AUDIO) }
    var isSubtitle: Bool { raw.media == Int32(LAV_SUBTITLE) }
    var doviBox: Data? { raw.dovi_profile >= 0 ? tupleData(raw.dovi_box, count: 24) : nil }
    var masteringDisplay: Data? { raw.has_mastering_display != 0 ? tupleData(raw.mastering_display, count: 24) : nil }
    var contentLight: Data? { raw.has_content_light != 0 ? tupleData(raw.content_light, count: 4) : nil }
    func seconds(_ ts: Int64) -> Double { Double(ts) * Double(raw.tb_num) / Double(raw.tb_den) }
    var summary: String {
        var s = "#\(index) \(codec)"
        if isVideo { s += " \(raw.width)x\(raw.height) prim=\(raw.color_primaries) trc=\(raw.color_trc) mtx=\(raw.colorspace)" }
        if isAudio { s += " \(raw.sample_rate)Hz ch=\(raw.channels) profile=\(raw.profile) fs=\(raw.frame_size)" }
        if raw.dovi_profile >= 0 { s += " DV-profile=\(raw.dovi_profile)" }
        if raw.has_mastering_display != 0 { s += " mdcv" }
        if raw.has_content_light != 0 { s += " clli" }
        s += " lang=\(language)\(title.isEmpty ? "" : " '\(title)'")\(raw.is_default != 0 ? " default" : "") extradata=\(extradata.count)B tb=\(raw.tb_num)/\(raw.tb_den)"
        return s
    }
}

struct Packet {
    let stream: Int
    let pts: Int64?   // stream time base
    let dts: Int64?
    let duration: Int64
    let keyframe: Bool
    let data: Data
}

final class Demuxer {
    private let file: OpaquePointer
    let streams: [StreamInfo]
    let durationSec: Double

    init(path: String) throws {
        var err = [CChar](repeating: 0, count: 256)
        guard let f = lav_open(path, &err, 256) else {
            throw NSError(domain: "lav", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        file = f
        durationSec = lav_duration_sec(f)
        var out: [StreamInfo] = []
        for i in 0..<lav_stream_count(f) {
            var info = LavStreamInfo()
            lav_stream_info(f, i, &info)
            let extra = info.extradata != nil && info.extradata_size > 0
                ? Data(bytes: info.extradata, count: Int(info.extradata_size)) : Data()
            out.append(StreamInfo(raw: info, codec: tupleString(info.codec_name), language: tupleString(info.language),
                                  title: tupleString(info.title), extradata: extra))
        }
        streams = out
    }

    deinit { lav_close(file) }

    /// nil at end of file.
    func read() -> Packet? {
        var p = LavPacket()
        let r = lav_read(file, &p)
        if r != 0 { if r < 0 { log("lav_read error \(r)") }; return nil }
        return Packet(stream: Int(p.stream),
                      pts: p.pts == Int64.min ? nil : p.pts,
                      dts: p.dts == Int64.min ? nil : p.dts,
                      duration: p.duration, keyframe: p.keyframe != 0,
                      data: p.size > 0 ? Data(bytes: p.data, count: Int(p.size)) : Data())
    }

    @discardableResult
    func seek(_ sec: Double) -> Int32 { lav_seek(file, sec) }
}

/// `spike info <file> [seekSec...]`: open time, streams, first video timestamps, seek costs.
func runInfo(_ path: String, seeks: [Double]) throws {
    let a = now()
    let d = try Demuxer(path: path)
    log(String(format: "open %.1f ms, duration %.1f s, libav %@", (now() - a) * 1000, d.durationSec, String(cString: lav_version())))
    d.streams.forEach { log($0.summary) }
    guard let v = d.streams.first(where: \.isVideo) else { return }
    var n = 0, nodts = 0
    var lines: [String] = []
    while n < 24, let p = d.read() {
        guard p.stream == v.index else { continue }
        if p.dts == nil { nodts += 1 }
        lines.append("pts=\(p.pts.map(String.init) ?? "-") dts=\(p.dts.map(String.init) ?? "-") dur=\(p.duration)\(p.keyframe ? " K" : "") \(p.data.count)B")
        n += 1
    }
    log("first video packets (decode order), \(nodts)/\(n) without dts:\n    " + lines.joined(separator: "\n    "))
    for s in seeks {
        let b = now()
        let r = d.seek(s)
        var first: Packet?
        var reads = 0
        while let p = d.read() { reads += 1; if p.stream == v.index { first = p; break } }
        let at = first.flatMap { $0.pts }.map { v.seconds($0) } ?? -1
        log(String(format: "seek %.0f s → r=%d first video pts=%.3f key=%@ after %d reads, %.1f ms",
                   s, r, at, first?.keyframe == true ? "yes" : "NO", reads, (now() - b) * 1000))
    }
}
