#if DEBUG || os(macOS)
import Foundation
import CoreVideo
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// Immutable after leaving the decode queue. Both comparison images come from this single decode.
public struct HDRComparisonSource: @unchecked Sendable {
    public let pixels: CVPixelBuffer
    public let seconds: Double
    public let metadata: VideoFrameSourceMetadata
}

/// Only on the extractor's serial queue. Keep the frame at or immediately before the paused
/// source clock. A sparse seek, an untagged frame or a missing timestamp must not yield a
/// plausible-looking but unrelated photo.
final class HDRFrameSelection {
    let target: Double
    let duration: Double
    private var metadata: HDR10StaticMetadataSEI.Values
    private let framing: VideoNALFraming?
    private let level1Table = DolbyVisionLevel1Table()
    private var level1: DolbyVisionLevel1?
    private var selected: UnsafeMutablePointer<AVFrame>?
    private var timestamp = -Double.infinity
    var timingOnly = false
    // A bounded Mac preview consumes each decoded image synchronously.
    // No queue of retained UHD frames or second seek for the B side.
    var consume: ((HDRComparisonSource) -> Bool)?
    private(set) var failed = false
    private(set) var interval: Range<Double>?

    init(target: Double, duration: Double, metadata: HDR10StaticMetadataSEI.Values, framing: VideoNALFraming?) {
        self.framing = framing
        self.target = target
        self.duration = duration
        self.metadata = metadata
    }

    deinit { av_frame_free(&selected) }

    func record(_ packet: UnsafePointer<AVPacket>, timeBase: AVRational) {
        guard let framing else { return }
        level1Table.store(packet, pts: SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase),
                          framing: framing)
    }

    func accept(_ frame: UnsafeMutablePointer<AVFrame>, timeBase: AVRational) -> Bool {
        let pts = frame.pointee.best_effort_timestamp == Int64.min ? frame.pointee.pts : frame.pointee.best_effort_timestamp
        guard pts != Int64.min, timeBase.den > 0 else { return false }
        let seconds = Double(pts) * Double(timeBase.num) / Double(timeBase.den)
        let epsilon = 0.000_01
        if timingOnly {
            // Wait for the next displayed frame, even on an exact hit. Never
            // synthesize a frame boundary from the nominal frame rate.
            if seconds > target + epsilon {
                if timestamp.isFinite, seconds - timestamp <= duration * 2 + 0.002 {
                    interval = timestamp..<seconds
                }
                return true
            }
            if seconds >= target - duration - 0.002 { timestamp = max(timestamp, seconds) }
            return false
        }
        if consume == nil && seconds > target + epsilon && (selected != nil || seconds - target > duration) { return true }
        metadata = HDR10StaticMetadataSEI.fromFrameSideData(frame).filling(from: metadata)
        let shot = level1Table.take(SourceTimestampBounds.cmTime(ticks: pts, timeBase: timeBase))
        if let consume {
            guard seconds >= target - epsilon else { return false }
            guard seconds > timestamp else { failed = true; return true }
            timestamp = seconds
            level1 = frame.pointee.pts == pts ? shot : nil
            return autoreleasepool {
                guard let source = convert(frame) else { failed = true; return true }
                return !consume(source)
            }
        }
        if seconds >= target - duration - 0.002, seconds > timestamp {
            av_frame_free(&selected)
            selected = av_frame_clone(frame)
            timestamp = seconds
            // An inferred clock may select a still, but cannot prove RPU identity.
            level1 = frame.pointee.pts == pts ? shot : nil
        }
        return seconds >= target - epsilon
    }

    func result() -> HDRComparisonSource? {
        guard let selected else { return nil }
        return convert(selected)
    }

    private func convert(_ f: UnsafeMutablePointer<AVFrame>) -> HDRComparisonSource? {
        guard f.pointee.color_trc == AVCOL_TRC_SMPTE2084,
              f.pointee.color_primaries == AVCOL_PRI_BT2020,
              f.pointee.colorspace == AVCOL_SPC_BT2020_NCL,
              f.pointee.color_range != AVCOL_RANGE_JPEG,
              f.pointee.format == AV_PIX_FMT_YUV420P10LE.rawValue || f.pointee.format == AV_PIX_FMT_P010LE.rawValue
        else { return nil }
        let w = f.pointee.width, h = f.pointee.height
        guard w > 0, h > 0, w <= 4096, h <= 2160, w % 2 == 0, h % 2 == 0 else { return nil }
        var output: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: String],
                                           kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(nil, Int(w), Int(h), kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                  attributes as CFDictionary, &output) == kCVReturnSuccess, let output,
              let sws = sws_getContext(w, h, AVPixelFormat(rawValue: f.pointee.format), w, h, AV_PIX_FMT_P010LE,
                                       Int32(SWS_POINT.rawValue), nil, nil, nil) else { return nil }
        defer { sws_freeContext(sws) }
        SoftwareVideoDecoder.scale(f, into: output, with: sws)
        let tags = ColorAttachments.presented(ColorDescription(frame: f))
        CVBufferSetAttachment(output, kCVImageBufferColorPrimariesKey, tags.primaries, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferTransferFunctionKey, tags.transfer, .shouldPropagate)
        CVBufferSetAttachment(output, kCVImageBufferYCbCrMatrixKey, tags.matrix, .shouldPropagate)
        SoftwareVideoDecoder.attachChromaLocation(f.pointee.chroma_location, to: output)
        SoftwareVideoDecoder.setHDR10(metadata, on: output)
        let hdr = HDR10StaticMetadata(masteringDisplayColorVolume: metadata.masteringDisplay,
                                      contentLightLevel: metadata.contentLightLevel)
        var info = VideoFrameSourceMetadata(
            masteringPeakNits: hdr?.masteringPeakNits ?? 0, masteringMinNits: hdr?.masteringMinNits ?? 0,
            maxCLL: hdr?.maxCLL ?? 0, maxFALL: hdr?.maxFALL ?? 0)
        info.dolbyVisionLevel1 = level1
        return HDRComparisonSource(pixels: output, seconds: timestamp, metadata: info)
    }
}
#endif
