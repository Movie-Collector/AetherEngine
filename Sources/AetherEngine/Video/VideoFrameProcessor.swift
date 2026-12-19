import CoreMedia
import CoreVideo
import Metal

/// MovieCollector patch (PATCHES.md, change 3): an app-supplied GPU stage for the picture processing route
/// (#957), set as `VideoProcessingOptions.frameProcessor`. The route, its checks (HDR10 only, no Dolby
/// Vision, no HDR10+, an HDR panel) and its pipeline stay the engine's; each frame the BT.2390 stage would
/// map goes to the processor instead.
///
/// `encode` is called on one thread, in decode order. The engine commits the returned command buffer, keeps
/// up to two frames in flight, delivers `output` once the work completed, and applies its own failure and
/// frame-budget rules (the stage switches itself off for the title as the built-in one does).
public protocol VideoFrameProcessor: AnyObject, Sendable {
    var wantsDolbyVisionLevel1: Bool { get }
    /// A different output transfer cannot safely interleave original frames.
    /// The host must coordinate a reload before returning to the source.
    var requiresMappedFrames: Bool { get }
    func droppedUnmappedFrame()
    func resetFrameHistory()

    /// Encodes one frame. `input` is 8 or 10-bit 4:2:0, PQ; `picture` is its clean aperture (even origin
    /// and size); `source` is the frame's own HDR10 metadata, else the stream's. Returns nil to drop (requiresMappedFrames) or deliver
    /// `input` unchanged. The output's attachments are the processor's to set, the HDR10 metadata included.
    func encode(_ input: CVPixelBuffer, picture: CGRect, pts: CMTime, source: VideoFrameSourceMetadata) throws
        -> VideoFrameProcessorWork?
}

public extension VideoFrameProcessor {
    var wantsDolbyVisionLevel1: Bool { false }
    var requiresMappedFrames: Bool { false }
    func droppedUnmappedFrame() {}
    func resetFrameHistory() {}
}

/// The HDR10 static metadata a frame carries (or its stream declares). 0 means unknown.
public struct VideoFrameSourceMetadata: Sendable, Equatable {
    public var masteringPeakNits: Double
    public var masteringMinNits: Double
    public var maxCLL: Int
    public var maxFALL: Int
    public var dolbyVisionLevel1: DolbyVisionLevel1?

    public init(masteringPeakNits: Double, masteringMinNits: Double, maxCLL: Int, maxFALL: Int) {
        self.masteringPeakNits = masteringPeakNits
        self.masteringMinNits = masteringMinNits
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }

    init(_ values: HDR10StaticMetadata) {
        self.init(masteringPeakNits: values.masteringPeakNits, masteringMinNits: values.masteringMinNits,
                  maxCLL: values.maxCLL, maxFALL: values.maxFALL)
    }
}

/// One frame's work: `commandBuffer`, not yet committed, writes `output`. `retained` is held until the
/// work completed (texture wrappers, the texture cache).
public struct VideoFrameProcessorWork: @unchecked Sendable {
    public let commandBuffer: MTLCommandBuffer
    public let output: CVPixelBuffer
    public let retained: [AnyObject]

    public init(commandBuffer: MTLCommandBuffer, output: CVPixelBuffer, retained: [AnyObject] = []) {
        self.commandBuffer = commandBuffer
        self.output = output
        self.retained = retained
    }
}
