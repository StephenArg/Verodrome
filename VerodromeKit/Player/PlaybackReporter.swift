import Foundation

/// What this device is doing, as told to the server.
public struct PlaybackReport: Sendable, Equatable {
    public enum State: String, Sendable {
        case playing, paused, stopped
    }

    public var songId: String
    public var state: State
    public var positionMs: Int
    public var rate: Float

    public init(songId: String, state: State, positionMs: Int, rate: Float = 1) {
        self.songId = songId
        self.state = state
        self.positionMs = positionMs
        self.rate = rate
    }

    /// Made up once per installation, so a server can tell two devices of one user apart.
    static let deviceId: String = {
        let key = "playbackReport.deviceId"
        if let stored = UserDefaults.standard.string(forKey: key) { return stored }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: key)
        return created
    }()
}

/// Keeps the server's idea of what is playing here up to date.
///
/// The server works out the position by itself while a song plays, so this only speaks up
/// when that would be wrong: another song, a pause, a seek, another speed. `playbackChanged`
/// may be called as often as the clock ticks.
@MainActor
final class PlaybackReporter {
    struct Playback: Equatable {
        var songId: String
        var entryId: UUID
        var position: TimeInterval
        var rate: Float
        var isPlaying: Bool
        /// Not making sound yet. The position may still be the last song's.
        var isLoading: Bool
    }

    struct Environment {
        var isEnabled: () -> Bool
        /// Nil while nothing is loaded, or something a server can't look up by id.
        var playback: () -> Playback?
        var send: (PlaybackReport) async throws -> Void
        /// Asks for time to finish after the app loses the foreground. Returns the call
        /// that gives it back.
        var beginBackgroundWork: () -> () -> Void = { {} }
    }

    struct Timing {
        /// Lets skipping through songs or dragging the slider settle into one report.
        var settle: Duration = .seconds(1)
        var retry: Duration = .seconds(30)
    }

    /// How far the server's estimate may be off before it is corrected.
    static let driftTolerance: TimeInterval = 3

    private struct Sent {
        var entryId: UUID
        var songId: String
        var state: PlaybackReport.State
        var position: TimeInterval
        var rate: Float
        var date: Date

        func position(at now: Date) -> TimeInterval {
            state == .playing ? position + now.timeIntervalSince(date) * Double(rate) : position
        }
    }

    private let timing: Timing
    private let now: () -> Date
    private var environment: Environment?
    /// What the server believes. Nil when it has no entry for this device.
    private var lastSent: Sent?
    private var sendTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    init(timing: Timing = Timing(), now: @escaping () -> Date = { Date() }) {
        self.timing = timing
        self.now = now
    }

    func attach(_ environment: Environment) {
        self.environment = environment
    }

    func playbackChanged() {
        guard sendTask == nil, retryTask == nil, nextUpdate() != nil else { return }
        let settle = timing.settle
        sendTask = Task { [weak self] in
            // Pausing from the lock screen lets iOS suspend the app within moments.
            let endBackgroundWork = self?.environment?.beginBackgroundWork()
            defer { endBackgroundWork?() }
            repeat {
                try? await Task.sleep(for: settle)
                guard !Task.isCancelled, await self?.sendNext() == true else { break }
            } while self?.nextUpdate() != nil
            // A cancelled run was already replaced by `accountWillChange`.
            if !Task.isCancelled { self?.sendTask = nil }
        }
    }

    /// Drops everything that belongs to the account being left. Its entry on the server
    /// runs out by itself.
    func accountWillChange() {
        sendTask?.cancel()
        retryTask?.cancel()
        (sendTask, retryTask) = (nil, nil)
        lastSent = nil
    }

    /// One report at a time, so an older one can't land after a newer one. False when the
    /// server wasn't reached.
    private func sendNext() async -> Bool {
        guard let environment, let update = nextUpdate() else { return true }
        do {
            try await environment.send(PlaybackReport(
                songId: update.songId,
                state: update.state,
                positionMs: Int((max(0, update.position) * 1000).rounded()),
                rate: update.rate
            ))
        } catch where !Self.isRefusal(error) {
            guard !Task.isCancelled else { return false }
            let delay = timing.retry
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                self?.retryTask = nil
                self?.playbackChanged()
            }
            return false
        } catch {
            // It won't take this one, for example a song it no longer has. Asking again
            // would get the same answer, so carry on as if it had been told.
        }
        guard !Task.isCancelled else { return false }
        lastSent = update.state == .stopped ? nil : update
        return true
    }

    private static func isRefusal(_ error: Error) -> Bool {
        error is XmlParseError || SubsonicServerApi.meansUnsupported(error)
    }

    /// What to tell the server now, or nil while its own estimate still holds.
    private func nextUpdate() -> Sent? {
        guard let environment else { return nil }
        let now = now()

        func stopped() -> Sent? {
            guard var update = lastSent else { return nil }
            update.position = update.position(at: now)
            update.state = .stopped
            update.date = now
            return update
        }

        // Also reached when the setting is turned off, which takes the entry away.
        guard environment.isEnabled(), let current = environment.playback() else { return stopped() }
        if current.isPlaying, current.isLoading { return nil }

        let update = Sent(
            entryId: current.entryId,
            songId: current.songId,
            state: current.isPlaying ? .playing : .paused,
            position: current.position,
            rate: current.rate,
            date: now
        )
        // A song that is only parked here is not being listened to: another one than was
        // playing, or the same one back at its beginning. Both are how a queue ends.
        let isParked = !current.isPlaying && current.position < 1
        guard let lastSent, lastSent.entryId == current.entryId, !isParked else {
            return current.isPlaying ? update : stopped()
        }
        if update.state == lastSent.state,
           update.state == .paused || update.rate == lastSent.rate,
           abs(update.position - lastSent.position(at: now)) < Self.driftTolerance {
            return nil
        }
        return update
    }
}
