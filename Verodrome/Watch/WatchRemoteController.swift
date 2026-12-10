import Combine
import UIKit
import VerodromeKit
import WatchConnectivity
import os

/// The iPhone end of the Apple Watch remote.
///
/// Answers the watch's requests (lists, play, Shuffle All, the favorite heart) and keeps
/// it told what is playing. A request can arrive after iOS has launched the app in the
/// background, with no window, so it starts the library itself the way CarPlay does.
///
/// Does nothing on iPad, or on an iPhone without a paired watch running the app.
@MainActor
final class WatchRemoteController: NSObject {
    static let shared = WatchRemoteController()

    nonisolated private static let logger = Logger(subsystem: "com.verodrome", category: "WatchRemote")
    private static let artworkSide: CGFloat = 120

    private let catalog = WatchRemoteCatalog()
    private var session: WCSession?
    private weak var observedPlayer: PlayerFacadeImpl?
    private var playerCancellables = Set<AnyCancellable>()
    private var notificationCancellables = Set<AnyCancellable>()
    private var pushTask: Task<Void, Never>?
    /// Last state handed to the watch. Unset after an error so the next change retries.
    private var lastPushed: WatchNowPlaying??
    private var cachedArtwork: (token: String, data: Data)?

    private override init() {
        super.init()
    }

    /// Call once, at launch. Cheap when there is no watch.
    func activate() {
        guard session == nil, WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
        self.session = session
        observeNotifications()
    }

    /// Called once the library is running, by the app's launch task or by a watch
    /// request, so the watch hears about playback the app started on its own.
    func libraryDidStart() {
        observePlayerIfNeeded()
        scheduleNowPlayingPush()
    }

    // MARK: - Requests

    private func respond(to data: Data) async -> WatchResponse {
        guard let envelope = try? WatchRemote.decode(WatchRequestEnvelope.self, from: data),
              envelope.version == WatchRemote.protocolVersion
        else {
            return .failed(.unsupportedVersion)
        }
        // A background launch is given a few seconds before iOS suspends the app again;
        // ask for enough to finish starting the library and answer.
        let backgroundTask = BackgroundTask(name: "WatchRemoteRequest")
        defer { backgroundTask.end() }
        await ensureLibraryStarted()
        guard catalog.isSignedIn else { return .failed(.notSignedIn) }

        switch envelope.request {
        case .list(let list):
            return .items(catalog.items(for: list))
        case .play(let item, let list):
            return catalog.play(item, from: list) ? .started : .failed(.notFound)
        case .shuffleAll:
            // Shuffle All asks the server for random songs, so it needs the syncer that
            // start-up finds after the library is ready.
            await ensureLibrarySyncer()
            return await catalog.shuffleAll() ? .started : .failed(.notFound)
        case .toggleFavorite:
            return await toggleFavorite()
        case .nowPlaying:
            return .nowPlaying(await currentNowPlaying())
        }
    }

    /// Waits until the library and player exist. The rest of start-up, which includes a
    /// round trip to the server, carries on without holding up the answer: the watch
    /// gives up on a reply after a few seconds.
    private func ensureLibraryStarted() async {
        let kit = VerodromeKit.shared
        if !kit.isInitialized {
            // The app's own launch task does this before `initialize()`. When this
            // request is what launched the app there is no launch task, so do it here.
            // If the launch task is already running, `initialize()` joins it.
            PersistentStorage.shared.configureMainContext()
            Task { await kit.initialize() }
            // `initialize()` sets `isInitialized` before its server round trip.
            let deadline = Date.now.addingTimeInterval(20)
            while !kit.isInitialized, Date.now < deadline {
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        libraryDidStart()
    }

    private func ensureLibrarySyncer() async {
        if VerodromeKit.shared.activeLibrarySyncer == nil {
            _ = try? await VerodromeKit.shared.ensureActiveLibrarySyncer()
        }
    }

    private func toggleFavorite() async -> WatchResponse {
        guard let song = catalog.currentSong() else {
            return .failed(VerodromeKit.shared.player?.currentItem == nil ? .nothingPlaying : .cannotFavorite)
        }
        let isFavorite = !song.isFavorite
        // The server round trip can be slow or, offline, queued for later. Answer with
        // the new state without waiting for it. Without a syncer the change would only
        // be saved locally, never sent, so make sure there is one first.
        Task {
            await ensureLibrarySyncer()
            try? await LibraryActions.shared.setFavorite(song: song, isFavorite: isFavorite)
        }
        guard var state = await currentNowPlaying() else { return .failed(.nothingPlaying) }
        state.isFavorite = isFavorite
        return .nowPlaying(state)
    }

    // MARK: - Now playing

    private func observeNotifications() {
        let center = NotificationCenter.default
        // Favorite changed anywhere: the phone, CarPlay, or the watch itself.
        center.publisher(for: .songMetadataRefreshed)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let playableId = note.object as? String,
                      playableId == VerodromeKit.shared.player?.currentItem?.playableId
                else { return }
                self?.scheduleNowPlayingPush()
            }
            .store(in: &notificationCancellables)
        center.publisher(for: .accountChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleNowPlayingPush() }
            .store(in: &notificationCancellables)
        // Playback started while the watch app was not installed yet, or before this
        // session finished activating, is sent the next time the app comes forward.
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard VerodromeKit.shared.isInitialized else { return }
                self?.libraryDidStart()
            }
            .store(in: &notificationCancellables)
    }

    private func observePlayerIfNeeded() {
        guard let player = VerodromeKit.shared.player, player !== observedPlayer else { return }
        observedPlayer = player
        playerCancellables.removeAll()
        player.$currentItem
            .map { $0?.id }
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleNowPlayingPush() }
            .store(in: &playerCancellables)
        player.$isPlaying
            .removeDuplicates()
            .sink { [weak self] _ in self?.scheduleNowPlayingPush() }
            .store(in: &playerCancellables)
    }

    private var watchAppIsReachable: Bool {
        guard let session, session.activationState == .activated else { return false }
        return session.isPaired && session.isWatchAppInstalled
    }

    /// `@Published` fires before the value changes, and a skip can change the item and
    /// the play state back to back, so wait a moment and send the settled state once.
    private func scheduleNowPlayingPush() {
        guard watchAppIsReachable else { return }
        pushTask?.cancel()
        pushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            let state = await self.currentNowPlaying()
            guard !Task.isCancelled else { return }
            self.push(state)
        }
    }

    private func push(_ state: WatchNowPlaying?) {
        guard let session, watchAppIsReachable else { return }
        if let lastPushed, lastPushed == state { return }
        var context: [String: Any] = [WatchRemote.versionKey: WatchRemote.protocolVersion]
        if let state, let data = try? WatchRemote.encode(state) {
            context[WatchRemote.nowPlayingKey] = data
        }
        do {
            try session.updateApplicationContext(context)
            lastPushed = .some(state)
        } catch {
            lastPushed = nil
            Self.logger.error("now playing update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func currentNowPlaying() async -> WatchNowPlaying? {
        guard let player = VerodromeKit.shared.player, let item = player.currentItem else { return nil }
        let song = catalog.currentSong()
        let artwork = await artworkJPEG(token: item.artworkId)
        return WatchNowPlaying(
            itemId: item.id,
            title: item.title,
            artist: item.artistName,
            album: item.albumName,
            isPlaying: player.isPlaying,
            canFavorite: song != nil,
            isFavorite: song?.isFavorite ?? false,
            artwork: artwork
        )
    }

    /// A small cover for the watch's Now Playing row: the system Now Playing screen
    /// draws its own full-size cover from the info center.
    private func artworkJPEG(token: String?) async -> Data? {
        guard let token, !token.isEmpty else { return nil }
        if let cachedArtwork, cachedArtwork.token == token { return cachedArtwork.data }
        let size = ArtworkPixelSize.thumbnail
        var image = ArtworkImageCache.shared.bestAvailableImage(for: token, size: size)?.image
        if image == nil {
            image = await ArtworkResolver.shared.loadImage(for: token, kind: .album, size: size)
        }
        guard let image, let data = Self.squareJPEG(image, side: Self.artworkSide) else { return nil }
        cachedArtwork = (token, data)
        return data
    }

    private static func squareJPEG(_ image: UIImage, side: CGFloat) -> Data? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let target = CGSize(width: side, height: side)
        let scale = max(side / image.size.width, side / image.size.height)
        let drawn = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let origin = CGPoint(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2)
        let square = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: origin, size: drawn))
        }
        return square.jpegData(compressionQuality: 0.7)
    }

    fileprivate func sessionStateChanged() {
        // A newly installed watch app, or a different paired watch, has seen nothing yet.
        lastPushed = nil
        if VerodromeKit.shared.isInitialized {
            libraryDidStart()
        }
    }

    fileprivate func handleMessage(_ data: Data, reply: WatchReply) {
        Task {
            let response = await respond(to: data)
            reply.send(response)
        }
    }
}

/// Keeps the app running in the background until a request is answered, and lets go
/// if iOS runs out of patience first.
@MainActor
private final class BackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// WatchConnectivity hands the reply block over on its own queue; this carries it to
/// the main actor and back.
private final class WatchReply: @unchecked Sendable {
    private let handler: (Data) -> Void

    init(_ handler: @escaping (Data) -> Void) {
        self.handler = handler
    }

    func send(_ response: WatchResponse) {
        let data = (try? WatchRemote.encode(response))
            ?? (try? WatchRemote.encode(WatchResponse.failed(.unavailable)))
            ?? Data()
        handler(data)
    }
}

extension WatchRemoteController: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        if let error {
            Self.logger.error("session activation failed: \(error.localizedDescription, privacy: .public)")
        }
        Task { @MainActor in self.sessionStateChanged() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// The person switched to another watch. Activate again to talk to the new one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.sessionStateChanged() }
    }

    nonisolated func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        let reply = WatchReply(replyHandler)
        Task { @MainActor in self.handleMessage(messageData, reply: reply) }
    }
}
