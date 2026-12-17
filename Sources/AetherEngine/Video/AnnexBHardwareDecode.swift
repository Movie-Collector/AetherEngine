import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// MovieCollector patch (PATCHES.md, change 4): Annex B HEVC (MPEG-TS, every Blu-ray m2ts) on the software
/// host's VideoToolbox decoder instead of libavcodec.
///
/// `HardwareVideoDecoder` builds its format description from an `hvcC` and wraps packets as they come, so an
/// Annex B stream (start-code extradata and packets) was classed unclassifiable and decoded on the CPU, which
/// a 4K UHD title can't sustain on an Apple TV (measured 16 to 18 fps at 250-385 % CPU). Here the stream's
/// Annex B parameter sets become a length-prefixed `hvcC` (`VideoConfigRecord.fromAnnexB`, movenc's own
/// writer) installed as the stream's extradata, kept only when VideoToolbox opens a hardware session for it;
/// the decoder then rewrites each Annex B packet to 4-byte length-prefixed NALs (`AnnexBSampleConverter`),
/// keeping the in-band VPS / SPS / PPS that a Blu-ray stream changes mid-title.
enum AnnexBHardwareDecode {
    /// Installs the converted record when the stream is Annex B HEVC and VideoToolbox opens it in hardware.
    /// True when it did; the stream is left as it was otherwise.
    static func installRecordIfHardwareDecodes(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) -> Bool {
        guard codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size > 0,
              VideoConfigRecord.isAnnexB(extradata, size: Int(codecpar.pointee.extradata_size))
        else { return false }
        let source = Array(UnsafeBufferPointer(start: extradata, count: Int(codecpar.pointee.extradata_size)))
        guard let record = VideoConfigRecord.fromAnnexB(
                  source, codecID: AV_CODEC_ID_HEVC, width: codecpar.pointee.width, height: codecpar.pointee.height),
              VTCapabilityProbe.configRecordCarriesParameterSets(record, codecID: AV_CODEC_ID_HEVC),
              let installed = allocate(record)
        else {
            EngineLog.emit("[AnnexB] no hvcC from the Annex B parameter sets; libavcodec decodes", category: .swPlayback)
            return false
        }
        let original = codecpar.pointee.extradata
        let originalSize = codecpar.pointee.extradata_size
        codecpar.pointee.extradata = installed
        codecpar.pointee.extradata_size = Int32(record.count)
        guard VTCapabilityProbe.hardwareDecodeVerdict(codecpar: codecpar).opensHardwareDecoder else {
            codecpar.pointee.extradata = original
            codecpar.pointee.extradata_size = originalSize
            var dropped: UnsafeMutableRawPointer? = UnsafeMutableRawPointer(installed)
            av_freep(&dropped)
            EngineLog.emit("[AnnexB] VideoToolbox can't open the converted hvcC; libavcodec decodes", category: .swPlayback)
            return false
        }
        var freed: UnsafeMutableRawPointer? = original.map { UnsafeMutableRawPointer($0) }
        av_freep(&freed)
        // The decoder asks for 10-bit buffers by `bits_per_raw_sample`, which an MPEG-TS probe can leave
        // unset; the record's bitDepthLumaMinus8 (byte 21) says it.
        if codecpar.pointee.bits_per_raw_sample == 0 {
            codecpar.pointee.bits_per_raw_sample = Int32(record[21] & 0x07) + 8
        }
        EngineLog.emit("[AnnexB] Annex B HEVC on VideoToolbox: \(source.count) B of parameter sets -> "
                       + "\(record.count) B hvcC; packets converted as they decode", category: .swPlayback)
        return true
    }

    /// Whether `payload` is Annex B: it opens with a start code and does not walk as a 4-byte
    /// length-prefixed chain (a length-prefixed packet can open with 00 00 01 when its first NAL is
    /// 256 to 511 bytes long, but then the chain walks exactly).
    static func isAnnexBPacket(_ payload: UnsafeRawBufferPointer) -> Bool {
        guard payload.count >= 4, payload[0] == 0, payload[1] == 0,
              payload[2] == 1 || (payload[2] == 0 && payload[3] == 1)
        else { return false }
        return !NALUnitChain.walksExactly(payload, lengthPrefixSize: 4)
    }

    private static func allocate(_ bytes: [UInt8]) -> UnsafeMutablePointer<UInt8>? {
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let raw = av_mallocz(bytes.count + pad) else { return nil }
        let pointer = raw.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { _ = memcpy(pointer, $0.baseAddress!, bytes.count) }
        return pointer
    }
}
