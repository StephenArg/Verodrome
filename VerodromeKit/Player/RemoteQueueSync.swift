import Foundation

/// Keeps the play queue on the server, so listening can move to another device.
///
/// The server holds one queue per user and the last writer wins, which sets the two rules
/// here. A device only saves while it is the one being listened to: opening the app restores
/// its own old queue, and saving that would wipe out what another device just left. And a
/// newer queue found on the server is offered, never applied, since taking it replaces the
/// one on this device.
@MainActor
public final class RemoteQueueSync: ObservableObject {
    /// A queue another device left behind, ready to be picked up here.
    public struct Offer: Equatable {
        public let queue: RemotePlayQueue
        public let song: IngestSong

        public var position: TimeInterval { TimeInterval(queue.positionMs) / 1000 }

        /// The app that left it, when it wasn't Verodrome. Every device running Verodrome
        /// saves under the same name, so there is nothing more to say about those.
        public var otherAppName: String? {
            guard let name = queue.changedBy, name.caseInsensitiveCompare("Verodrome") != .orderedSame else { return nil }
            return name
        }
    }

    /// What this device's player is doing.
    struct LocalQueue {
        var items: [QueueItem]
        var currentIndex: Int
        var position: TimeInterval
        var isPlaying: Bool
        var contextGeneration: Int
        /// The account whose server keeps the queue. It only knows its own songs.
        var accountKey: String?
    }

    struct Environment {
        var isEnabled: () -> Bool
        var accountKey: () -> String?
        var localQueue: () -> LocalQueue?
        /// Nil when the server can't store a queue. Throws when it can't be reached.
        var provider: () async throws -> (any PlayQueueSyncing)?
        var play: (_ items: [QueueItem], _ index: Int, _ position: TimeInterval) async -> Void
        /// Asks for time to finish a save after the app loses the foreground. Returns the
        /// call that gives it back.
        var beginBackgroundWork: () -> () -> Void = { {} }
    }

    struct Timing {
        /// Lets a burst of changes settle into one save.
        var settle: Duration = .seconds(1)
        /// How often the position is saved while a track simply plays on.
        var whilePlaying: Duration = .seconds(60)
        var minimumCheckGap: TimeInterval = 10
    }

    enum Decision: Equatable {
        case nothing, offer, saveLocal
    }

    /// What this device remembers per account between launches.
    struct Memory: Codable, Equatable {
        /// The last queue saved from here, to recognise it when the server returns it.
        var lastSaved: String?
        /// When this device was last listened to without the server hearing about it.
        var unsavedSince: Date?
        /// The list of songs last turned down, and how long that holds. Another list is
        /// offered regardless.
        var dismissedSongs: String?
        var dismissedUntil: Date?
    }

    @Published public private(set) var offer: Offer?

    /// Enough for a long evening. The server answers with every song in full each time the
    /// app is opened, so the whole of an endless shuffle is not worth sending.
    static let maximumSongs = 500
    static let playedSongsKept = 50
    /// Older queues are more likely forgotten than unfinished.
    static let maximumAge: TimeInterval = 7 * 24 * 60 * 60
    /// A dismissed queue keeps changing while the other device plays on. After this long it
    /// counts as news again.
    static let dismissalLength: TimeInterval = 30 * 60
    private static let samePlaceTolerance = 5000
    private static let memoryKeyPrefix = "remoteQueue."

    private let defaults: UserDefaults
    private let timing: Timing
    private let now: () -> Date
    private var environment: Environment?

    /// True once this device has played something since the account became active, and until
    /// it sees that another one has taken over.
    private var isArmed = false
    /// Something happened here that the server hasn't been told. Comparing positions isn't
    /// enough: a paused clock can still settle by a few milliseconds, and saving that would
    /// put this queue back over a newer one.
    private var hasChanges = false
    /// The context that was loaded when the account changed. It belongs to the last account,
    /// so it doesn't arm even while it is still playing.
    private var foreignContext: Int?
    /// This server has no such call. Asked again after the next account change or launch.
    private var isUnsupported = false
    private var settleTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var saveAgain = false
    private var playingTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?
    private var lastCheck: Date?

    init(defaults: UserDefaults = .standard, timing: Timing = Timing(), now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.timing = timing
        self.now = now
    }

    func attach(_ environment: Environment) {
        self.environment = environment
    }

    // MARK: - Player events

    func playbackChanged(isPlaying: Bool) {
        playingTask?.cancel()
        playingTask = nil
        if isPlaying {
            // Playing something here makes this the newest queue.
            offer = nil
            if let foreignContext, foreignContext == environment?.localQueue()?.contextGeneration { return }
            isArmed = true
            startPlayingSaves()
        }
        scheduleSave()
    }

    /// The playing song or the list around it changed.
    func queueChanged() {
        if let foreignContext, let local = environment?.localQueue(),
           local.isPlaying, local.contextGeneration != foreignContext {
            self.foreignContext = nil
            isArmed = true
            startPlayingSaves()
        }
        scheduleSave()
    }

    /// Drops everything that belongs to the account being left. Its queue may keep playing
    /// for a moment, and must not be saved as the next account's.
    func accountWillChange() {
        for task in [settleTask, saveTask, playingTask, checkTask] { task?.cancel() }
        (settleTask, saveTask, playingTask, checkTask) = (nil, nil, nil, nil)
        saveAgain = false
        isArmed = false
        hasChanges = false
        foreignContext = environment?.localQueue()?.contextGeneration
        isUnsupported = false
        lastCheck = nil
        offer = nil
    }

    func settingChanged(isEnabled: Bool) {
        if isEnabled {
            lastCheck = nil
            if environment?.localQueue()?.isPlaying == true { playbackChanged(isPlaying: true) }
            Task { await check() }
        } else {
            offer = nil
            settleTask?.cancel()
            playingTask?.cancel()
        }
    }

    // MARK: - Saving

    /// Saves now if anything changed, for when the app is about to be suspended.
    func saveNow() async {
        guard isArmed, hasChanges || environment?.localQueue()?.isPlaying == true else { return }
        settleTask?.cancel()
        await save()
    }

    private func scheduleSave() {
        guard isArmed, canSync else { return }
        hasChanges = true
        settleTask?.cancel()
        let delay = timing.settle
        settleTask = Task { [weak self] in
            // Pausing from the lock screen lets iOS suspend the app within moments.
            let endBackgroundWork = self?.environment?.beginBackgroundWork()
            defer { endBackgroundWork?() }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.save()
        }
    }

    private func startPlayingSaves() {
        playingTask?.cancel()
        let interval = timing.whilePlaying
        playingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.save()
            }
        }
    }

    private var canSync: Bool {
        guard let environment, !isUnsupported else { return false }
        return environment.isEnabled() && environment.accountKey() != nil
    }

    /// One save at a time, so an older queue can't land after a newer one.
    private func save() async {
        if let saveTask {
            saveAgain = true
            await saveTask.value
            return
        }
        let task = Task { [weak self] in
            repeat {
                self?.saveAgain = false
                await self?.saveOnce()
            } while self?.saveAgain == true && !Task.isCancelled
            // A cancelled run was already replaced by `accountWillChange`.
            if !Task.isCancelled { self?.saveTask = nil }
        }
        saveTask = task
        await task.value
    }

    private func saveOnce() async {
        guard canSync, let environment, let key = environment.accountKey(),
              let snapshot = environment.localQueue().flatMap(Self.snapshot) else { return }
        var memory = memory(for: key)
        // Cleared before the request, so a change made during it still counts.
        hasChanges = false
        guard snapshot.fingerprint != memory.lastSaved else { return }
        memory.unsavedSince = now()
        store(memory, for: key)
        do {
            guard let provider = try await environment.provider() else {
                isUnsupported = !Task.isCancelled
                return
            }
            try Task.checkCancellation()
            let sent = try await provider.savePlayQueue(snapshot)
            guard !Task.isCancelled else { return }
            memory.lastSaved = sent.fingerprint
            memory.unsavedSince = nil
            memory.dismissedSongs = nil
            memory.dismissedUntil = nil
            store(memory, for: key)
        } catch {
            guard !Task.isCancelled else { return }
            hasChanges = true
            note(error, while: "save")
        }
    }

    /// The part of the queue a server can hold: library songs. Nil while something else is
    /// playing, such as a radio station, so the last real queue stays where it is.
    static func snapshot(of local: LocalQueue) -> PlayQueueSnapshot? {
        func isStorable(_ item: QueueItem) -> Bool {
            guard item.kind == .song, !item.isLiveStream else { return false }
            return local.accountKey == nil || ScopedID.accountKey(of: item.playableId) == local.accountKey
        }
        guard local.items.indices.contains(local.currentIndex),
              isStorable(local.items[local.currentIndex]) else { return nil }
        return PlayQueueSnapshot(
            songIds: local.items.filter(isStorable).map { ScopedID.remoteId(of: $0.playableId) },
            currentIndex: local.items[..<local.currentIndex].filter(isStorable).count,
            positionMs: Int((max(0, local.position) * 1000).rounded())
        ).windowed(limit: maximumSongs, behind: playedSongsKept)
    }

    // MARK: - Picking up

    /// Looks for a queue left by another device. Meant for when the app comes to the front;
    /// does nothing while this device is playing.
    public func check() async {
        guard canSync, checkTask == nil, environment?.localQueue()?.isPlaying != true else { return }
        if let lastCheck, now().timeIntervalSince(lastCheck) < timing.minimumCheckGap { return }
        lastCheck = now()
        let task = Task { [weak self] in
            await self?.checkOnce()
            if !Task.isCancelled { self?.checkTask = nil }
        }
        checkTask = task
        await task.value
    }

    private func checkOnce() async {
        guard let environment, let key = environment.accountKey() else { return }
        do {
            guard let provider = try await environment.provider() else {
                isUnsupported = !Task.isCancelled
                return
            }
            try Task.checkCancellation()
            let remote = try await provider.fetchPlayQueue()
            // Playback may have started while the answer was on its way.
            let local = environment.localQueue()
            guard !Task.isCancelled, canSync, local?.isPlaying != true else { return }
            let memory = memory(for: key)
            let decision = Self.decide(remote: remote, local: local, memory: memory, now: now())
            if decision != .saveLocal, let remote, remote.snapshot.fingerprint != memory.lastSaved {
                isArmed = false
            }
            switch decision {
            case .nothing:
                offer = nil
            case .offer:
                offer = remote.flatMap { queue in queue.currentSong.map { Offer(queue: queue, song: $0) } }
            case .saveLocal:
                offer = nil
                await save()
            }
        } catch {
            guard !Task.isCancelled else { return }
            note(error, while: "check")
        }
    }

    static func decide(remote: RemotePlayQueue?, local: LocalQueue?, memory: Memory, now: Date) -> Decision {
        let current = local.flatMap(snapshot)
        // Listening done offline here, after whatever the server knows about.
        if let unsaved = memory.unsavedSince, current != nil, unsaved > (remote?.changed ?? .distantPast) {
            return .saveLocal
        }
        guard let remote, let song = remote.currentSong else { return .nothing }
        if remote.snapshot.fingerprint == memory.lastSaved { return .nothing }
        if let changed = remote.changed {
            if now.timeIntervalSince(changed) > maximumAge { return .nothing }
            if let dismissed = memory.dismissedUntil, changed <= dismissed,
               remote.snapshot.songsFingerprint == memory.dismissedSongs { return .nothing }
        }
        // Already here, whatever the lists around the song look like.
        if let current, current.songIds[current.currentIndex] == song.id,
           abs(current.positionMs - remote.positionMs) < samePlaceTolerance {
            return .nothing
        }
        return .offer
    }

    /// Replaces this device's queue with the offered one and plays on from its position.
    public func acceptOffer() async {
        guard let offer, let environment else { return }
        self.offer = nil
        let duration = offer.song.duration ?? 0
        // The other device had all but finished the song.
        let position = duration > 0 && offer.position > duration - 3 ? 0 : offer.position
        let account = environment.accountKey()
        await environment.play(
            offer.queue.songs.map { QueueItem.from($0, account: account) },
            offer.queue.currentIndex,
            position
        )
    }

    public func dismissOffer() {
        guard let offer else { return }
        self.offer = nil
        guard let key = environment?.accountKey() else { return }
        var memory = memory(for: key)
        memory.dismissedSongs = offer.queue.snapshot.songsFingerprint
        memory.dismissedUntil = (offer.queue.changed ?? now()).addingTimeInterval(Self.dismissalLength)
        store(memory, for: key)
    }

    // MARK: - Support

    private func note(_ error: Error, while action: String) {
        if SubsonicServerApi.meansUnsupported(error) { isUnsupported = true }
        Task { await EventLogger.shared.info("queue-sync", "Queue \(action) failed: \(error.localizedDescription)") }
    }

    func memory(for key: String) -> Memory {
        defaults.data(forKey: Self.memoryKeyPrefix + key)
            .flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } ?? Memory()
    }

    private func store(_ memory: Memory, for key: String) {
        guard let data = try? JSONEncoder().encode(memory) else { return }
        defaults.set(data, forKey: Self.memoryKeyPrefix + key)
    }
}
