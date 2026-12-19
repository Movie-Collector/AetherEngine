import AetherLibavcodec
import CoreMedia
import Dovi
import Foundation

/// MovieCollector patch 3. Shot statistics in 12-bit PQ codes, never display attachments.
public struct DolbyVisionLevel1: Equatable, Sendable {
    public let minimum: UInt16
    public let midpoint: UInt16
    public let maximum: UInt16

    // Projector playback and previews. Copy the primary trim fields while the validated RPU is
    // alive. Keep L8 display indices distinct from L2 PQ target codes.
    #if DEBUG || os(macOS) || os(tvOS)
    public struct Trim: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            case level2(pq: UInt16)
            case level8(display: UInt8)
        }
        public let target: Target
        public let slope: UInt16
        public let offset: UInt16
        public let power: UInt16
        public private(set) var saturation: UInt16 = 2048
        public private(set) var chroma: UInt16 = 2048
    }
    public private(set) var trims: [Trim] = []
    #endif

    static func read(_ data: UnsafePointer<UInt8>, size: Int, framing: VideoNALFraming) -> Self? {
        guard size > 4 else { return nil }
        var result: Self?
        var found = false
        A53SEIParser.forEachNAL(data, size, framing) { nal, count in
            guard count >= 2, (nal[0] >> 1) & 63 == 62 else { return }
            // A packet with multiple RPUs has no unambiguous association.
            guard !found else { result = nil; return }
            found = true
            guard count <= 16_384, nal[0] == 0x7c, nal[1] == 1,
                  let rpu = DoviRpuGuard.parse(nal, count) else { return }
            defer { dovi_rpu_free(rpu) }
            guard let dm = dovi_rpu_get_vdr_dm_data(rpu) else { return }
            defer { dovi_rpu_free_vdr_dm_data(dm) }
            guard let l1 = dm.pointee.dm_data.level1?.pointee,
                  l1.min_pq <= l1.avg_pq, l1.avg_pq <= l1.max_pq,
                  l1.max_pq > l1.min_pq, l1.max_pq <= 4095 else { return }
            var shot = Self(minimum: l1.min_pq, midpoint: l1.avg_pq, maximum: l1.max_pq)
            #if DEBUG || os(macOS) || os(tvOS)
            let blocks = dm.pointee.dm_data
            guard blocks.level2.len <= 16, blocks.level8.len <= 16 else { result = shot; return }
            if let list = blocks.level2.list {
                for index in 0..<Int(blocks.level2.len) {
                    guard let block = list[index]?.pointee else { continue }
                    shot.trims.append(Trim(target: .level2(pq: block.target_max_pq),
                                           slope: block.trim_slope, offset: block.trim_offset, power: block.trim_power,
                                           saturation: block.trim_saturation_gain, chroma: block.trim_chroma_weight))
                }
            }
            if let list = blocks.level8.list {
                for index in 0..<Int(blocks.level8.len) {
                    guard let block = list[index]?.pointee else { continue }
                    shot.trims.append(Trim(target: .level8(display: block.target_display_index),
                                           slope: block.trim_slope, offset: block.trim_offset, power: block.trim_power,
                                           saturation: block.trim_saturation_gain, chroma: block.trim_chroma_weight))
                }
            }
            #endif
            result = shot
        }
        return result
    }
}

/// Per decoder/reader. Match reordered pictures by exact presentation timestamp, never by
/// arrival order. A seek or missing RPU must never borrow a previous shot's statistics.
final class DolbyVisionLevel1Table: @unchecked Sendable {
    private struct Key: Hashable {
        let value: Int64
        let scale: Int32
        let epoch: Int64
        init(_ pts: CMTime) { value = pts.value; scale = pts.timescale; epoch = pts.epoch }
    }
    private let lock = NSLock()
    private struct Pending { let shot: DolbyVisionLevel1? }
    private var pending: [Key: Pending] = [:]

    func store(_ packet: UnsafePointer<AVPacket>, pts: CMTime, framing: VideoNALFraming) {
        guard pts.isNumeric else { return }
        let value = packet.pointee.data.flatMap {
            DolbyVisionLevel1.read($0, size: Int(packet.pointee.size), framing: framing)
        }
        lock.withLock {
            // Bound memory for decoder drops and pre-roll.
            if pending.count >= 64 { pending.removeAll(keepingCapacity: true) }
            // Even an untagged packet can make a pending timestamp ambiguous.
            let key = Key(pts)
            pending[key] = Pending(shot: pending[key] == nil ? value : nil)
        }
    }

    @discardableResult func take(_ pts: CMTime) -> DolbyVisionLevel1? {
        guard pts.isNumeric else { return nil }
        return lock.withLock { pending.removeValue(forKey: Key(pts))?.shot }
    }

    func reset() { lock.withLock { pending.removeAll() } }
}
