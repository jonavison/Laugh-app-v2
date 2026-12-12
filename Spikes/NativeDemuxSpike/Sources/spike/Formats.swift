import AudioToolbox
import CoreMedia
import Foundation

struct VideoFormatOptions {
    var dolbyVisionCodecType = false   // 'dvh1' instead of 'hvc1' + dvvC
    var includeDoviBox = true
}

func makeVideoFormat(_ s: StreamInfo, _ o: VideoFormatOptions) -> CMVideoFormatDescription? {
    let codecType: CMVideoCodecType
    let atom: String
    switch s.codec {
    case "h264": codecType = kCMVideoCodecType_H264; atom = "avcC"
    case "hevc":
        codecType = (o.dolbyVisionCodecType && s.doviBox != nil) ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC
        atom = "hvcC"
    default: log("video codec \(s.codec) not in spike"); return nil
    }
    guard let first = s.extradata.first, first == 1 else {
        log("extradata is not \(atom) (first byte \(s.extradata.first.map(String.init) ?? "none"))"); return nil
    }
    var atoms: [String: Any] = [atom: s.extradata]
    if o.includeDoviBox, let dv = s.doviBox {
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
    let st = CMVideoFormatDescriptionCreate(allocator: nil, codecType: codecType, width: s.raw.width, height: s.raw.height,
                                            extensions: ext as CFDictionary, formatDescriptionOut: &fd)
    if st != noErr { log("CMVideoFormatDescriptionCreate \(st)") }
    return fd
}

/// MPEG-4 ES_Descriptor wrapping an AudioSpecificConfig (AAC magic cookie).
func esdsCookie(asc: Data) -> Data {
    func desc(_ tag: UInt8, _ body: Data) -> Data {
        var d = Data([tag, 0x80, 0x80, 0x80, UInt8(body.count)]); d.append(body); return d
    }
    let decSpecific = desc(0x05, asc)
    let decConfig = desc(0x04, Data([0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) + decSpecific)
    let sl = desc(0x06, Data([0x02]))
    return desc(0x03, Data([0, 0, 0]) + decConfig + sl)
}

/// Compressed passthrough formats only; anything else needs the (later) PCM decode path.
func makeAudioFormat(_ s: StreamInfo) -> (CMAudioFormatDescription, framesPerPacket: Int)? {
    var asbd = AudioStreamBasicDescription()
    asbd.mSampleRate = Float64(s.raw.sample_rate)
    asbd.mChannelsPerFrame = UInt32(s.raw.channels)
    var cookie: Data?
    switch s.codec {
    case "eac3": asbd.mFormatID = kAudioFormatEnhancedAC3; asbd.mFramesPerPacket = 1536
    case "ac3": asbd.mFormatID = kAudioFormatAC3; asbd.mFramesPerPacket = 1536
    case "aac": asbd.mFormatID = kAudioFormatMPEG4AAC; asbd.mFramesPerPacket = 1024; cookie = esdsCookie(asc: s.extradata)
    default: log("audio codec \(s.codec) needs PCM decode (not in spike)"); return nil
    }
    var fd: CMAudioFormatDescription?
    let st: OSStatus = cookie.map { c in
        c.withUnsafeBytes { p in
            CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                           magicCookieSize: c.count, magicCookie: p.baseAddress, extensions: nil, formatDescriptionOut: &fd)
        }
    } ?? CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
    if st != noErr { log("CMAudioFormatDescriptionCreate \(st)"); return nil }
    return fd.map { ($0, Int(asbd.mFramesPerPacket)) }
}

func blockBuffer(_ data: Data) -> CMBlockBuffer? {
    var bb: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                             customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0,
                                             blockBufferOut: &bb) == noErr, let bb else { return nil }
    let st = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: bb, offsetIntoDestination: 0, dataLength: data.count) }
    return st == noErr ? bb : nil
}

func cmTime(_ ts: Int64, _ s: StreamInfo) -> CMTime {
    CMTime(value: ts * Int64(s.raw.tb_num), timescale: s.raw.tb_den)
}

func videoSample(_ p: Packet, _ s: StreamInfo, _ fd: CMVideoFormatDescription, useDts: Bool, hide: Bool) -> CMSampleBuffer? {
    guard let pts = p.pts, let bb = blockBuffer(p.data) else { return nil }
    var timing = CMSampleTimingInfo(duration: p.duration > 0 ? cmTime(p.duration, s) : .invalid,
                                    presentationTimeStamp: cmTime(pts, s),
                                    decodeTimeStamp: useDts ? (p.dts.map { cmTime($0, s) } ?? .invalid) : .invalid)
    var size = p.data.count
    var sb: CMSampleBuffer?
    guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: bb, formatDescription: fd, sampleCount: 1,
                                    sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                    sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
          let sb else { return nil }
    if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
        if !p.keyframe {
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if hide {
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DoNotDisplay).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
    }
    return sb
}

func audioSample(_ p: Packet, _ s: StreamInfo, _ fd: CMAudioFormatDescription) -> CMSampleBuffer? {
    guard let pts = p.pts, let bb = blockBuffer(p.data) else { return nil }
    var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(p.data.count))
    var sb: CMSampleBuffer?
    let st = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: bb, formatDescription: fd,
                                                                  sampleCount: 1, presentationTimeStamp: cmTime(pts, s),
                                                                  packetDescriptions: &desc, sampleBufferOut: &sb)
    return st == noErr ? sb : nil
}
