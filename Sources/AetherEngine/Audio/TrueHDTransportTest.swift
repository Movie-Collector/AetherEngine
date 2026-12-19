#if DEBUG
import os

/// MovieCollector patch 10. One test per TrueHD producer. A change takes effect
/// at a complete IEC 61937 burst boundary, before the renderer's queue.
public final class TrueHDTransportTest: Sendable {
    public enum Order: String, CaseIterable, Sendable {
        case original = "Original"
        case centerLFE = "Swap 3 and 4"
        case surrounds = "Swap 5–6 with 7–8"
        case both = "Both swaps"

        // Treat these as transport words, never as amplitudes. Each HDMI frame
        // has eight consecutive 16-bit words. Preserve both bytes of each word.
        fileprivate func apply(to bytes: inout [UInt8]) {
            guard self != .original else { return }
            let front = self == .centerLFE || self == .both
            let rear = self == .surrounds || self == .both
            bytes.withUnsafeMutableBufferPointer { b in
                for i in stride(from: 0, to: b.count, by: 16) {
                    if front {
                        b.swapAt(i + 4, i + 6)
                        b.swapAt(i + 5, i + 7)
                    }
                    if rear {
                        for j in 8...11 { b.swapAt(i + j, i + j + 4) }
                    }
                }
            }
        }
    }

    public struct Status: Sendable {
        public fileprivate(set) var order: Order = .original
        public fileprivate(set) var bursts = 0
        public fileprivate(set) var errors = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: Status())
    public var status: Status { state.withLock { $0 } }

    public func select(_ order: Order) {
        state.withLock { if $0.order != order { $0 = Status(order: order) } }
    }

    func recordError() { state.withLock { $0.errors += 1 } }

    func prepare(_ bytes: inout [UInt8]) {
        let burstSize = 61_440
        guard !bytes.isEmpty, bytes.count.isMultiple(of: burstSize) else {
            recordError()
            return
        }
        let count = bytes.count / burstSize
        let order = state.withLock { s in
            s.bursts += count
            return s.order
        }
        order.apply(to: &bytes)
    }
}

extension AetherEngine {
    public var trueHDTransportTest: TrueHDTransportTest? { softwareHost?.trueHDTransportTest }
}
#endif
