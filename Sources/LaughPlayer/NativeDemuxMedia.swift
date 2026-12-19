import AudioToolbox
import CoreMedia
import Foundation
import LibavEmbed

// NativeDemuxEngine media layer (ADR 0007): libavformat demux via LibavEmbed, CoreMedia
// format descriptions and compressed sample buffers for Apple's renderers.

enum NativeDemuxRuntime {
    /// Loads the bundled FFmpeg once. False on App Store builds, missing dylibs or ABI mismatch.
    static let isAvailable: Bool = {
        guard let dir = libraryDirectory() else {
            PlaybackTrace.emit("[DEBUG-native] libav unavailable: no codec-tools/lib")
            return false
        }
        let ok = lav_embed_load(dir) == 0
        if ok {
            PlaybackTrace.emit("[DEBUG-native] libav \(String(cString: lav_embed_version())) loaded from \(dir)")
        } else {
            PlaybackTrace.emit("[DEBUG-native] libav unavailable: \(String(cString: lav_embed_load_error()))")
        }
        return ok
    }()

    /// App bundle first, and stop at the first hit: never resolve SwiftPM's `Bundle.module`
    /// here (its build-folder fallback under ~/Desktop hung the app in a privacy check).
    private static func libraryDirectory() -> String? {
        let candidates: [() -> String?] = [
            { Bundle.main.resourcePath.map { "\($0)/codec-tools/lib" } },
            { ResourceBundle.bundle.resourcePath.map { "\($0)/codec-tools/lib" } },
            { FileManager.default.currentDirectoryPath + "/Sources/LaughPlayer/codec-tools/lib" }
        ]
        for candidate in candidates {
            if let dir = candidate(), FileManager.default.fileExists(atPath: "\(dir)/libavformat.62.dylib") {
                return dir
            }
        }
        return nil
    }
}

private func tupleString<T>(_ t: T) -> String {
    withUnsafeBytes(of: t) { raw in
        let bytes = raw.bindMemory(to: CChar.self)
        return String(cString: bytes.baseAddress!)
    }
}

private func tupleData<T>(_ t: T, count: Int) -> Data {
    withUnsafeBytes(of: t) { Data($0.prefix(count)) }
}

struct NativeDemuxStream {
    let raw: LavStreamInfo
    let codec: String
    let language: String
    let title: String
    let extradata: Data

    var index: Int { Int(raw.index) }
    var isVideo: Bool { raw.media == Int32(LAV_VIDEO) }
    var isAudio: Bool { raw.media == Int32(LAV_AUDIO) }
    var isSubtitle: Bool { raw.media == Int32(LAV_SUBTITLE) }
    var isDefault: Bool { raw.is_default != 0 }
    var isForced: Bool { raw.is_forced != 0 }
    var doviBox: Data? { raw.dovi_profile >= 0 ? tupleData(raw.dovi_box, count: 24) : nil }
    var masteringDisplay: Data? { raw.has_mastering_display != 0 ? tupleData(raw.mastering_display, count: 24) : nil }
    var contentLight: Data? { raw.has_content_light != 0 ? tupleData(raw.content_light, count: 4) : nil }

    func seconds(_ ts: Int64) -> Double { Double(ts) * Double(raw.tb_num) / Double(raw.tb_den) }
    func time(_ ts: Int64) -> CMTime { CMTime(value: ts * Int64(raw.tb_num), timescale: raw.tb_den) }

    /// Video Apple's display layer decodes from Matroska's avcC/hvcC as-is.
    var isPlayableVideo: Bool {
        guard isVideo, ["h264", "hevc"].contains(codec) else { return false }
        return extradata.first == 1
    }

    /// Audio passed to AVSampleBufferAudioRenderer as the original bitstream.
    var isPassthroughAudio: Bool {
        guard isAudio, raw.sample_rate > 0, raw.channels > 0 else { return false }
        switch codec {
        case "ac3", "eac3": return true
        case "aac": return !extradata.isEmpty
        default: return false
        }
    }

    /// Text subtitles drawn by the shared subtitle overlay.
    var isTextSubtitle: Bool {
        isSubtitle && ["subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text"].contains(codec)
    }

    var summary: String {
        var s = "#\(index) \(codec)"
        if isVideo { s += " \(raw.width)x\(raw.height)" }
        if isAudio { s += " \(raw.sample_rate)Hz ch=\(raw.channels)" }
        if raw.dovi_profile >= 0 { s += " DV\(raw.dovi_profile)" }
        if !language.isEmpty { s += " \(language)" }
        if isDefault { s += " default" }
        return s
    }
}

struct NativeDemuxPacket {
    let stream: Int
    let pts: Int64?
    let dts: Int64?
    let duration: Int64
    let keyframe: Bool
    let data: Data
}

/// One libavformat demuxer. Not thread-safe: open on any thread, then use from one thread.
final class NativeDemuxer: @unchecked Sendable {
    private let file: OpaquePointer
    let streams: [NativeDemuxStream]
    let durationSec: Double

    init(path: String) throws {
        guard NativeDemuxRuntime.isAvailable else {
            throw NSError(domain: "NativeDemux", code: 1, userInfo: [NSLocalizedDescriptionKey: "libav unavailable"])
        }
        var err = [CChar](repeating: 0, count: 256)
        guard let f = lav_open(path, &err, 256) else {
            throw NSError(domain: "NativeDemux", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: err)])
        }
        file = f
        durationSec = lav_duration_sec(f)
        var out: [NativeDemuxStream] = []
        for i in 0..<lav_stream_count(f) {
            var info = LavStreamInfo()
            guard lav_stream_info(f, i, &info) == 0 else { continue }
            let extra = info.extradata != nil && info.extradata_size > 0
                ? Data(bytes: info.extradata, count: Int(info.extradata_size)) : Data()
            out.append(NativeDemuxStream(
                raw: info,
                codec: tupleString(info.codec_name),
                language: tupleString(info.language),
                title: tupleString(info.title),
                extradata: extra
            ))
        }
        streams = out
    }

    deinit { lav_close(file) }

    /// nil at end of file (or a read error, logged).
    func read() -> NativeDemuxPacket? {
        var p = LavPacket()
        let r = lav_read(file, &p)
        if r != 0 {
            if r < 0 { PlaybackTrace.emit("[DEBUG-native] read error \(r)") }
            return nil
        }
        return NativeDemuxPacket(
            stream: Int(p.stream),
            pts: p.pts == Int64.min ? nil : p.pts,
            dts: p.dts == Int64.min ? nil : p.dts,
            duration: p.duration,
            keyframe: p.keyframe != 0,
            data: p.size > 0 ? Data(bytes: p.data, count: Int(p.size)) : Data()
        )
    }

    func seek(_ sec: Double) { _ = lav_seek(file, sec) }
}

enum NativeDemuxFormats {
    static func video(_ s: NativeDemuxStream) -> CMVideoFormatDescription? {
        guard s.isPlayableVideo else { return nil }
        let isHEVC = s.codec == "hevc"
        var atoms: [String: Any] = [isHEVC ? "hvcC" : "avcC": s.extradata]
        if isHEVC, let dv = s.doviBox {
            // DV profile 8 keeps 'hvc1' + dvvC (HDR10/SDR-compatible base); verified on Arcane DV 8.1.
            atoms[s.raw.dovi_profile > 7 ? "dvvC" : "dvcC"] = dv
        }
        var ext: [CFString: Any] = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: atoms]
        switch s.raw.color_primaries {
        case 1: ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_709_2
        case 9: ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_ITU_R_2020
        case 12: ext[kCMFormatDescriptionExtension_ColorPrimaries] = kCMFormatDescriptionColorPrimaries_P3_D65
        default: break
        }
        switch s.raw.color_trc {
        case 1: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_709_2
        case 16: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ
        case 18: ext[kCMFormatDescriptionExtension_TransferFunction] = kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG
        default: break
        }
        switch s.raw.colorspace {
        case 1: ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2
        case 9: ext[kCMFormatDescriptionExtension_YCbCrMatrix] = kCMFormatDescriptionYCbCrMatrix_ITU_R_2020
        default: break
        }
        if s.raw.color_range == 2 { ext[kCMFormatDescriptionExtension_FullRangeVideo] = true }
        if let m = s.masteringDisplay { ext[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = m }
        if let c = s.contentLight { ext[kCMFormatDescriptionExtension_ContentLightLevelInfo] = c }
        var fd: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: nil,
            codecType: isHEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            width: s.raw.width,
            height: s.raw.height,
            extensions: ext as CFDictionary,
            formatDescriptionOut: &fd
        )
        if status != noErr { PlaybackTrace.emit("[DEBUG-native] video format error \(status)") }
        return fd
    }

    /// MPEG-4 ES_Descriptor around an AudioSpecificConfig (AAC magic cookie).
    static func esdsCookie(asc: Data) -> Data {
        func desc(_ tag: UInt8, _ body: Data) -> Data {
            var d = Data([tag, 0x80, 0x80, 0x80, UInt8(truncatingIfNeeded: body.count)])
            d.append(body)
            return d
        }
        let decSpecific = desc(0x05, asc)
        let decConfig = desc(0x04, Data([0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) + decSpecific)
        let sl = desc(0x06, Data([0x02]))
        return desc(0x03, Data([0, 0, 0]) + decConfig + sl)
    }

    static func audio(_ s: NativeDemuxStream) -> CMAudioFormatDescription? {
        guard s.isPassthroughAudio else { return nil }
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = Float64(s.raw.sample_rate)
        asbd.mChannelsPerFrame = UInt32(s.raw.channels)
        var cookie: Data?
        switch s.codec {
        case "eac3": asbd.mFormatID = kAudioFormatEnhancedAC3; asbd.mFramesPerPacket = 1536
        case "ac3": asbd.mFormatID = kAudioFormatAC3; asbd.mFramesPerPacket = 1536
        default: asbd.mFormatID = kAudioFormatMPEG4AAC; asbd.mFramesPerPacket = 1024; cookie = esdsCookie(asc: s.extradata)
        }
        var fd: CMAudioFormatDescription?
        let status: OSStatus
        if let cookie {
            status = cookie.withUnsafeBytes { p in
                CMAudioFormatDescriptionCreate(
                    allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                    magicCookieSize: cookie.count, magicCookie: p.baseAddress,
                    extensions: nil, formatDescriptionOut: &fd
                )
            }
        } else {
            status = CMAudioFormatDescriptionCreate(
                allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd
            )
        }
        if status != noErr { PlaybackTrace.emit("[DEBUG-native] audio format error \(status)") }
        return fd
    }

    private static func blockBuffer(_ data: Data) -> CMBlockBuffer? {
        var bb: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &bb
        ) == noErr, let bb else { return nil }
        let status = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count)
        }
        return status == noErr ? bb : nil
    }

    /// Matroska gives PTS only for the first frames after a seek; Apple's decoder reorders by
    /// PTS itself, so DTS is left invalid (verified on B-frame HEVC and H.264).
    static func videoSample(
        _ p: NativeDemuxPacket,
        _ s: NativeDemuxStream,
        _ fd: CMVideoFormatDescription,
        hidden: Bool
    ) -> CMSampleBuffer? {
        guard let pts = p.pts, !p.data.isEmpty, let bb = blockBuffer(p.data) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: p.duration > 0 ? s.time(p.duration) : .invalid,
            presentationTimeStamp: s.time(pts),
            decodeTimeStamp: .invalid
        )
        var size = p.data.count
        var sb: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb
        ) == noErr, let sb else { return nil }
        if !p.keyframe || hidden,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            let yes = Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            if !p.keyframe {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(), yes)
            }
            if hidden {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(), yes)
            }
        }
        return sb
    }

    static func audioFramesPerPacket(_ s: NativeDemuxStream) -> Int {
        switch s.codec {
        case "ac3", "eac3": return 1536
        default: return 1024
        }
    }

    /// Presentation time must abut sample-accurately. Matroska 1 ms audio tb rounds AAC
    /// 1024/48000 s to 21/22 ms; those gaps make AVSampleBufferAudioRenderer crackle.
    static func audioSample(
        _ p: NativeDemuxPacket,
        _ fd: CMAudioFormatDescription,
        presentationTime: CMTime
    ) -> CMSampleBuffer? {
        guard !p.data.isEmpty, let bb = blockBuffer(p.data) else { return nil }
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.data.count))
        var sb: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1,
            presentationTimeStamp: presentationTime, packetDescriptions: &desc, sampleBufferOut: &sb
        )
        return status == noErr ? sb : nil
    }
}

enum NativeDemuxSubtitleText {
    /// Cue text from a Matroska subtitle packet. ASS/SSA packets carry
    /// "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text".
    static func text(from data: Data, codec: String) -> String {
        guard var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return "" }
        if codec == "ass" || codec == "ssa" {
            var commas = 0
            if let cut = text.firstIndex(where: { ch in
                if ch == "," { commas += 1 }
                return commas == 8
            }) {
                text = String(text[text.index(after: cut)...])
            }
            text = text.replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

enum NativeDemuxTrackChoice {
    /// ISO 639-2 codes for the user's preferred languages ("eng" for en-US).
    static var preferredLanguageCodes: [String] {
        Locale.preferredLanguages.compactMap {
            Locale.Language(identifier: $0).languageCode?.identifier(.alpha3)
        }
    }

    /// Preferred language first, then the file's default flag, then the first track.
    static func audio(_ streams: [NativeDemuxStream], preferred: [String] = preferredLanguageCodes) -> NativeDemuxStream? {
        let audios = streams.filter(\.isAudio)
        for code in preferred {
            if let match = audios.first(where: { $0.language == code && $0.isPassthroughAudio })
                ?? audios.first(where: { $0.language == code }) {
                return match
            }
        }
        return audios.first(where: \.isDefault) ?? audios.first
    }

    /// Subtitles in the user's language, full dialogue before "Forced" (signs-only) tracks.
    static func preferredSubtitle(in tracks: [SubtitleTrackInfo], preferred: [String] = preferredLanguageCodes) -> SubtitleTrackInfo? {
        func matches(_ track: SubtitleTrackInfo, _ code: String) -> Bool {
            guard let language = track.language?.lowercased(), !language.isEmpty else { return false }
            if language == code { return true }
            return Locale.Language(identifier: language).languageCode?.identifier(.alpha3) == code
        }
        func isForced(_ track: SubtitleTrackInfo) -> Bool {
            (track.title ?? "").localizedCaseInsensitiveContains("forced")
        }
        for code in preferred {
            let inLanguage = tracks.filter { matches($0, code) }
            if let full = inLanguage.first(where: { !isForced($0) }) ?? inLanguage.first { return full }
        }
        return nil
    }
}
