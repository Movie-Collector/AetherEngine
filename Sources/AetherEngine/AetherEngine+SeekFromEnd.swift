import Foundation

// MovieCollector patch (Vendor/AetherEngine/PATCHES.md, changes 6 and 7): seeking a VOD session
// that reached `.ended`, and keeping an end that arrives while a load or seek is still settling.

extension AetherEngine {
    /// Change 6: whether a host `seek(to:)` on a session in `.ended` resumes it at the target instead
    /// of being ignored. VOD video sessions only, whose native (AVPlayer) or software host stays
    /// mounted after the end: the native item can seek back from its end (AE#1113 does it too) and
    /// the software host clears its end flags on every seek. Live, audio-only and torn-down sessions
    /// keep the upstream rule (`.ended` is terminal).
    nonisolated static func seekFromEndResumes(
        state: PlaybackState, isLive: Bool, hasVideoHost: Bool, hasAudioOnlyHost: Bool
    ) -> Bool {
        state == .ended && !isLive && hasVideoHost && !hasAudioOnlyHost
    }

    /// Change 7: the state a load's autostart publishes after it started the host, or nil to keep
    /// the current one. An item that ended during the load (a start position in the last frames of a
    /// short item) has published `.ended` through the host's end sink, and the host will not report
    /// that end again, so `.playing` over it would leave a session that never ends.
    nonisolated static func autostartState(from current: PlaybackState) -> PlaybackState? {
        current == .ended ? nil : .playing
    }

    /// Change 6: what a seek out of `.ended` does once the public `seek(to:)` returns.
    enum SeekFromEndSettlement: Equatable {
        /// The seek landed on a stopped transport: play.
        case play
        /// A newer seek owns the landing; its own `seek(to:)` settles the owed play.
        case wait
        /// Nothing to do (rejected, ended again, failed, stopped, or another load).
        case drop
    }

    nonisolated static func seekFromEndSettlement(
        owedGeneration: UInt64, loadGeneration: UInt64, state: PlaybackState
    ) -> SeekFromEndSettlement {
        guard owedGeneration == loadGeneration else { return .drop }
        switch state {
        case .paused, .playing: return .play
        case .seeking, .loading: return .wait
        case .idle, .ended, .error: return .drop
        }
    }

    /// Change 6: called by `seek(to:exact:)` before the seek. On an ended VOD video session it lets
    /// that seek through the `.ended` guard and owes the session a `play()` once it lands.
    func armSeekFromEnd() {
        guard Self.seekFromEndResumes(
            state: state, isLive: isLive,
            hasVideoHost: nativeHost != nil || softwareHost != nil,
            hasAudioOnlyHost: audioHost != nil || audioAVPlayerActive
        ) else { return }
        seekFromEndPlayOwed = loadGeneration
    }

    /// Change 6: called by `seek(to:exact:)` after the seek returned. Plays a session that a seek
    /// out of `.ended` landed on a stopped transport (the item ended with the player's rate at 0, the
    /// software host with its loops parked). The host is started directly rather than through
    /// `play()`: on an item shorter than `endOfMediaEpsilonSeconds` every position reads as the end,
    /// and `play()` would rewind to 0 (#164) instead of playing from the target.
    func settleSeekFromEnd() {
        guard let owed = seekFromEndPlayOwed else { return }
        switch Self.seekFromEndSettlement(owedGeneration: owed, loadGeneration: loadGeneration, state: state) {
        case .wait:
            return
        case .drop:
            seekFromEndPlayOwed = nil
        case .play:
            seekFromEndPlayOwed = nil
            if let host = softwareHost {
                host.play()
            } else {
                nativeHost?.play()
            }
            if state == .paused { state = .playing }
            EngineLog.emit("[AetherEngine] seek from .ended landed; playing from \(String(format: "%.2f", currentTime))s", category: .engine)
        }
    }
}
