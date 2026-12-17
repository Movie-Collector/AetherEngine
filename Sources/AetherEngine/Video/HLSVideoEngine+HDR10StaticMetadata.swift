import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

// MovieCollector patch (see apps/apple/Vendor/AetherEngine/PATCHES.md).
//
// The native route's fMP4 muxer (movenc) writes the `mdcv` and `clli` boxes only from the stream's coded
// side data, which only a container declaration fills (Matroska colour metadata, `mdcv` / `clli` in MP4).
// An MPEG-TS stream (Blu-ray m2ts) never has one, and some Matroska remuxes leave it out, though the HEVC
// SEI carries both in every IRAP. AVPlayer then has no static metadata for the HDMI infoframe and tvOS
// sends generic values: measured through an HDFury VRROOM on an Apple TV 4K (tvOS 27.2.1), 3999 / 0.005
// nit and MaxCLL/FALL 4000/1000 for a disc whose SEI says 1000 / 0 nit and 1000/73. A projector that
// tone-maps from those values shows a much darker picture.
//
// So, before the muxer is built, the SEI of the first key frames fills what the container left out, as
// coded side data on the source stream: movenc then writes the boxes, and every other reader of the
// stream (the hardware decoder's format description, the load's picture processing decision) sees the
// same values. The same sources and order as `HDR10StaticMetadataSEI.declared(by:)` and the software
// path's in-band scan (AE#957); the container's own values are never replaced.
extension HLSVideoEngine {

    /// Video packets the scan reads at most, key frames or not, before it gives up.
    static let hdr10SEIScanVideoPacketBudget = 48

    /// Fills the source stream's missing HDR10 static metadata from the SEI of its first key frames. HEVC PQ
    /// only, VOD only (a live feed cannot be rewound). Leaves the demuxer cursor where it stopped, like the
    /// framing probe: the producer seeks before it reads.
    func fillHDR10StaticMetadataFromSEI(
        demuxer: Demuxer,
        videoStreamIndex: Int32,
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        framing: VideoNALFraming?,
        isLive: Bool
    ) {
        guard !isLive, demuxer.isSourceSeekable,
              codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 else { return }
        let (declared, source) = HDR10StaticMetadataSEI.declared(by: UnsafePointer(codecpar))
        guard !declared.isComplete else { return }

        let packetFraming = framing ?? Self.hdr10SEIFraming(codecpar)
        var found = HDR10StaticMetadataSEI.Values.none
        var keyFrames = 0
        var videoPackets = 0
        scanSourceHead(demuxer: demuxer, rewind: true, readBudget: 512) { pkt in
            guard pkt.pointee.stream_index == videoStreamIndex,
                  let data = pkt.pointee.data, pkt.pointee.size > 0 else { return false }
            videoPackets += 1
            if (pkt.pointee.flags & AV_PKT_FLAG_KEY) != 0 { keyFrames += 1 }
            found = found.filling(from: HDR10StaticMetadataSEI.scan(
                UnsafePointer(data), size: Int(pkt.pointee.size), codec: .hevc, framing: packetFraming))
            return declared.filling(from: found).isComplete
                || keyFrames >= HDR10StaticMetadataSEI.keyFramesToScan
                || videoPackets >= Self.hdr10SEIScanVideoPacketBudget
        }

        let added = HDR10StaticMetadataSEI.Values(
            masteringDisplay: declared.masteringDisplay == nil ? found.masteringDisplay : nil,
            contentLightLevel: declared.contentLightLevel == nil ? found.contentLightLevel : nil)
        let wrote = Self.addHDR10CodedSideData(added, to: codecpar)
        EngineLog.emit(
            "[HLSVideoEngine] HDR10 static metadata: \(source) "
            + HardwareVideoDecoder.describe(declared)
            + (wrote.isEmpty
                ? ", none in the first \(videoPackets) video packets"
                : "; from the SEI for the fMP4 (\(wrote.joined(separator: ", "))): "
                    + HardwareVideoDecoder.describe(declared.filling(from: added))),
            category: .session
        )
    }

    /// The framing the packets most likely have when the framing probe was not conclusive: what the
    /// extradata says (an `hvcC` record means length-prefixed, anything else Annex B).
    static func hdr10SEIFraming(_ codecpar: UnsafePointer<AVCodecParameters>) -> VideoNALFraming {
        guard let extradata = codecpar.pointee.extradata, codecpar.pointee.extradata_size >= 23,
              extradata[0] == 1 else { return .annexB }
        return .lengthPrefixed(size: Int(extradata[21] & 0x03) + 1)
    }

    /// Adds the values as coded side data (the layout movenc and every FFmpeg consumer read). Returns
    /// the names of what it added; a value already declared there is left alone.
    @discardableResult
    static func addHDR10CodedSideData(
        _ values: HDR10StaticMetadataSEI.Values, to codecpar: UnsafeMutablePointer<AVCodecParameters>
    ) -> [String] {
        var added: [String] = []
        if let bytes = values.masteringDisplay, let metadata = masteringDisplayMetadata(bytes),
           av_packet_side_data_get(codecpar.pointee.coded_side_data, codecpar.pointee.nb_coded_side_data,
                                   AV_PKT_DATA_MASTERING_DISPLAY_METADATA) == nil,
           let item = av_packet_side_data_new(
               &codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
               AV_PKT_DATA_MASTERING_DISPLAY_METADATA, MemoryLayout<AVMasteringDisplayMetadata>.size, 0),
           let data = item.pointee.data {
            data.withMemoryRebound(to: AVMasteringDisplayMetadata.self, capacity: 1) { $0.pointee = metadata }
            added.append("mastering display")
        }
        if let bytes = values.contentLightLevel, bytes.count == HDR10StaticMetadataSEI.contentLightLevelSize,
           av_packet_side_data_get(codecpar.pointee.coded_side_data, codecpar.pointee.nb_coded_side_data,
                                   AV_PKT_DATA_CONTENT_LIGHT_LEVEL) == nil,
           let item = av_packet_side_data_new(
               &codecpar.pointee.coded_side_data, &codecpar.pointee.nb_coded_side_data,
               AV_PKT_DATA_CONTENT_LIGHT_LEVEL, MemoryLayout<AVContentLightMetadata>.size, 0),
           let data = item.pointee.data {
            let b = [UInt8](bytes)
            var metadata = AVContentLightMetadata()
            metadata.MaxCLL = UInt32(b[0]) << 8 | UInt32(b[1])
            metadata.MaxFALL = UInt32(b[2]) << 8 | UInt32(b[3])
            data.withMemoryRebound(to: AVContentLightMetadata.self, capacity: 1) { $0.pointee = metadata }
            added.append("content light level")
        }
        return added
    }

    /// The SEI's 24 bytes (G, B, R primaries and the white point in 0.00002 units, then peak and minimum
    /// luminance in 0.0001 nit, big endian) as FFmpeg's struct; the inverse of
    /// `HDR10StaticMetadataSEI.masteringDisplay(_:)`. nil unless 24 bytes.
    static func masteringDisplayMetadata(_ bytes: Data) -> AVMasteringDisplayMetadata? {
        guard bytes.count == HDR10StaticMetadataSEI.masteringDisplaySize else { return nil }
        let b = [UInt8](bytes)
        func u16(_ i: Int) -> Int32 { Int32(b[i]) << 8 | Int32(b[i + 1]) }
        func u32(_ i: Int) -> Int32 {
            Int32(truncatingIfNeeded: UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3]))
        }
        func chromaticity(_ i: Int) -> AVRational { AVRational(num: u16(i), den: 50_000) }
        var m = AVMasteringDisplayMetadata()
        // FFmpeg stores red, green, blue; the SEI order is green, blue, red.
        m.display_primaries = (
            (chromaticity(8), chromaticity(10)),
            (chromaticity(0), chromaticity(2)),
            (chromaticity(4), chromaticity(6)))
        m.white_point = (chromaticity(12), chromaticity(14))
        m.max_luminance = AVRational(num: u32(16), den: 10_000)
        m.min_luminance = AVRational(num: u32(20), den: 10_000)
        m.has_primaries = 1
        m.has_luminance = 1
        return m
    }
}
