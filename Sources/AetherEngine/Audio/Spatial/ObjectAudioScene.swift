import Foundation
#if TrueHDObjectAudio || DTSXObjectAudio
import Accelerate
#endif

/// One short window of an object-audio presentation (TrueHD Atmos, DTS:X): every element with its
/// position, metadata gain and signal level, and the level of each speaker of a layout.
///
/// For hosts that show what object audio is doing (meters, a room view). Recording is off by
/// default and costs nothing until `ObjectAudioScene.isRecording` is set: a bridge built afterwards
/// keeps a bounded queue that `AetherEngine.takeObjectAudioScenes()` drains. A host that plays the
/// stream some other way (bitstream passthrough) can decode the same packets for display with
/// `ObjectAudioSceneDecoder`.
public struct ObjectAudioScene: Sendable, Equatable {

    /// What one element of the presentation is.
    public enum ElementKind: Sendable, Equatable {
        /// A bed channel. The speaker is nil for a bed position the room model has no speaker for
        /// (screen, centre back, top centre); `position` still says where it sits.
        case bed(SpatialSpeaker?)
        /// The low-frequency effects channel. It has no position.
        case lfe
        /// A dynamic object, positioned by metadata.
        case object
    }

    public struct Element: Sendable, Equatable {
        /// The element's index in the presentation, which is also its decoded channel.
        public var index: Int
        public var kind: ElementKind
        /// Allocentric room position (see `SpatialSpeaker.roomPosition`). Nil for the LFE and for an
        /// object without metadata yet.
        public var position: SIMD3<Float>?
        /// Metadata gain, linear. Zero for an inactive object.
        public var gain: Float
        /// RMS of the element's decoded signal over the window, before `gain`. Full scale is 1.
        public var level: Float

        public var isActive: Bool { gain > 0 }

        public init(index: Int, kind: ElementKind, position: SIMD3<Float>?, gain: Float, level: Float) {
            self.index = index
            self.kind = kind
            self.position = position
            self.gain = gain
            self.level = level
        }
    }

    /// Where `speakerLevels` comes from.
    public enum SpeakerLevelSource: Sendable, Equatable {
        /// Measured on the bed the engine renders and plays.
        case rendered
        /// Each element's level times its panning gains into the layout, summed in power. Elements are
        /// treated as uncorrelated point sources; this is what a renderer would send, not a measurement.
        case estimated
    }

    /// Source time of the window's first frame, in seconds.
    public var seconds: Double
    public var duration: Double
    public var layout: SpatialSpeakerLayout
    public var elements: [Element]
    /// RMS per speaker of `layout`, in its channel order. Full scale is 1.
    public var speakerLevels: [Float]
    public var speakerLevelSource: SpeakerLevelSource

    public init(seconds: Double, duration: Double, layout: SpatialSpeakerLayout, elements: [Element],
                speakerLevels: [Float], speakerLevelSource: SpeakerLevelSource) {
        self.seconds = seconds
        self.duration = duration
        self.layout = layout
        self.elements = elements
        self.speakerLevels = speakerLevels
        self.speakerLevelSource = speakerLevelSource
    }

    private static let recordingLock = NSLock()
    nonisolated(unsafe) private static var recording = false

    /// Whether object-audio bridges built from now on record scenes. Off by default.
    public static var isRecording: Bool {
        get { recordingLock.withLock { recording } }
        set { recordingLock.withLock { recording = newValue } }
    }
}

public extension SpatialSpeaker {
    /// Allocentric position: `x` left (0) to right (1), `y` front (0) to back (1), `z` ear level (0)
    /// to ceiling (1). The LFE reports the front centre; it is never panned.
    var roomPosition: SIMD3<Float> { position }
    var isLowFrequencyEffects: Bool { isLFE }
}

#if TrueHDObjectAudio || DTSXObjectAudio

/// Builds `ObjectAudioScene`s from decoded blocks on a fixed grid of 10 ms windows. With rendered
/// output it waits for the bed covering a window and reports its levels; otherwise it estimates
/// them from the elements' panning gains.
final class ObjectAudioSceneBuilder: @unchecked Sendable {
    static let windowsPerSecond = 100
    /// Scenes kept for the host: about 40 s, more than a demuxer reads ahead.
    static let capacity = 4096
    /// Element windows waiting for their rendered bed before they go out with estimated levels.
    static let pendingLimit = 400

    let layout: SpatialSpeakerLayout
    let sampleRate: Int
    let windowFrames: Int
    let rendersOutput: Bool

    private var placement: ObjectAudioPlacement?
    private var generation = -1
    private var roles: [ObjectAudioRole] = []
    private var states: [ObjectAudioElementState?] = []
    private var gains = ObjectAudioGainSnapshot()

    private var elementWindow: Int64?
    private var elementSquares: [Double] = []
    private var estimatedSquares: [Double]
    private var elementFrames = 0

    private var renderWindow: Int64?
    private var renderSquares: [Double]
    private var renderFrames = 0

    private var pending: [ObjectAudioScene] = []
    private var pendingWindows: [Int64] = []

    private let outputLock = NSLock()
    private var output: [ObjectAudioScene] = []
    private var dropped = 0

    init(layout: SpatialSpeakerLayout, sampleRate: Int, rendersOutput: Bool) {
        self.layout = layout
        self.sampleRate = sampleRate
        self.rendersOutput = rendersOutput
        windowFrames = max(1, sampleRate / Self.windowsPerSecond)
        estimatedSquares = Array(repeating: 0, count: layout.channelCount)
        renderSquares = Array(repeating: 0, count: layout.channelCount)
    }

    /// A seek or restart: open windows and scenes still waiting for their bed are dropped, and every
    /// object waits for its next metadata. Scenes already queued for the host stay.
    func reset() {
        elementWindow = nil
        elementFrames = 0
        renderWindow = nil
        renderFrames = 0
        pending.removeAll()
        pendingWindows.removeAll()
        placement?.reset()
        for i in states.indices { states[i] = nil }
    }

    /// One decoded block whose first frame sits at `startFrame` on the source timeline, in frames at
    /// `sampleRate`. Its metadata applies from the block's start.
    func add(roles blockRoles: [ObjectAudioRole], planes: [UnsafePointer<Float>], frameCount: Int,
             updates: [ObjectAudioMetadataUpdate], configurationGeneration: Int, startFrame: Int64) {
        guard frameCount > 0 else { return }
        if placement == nil || configurationGeneration != generation || blockRoles.count != roles.count {
            closeElementWindow()
            placement = ObjectAudioPlacement(layout: layout, roles: blockRoles)
            generation = configurationGeneration
            roles = blockRoles
            states = Array(repeating: nil, count: blockRoles.count)
            elementSquares = Array(repeating: 0, count: blockRoles.count)
        }
        placement!.apply(updates)
        for update in updates {
            for (index, state) in update.states.enumerated() where index < states.count {
                if let state { states[index] = state }
            }
        }
        let window = Self.floorDiv(startFrame, Int64(windowFrames))
        if elementWindow != window {
            closeElementWindow()
            elementWindow = window
        }
        placement!.snapshot(into: &gains)
        let channels = layout.channelCount
        for e in 0..<min(planes.count, roles.count) {
            var squares: Float = 0
            vDSP_svesq(planes[e], 1, &squares, vDSP_Length(frameCount))
            elementSquares[e] += Double(squares)
            guard squares > 0 else { continue }
            let row = e * channels
            for c in 0..<channels {
                let g = gains.layoutGains[row + c]
                if g != 0 { estimatedSquares[c] += Double(g * g) * Double(squares) }
            }
        }
        elementFrames += frameCount
    }

    /// Rendered bed frames (one plane per layout channel) that play from `startFrame`.
    func addRendered(_ planes: [UnsafePointer<Float>], frameCount: Int, startFrame: Int64) {
        guard rendersOutput, frameCount > 0, planes.count >= layout.channelCount else { return }
        var done = 0
        while done < frameCount {
            let frame = startFrame + Int64(done)
            let window = Self.floorDiv(frame, Int64(windowFrames))
            if renderWindow != window {
                closeRenderWindow()
                renderWindow = window
            }
            let end = (window + 1) * Int64(windowFrames)
            let take = Int(min(Int64(frameCount - done), end - frame))
            for c in 0..<layout.channelCount {
                var squares: Float = 0
                vDSP_svesq(planes[c] + done, 1, &squares, vDSP_Length(take))
                renderSquares[c] += Double(squares)
            }
            renderFrames += take
            done += take
            if Int64(done) + startFrame == end { closeRenderWindow() }
        }
    }

    /// Scenes since the last call, oldest first.
    func take() -> [ObjectAudioScene] {
        outputLock.withLock {
            defer { output.removeAll(keepingCapacity: true) }
            return output
        }
    }

    // MARK: - Windows

    private func closeElementWindow() {
        guard let window = elementWindow, elementFrames > 0 else {
            elementWindow = nil
            return
        }
        let frames = Double(elementFrames)
        var elements: [ObjectAudioScene.Element] = []
        elements.reserveCapacity(roles.count)
        for (index, role) in roles.enumerated() {
            let state = states[index]
            let kind: ObjectAudioScene.ElementKind
            let position: SIMD3<Float>?
            let gain: Float
            switch role {
            case .object:
                kind = .object
                position = state?.position
                gain = state?.gain ?? 0
            case .bed(let speaker):
                kind = .bed(speaker)
                position = speaker.position
                gain = state?.gain ?? 1
            case .fixed(let p):
                kind = .bed(nil)
                position = p
                gain = state?.gain ?? 1
            case .lfe:
                kind = .lfe
                position = nil
                gain = state?.gain ?? 1
            }
            elements.append(.init(index: index, kind: kind, position: position, gain: gain,
                                  level: Float((elementSquares[index] / frames).squareRoot())))
        }
        let scene = ObjectAudioScene(
            seconds: Double(window * Int64(windowFrames)) / Double(sampleRate),
            duration: Double(windowFrames) / Double(sampleRate),
            layout: layout, elements: elements,
            speakerLevels: estimatedSquares.map { Float(($0 / frames).squareRoot()) },
            speakerLevelSource: .estimated)
        for i in elementSquares.indices { elementSquares[i] = 0 }
        for i in estimatedSquares.indices { estimatedSquares[i] = 0 }
        elementFrames = 0
        elementWindow = nil
        if rendersOutput {
            pending.append(scene)
            pendingWindows.append(window)
            if pending.count > Self.pendingLimit {
                emit(pending.removeFirst())
                pendingWindows.removeFirst()
            }
        } else {
            emit(scene)
        }
    }

    private func closeRenderWindow() {
        guard let window = renderWindow, renderFrames > 0 else {
            renderWindow = nil
            return
        }
        let frames = Double(renderFrames)
        let levels = renderSquares.map { Float(($0 / frames).squareRoot()) }
        for i in renderSquares.indices { renderSquares[i] = 0 }
        renderFrames = 0
        renderWindow = nil
        // Windows the bed has passed without covering them go out as they are.
        while let first = pendingWindows.first, first <= window {
            var scene = pending.removeFirst()
            pendingWindows.removeFirst()
            if first == window {
                scene.speakerLevels = levels
                scene.speakerLevelSource = .rendered
            }
            emit(scene)
        }
    }

    private func emit(_ scene: ObjectAudioScene) {
        outputLock.withLock {
            output.append(scene)
            if output.count > Self.capacity {
                output.removeFirst(output.count - Self.capacity)
                dropped += 1
            }
        }
    }

    static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
    }
}

#endif

#if TrueHDObjectAudio

/// Decodes an object-audio bitstream for display only: the elements and an estimate of the
/// speaker levels for `layout`, from packets a host also sends somewhere else (an HDMI receiver).
/// Nothing is played. One thread at a time; it does its work inside `push`.
public final class ObjectAudioSceneDecoder: @unchecked Sendable {

    public enum Codec: Sendable {
        /// TrueHD with Atmos (presentation 3 and its object audio metadata).
        case trueHD
    }

    public let layout: SpatialSpeakerLayout
    private let decoder: ObjectAudioDecoding
    private var builder: ObjectAudioSceneBuilder?
    private var originSeconds: Double?
    private var selfResets = 0
    /// Packets the decoder refused or failed on since it was created.
    public private(set) var errorCount = 0
    /// Decoded blocks since it was created.
    public private(set) var blockCount = 0

    public init(codec: Codec = .trueHD, layout: SpatialSpeakerLayout = .l714) throws {
        self.layout = layout
        switch codec {
        case .trueHD: decoder = try TrueHDObjectAudioDecoder()
        }
    }

    /// One packet whose first sample plays at `seconds` on the source timeline. Returns the scenes it
    /// completed, oldest first. The timeline is anchored on the first packet after a reset; later
    /// timestamps are not followed, so reset on a seek.
    public func push(_ bytes: UnsafeRawBufferPointer, seconds: Double) -> [ObjectAudioScene] {
        if decoder.selfResetCount != selfResets {
            selfResets = decoder.selfResetCount
            originSeconds = nil
            builder?.reset()
        }
        do {
            try decoder.push(bytes)
        } catch {
            errorCount += 1
            return builder?.take() ?? []
        }
        if originSeconds == nil, seconds.isFinite { originSeconds = seconds }
        do {
            while let block = try decoder.nextBlock() {
                blockCount += 1
                if builder?.sampleRate != block.sampleRate {
                    builder = ObjectAudioSceneBuilder(layout: layout, sampleRate: block.sampleRate, rendersOutput: false)
                }
                let origin = Int64(((originSeconds ?? 0) * Double(block.sampleRate)).rounded())
                if block.isDiscontinuity { builder!.reset() }
                builder!.add(roles: block.roles, planes: block.planes, frameCount: block.frameCount,
                             updates: block.updates, configurationGeneration: block.configurationGeneration,
                             startFrame: origin + block.inputFrameOffset)
            }
        } catch {
            errorCount += 1
        }
        return builder?.take() ?? []
    }

    /// Drop all state, for a seek. Decoding resumes at the next major sync.
    public func reset() {
        decoder.reset()
        selfResets = decoder.selfResetCount
        originSeconds = nil
        builder?.reset()
        _ = builder?.take()
    }
}

#endif
